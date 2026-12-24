defmodule Rediscl.Work do
  @moduledoc false
  @doc false
  use GenServer

  alias Rediscl.Connection.Owner
  alias Rediscl.Driver

  # The legacy :timeout setting only ever bounded the Poolboy checkout.
  @legacy_timeout Application.compile_env(:rediscl, :timeout, 15_000)
  @checkout_timeout Application.compile_env(:rediscl, :checkout_timeout, @legacy_timeout)
  @connect_timeout Application.compile_env(:rediscl, :connect_timeout, 5_000)
  @command_timeout Application.compile_env(:rediscl, :command_timeout, 5_000)

  password = to_charlist(Application.compile_env(:rediscl, :password, ""))
  database = Application.compile_env(:rediscl, :database, 0)

  unless is_integer(database) or database == :undefined do
    raise ArgumentError, ":rediscl :database must be an integer or :undefined"
  end

  # Commands that prepare every new connection before its first caller.
  @setup if(password == [], do: [], else: [["AUTH", password]]) ++
           if(database in [0, :undefined], do: [], else: [["SELECT", database]])

  # Poolboy serializes starts through its worker supervisor. Stop counting
  # after the initial fill so overflow and replacement workers never wait.
  def start_link([{:pool_startup, gate, size, batch_size, interval_ms}]) do
    started = :atomics.get(gate, 1)

    if started < size do
      :atomics.put(gate, 1, started + 1)

      if started > 0 and rem(started, batch_size) == 0 do
        Process.sleep(interval_ms)
      end
    end

    start_link([])
  end

  def start_link(_args) do
    GenServer.start_link(__MODULE__, [], [])
  end

  # Connect after the start returns. An unreachable server then neither delays
  # nor fails the pool, and the first call still waits for this attempt.
  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    {:ok, %{conn: nil}, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case connect(now() + @connect_timeout) do
      {:ok, conn} ->
        {:noreply, %{state | conn: conn}}

      {:error, reason} ->
        # OTP 22 accepts only a charlist format here.
        :logger.warning(~c"Rediscl could not connect: ~p", [reason])
        {:noreply, state}
    end
  end

  @impl true
  def handle_call(%{command: command, params: params} = call, _from, state) do
    deadline = Map.get(call, :deadline)

    if remaining(deadline, @command_timeout) == 0 and deadline != nil do
      {:reply, {:error, :deadline_exceeded}, state}
    else
      dispatch(command, params, state, deadline)
    end
  end

  defp dispatch(command, params, state, deadline) do
    limit = now() + @command_timeout
    until = if is_nil(deadline), do: limit, else: min(deadline, limit)

    # Reconnecting may consume the remaining budget. Never replay after handoff.
    case ensure(state.conn, until) do
      {:ok, conn} ->
        reply(request(command, conn, params, until), until, %{state | conn: conn})

      {:error, _} ->
        expired? = is_integer(deadline) and now() >= deadline
        reason = if expired?, do: :deadline_exceeded, else: :no_connection
        {:reply, {:error, reason}, %{state | conn: nil}}
    end
  end

  defp request(:query, conn, params, until), do: Driver.query(conn, params, until)
  defp request(:query_pipe, conn, params, until), do: Driver.query_pipe(conn, params, until)

  # An expired command still exits its caller with :timeout and replaces this
  # worker. A connection lost while waiting is still reported as :tcp_closed.
  defp reply({:error, :outcome_unknown}, until, state) do
    if now() >= until,
      do: {:stop, :timeout, state},
      else: {:reply, {:error, :tcp_closed}, %{state | conn: nil}}
  end

  # The driver stops after these errors. Drop it now, since it may still look
  # alive to the next call for a moment.
  defp reply({:error, reason} = result, _until, state)
       when reason in [:closed, :protocol_error],
       do: {:reply, result, %{state | conn: nil}}

  defp reply(result, _until, state), do: {:reply, result, state}

  # Only a new call replaces a lost connection.
  defp ensure(conn, until) do
    if is_pid(conn) and Process.alive?(conn),
      do: {:ok, conn},
      else: connect(min(until, now() + @connect_timeout))
  end

  defp connect(until) do
    with {:ok, endpoint} <- Owner.configured_endpoint(),
         {:ok, conn} <- Driver.start_link(endpoint, until, :owner_connect) do
      if Enum.all?(@setup, &(Driver.query(conn, &1, until) == {:ok, "OK"})) do
        {:ok, conn}
      else
        Driver.close(conn)
        {:error, :setup_failed}
      end
    else
      :error -> {:error, :invalid_endpoint}
      {:error, _} = error -> error
    end
  end

  @impl true
  def handle_info({:EXIT, conn, reason}, %{conn: conn} = state) when reason != :normal do
    # Preserve the original linked failure for the active client only.
    {:stop, reason, state}
  end

  # A normal close is handled on the next call. An unsuccessful start never
  # owned the connection, so its exit must not take down a later client.
  def handle_info(_message, state), do: {:noreply, state}

  # A normal exit does not propagate over a link. Stop the owned client
  # explicitly, even when its socket is disconnected or reconnecting.
  @impl true
  def terminate(:normal, %{conn: conn}) when is_pid(conn) do
    GenServer.stop(conn, :normal, 1_000)
  catch
    :exit, _reason ->
      # The client may have exited concurrently or be blocked in connect.
      Process.exit(conn, :shutdown)
      :ok
  end

  def terminate(_reason, _state), do: :ok

  def perform(call) do
    :poolboy.transaction(
      Rediscl,
      fn worker ->
        # A caller timeout does not cancel a write already sent to the server.
        GenServer.call(worker, call, @command_timeout)
      end,
      @checkout_timeout
    )
  end

  @doc false
  @spec try_perform(:query | :query_pipe, list(), integer() | nil) :: term()
  def try_perform(command, args, deadline)
      when command in [:query, :query_pipe] and (is_nil(deadline) or is_integer(deadline)) do
    timeout = remaining(deadline, @checkout_timeout)

    if is_integer(deadline) and timeout == 0 do
      {:error, :deadline_exceeded}
    else
      case :poolboy.checkout(Rediscl, false, timeout) do
        :full ->
          {:error, :busy}

        worker when is_pid(worker) ->
          try do
            call = %{command: command, params: args}

            if is_nil(deadline),
              do: GenServer.call(worker, call, @command_timeout),
              else: call_before(worker, call, deadline)
          after
            :poolboy.checkin(Rediscl, worker)
          end
      end
    end
  end

  def try_perform(_, _, deadline) when not is_nil(deadline) and not is_integer(deadline) do
    raise ArgumentError, "deadline must be an absolute monotonic timestamp in milliseconds"
  end

  defp remaining(nil, limit), do: limit

  defp remaining(deadline, limit) when is_integer(deadline) do
    max(0, min(deadline - System.monotonic_time(:millisecond), limit))
  end

  defp perform(call, nil), do: perform(call)

  defp perform(call, deadline) when is_integer(deadline) do
    case remaining(deadline, @checkout_timeout) do
      0 -> {:error, :deadline_exceeded}
      wait -> :poolboy.transaction(Rediscl, &call_before(&1, call, deadline), wait)
    end
  end

  defp perform(_call, _deadline) do
    raise ArgumentError, "deadline must be an absolute monotonic timestamp in milliseconds"
  end

  defp call_before(worker, call, deadline) do
    # A shorter worker timeout also limits how long a message can sit queued.
    now = System.monotonic_time(:millisecond)
    wait = min(deadline - now, @command_timeout)

    if wait > 0 do
      GenServer.call(worker, Map.put(call, :deadline, now + wait), wait)
    else
      {:error, :deadline_exceeded}
    end
  end

  def query(args) do
    __MODULE__.perform(%{command: :query, params: args})
  end

  def query(args, deadline) do
    perform(%{command: :query, params: args}, deadline)
  end

  def query_pipe(args) do
    __MODULE__.perform(%{command: :query_pipe, params: args})
  end

  def query_pipe(args, deadline) do
    perform(%{command: :query_pipe, params: args}, deadline)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
