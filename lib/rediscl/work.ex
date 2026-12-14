defmodule Rediscl.Work do
  @moduledoc false
  @doc false
  use GenServer

  @host Application.compile_env(:rediscl, :host, "127.0.0.1")
  @port Application.compile_env(:rediscl, :port, 6379)
  @database Application.compile_env(:rediscl, :database, 0)
  @password Application.compile_env(:rediscl, :password, "")
  # The legacy :timeout setting only ever bounded the Poolboy checkout.
  @legacy_timeout Application.compile_env(:rediscl, :timeout, 15_000)
  @checkout_timeout Application.compile_env(:rediscl, :checkout_timeout, @legacy_timeout)
  @connect_timeout Application.compile_env(:rediscl, :connect_timeout, 5_000)
  @command_timeout Application.compile_env(:rediscl, :command_timeout, 5_000)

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

  @impl true
  def init(_) do
    # A failed start_link can also signal an exit to the worker.
    Process.flag(:trap_exit, true)

    case build_conn() do
      {:ok, conn} -> {:ok, %{conn: conn}}
      {:error, reason} -> {:stop, reason}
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

  defp dispatch(command, params, %{conn: conn} = state, deadline) do
    case ensure(conn) do
      {:error, :no_connection} = error ->
        {:reply, error, state}

      client when is_pid(client) ->
        # Reconnecting may have consumed the remaining budget. Keep the new
        # client even if this request expires. Never replay after handoff.
        timeout = remaining(deadline, @command_timeout)

        reply =
          case command do
            _ when timeout == 0 and deadline != nil -> {:error, :deadline_exceeded}
            :query -> :eredis.q(client, params, timeout)
            :query_pipe -> :eredis.qp(client, params, timeout)
          end

        {:reply, reply, %{state | conn: client}}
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
  def terminate(:normal, %{conn: conn}) do
    GenServer.stop(conn, :normal, 1_000)
  catch
    :exit, _reason ->
      # The client may have exited concurrently or be blocked in connect.
      Process.exit(conn, :shutdown)
      :ok
  end

  def terminate(_reason, _state), do: :ok

  @doc false
  @spec ensure(pid()) :: pid() | {:error, :no_connection}
  def ensure(conn) when is_pid(conn) do
    # A live eredis process manages its own socket reconnection.
    if Process.alive?(conn) do
      conn
    else
      case build_conn() do
        {:ok, client} -> client
        {:error, _reason} -> {:error, :no_connection}
      end
    end
  end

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

  defp build_conn do
    :eredis.start_link([host: @host,
      port: @port,
      database: @database,
      password: to_charlist(@password),
      connect_timeout: @connect_timeout,
      socket_options: [{:keepalive, true}]])
  end
end
