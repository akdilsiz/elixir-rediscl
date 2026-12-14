defmodule Rediscl.Connection.Owner do
  @moduledoc false
  use GenServer, restart: :temporary

  @host Application.compile_env(:rediscl, :host, "127.0.0.1")
  @port Application.compile_env(:rediscl, :port, 6379)
  @database Application.compile_env(:rediscl, :database, 0)
  @password Application.compile_env(:rediscl, :password, "")
  @connect_timeout Application.compile_env(:rediscl, :connect_timeout, 5_000)
  @command_timeout Application.compile_env(:rediscl, :command_timeout, 5_000)

  @doc false
  @spec start_link({pid(), reference(), integer()}) :: GenServer.on_start()
  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init({caller, token, deadline}) do
    Process.flag(:trap_exit, true)

    state = %{
      caller: caller,
      caller_ref: Process.monitor(caller),
      token: token,
      deadline: deadline,
      until: deadline,
      driver: nil,
      driver_ref: nil,
      op: :new,
      from: nil
    }

    {:ok, state, remaining(deadline)}
  end

  @impl true
  def handle_call({token, op}, {caller, _} = from, s) do
    cond do
      token != s.token -> reject(from, :closed, s)
      caller != s.caller -> reject(from, :not_owner, s)
      s.op == :closing or s.from != nil -> reject(from, :closed, s)
      now() >= s.deadline -> finish(%{s | from: from}, {:error, :deadline_exceeded})
      op == :open and s.op == :new -> open(%{s | from: from})
      s.op != :ready -> reject(from, :closed, s)
      op == :close -> close(%{s | from: from})
      op in [:client_id, :get_name] -> dispatch(%{s | from: from}, op)
      match?({:set_name, name} when is_binary(name), op) -> dispatch(%{s | from: from}, op)
      true -> reject(from, :closed, s)
    end
  end

  def handle_call(_, from, s), do: reject(from, :closed, s)

  defp reject(from, reason, s) do
    GenServer.reply(from, {:error, reason})
    wait(s)
  end

  defp open(s) do
    owner = self()
    until = min(s.deadline, now() + @connect_timeout)
    driver = :proc_lib.spawn_link(fn -> connect(owner, until) end)
    wait(%{s | driver: driver, driver_ref: Process.monitor(driver), op: :connecting, until: until})
  end

  # eredis 1.7.1: keep the driver PID known even while init blocks on socket I/O.
  defp connect(owner, until) do
    timeout = remaining(until)
    if timeout == 0, do: exit(:normal)

    options = [
      host: @host,
      port: @port,
      database: @database,
      password: to_charlist(@password),
      connect_timeout: timeout,
      reconnect_sleep: :no_reconnect,
      socket_options: [{:keepalive, true}]
    ]

    case :eredis_client.init(options) do
      {:ok, state} ->
        send(owner, {:connected, self()})
        :gen_server.enter_loop(:eredis_client, [], state)

      _ ->
        exit(:normal)
    end
  end

  defp dispatch(s, op) do
    cond do
      now() >= s.deadline ->
        finish(s, {:error, :deadline_exceeded})

      not Process.alive?(s.driver) ->
        finish(s, {:error, disconnected(s)})

      true ->
        until = min(s.deadline, now() + @command_timeout)
        :ok = :eredis.q_async(s.driver, params(op), self())
        wait(%{s | op: op, until: until})
    end
  end

  defp params(:ping), do: ["PING"]
  defp params(:client_id), do: ["CLIENT", "ID"]
  defp params(:get_name), do: ["CLIENT", "GETNAME"]
  defp params({:set_name, name}), do: ["CLIENT", "SETNAME", name]

  @impl true
  def handle_info({:connected, driver}, %{driver: driver, op: :connecting} = s) do
    if now() >= s.until, do: expire(s), else: dispatch(s, :ping)
  end

  def handle_info({:response, reply}, %{from: from, op: op} = s)
      when not is_nil(from) and op not in [:connecting, :closing] do
    case decode(op, reply) do
      {:error, _} = error ->
        finish(s, error)

      result ->
        now = now()

        cond do
          now >= s.deadline ->
            finish(s, {:error, :deadline_exceeded})

          now >= s.until and op == :ping ->
            finish(s, {:error, :connection_failed})

          now >= s.until ->
            finish(s, {:error, :deadline_exceeded})

          not Process.alive?(s.driver) ->
            finish(s, {:error, :closed})

          true ->
            GenServer.reply(from, result)
            wait(%{s | op: :ready, from: nil, until: s.deadline})
        end
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{caller_ref: ref} = s), do: finish(s, nil)

  def handle_info({:DOWN, ref, :process, driver, _}, %{driver_ref: ref, driver: driver} = s) do
    if s.from, do: GenServer.reply(s.from, {:error, disconnected(s)})
    {:stop, :normal, %{s | driver: nil}}
  end

  def handle_info({:cancel, token}, %{token: token} = s), do: finish(s, nil)
  def handle_info(:timeout, s), do: wait(s)
  def handle_info(_, s), do: wait(s)

  defp wait(%{op: :closing} = s), do: {:noreply, s}

  defp wait(s) do
    case remaining(s.until) do
      0 -> expire(s)
      timeout -> {:noreply, s, timeout}
    end
  end

  defp expire(s) do
    reason =
      if s.op in [:new, :connecting, :ping, :ready] and now() >= s.deadline,
        do: :deadline_exceeded,
        else: disconnected(s)

    finish(s, {:error, reason})
  end

  defp disconnected(%{op: op}) when op in [:connecting, :ping], do: :connection_failed
  defp disconnected(%{op: op}) when op in [:new, :ready, :closing], do: :closed
  defp disconnected(_), do: :outcome_unknown

  defp decode(:ping, {:ok, "PONG"}), do: :ok
  defp decode(:ping, _), do: {:error, :connection_failed}
  defp decode(:get_name, {:ok, name}) when name in [nil, :undefined], do: {:ok, nil}
  defp decode(:get_name, {:ok, name}) when is_binary(name), do: {:ok, name}
  defp decode(:client_id, {:ok, id}) when is_binary(id) or is_integer(id), do: {:ok, to_string(id)}
  defp decode({:set_name, _}, {:ok, "OK"}), do: {:ok, "OK"}
  defp decode(_, {:error, reason}) when is_binary(reason), do: {:error, {:redis, reason}}
  defp decode(_, {:error, :no_connection}), do: {:error, :closed}
  defp decode(_, _), do: {:error, :outcome_unknown}

  defp close(s) do
    :ok = GenServer.stop(s.driver, :normal, 150)
    {:stop, :normal, :ok, %{s | driver: nil}}
  catch
    :exit, _ -> finish(s, {:error, :close_failed})
  end

  defp finish(s, result) do
    if s.driver, do: Process.exit(s.driver, :kill)
    if result && s.from, do: GenServer.reply(s.from, result)

    if s.driver do
      {:noreply, %{s | from: nil, op: :closing}}
    else
      {:stop, :normal, s}
    end
  end

  @impl true
  def terminate(_, %{driver: nil}), do: :ok

  def terminate(_, %{driver: driver, driver_ref: ref}) do
    Process.exit(driver, :kill)

    receive do
      {:DOWN, ^ref, :process, ^driver, _} -> :ok
    after
      250 -> :ok
    end
  end

  defp remaining(until), do: min(max(until - now(), 0), 4_294_967_295)
  defp now, do: System.monotonic_time(:millisecond)
end
