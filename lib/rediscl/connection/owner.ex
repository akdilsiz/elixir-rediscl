defmodule Rediscl.Connection.Owner do
  @moduledoc false
  use GenServer, restart: :temporary

  alias Rediscl.Driver

  @host Application.compile_env(:rediscl, :host, "127.0.0.1")
  @database Application.compile_env(:rediscl, :database, 0)
  @password Application.compile_env(:rediscl, :password, "")
  @connect_timeout Application.compile_env(:rediscl, :connect_timeout, 5_000)
  @command_timeout Application.compile_env(:rediscl, :command_timeout, 5_000)

  # Parse literals here, but leave name resolution to the cancellable Driver.
  port = Application.compile_env(:rediscl, :port, 6379)

  @endpoint (case @host do
               {:local, path} when is_binary(path) or is_list(path) ->
                 {:ok, {:local, IO.iodata_to_binary(path)}}

               ip when tuple_size(ip) in [4, 8] ->
                 {:ok, {ip, port}}

               host when is_binary(host) or is_list(host) ->
                 name = to_charlist(host)

                 case :inet.parse_strict_address(name) do
                   {:ok, ip} -> {:ok, {ip, port}}
                   {:error, _} when name != [] -> {:ok, {name, port}}
                   _ -> {:error, :invalid_endpoint}
                 end

               _ ->
                 {:error, :invalid_endpoint}
             end)

  # The pool and isolated scopes must read host names, IPs and paths alike.
  @doc false
  def configured_endpoint, do: @endpoint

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
      opening: %{
        endpoint: @endpoint,
        connect_timeout: @connect_timeout,
        password: &password/0,
        database: @database
      },
      driver: nil,
      driver_ref: nil,
      request: nil,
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

  # Keep credentials out of the opening state and its diagnostic representation.
  defp password, do: @password

  defp open(s) do
    until = min(s.deadline, now() + s.opening.connect_timeout)

    # Only init runs synchronously. All socket work stays in the linked Driver.
    with {:ok, endpoint} <- s.opening.endpoint,
         {:ok, driver} <- GenServer.start_link(Driver, self()) do
      linked = %{s | driver: driver, driver_ref: Process.monitor(driver), until: until}
      request(linked, :connecting, {:owner_connect, endpoint, until})
    else
      _ -> finish(s, {:error, :connection_failed})
    end
  end

  defp request(s, op, message) do
    if now() >= s.until do
      finish(s, {:error, if(op == :connecting, do: setup_failure(s), else: :deadline_exceeded)})
    else
      ref = Driver.request(s.driver, message)
      wait(%{s | op: op, request: ref})
    end
  end

  # AUTH and SELECT share the original connect budget, not a fresh one per step.
  defp prepare(s, step) do
    password = if step == :connecting, do: s.opening.password.()

    cond do
      now() >= s.until ->
        expire(s)

      password not in [nil, "", []] ->
        request(s, :auth, {:command, ["AUTH", to_string(password)], s.until})

      step != :select and s.opening.database != 0 ->
        request(s, :select, {:command, ["SELECT", to_string(s.opening.database)], s.until})

      true ->
        dispatch(%{s | opening: nil}, :ping)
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
        request(%{s | until: until}, op, {:command, params(op), until})
    end
  end

  defp params(:ping), do: ["PING"]
  defp params(:client_id), do: ["CLIENT", "ID"]
  defp params(:get_name), do: ["CLIENT", "GETNAME"]
  defp params({:set_name, name}), do: ["CLIENT", "SETNAME", name]

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{caller_ref: ref} = s), do: finish(s, nil)

  def handle_info({:DOWN, ref, :process, driver, _}, %{driver_ref: ref, driver: driver} = s) do
    if s.from, do: GenServer.reply(s.from, {:error, disconnected(s)})
    {:stop, :normal, %{s | driver: nil}}
  end

  def handle_info({:cancel, token}, %{token: token} = s), do: finish(s, nil)
  def handle_info(:timeout, s), do: wait(s)

  # Only the current Driver and the single outstanding tag can advance the scope.
  def handle_info({{Driver, driver, ref}, reply}, %{driver: driver, request: ref} = s)
      when is_reference(ref) and s.op != :closing,
      do: driver_reply(%{s | request: nil}, reply)

  def handle_info(_, %{request: ref} = s) when is_reference(ref), do: wait(s)

  def handle_info({:response, reply}, %{from: from, op: op} = s)
      when not is_nil(from) and op not in [:connecting, :closing],
      do: complete(s, reply)

  def handle_info(_, s), do: wait(s)

  defp driver_reply(%{op: :connecting} = s, :ok), do: prepare(s, :connecting)

  defp driver_reply(%{op: op} = s, {:ok, {:simple, "OK"}}) when op in [:auth, :select],
    do: prepare(s, op)

  defp driver_reply(%{op: op} = s, _) when op in [:connecting, :auth, :select],
    do: finish(s, {:error, setup_failure(s)})

  defp driver_reply(%{op: :ping} = s, {:ok, {:simple, "PONG"}}), do: complete(s, {:ok, "PONG"})
  defp driver_reply(%{op: :ping} = s, _), do: finish(s, {:error, setup_failure(s)})

  defp driver_reply(%{op: :client_id} = s, {:ok, {:integer, id}}), do: complete(s, {:ok, id})
  defp driver_reply(%{op: :get_name} = s, {:ok, {:bulk, name}}), do: complete(s, {:ok, name})

  defp driver_reply(%{op: {:set_name, _}} = s, {:ok, {:simple, "OK"}}),
    do: complete(s, {:ok, "OK"})

  defp driver_reply(s, {:ok, {:error, reason}}), do: complete(s, {:error, reason})
  defp driver_reply(s, {:error, :deadline_exceeded}), do: finish(s, {:error, :deadline_exceeded})

  # Encoder rejections precede any send. Retire this scope without claiming a
  # Redis reply or an uncertain write; the public contract has no codec error.
  defp driver_reply(s, {:error, reason})
       when reason in [:closed, :limit_exceeded, :invalid_command],
       do: finish(s, {:error, :closed})

  defp driver_reply(s, _), do: finish(s, {:error, :outcome_unknown})

  defp setup_failure(s) do
    if now() >= s.deadline, do: :deadline_exceeded, else: :connection_failed
  end

  defp complete(%{op: op, from: from} = s, reply) do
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

  defp wait(%{op: :closing} = s), do: {:noreply, s}

  defp wait(s) do
    case remaining(s.until) do
      0 -> expire(s)
      timeout -> {:noreply, s, timeout}
    end
  end

  defp expire(s) do
    reason =
      if s.op in [:new, :connecting, :auth, :select, :ping, :ready] and now() >= s.deadline,
        do: :deadline_exceeded,
        else: disconnected(s)

    finish(s, {:error, reason})
  end

  defp disconnected(%{op: op}) when op in [:connecting, :auth, :select, :ping],
    do: :connection_failed

  defp disconnected(%{op: op}) when op in [:new, :ready, :closing], do: :closed
  defp disconnected(_), do: :outcome_unknown

  defp decode(:ping, {:ok, "PONG"}), do: :ok
  defp decode(:ping, _), do: {:error, :connection_failed}
  defp decode(:get_name, {:ok, name}) when name in [nil, :undefined], do: {:ok, nil}
  defp decode(:get_name, {:ok, name}) when is_binary(name), do: {:ok, name}

  defp decode(:client_id, {:ok, id}) when is_binary(id) or is_integer(id),
    do: {:ok, to_string(id)}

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
