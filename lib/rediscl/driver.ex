defmodule Rediscl.Driver do
  @moduledoc false
  use GenServer, restart: :temporary

  alias Rediscl.RESP2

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

  # Connect in the owner process after linking so failed connects stop normally.
  @spec start_link(endpoint(), deadline()) ::
          {:ok, pid()} | {:error, :deadline_exceeded | :connection_failed}
  def start_link(endpoint, deadline) do
    request = {:connect, endpoint, deadline}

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
          expired?(state, deadline) -> {:stop, :normal, {:error, :deadline_exceeded}, connected}
          arm(socket) == :ok -> {:reply, :ok, connected}
          true -> {:stop, :normal, {:error, :connection_failed}, connected}
        end

      {:error, reason} ->
        {:stop, :normal, {:error, reason}, state}
    end
  end

  def handle_call(:close, _from, state), do: {:stop, :normal, :ok, state}

  def handle_call({:command, _, _}, _from, %{request: request} = state) when request != nil,
    do: {:reply, {:error, :busy}, state}

  def handle_call({:command, args, deadline}, from, state) do
    with false <- expired?(state, deadline),
         {:ok, data} <- RESP2.encode(args) do
      prepare_send(state, from, data, deadline)
    else
      true -> {:reply, {:error, :deadline_exceeded}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_info({:tcp, socket, _}, %{socket: socket, request: nil} = state),
    do: {:stop, :normal, state}

  def handle_info({:tcp, socket, chunk}, %{socket: socket, request: request} = state) do
    if expired?(state, request.deadline) do
      {:stop, :normal, state}
    else
      result = RESP2.feed(request.parser, chunk)

      if expired?(state, request.deadline) do
        {:stop, :normal, state}
      else
        receive_result(result, state)
      end
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state), do: {:stop, :normal, state}
  def handle_info({:tcp_error, socket, _}, %{socket: socket} = state), do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _, _}, %{owner_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _, _}, %{request: %{ref: ref}} = state),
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

  # Only isolated scopes opt into name resolution and TCP keepalive. The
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

  defp prepare_send(state, {caller, _} = from, data, deadline) do
    ref = Process.monitor(caller)
    timeout = remaining(state, deadline)

    cond do
      timeout == 0 ->
        Process.demonitor(ref, [:flush])
        {:reply, {:error, :deadline_exceeded}, state}

      :inet.setopts(state.socket, send_timeout: timeout) != :ok ->
        {:stop, :normal, {:error, :closed}, state}

      not Process.alive?(state.owner) or not Process.alive?(caller) ->
        {:stop, :normal, {:error, :closed}, state}

      expired?(state, deadline) ->
        Process.demonitor(ref, [:flush])
        {:reply, {:error, :deadline_exceeded}, state}

      true ->
        # Even a failed send may have written bytes. Never retry on this socket.
        case state.send.(state.socket, data) do
          :ok ->
            request = %{from: from, ref: ref, deadline: deadline, parser: RESP2.new()}
            pending = %{state | request: schedule(state, request)}
            if expired?(state, deadline), do: {:stop, :normal, pending}, else: {:noreply, pending}

          {:error, _} ->
            {:stop, :normal, {:error, :outcome_unknown}, state}
        end
    end
  end

  defp receive_result({:more, parser}, state) do
    case arm(state.socket) do
      :ok -> {:noreply, put_in(state.request.parser, parser)}
      _ -> {:stop, :normal, state}
    end
  end

  defp receive_result({:ok, value, <<>>}, state) do
    # Stay armed while idle to detect an unsolicited reply or a peer close.
    armed = arm(state.socket)

    if expired?(state, state.request.deadline) do
      {:stop, :normal, state}
    else
      reply(state.request, {:ok, value})
      idle = %{state | request: nil}
      if armed == :ok, do: {:noreply, idle}, else: {:stop, :normal, idle}
    end
  end

  # A malformed frame or trailing bytes break the one-reply contract.
  defp receive_result(_, state) do
    reply(state.request, {:error, :protocol_error})
    {:stop, :normal, %{state | request: nil}}
  end

  defp reply(request, result) do
    Process.cancel_timer(request.timer)
    Process.demonitor(request.ref, [:flush])
    GenServer.reply(request.from, result)
  end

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
