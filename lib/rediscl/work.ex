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
  def handle_call(%{command: command, params: params}, _from, %{conn: conn} = state) do
    case ensure(conn) do
      {:error, :no_connection} = error ->
        {:reply, error, state}

      client when is_pid(client) ->
        # Never retry after dispatch: a lost reply does not rule out a write.
        reply =
          case command do
            :query -> :eredis.q(client, params, @command_timeout)
            :query_pipe -> :eredis.qp(client, params, @command_timeout)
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

  def query(args) do
    __MODULE__.perform(%{command: :query, params: args})
  end

  def query_pipe(args) do
    __MODULE__.perform(%{command: :query_pipe, params: args})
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
