defmodule Rediscl.Driver do
  @moduledoc false
  use GenServer, restart: :temporary

  alias Rediscl.RESP2
  alias Rediscl.RESP2.SimpleReplies

  @type endpoint :: {:inet.ip_address(), :inet.port_number()} | {:local, binary()}
  @typep owner_endpoint :: endpoint() | {charlist(), :inet.port_number()}
  @type deadline :: integer()
  @type reason ::
          :closed
          | :busy
          | :deadline_exceeded
          | :invalid_command
          | :limit_exceeded
          | :outcome_unknown
          | :protocol_error

  @max_timeout 4_294_967_295
  @request_modes [:command, :query, :query_pipe]
  # Only the verified OTP22 build can extend numeric credit to query pipelines.
  @pipeline_credit System.otp_release() == "22"

  # Connect in the owner process after linking so failed connects stop normally.
  # Only :owner_connect resolves host names and enables TCP keepalive.
  @spec start_link(owner_endpoint(), deadline(), :connect | :owner_connect) ::
          {:ok, pid()} | {:error, :deadline_exceeded | :connection_failed}
  def start_link(endpoint, deadline, mode \\ :connect) do
    request = {mode, endpoint, deadline}

    with {:ok, pid} <- otp_call(fn -> GenServer.start_link(__MODULE__, self()) end),
         :ok <- otp_call(fn -> GenServer.call(pid, request, :infinity) end) do
      {:ok, pid}
    else
      {:error, :deadline_exceeded} -> {:error, :deadline_exceeded}
      _ -> {:error, :connection_failed}
    end
  end

  # Trusted, preapproved one-command/one-reply vectors only. No session mode
  # changes, unsolicited pushes or pipelines. The driver owns the only timeout.
  @spec command(pid(), list(), deadline()) :: {:ok, RESP2.value()} | {:error, reason()}
  def command(pid, args, deadline) do
    otp_call(fn -> GenServer.call(pid, {:command, args, deadline}, :infinity) end)
  end

  # Pool queries take any command with one reply and return plain values. The
  # typed command/3 above stays separate for isolated connections.
  @doc false
  @spec query(pid(), list(), deadline()) :: {:ok, term()} | {:error, term()}
  def query(pid, args, deadline) do
    call = {:query, args, deadline}

    with {:ok, value} <- otp_call(fn -> GenServer.call(pid, call, :infinity) end) do
      query_reply(value)
    end
  end

  @doc false
  @spec query_pipe(pid(), [list()], deadline()) :: [tuple()] | {:error, reason()}
  def query_pipe(_, [], _), do: []

  def query_pipe(pid, commands, deadline) do
    call = {:query_pipe, commands, deadline}

    with {:ok, values} <- otp_call(fn -> GenServer.call(pid, call, :infinity) end) do
      Enum.map(values, &query_reply/1)
    end
  end

  defp query_reply({:error, message}), do: {:error, message}
  defp query_reply(value), do: {:ok, query_value(value)}

  # Nested errors occupy an array position, not a new command slot.
  defp query_value({:integer, n}), do: Integer.to_string(n)
  defp query_value({kind, nil}) when kind in [:array, :bulk], do: :undefined
  defp query_value({:array, items}), do: Enum.map(items, &query_value/1)
  defp query_value({kind, data}) when kind in [:simple, :bulk, :error], do: data

  # Internal, monitored Owner path. Reuse the same send, timer and reply logic
  # as synchronous calls without depending on OTP 23 request aliases.
  @doc false
  @spec request(
          pid(),
          {:connect, endpoint(), deadline()}
          | {:owner_connect, owner_endpoint(), deadline()}
          | {:command, list(), deadline()}
        ) :: reference()
  def request(driver, message) do
    ref = make_ref()
    GenServer.cast(driver, {:request, self(), ref, message})
    ref
  end

  # Startup maps both exit categories to a connection failure. For commands,
  # an unexpected exit may mean the server already applied the write.
  defp otp_call(operation) do
    operation.()
  catch
    :exit, {:noproc, _} -> {:error, :closed}
    :exit, {:normal, _} -> {:error, :closed}
    :exit, _ -> {:error, :outcome_unknown}
  end

  @spec close(pid()) :: :ok
  def close(pid) do
    GenServer.call(pid, :close, :infinity)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(owner) do
    # A normal owner exit would otherwise be ignored by a linked process.
    state = %{
      owner: owner,
      owner_ref: Process.monitor(owner),
      socket: nil,
      request: nil,
      single_window: :once,
      now: fn -> System.monotonic_time(:millisecond) end,
      connect: &:gen_tcp.connect/4,
      send: &:gen_tcp.send/2
    }

    {:ok, state}
  end

  @impl true
  def handle_cast({:request, owner, ref, message}, %{owner: owner} = state)
      when is_reference(ref) do
    from = {owner, {__MODULE__, self(), ref}}

    case handle_call(message, from, state) do
      {:reply, reply, next} ->
        GenServer.reply(from, reply)
        {:noreply, next}

      {:stop, reason, reply, next} ->
        GenServer.reply(from, reply)
        {:stop, reason, next}

      pending ->
        pending
    end
  end

  def handle_cast(_, state), do: {:noreply, state}

  @impl true
  def handle_call(
        {mode, endpoint, deadline},
        {owner, _},
        %{owner: owner, socket: nil} = state
      )
      when mode in [:connect, :owner_connect] do
    case connect(state, mode, endpoint, deadline) do
      {:ok, socket} ->
        connected = %{state | socket: socket}

        cond do
          expired?(state, deadline) ->
            {:stop, :normal, {:error, :deadline_exceeded}, connected}

          arm(socket) == :ok ->
            {:reply, :ok, %{connected | single_window: single_window(socket, endpoint)}}

          true ->
            {:stop, :normal, {:error, :connection_failed}, connected}
        end

      {:error, reason} ->
        {:stop, :normal, {:error, reason}, state}
    end
  end

  def handle_call(:close, _from, state), do: {:stop, :normal, :ok, state}

  def handle_call({mode, _, _}, _from, %{request: request} = state)
      when mode in @request_modes and request != nil,
      do: {:reply, {:error, :busy}, state}

  def handle_call({mode, args, deadline}, from, state) when mode in @request_modes do
    with false <- expired?(state, deadline),
         {:ok, data, count} <- encode(mode, args) do
      prepare_send(state, from, data, deadline, count, mode)
    else
      true -> {:reply, {:error, :deadline_exceeded}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp encode(:command, args) do
    with {:ok, data} <- RESP2.encode(args), do: {:ok, data, nil}
  end

  defp encode(:query, command) do
    with {:ok, frame} <- RESP2.encode_query(command), do: {:ok, frame, nil}
  end

  defp encode(:query_pipe, commands), do: encode_pipe(commands, 0, [])

  # Validate every command before the first byte is sent.
  defp encode_pipe([], count, frames) when count > 0, do: {:ok, Enum.reverse(frames), count}

  defp encode_pipe([command | rest], count, frames) do
    with {:ok, frame} <- RESP2.encode_query(command),
         do: encode_pipe(rest, count + 1, [frame | frames])
  end

  defp encode_pipe(_, _, _), do: {:error, :invalid_command}

  @impl true
  def handle_info({:tcp, socket, _}, %{socket: socket, request: nil} = state),
    do: {:stop, :normal, state}

  def handle_info({:tcp, socket, chunk}, %{socket: socket, request: request} = state) do
    if expired?(state, request.deadline) do
      {:stop, :normal, state}
    else
      result = decode(request, chunk)

      if expired?(state, request.deadline) do
        {:stop, :normal, state}
      else
        receive_result(result, state)
      end
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state), do: {:stop, :normal, state}
  def handle_info({:tcp_error, socket, _}, %{socket: socket} = state), do: {:stop, :normal, state}

  # A delayed passive notification may follow a newer arm. Never grant credit here.
  def handle_info({:tcp_passive, _socket}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, owner, _}, %{owner: owner, owner_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info(
        {:DOWN, ref, :process, caller, _},
        %{request: %{from: {caller, _}, ref: ref} = request} = state
      )
      when not is_map_key(request, :owner_call),
      do: {:stop, :normal, state}

  def handle_info({:deadline, ref}, %{request: %{ref: ref} = request} = state) do
    if expired?(state, request.deadline) do
      {:stop, :normal, state}
    else
      {:noreply, %{state | request: schedule(state, request)}}
    end
  end

  # A cancelled timer may already be in the mailbox. Never reuse a request ref.
  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    if state.socket, do: :gen_tcp.close(state.socket)
    if state.request, do: reply(state.request, {:error, :outcome_unknown})
    :ok
  end

  # Managed connections opt into name resolution and TCP keepalive. The
  # linked Driver can be killed even while the resolver is still blocked.
  defp connect(state, mode, endpoint, deadline) do
    case {mode, endpoint} do
      {:owner_connect, {name, port}} when is_list(name) and port in 0..65_535 ->
        connect_name(state, name, port, deadline, [:inet6, :inet])

      _ ->
        dial(state, mode, endpoint, deadline)
    end
  catch
    _, _ -> {:error, :connection_failed}
  end

  defp connect_name(_, _, _, _, []), do: {:error, :connection_failed}

  defp connect_name(state, name, port, deadline, [family | rest]) do
    # Try IPv6 first, then IPv4 if no connection was made. No retry after
    # acquiring a socket, even if arming, AUTH, SELECT or PING fails.
    with timeout when timeout > 0 <- remaining(state, deadline),
         {:ok, addresses} <- :inet.getaddrs(name, family, timeout) do
      addresses
      |> Enum.uniq()
      |> Enum.reduce_while({:error, :connection_failed}, fn ip, _ ->
        case dial(state, :owner_connect, {ip, port}, deadline) do
          {:error, :connection_failed} = failed -> {:cont, failed}
          result -> {:halt, result}
        end
      end)
    else
      0 -> {:error, :deadline_exceeded}
      {:error, _} -> {:error, :connection_failed}
    end
    |> case do
      {:error, :connection_failed} -> connect_name(state, name, port, deadline, rest)
      result -> result
    end
  end

  defp dial(state, mode, endpoint, deadline) do
    case remaining(state, deadline) do
      0 -> {:error, :deadline_exceeded}
      timeout -> open_socket(state.connect, endpoint, mode, timeout)
    end
  end

  defp open_socket(connect, {:local, path}, _, timeout) when is_binary(path),
    do: open_socket(connect, {:local, path}, 0, [], timeout)

  defp open_socket(connect, {ip, port}, mode, timeout) when tuple_size(ip) in [4, 8] do
    family = if tuple_size(ip) == 4, do: :inet, else: :inet6
    options = if mode == :owner_connect, do: [family, keepalive: true], else: [family]
    open_socket(connect, ip, port, options, timeout)
  end

  defp open_socket(_, _, _, _), do: {:error, :connection_failed}

  defp open_socket(connect, address, port, family, timeout) when port in 0..65_535 do
    options = family ++ [:binary, packet: :raw, active: false, send_timeout_close: true]

    case connect.(address, port, options, timeout) do
      {:ok, socket} -> {:ok, socket}
      {:error, :timeout} -> {:error, :deadline_exceeded}
      {:error, _} -> {:error, :connection_failed}
    end
  end

  # Only the verified classic TCP driver gets a second delivery. Keep local
  # sockets, other backends and unverified runtimes on the one-shot path.
  defp single_window(_socket, {:local, _}), do: :once

  defp single_window(socket, _endpoint) when is_port(socket) do
    if :erlang.system_info(:otp_release) in [~c"22", ~c"23"] and
         Port.info(socket, :name) == {:name, ~c"tcp_inet"} do
      2
    else
      :once
    end
  end

  defp single_window(_, _), do: :once

  defp request_window(%{single_window: 2}, nil), do: 2
  defp request_window(_, _), do: :once

  # A complete, immutable initial state: no socket, request, or reply bytes.
  # Fragment parsing returns a new value local to the pending request.
  @query_parser RESP2.new_query()

  # Work owns its Driver. A single query starts with one request record instead
  # of building and merging a parser map per call. Never reuse the owner ref.
  defp track_caller(owner, {owner, _} = from, deadline, :query, window) do
    %{
      ref: make_ref(),
      owner_call: true,
      from: from,
      deadline: deadline,
      parser: @query_parser,
      first_delivery: window == 2
    }
  end

  defp track_caller(owner, {owner, _} = from, deadline, _, _) do
    %{ref: make_ref(), owner_call: true, from: from, deadline: deadline}
  end

  defp track_caller(_, {caller, _} = from, deadline, _, _) do
    %{ref: Process.monitor(caller), from: from, deadline: deadline}
  end

  defp release_caller(%{owner_call: true}), do: :ok
  defp release_caller(%{ref: ref}), do: Process.demonitor(ref, [:flush])

  defp prepare_send(state, {caller, _} = from, data, deadline, count, mode) do
    window =
      case {mode, count, state} do
        {:query_pipe, _, %{single_window: 2}} when @pipeline_credit -> 2
        _ -> request_window(state, count)
      end

    tracking = track_caller(state.owner, from, deadline, mode, window)
    timeout = remaining(state, deadline)

    cond do
      timeout == 0 ->
        release_caller(tracking)
        {:reply, {:error, :deadline_exceeded}, state}

      not ready_to_send?(state.socket, timeout, window) ->
        {:stop, :normal, {:error, :closed}, state}

      not Process.alive?(state.owner) or (caller != state.owner and not Process.alive?(caller)) ->
        {:stop, :normal, {:error, :closed}, state}

      expired?(state, deadline) ->
        release_caller(tracking)
        {:reply, {:error, :deadline_exceeded}, state}

      true ->
        # Even a failed send may have written bytes. Never retry on this socket.
        case state.send.(state.socket, data) do
          :ok ->
            request =
              case tracking do
                %{parser: _} -> tracking
                _ -> Map.merge(tracking, decoder(count, window, mode))
              end

            pending = %{state | request: schedule(state, request)}
            if expired?(state, deadline), do: {:stop, :normal, pending}, else: {:noreply, pending}

          {:error, _} ->
            {:stop, :normal, {:error, :outcome_unknown}, state}
        end
    end
  end

  # A call can precede an idle socket event in the mailbox. Check both the
  # passive socket and delivered events before writing. RESP2 cannot identify
  # unsolicited bytes that arrive after this check as belonging to an old call.
  # Passive mode resets any unused numeric credit before the next write.
  defp ready_to_send?(socket, timeout, window) do
    with :ok <- :inet.setopts(socket, active: false, send_timeout: timeout),
         {:error, :timeout} <- :gen_tcp.recv(socket, 0, 0),
         :ok <- :inet.setopts(socket, active: window) do
      receive do
        {:tcp, ^socket, _} -> false
        {:tcp_closed, ^socket} -> false
        {:tcp_error, ^socket, _} -> false
      after
        0 -> true
      end
    else
      _ -> false
    end
  end

  defp decoder(nil, 2, mode), do: Map.put(decoder(nil, :once, mode), :first_delivery, true)
  defp decoder(nil, :once, :command), do: %{parser: RESP2.new()}
  defp decoder(nil, :once, :query), do: %{parser: @query_parser}
  defp decoder(count, 2, mode), do: Map.put(decoder(count, :once, mode), :first_delivery, true)
  defp decoder(count, :once, :query_pipe), do: %{parser: @query_parser, left: count, replies: []}

  defp decode(%{left: count, replies: []} = request, <<?+, _::binary>> = chunk) when count > 1 do
    case SimpleReplies.decode(chunk, count) do
      :fallback -> consume(request, request.parser, chunk, count, [])
      result -> result
    end
  end

  defp decode(%{left: count} = request, chunk) do
    consume(request, request.parser, chunk, count, request.replies)
  end

  defp decode(request, chunk) do
    case RESP2.feed(request.parser, chunk) do
      {:more, parser} -> {:more, %{request | parser: parser}}
      result -> result
    end
  end

  # Keep the request intact until the socket needs another chunk.
  defp consume(request, parser, chunk, count, replies) do
    case RESP2.feed(parser, chunk) do
      {:ok, value, rest} when count > 1 ->
        consume(request, @query_parser, rest, count - 1, [value | replies])

      {:ok, value, <<>>} ->
        {:ok, Enum.reverse([value | replies]), <<>>}

      {:more, partial} ->
        {:more, %{request | parser: partial, left: count, replies: replies}}

      _ ->
        :invalid
    end
  end

  # The second TCP message is already authorized, even if it is still in
  # transit. Every subsequent fragment returns to one-shot delivery.
  defp receive_result({:more, %{first_delivery: true} = request}, state) do
    {:noreply, %{state | request: Map.delete(request, :first_delivery)}}
  end

  defp receive_result({:more, request}, state) do
    case arm(state.socket) do
      :ok -> {:noreply, %{state | request: request}}
      _ -> {:stop, :normal, state}
    end
  end

  defp receive_result({:ok, value, <<>>}, state) do
    # Stay armed while idle to detect an unsolicited reply or a peer close.
    armed = arm_idle(state.socket, state.request)

    if expired?(state, state.request.deadline) do
      {:stop, :normal, state}
    else
      reply(state.request, {:ok, value})
      idle = %{state | request: nil}
      if armed == :ok, do: {:noreply, idle}, else: {:stop, :normal, idle}
    end
  end

  # A malformed frame or trailing bytes break response alignment.
  defp receive_result(_, state) do
    reply(state.request, {:error, :protocol_error})
    {:stop, :normal, %{state | request: nil}}
  end

  defp reply(request, result) do
    Process.cancel_timer(request.timer)
    release_caller(request)
    GenServer.reply(request.from, result)
  end

  # On a complete first reply the second delivery already watches the idle socket.
  defp arm_idle(_, %{first_delivery: true}), do: :ok
  defp arm_idle(socket, _), do: arm(socket)

  defp arm(socket), do: :inet.setopts(socket, active: :once)

  defp schedule(state, request) do
    timeout = remaining(state, request.deadline)
    timer = Process.send_after(self(), {:deadline, request.ref}, timeout)
    Map.put(request, :timer, timer)
  end

  defp expired?(state, deadline), do: remaining(state, deadline) == 0

  defp remaining(state, deadline) do
    (deadline - state.now.()) |> max(0) |> min(@max_timeout)
  end
end
