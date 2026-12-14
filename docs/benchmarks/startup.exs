defmodule StartupEvidence do
  # Startup only. Observe transport return categories, never print args, socket
  # handles, PID identities, or gen_server state. Product/driver are unchanged.
  @mfa {:gen_tcp, :connect, 4}
  @driver {:eredis_client, :connect, 1}
  @reconnect {:eredis_client, :maybe_reconnect, 2}
  @window_ms 1_000
  def now, do: System.monotonic_time(:millisecond)
  def stamp, do: System.monotonic_time(:nanosecond)
  def ms(ns), do: Float.round(ns / 1_000_000, 3)

  def listener(socket, stage, epoch) do
    t = stamp()
    {lines, rc} = System.cmd("ss", ["-Hxl", "-n"], stderr_to_stdout: true)

    counts =
      for line <- String.split(lines, "\n"),
          ["u_str", "LISTEN", current, limit, ^socket | _] <- [String.split(line)],
          do: {current, limit}

    case {rc, counts} do
      {0, [{current, limit}]} ->
        IO.puts(
          "LISTENER #{stage}: request_ms=#{ms(t - epoch)} finish_ms=#{ms(stamp() - epoch)} recv_q=#{current} max=#{limit}"
        )

      _ ->
        IO.puts("LISTENER #{stage}: measurement unavailable (exit=#{rc})")
    end
  end

  def start(socket, size) do
    Code.ensure_loaded!(:gen_tcp)
    Code.ensure_loaded!(:eredis_client)
    epoch = stamp()
    listener(socket, "idle", epoch)
    epoch = stamp()
    deadline = now() + @window_ms
    parent = self()
    token = make_ref()

    tracer =
      spawn_link(fn ->
        loop(%{
          size: size,
          parent: parent,
          token: token,
          epoch: epoch,
          socket: socket,
          begun: 0,
          pending: %{},
          rows: [],
          attempts: %{},
          oks: MapSet.new(),
          driver_pending: %{},
          driver_rows: [],
          driver_attempts: %{},
          driver_ok: MapSet.new(),
          driver_error: false,
          lost: %{},
          retries_started: 0,
          first_error: false,
          samplers: []
        })
      end)

    1 = :erlang.trace_pattern(@mfa, [{:_, [], [{:return_trace}]}], [:local])
    1 = :erlang.trace_pattern(@driver, [{:_, [], [{:return_trace}]}], [:local])

    1 =
      :erlang.trace_pattern(
        @reconnect,
        [
          {[:"$1", :_], [{:is_atom, :"$1"}], [{:message, :"$1"}]},
          {:_, [], [{:message, :other}]}
        ],
        [:local]
      )

    :erlang.trace(:new, true, [:call, :arity, :monotonic_timestamp, {:tracer, tracer}])
    {tracer, token, deadline, epoch}
  end

  defp sample(st, stage) do
    parent = self()
    token = make_ref()

    spawn(fn ->
      try do
        listener(st.socket, stage, st.epoch)
      after
        send(parent, {:sample_done, token})
      end
    end)

    %{st | samplers: [token | st.samplers]}
  end

  defp loop(st) do
    receive do
      {:trace_ts, pid, :call, @mfa, started} ->
        if st.begun >= st.size * 32, do: raise("startup trace event guard")
        loop(%{st | begun: st.begun + 1, pending: Map.put(st.pending, pid, started)})

      {:trace_ts, pid, :return_from, @mfa, result, ended} ->
        {started, pending} = Map.pop!(st.pending, pid)
        attempt = Map.get(st.attempts, pid, 0) + 1

        category =
          case result do
            {:ok, _} -> :ok
            {:error, reason} when is_atom(reason) -> reason
            _ -> :other
          end

        a = System.convert_time_unit(started, :native, :nanosecond) - st.epoch
        b = System.convert_time_unit(ended, :native, :nanosecond) - st.epoch
        oks = if category == :ok, do: MapSet.put(st.oks, pid), else: st.oks
        n = MapSet.size(oks)

        st = %{
          st
          | pending: pending,
            attempts: Map.put(st.attempts, pid, attempt),
            oks: oks,
            rows: [{attempt, a, b, category} | st.rows]
        }

        st =
          cond do
            category != :ok and not st.first_error ->
              sample(%{st | first_error: true}, "first_socket_error")

            category == :ok and attempt == 1 and rem(n, div(st.size, 4)) == 0 ->
              sample(st, "success_#{n}")

            true ->
              st
          end

        loop(st)

      {:trace_ts, _pid, :call, @reconnect, :retry, _time} ->
        loop(%{st | retries_started: st.retries_started + 1})

      {:trace_ts, pid, :call, @reconnect, reason, _time} ->
        first = map_size(st.lost) == 0

        st = %{
          st
          | lost: Map.update(st.lost, reason, 1, &(&1 + 1)),
            driver_ok: MapSet.delete(st.driver_ok, pid)
        }

        loop(if first, do: sample(st, "first_driver_socket_loss"), else: st)

      {:trace_ts, pid, :call, @driver, started} ->
        loop(%{st | driver_pending: Map.put(st.driver_pending, pid, started)})

      {:trace_ts, pid, :return_from, @driver, result, ended} ->
        {started, pending} = Map.pop!(st.driver_pending, pid)
        attempt = Map.get(st.driver_attempts, pid, 0) + 1

        category =
          case result do
            {:ok, _state} -> :ok
            {:error, {group, reason}} when is_atom(group) and is_atom(reason) -> {group, reason}
            {:error, {group, _}} when is_atom(group) -> {group, :other}
            {:error, reason} when is_atom(reason) -> reason
            _ -> :other
          end

        a = System.convert_time_unit(started, :native, :nanosecond) - st.epoch
        b = System.convert_time_unit(ended, :native, :nanosecond) - st.epoch

        ready =
          if category == :ok,
            do: MapSet.put(st.driver_ok, pid),
            else: MapSet.delete(st.driver_ok, pid)

        if MapSet.size(st.driver_ok) < st.size and MapSet.size(ready) == st.size,
          do: send(st.parent, {:driver_ready, st.token})

        st = %{
          st
          | driver_pending: pending,
            driver_attempts: Map.put(st.driver_attempts, pid, attempt),
            driver_ok: ready,
            driver_rows: [{attempt, a, b, category} | st.driver_rows]
        }

        loop(
          if category != :ok and not st.driver_error,
            do: sample(%{st | driver_error: true}, "first_driver_error"),
            else: st
        )

      {:finish, path} ->
        for token <- st.samplers do
          receive do
            {:sample_done, ^token} -> :ok
          after
            1_000 -> raise("listener observation deadline")
          end
        end

        rows = Enum.reverse(st.rows)

        data = [
          "attempt\tstart_ns\tend_ns\tcategory\n",
          Enum.map(rows, fn {i, a, b, k} -> "#{i}\t#{a}\t#{b}\t#{k}\n" end)
        ]

        File.write!(path, data, [:exclusive])
        first = for {1, _, _, k} <- rows, do: k
        retries = for {i, _, _, k} <- rows, i > 1, do: k

        IO.puts(
          "SOCKET TRACE: started=#{st.begun} first=#{inspect(Enum.frequencies(first))} retries=#{inspect(Enum.frequencies(retries))} distinct_ok=#{MapSet.size(st.oks)} pending=#{map_size(st.pending)}"
        )

        driver = Enum.reverse(st.driver_rows)

        data = [
          "attempt\tstart_ns\tend_ns\tcategory\n",
          Enum.map(driver, fn {i, a, b, k} -> "#{i}\t#{a}\t#{b}\t#{inspect(k)}\n" end)
        ]

        File.write!(String.replace_suffix(path, "-connect.tsv", "-driver.tsv"), data, [:exclusive])

        first = for {1, _, _, k} <- driver, do: k
        retries = for {i, _, _, k} <- driver, i > 1, do: k

        IO.puts(
          "EREDIS TRACE: first=#{inspect(Enum.frequencies(first))} natural_reconnect=#{inspect(Enum.frequencies(retries))} distinct_ready=#{MapSet.size(st.driver_ok)} pending=#{map_size(st.driver_pending)} socket_loss=#{inspect(st.lost)} reconnect_handler=#{st.retries_started}"
        )

        send(st.parent, {:socket_trace_done, st.token, MapSet.size(st.driver_ok)})
    end
  end

  def await({_, token, deadline, _}) do
    receive do
      {:driver_ready, ^token} -> now() <= deadline
    after
      max(deadline - now(), 0) -> false
    end
  end

  def stop({tracer, token, _, _}, path) do
    :erlang.trace(:new, false, [:call])
    :erlang.trace(:all, false, [:call])
    1 = :erlang.trace_pattern(@mfa, false, [:local])
    1 = :erlang.trace_pattern(@driver, false, [:local])
    1 = :erlang.trace_pattern(@reconnect, false, [:local])
    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    after
      200 -> raise("socket trace barrier")
    end

    send(tracer, {:finish, path})

    receive do
      {:socket_trace_done, ^token, n} -> n
    after
      5_000 -> raise("socket trace flush")
    end
  end
end
