defmodule RedisclTest do
  use ExUnit.Case
  doctest Rediscl

  test "start tests" do
    assert :ok
  end

  alias Rediscl.Connection
  alias Rediscl.Driver
  alias Rediscl.Query
  alias Rediscl.Superv
  alias Rediscl.Work

  test "stop shuts down an unnamed supervisor normally with either arity" do
    for stop <- [&Superv.stop/1, &Superv.stop(&1, 1_000)] do
      {:ok, pid} = Supervisor.start_link([], strategy: :one_for_one)
      ref = Process.monitor(pid)

      try do
        assert stop.(pid) == :ok
        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
      after
        if Process.alive?(pid), do: Supervisor.stop(pid)
      end
    end
  end

  test "nonblocking queries respect pool capacity and deadlines" do
    child = ~S"""
    import ExUnit.Assertions
    alias Rediscl.Query

    defmodule PoolProbe do
      use GenServer

      def start_link([observer]), do: GenServer.start_link(__MODULE__, observer)
      def init(observer), do: {:ok, observer}

      def handle_call(:barrier, _from, observer), do: {:reply, :ok, observer}

      def handle_call(%{command: command, params: params}, _from, observer) do
        send(observer, {:worker_call, self(), command, params})
        {:reply, {:ok, "PONG"}, observer}
      end
    end

    # An empty pipeline succeeds even before there is a pool to check out from.
    assert Query.try_pipe_results([]) == {:ok, []}

    {:ok, _pool} =
      :poolboy.start_link(
        [name: {:local, Rediscl}, worker_module: PoolProbe, size: 1, max_overflow: 1],
        [self()]
      )

    base = :poolboy.checkout(Rediscl, false, 1_000)
    assert is_pid(base)

    try do
      assert Query.try_command(["PING"]) == {:ok, "PONG"}
      assert_receive {:worker_call, ping_worker, :query, ["PING"]}, 0
      assert is_pid(ping_worker) and ping_worker != base

      overflow = :poolboy.checkout(Rediscl, false, 1_000)
      assert is_pid(overflow) and overflow != base

      try do
        command = ["INCR", "owned"]
        assert Query.try_command(command) == {:error, :busy}
        assert Query.try_pipe_results([command]) == {:error, :busy}

        expired = System.monotonic_time(:millisecond) - 1
        assert Query.try_command(command, deadline: expired) == {:error, :deadline_exceeded}
        assert Query.try_pipe_results([command], deadline: expired) == {:error, :deadline_exceeded}
        assert Query.try_pipe_results([]) == {:ok, []}

        assert GenServer.call(base, :barrier) == :ok
        assert GenServer.call(overflow, :barrier) == :ok
        refute_receive {:worker_call, _, _, _}, 0
      after
        :poolboy.checkin(Rediscl, overflow)
      end
    after
      :poolboy.checkin(Rediscl, base)
    end

    assert Query.try_command(["PING"]) == {:ok, "PONG"}
    assert_receive {:worker_call, ^base, :query, ["PING"]}, 0
    """

    run_pool_probe!(child)
  end

  test "returns the same worker after command and pipeline errors and timeouts" do
    child = ~S"""
    import ExUnit.Assertions
    alias Rediscl.Query

    defmodule RecoveryProbe do
      use GenServer

      def start_link([observer]), do: GenServer.start_link(__MODULE__, observer)

      @impl true
      def init(observer), do: {:ok, observer}

      @impl true
      def handle_call(%{command: command, params: params}, _from, observer) do
        # Withhold the reply without blocking the worker or killing the caller.
        result =
          case {command, params} do
            {:query, ["ERROR"]} -> {:reply, {:error, "ERR deliberate"}, observer}
            {:query_pipe, [["ERROR"]]} -> {:reply, [{:error, "ERR deliberate"}], observer}
            {:query, ["HOLD"]} -> {:noreply, observer}
            {:query_pipe, [["HOLD"]]} -> {:noreply, observer}
            {:query, ["PING"]} -> {:reply, {:ok, "PONG"}, observer}
          end

        send(observer, {:dispatch, command, params, self()})
        result
      end
    end

    {:ok, _pool} =
      :poolboy.start_link(
        [name: {:local, Rediscl}, worker_module: RecoveryProbe, size: 1, max_overflow: 0],
        [self()]
      )

    worker = :poolboy.checkout(Rediscl, false, 1_000)
    assert is_pid(worker)
    :poolboy.checkin(Rediscl, worker)

    timeout_opts = fn -> [deadline: System.monotonic_time(:millisecond) + 500] end

    assert_recovered = fn command, params ->
      assert_receive {:dispatch, ^command, ^params, ^worker}, 1_000
      assert Process.alive?(worker)

      checked_out = :poolboy.checkout(Rediscl, false, 1_000)
      assert is_pid(checked_out)

      try do
        assert checked_out == worker
      after
        :poolboy.checkin(Rediscl, checked_out)
      end

      assert Query.try_command(["PING"]) == {:ok, "PONG"}
      assert_receive {:dispatch, :query, ["PING"], ^worker}, 1_000
      refute_received {:dispatch, _, _, _}
    end

    assert Query.try_command(["ERROR"]) == {:error, "deliberate"}
    assert_recovered.(:query, ["ERROR"])

    assert Query.try_pipe_results([["ERROR"]]) == {:ok, [{:error, "ERR deliberate"}]}
    assert_recovered.(:query_pipe, [["ERROR"]])

    assert {:timeout, _} = catch_exit(Query.try_command(["HOLD"], timeout_opts.()))
    assert_recovered.(:query, ["HOLD"])

    assert {:timeout, _} = catch_exit(Query.try_pipe_results([["HOLD"]], timeout_opts.()))
    assert_recovered.(:query_pipe, [["HOLD"]])
    """

    run_pool_probe!(child)
  end

  test "pool defaults to 17 fixed workers and keeps partial settings unchanged" do
    source = Path.expand("../lib/rediscl.ex", __DIR__)

    # Compile in a separate VM. This VM's pool must keep its own settings.
    child = ~S"""
    import ExUnit.Assertions

    [source] = System.argv()
    assert :code.which(Rediscl) == :non_existing

    defmodule Rediscl.Superv do
      def start_link(conf), do: {:ok, conf}
    end

    for {settings, size, max_overflow} <- [
          {[], 17, 0},
          {[pool: 15], 15, 2},
          {[pool: 5], 5, 2},
          {[pool_max_overflow: 5], 15, 5},
          {[pool: 5, pool_max_overflow: 0], 5, 0},
          {[pool: 15, pool_max_overflow: 2], 15, 2}
        ] do
      for key <- [:pool, :pool_max_overflow], do: Application.delete_env(:rediscl, key)
      Application.put_all_env(rediscl: settings)
      Code.compile_file(source)

      assert {:ok, conf} = Rediscl.start(:normal, [])

      assert conf == [
               name: {:local, Rediscl},
               worker_module: Rediscl.Work,
               size: size,
               max_overflow: max_overflow
             ]
    end
    """

    env = Enum.map(~w(ELIXIR_ERL_OPTIONS ERL_AFLAGS ERL_FLAGS ERL_LIBS ERL_ZFLAGS), &{&1, nil})

    {output, status} =
      System.cmd("elixir", ["--erl", "+S 2:2 +SDcpu 1 +SDio 1", "-e", child, "--", source],
        cd: System.tmp_dir!(),
        env: env,
        stderr_to_stdout: true
      )

    assert status == 0, "isolated pool default contract failed (exit #{status}):\n#{output}"
  end

  test "pool startup validates options only for Work and preserves the default child" do
    conf = [worker_module: Work, size: 3, max_overflow: 1]
    other_conf = Keyword.put(conf, :worker_module, __MODULE__)
    duplicate = [batch_size: 2, interval_ms: 1, batch_size: 3]

    for {config, setting} <- [
          {conf, :error},
          {conf, {:ok, :disabled}},
          {other_conf, {:ok, duplicate}}
        ] do
      spec = :poolboy.child_spec(Rediscl, config, [])
      {:ok, {_, [expected]}} = Supervisor.init([spec], strategy: :one_for_one)
      assert {:ok, {_, [^expected | _]}} = init_with_pool_startup(config, setting)
    end

    for invalid <- [
          :invalid,
          [batch_size: 2],
          [interval_ms: 1],
          [batch_size: 0, interval_ms: 1],
          [batch_size: 2, interval_ms: -1],
          [batch_size: 2, interval_ms: 1.5],
          duplicate,
          [batch_size: 2, interval_ms: 1, interval_ms: 2]
        ] do
      assert_raise ArgumentError, ~r/:pool_startup/, fn ->
        init_with_pool_startup(conf, {:ok, invalid})
      end
    end
  end

  test "the paced child serves three base workers and one overflow worker" do
    conf = [worker_module: Work, size: 3, max_overflow: 1]
    opts = [batch_size: 2, interval_ms: 1]
    start = {Superv, :start_paced_pool, [conf, 3, 2, 1]}
    spec = {Rediscl, start, :permanent, 5_000, :worker, [:poolboy]}
    {:ok, {_, [expected]}} = Supervisor.init([spec], strategy: :one_for_one)
    {:ok, {_, [child | _]}} = init_with_pool_startup(conf, {:ok, opts})
    assert child == expected
    assert {:ok, {_, [^child | _]}} = init_with_pool_startup(conf, {:ok, Enum.reverse(opts)})

    global_pool = Process.whereis(Rediscl)
    {:ok, sup} = Supervisor.start_link([child], strategy: :one_for_one)

    try do
      assert [{Rediscl, pool, :worker, _}] = Supervisor.which_children(sup)
      assert Process.whereis(Rediscl) == global_pool
      assert :poolboy.status(pool) == {:ready, 3, 0, 0}

      workers = for _ <- 1..4, do: :poolboy.checkout(pool, false)
      assert length(Enum.uniq(workers)) == 4

      for pid <- workers do
        assert is_pid(pid) and Process.alive?(pid)
        assert GenServer.call(pid, %{command: :query, params: ["PING"]}) == {:ok, "PONG"}
      end

      assert :poolboy.checkout(pool, false) == :full
      Enum.each(workers, &:poolboy.checkin(pool, &1))
      assert :poolboy.status(pool) == {:ready, 3, 0, 0}
    after
      Supervisor.stop(sup)
    end

    assert Process.whereis(Rediscl) == global_pool
  end

  # Restore the setting before starting any workers, including on invalid input.
  defp init_with_pool_startup(conf, setting) do
    previous = Application.fetch_env(:rediscl, :pool_startup)

    try do
      case setting do
        :error -> Application.delete_env(:rediscl, :pool_startup)
        {:ok, value} -> Application.put_env(:rediscl, :pool_startup, value)
      end

      Superv.init(conf)
    after
      case previous do
        :error -> Application.delete_env(:rediscl, :pool_startup)
        {:ok, value} -> Application.put_env(:rediscl, :pool_startup, value)
      end
    end
  end

  test "pool startup validates options and defaults to the ordinary child spec" do
    child = ~S"""
    import ExUnit.Assertions
    alias Rediscl.{Superv, Work}

    conf = [name: {:local, Rediscl}, worker_module: Work, size: 3, max_overflow: 1]
    ordinary = :poolboy.child_spec(Rediscl, conf, [])
    expected = Supervisor.init([ordinary], strategy: :one_for_one)
    assert Superv.init(conf) == expected
    Application.put_env(:rediscl, :pool_startup, :disabled)
    assert Superv.init(conf) == expected

    for options <- [
          nil,
          :invalid,
          [],
          [batch_size: 2],
          [interval_ms: 7],
          [batch_size: 0, interval_ms: 7],
          [batch_size: 1.5, interval_ms: 7],
          [batch_size: 2, interval_ms: 0],
          [batch_size: 2, interval_ms: -1],
          [batch_size: 2, interval_ms: "7"],
          [batch_size: 2, interval_ms: 4_294_967_296],
          [batch_size: 2, batch_size: 2],
          [interval_ms: 7, interval_ms: 7],
          [batch_size: 2, interval_ms: 7, unknown: true],
          [batch_size: 2, other: 7]
        ] do
      Application.put_env(:rediscl, :pool_startup, options)
      assert_raise ArgumentError, ~r/:pool_startup/, fn -> Superv.init(conf) end
    end

    Application.put_env(:rediscl, :pool_startup, interval_ms: 7, batch_size: 2)
    legacy = Keyword.put(conf, :worker_module, :other_worker)
    child = :poolboy.child_spec(Rediscl, legacy, [])
    assert Superv.init(legacy) == Supervisor.init([child], strategy: :one_for_one)
    """

    run_pool_probe!(child)
  end

  test "paces only initial batches and starts a fresh sequence on pool restart" do
    child = ~S"""
    import ExUnit.Assertions
    alias Rediscl.{Query, Superv, Work}

    {:ok, _} = Application.ensure_all_started(:poolboy)
    Code.ensure_loaded!(Work)
    Code.ensure_loaded!(Process)

    # Count pauses rather than asserting wall-clock latency in a shared CI VM.
    count_pauses = fn ->
      ref = :erlang.trace_delivered(:all)

      drain = fn drain, count ->
        receive do
          {:trace, _, :call, {Process, :sleep, [7]}} -> drain.(drain, count + 1)
          {:trace_delivered, :all, ^ref} -> count
        after
          5_000 -> flunk("trace barrier timed out")
        end
      end

      drain.(drain, 0)
    end

    config = fn size ->
      [name: {:local, Rediscl}, worker_module: Work, size: size, max_overflow: 1]
    end

    checkout = fn ->
      worker = :poolboy.checkout(Rediscl, false, 5_000)
      assert is_pid(worker)
      assert {:ok, "PONG"} = GenServer.call(worker, %{command: :query, params: ["PING"]})
      worker
    end

    1 = :erlang.trace_pattern({Process, :sleep, 1}, [{[7], [], []}], [:local])
    :erlang.trace(:new, true, [:call, {:tracer, self()}])

    try do
      {:ok, default} = Superv.start_link(config.(3))
      assert count_pauses.() == 0
      assert Query.try_command(["PING"]) == {:ok, "PONG"}
      :ok = Supervisor.stop(default)

      Application.put_env(:rediscl, :pool_startup, interval_ms: 7, batch_size: 2)

      for {size, expected} <- [{1, 0}, {2, 0}, {3, 1}, {4, 1}, {5, 2}] do
        {:ok, sup} = Superv.start_link(config.(size))

        try do
          assert count_pauses.() == expected
          assert Query.try_command(["PING"]) == {:ok, "PONG"}

          # A fifth start would cross a batch boundary if overflow were counted.
          if size == 4 do
            workers = for _ <- 1..size, do: checkout.()
            overflow = checkout.()
            refute overflow in workers
            assert count_pauses.() == 0
            Enum.each([overflow | workers], &:poolboy.checkin(Rediscl, &1))
            assert {:ready, ^size, 0, 0} = :poolboy.status(Rediscl)

            # Wait for replacement, not merely the old worker's exit.
            1 = :erlang.trace_pattern({Work, :start_link, 1}, [{:_, [], [{:return_trace}]}], [])
            [old | _] = workers
            :ok = GenServer.stop(old, :normal, 5_000)

            assert_receive {:trace, _, :return_from, {Work, :start_link, 1}, {:ok, replacement}},
                           5_000

            :erlang.trace_pattern({Work, :start_link, 1}, false, [])
            current = for _ <- 1..size, do: checkout.()
            assert replacement in current
            refute old in current
            Enum.each(current, &:poolboy.checkin(Rediscl, &1))
            assert {:ready, ^size, 0, 0} = :poolboy.status(Rediscl)
            assert count_pauses.() == 0

            old_pool = Process.whereis(Rediscl)
            :ok = Supervisor.terminate_child(sup, Rediscl)
            {:ok, restarted} = Supervisor.restart_child(sup, Rediscl)
            refute restarted == old_pool
            assert count_pauses.() == expected
            assert Query.try_command(["PING"]) == {:ok, "PONG"}
          end
        after
          Supervisor.stop(sup)
        end
      end
    after
      :erlang.trace(:new, false, [:call])
      :erlang.trace_pattern({Work, :start_link, 1}, false, [])
      :erlang.trace_pattern({Process, :sleep, 1}, false, [:local])
    end
    """

    run_pool_probe!(child)
  end

  defp run_pool_probe!(child) do
    ebin_args =
      Enum.flat_map([Rediscl, :poolboy], fn module ->
        path = :code.where_is_file(String.to_charlist("#{module}.beam"))
        ["-pa", path |> List.to_string() |> Path.dirname()]
      end)

    {output, status} =
      System.cmd(
        "elixir",
        ["--erl", "+S 2:2 +SDcpu 1 +SDio 1"] ++ ebin_args ++ ["-e", child],
        env: Enum.map(~w(ELIXIR_ERL_OPTIONS ERL_AFLAGS ERL_FLAGS ERL_LIBS ERL_ZFLAGS), &{&1, nil}),
        cd: System.tmp_dir!(),
        stderr_to_stdout: true
      )

    assert status == 0, output
  end

  test "a full pool rejects writes without queuing them" do
    [single, piped] =
      for _ <- 1..2 do
        "rediscl:pool-full:" <> Base.encode16(:crypto.strong_rand_bytes(16))
      end

    for {key, value} <- [{single, "10"}, {piped, "20"}] do
      assert Query.get(key) == {:error, :undefined}
      assert Query.set_ex(key, 120, value) == {:ok, "OK"}

      on_exit(fn ->
        assert Query.del(key) == {:ok, "1"}
        assert Query.get(key) == {:error, :undefined}
      end)

      assert Query.get(key) == {:ok, value}
    end

    # The child has its own registered pool but uses the same compiled Work module.
    child = ~S"""
    import ExUnit.Assertions
    alias Rediscl.Query
    alias Rediscl.Work

    [single, piped] = System.argv()
    {:ok, _} = Application.ensure_all_started(:poolboy)

    {:ok, _pool} =
      :poolboy.start_link(
        [name: {:local, Rediscl}, worker_module: Work, size: 1, max_overflow: 1],
        []
      )

    base = :poolboy.checkout(Rediscl, false, 1_000)
    assert is_pid(base)

    try do
      assert Query.try_command(["GET", single]) == {:ok, "10"}
      overflow = :poolboy.checkout(Rediscl, false, 1_000)
      assert is_pid(overflow)

      try do
        assert base != overflow
        assert Query.try_command(["INCR", single]) == {:error, :busy}
        assert Query.try_pipe_results([["INCR", piped]]) == {:error, :busy}
      after
        :poolboy.checkin(Rediscl, overflow)
      end
    after
      :poolboy.checkin(Rediscl, base)
    end

    assert Query.get(single) == {:ok, "10"}
    assert Query.get(piped) == {:ok, "20"}
    assert Query.try_command(["INCR", single]) == {:ok, "11"}
    assert Query.try_pipe_results([["INCR", piped]]) == {:ok, [{:ok, "21"}]}
    IO.puts("pool-full-ok:" <> single)
    """

    ebin_args =
      Enum.flat_map([Rediscl, :poolboy], fn module ->
        path = :code.where_is_file(String.to_charlist("#{module}.beam"))
        ["-pa", path |> List.to_string() |> Path.dirname()]
      end)

    {output, status} =
      System.cmd(
        "elixir",
        ["--erl", "+S 2:2 +SDcpu 1 +SDio 1"] ++ ebin_args ++ ["-e", child, "--", single, piped],
        env: Enum.map(~w(ELIXIR_ERL_OPTIONS ERL_AFLAGS ERL_FLAGS ERL_LIBS ERL_ZFLAGS), &{&1, nil}),
        cd: System.tmp_dir!(),
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert String.contains?(output, "pool-full-ok:" <> single)
    assert Query.get(single) == {:ok, "11"}
    assert Query.get(piped) == {:ok, "21"}
  end

  test "empty pipeline succeeds even after its deadline" do
    assert Query.try_pipe_results([]) == {:ok, []}

    deadline = System.monotonic_time(:millisecond) - 1
    assert Query.try_pipe_results([], deadline: deadline) == {:ok, []}
  end

  test "invalid command vectors raise the same error directly and in a pipeline" do
    message = "expected a proper list starting with a non-empty binary"

    for vector <- [[], [""], [:ping], ["PING" | :bad_tail]] do
      assert_raise ArgumentError, message, fn ->
        Query.try_command(vector)
      end

      assert_raise ArgumentError, message, fn ->
        Query.try_pipe_results([["PING"], vector])
      end
    end
  end

  test "malformed outer pipeline lists raise a distinct error" do
    for vectors <- [:not_a_list, [["PING"] | :bad_tail]] do
      assert_raise ArgumentError, "expected a proper list of command vectors", fn ->
        Query.try_pipe_results(vectors)
      end
    end
  end

  test "query APIs preserve read-only replies and pipeline order" do
    pipeline = [["PING"], ["ECHO", "second"], ["PING"]]
    expected = {:ok, [ok: "PONG", ok: "second", ok: "PONG"]}

    assert Query.try_command(["PING"]) == {:ok, "PONG"}
    assert Query.try_pipe_results(pipeline) == expected

    for deadline <- [nil, System.monotonic_time(:millisecond) + 5_000] do
      assert Query.try_command(["PING"], deadline: deadline) == {:ok, "PONG"}
      assert Query.try_pipe_results(pipeline, deadline: deadline) == expected
    end

    assert_raise ArgumentError, fn -> Query.try_command(["PING"], deadline: :invalid) end
    assert_raise ArgumentError, fn -> Query.try_pipe_results(pipeline, deadline: :invalid) end
    assert Query.command("PING") == {:ok, "PONG"}
  end

  defp isolated_deadline, do: [deadline: System.monotonic_time(:millisecond) + 5_000]

  defp start_isolated_supervisor do
    start_supervised!(
      {DynamicSupervisor,
       name: Rediscl.Connection.Supervisor, strategy: :one_for_one, max_children: 1}
    )
  end

  defmodule IsolatedLifecycleStub do
    use GenServer, restart: :temporary

    def start_link({state, opts}), do: GenServer.start_link(__MODULE__, state, opts)

    @impl true
    def init(state), do: {:ok, state}

    # Only these two DynamicSupervisor calls are stubbed; owner calls use GenServer.
    @impl true
    def handle_call({:start_child, _}, {caller, _}, {:supervisor, test, result} = state) do
      send(test, {:isolated_start, self(), caller})

      case result do
        :exit -> {:stop, :normal, state}
        reply -> {:reply, reply, state}
      end
    end

    def handle_call(
          {:terminate_child, owner},
          {caller, _},
          {:supervisor, test, {:ok, owner}} = state
        ) do
      send(test, {:isolated_terminate, self(), caller, owner})
      {:reply, {:error, :not_found}, state}
    end

    def handle_call({token, op}, {caller, _}, {:owner, test, stop_on} = state) do
      send(test, {:isolated_call, self(), caller, token, op})

      cond do
        op == stop_on -> {:stop, :normal, state}
        op == :open -> {:reply, :ok, state}
        true -> {:reply, {:error, :unexpected_operation}, state}
      end
    end

    @impl true
    def handle_info({:cancel, _}, {:owner, _, _} = state), do: {:stop, :normal, state}
  end

  defp start_isolated_supervisor(result) do
    name = Rediscl.Connection.Supervisor
    assert Process.whereis(name) == nil
    start_supervised!({IsolatedLifecycleStub, {{:supervisor, self(), result}, [name: name]}})
  end

  for {op, error} <- [open: :connection_failed, client_id: :outcome_unknown, close: :close_failed] do
    test "with_isolated classifies owner exit during #{op}" do
      assert_isolated_owner_exit(unquote(op), unquote(error))
    end
  end

  defp assert_isolated_owner_exit(op, expected_error) do
    caller = self()

    owner =
      start_supervised!({IsolatedLifecycleStub, {{:owner, caller, op}, []}},
        id: :isolated_test_owner
      )

    monitor = Process.monitor(owner)
    supervisor = start_isolated_supervisor({:ok, owner})

    assert Connection.with_isolated(isolated_deadline(), fn conn ->
             send(caller, {:isolated_callback, self()})

             if op == :client_id do
               assert Connection.client_id(conn) == {:error, :outcome_unknown}
               assert Connection.get_name(conn) == {:error, :closed}
             end

             :callback_success
           end) == {:error, expected_error}

    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}, 1_000
    assert_received {:isolated_start, ^supervisor, ^caller}
    assert_received {:isolated_call, ^owner, ^caller, token, :open}

    if op != :open do
      assert_received {:isolated_callback, ^caller}
      assert_received {:isolated_call, ^owner, ^caller, ^token, ^op}
    end

    assert_received {:isolated_terminate, ^supervisor, ^caller, ^owner}
    refute_received {:isolated_start, _, _}
    refute_received {:isolated_callback, _}
    refute_received {:isolated_call, _, _, _, _}
    refute_received {:isolated_terminate, _, _, _}
  end

  for {reply, error} <- [{{:error, :failed_to_start_child}, :connection_failed}, {:exit, :disabled}] do
    test "with_isolated classifies supervisor start failure as #{error}" do
      caller = self()
      supervisor = start_isolated_supervisor(unquote(Macro.escape(reply)))

      assert Connection.with_isolated(isolated_deadline(), fn _ ->
               send(caller, {:isolated_callback, self()})
               :callback_success
             end) == {:error, unquote(error)}

      assert_received {:isolated_start, ^supervisor, ^caller}
      refute_received {:isolated_start, _, _}
      refute_received {:isolated_callback, _}
      refute_received {:isolated_terminate, _, _, _}
    end
  end

  test "rejects malformed deadlines before attempting a checkout" do
    [deadline: deadline] = isolated_deadline()

    for opts <- [[], [deadline: nil], [deadline: 1.0], [deadline: deadline, deadline: deadline]] do
      assert_raise ArgumentError, fn ->
        Connection.with_isolated(opts, fn _ -> flunk("callback ran") end)
      end
    end
  end

  test "does not enter disabled or expired scopes" do
    assert {:error, :disabled} =
             Connection.with_isolated(isolated_deadline(), fn _ -> flunk("callback ran") end)

    start_isolated_supervisor()
    expired = System.monotonic_time(:millisecond) - 1

    assert {:error, :deadline_exceeded} =
             Connection.with_isolated([deadline: expired], fn _ -> flunk("callback ran") end)
  end

  for {op, reply, expected} <- [
        {:ping, {:ok, "PONG"}, {:error, :connection_failed}},
        {:client_id, {:ok, "42"}, {:error, :deadline_exceeded}}
      ] do
    test "#{op} rejects a reply after the command budget while the scope is open" do
      tag = make_ref()

      {driver, monitor} =
        spawn_monitor(fn ->
          receive do
            :stop -> :ok
          after
            60_000 -> :ok
          end
        end)

      try do
        now = System.monotonic_time(:millisecond)

        state = %{
          op: unquote(op),
          from: {self(), tag},
          driver: driver,
          until: now - 1,
          deadline: now + 60_000
        }

        expected = unquote(expected)

        assert {:noreply, %{op: :closing, from: nil}} =
                 Rediscl.Connection.Owner.handle_info({:response, unquote(reply)}, state)

        assert_receive {^tag, ^expected}, 1_000
        assert_receive {:DOWN, ^monitor, :process, ^driver, :killed}, 1_000
      after
        Process.exit(driver, :kill)
        Process.demonitor(monitor, [:flush])
      end
    end
  end

  test "a rejected name closes the scope and returns its slot" do
    start_isolated_supervisor()
    test_pid = self()
    tag = make_ref()
    invalid_name = "invalid name"

    result =
      Connection.with_isolated(isolated_deadline(), fn conn ->
        assert {:error, {:redis, message}} = Connection.set_name(conn, invalid_name)
        assert is_binary(message) and byte_size(message) > 0
        send(test_pid, {tag, message})
        assert Connection.get_name(conn) == {:error, :closed}
        :ignored
      end)

    assert_received {^tag, message}
    assert result == {:error, {:redis, message}}

    assert {:ok, :fresh} =
             Connection.with_isolated(isolated_deadline(), fn next ->
               assert {:ok, nil} = Connection.get_name(next)
               :fresh
             end)
  end

  for {name, op, event, deadline_offset, reason} <- [
        {"a malformed PING reply", :ping, {:response, {:ok, "not PONG"}}, 5_000,
         :connection_failed},
        {"an unrecognized command result", :get_name, {:response, {:error, :lost_command}},
         5_000, :outcome_unknown},
        {"a reply reporting no connection", :get_name, {:response, {:error, :no_connection}},
         5_000, :closed},
        {"a deadline while waiting for a connection", :connecting, :timeout, -1,
         :deadline_exceeded},
        {"a timeout after sending a command", :get_name, :timeout, -1, :outcome_unknown},
        {"a late reply reporting no connection", :get_name,
         {:response, {:error, :no_connection}}, -1, :closed}
      ] do
    test "the owner finishes on #{name}" do
      {driver, observer} = isolated_callback_dummy()
      tag = make_ref()
      event = unquote(Macro.escape(event))
      reason = unquote(reason)

      state =
        isolated_callback_state(driver, unquote(op), {self(), tag}, unquote(deadline_offset))

      assert {:noreply, %{op: :closing, from: nil}} =
               Rediscl.Connection.Owner.handle_info(event, state)

      assert_received {^tag, {:error, ^reason}}
      assert_receive {:DOWN, ^observer, :process, ^driver, :killed}, 1_000
    end
  end

  test "an expired open stops without starting a driver" do
    state = isolated_callback_state(nil, :new, nil, -1)
    tag = make_ref()
    from = {self(), tag}

    assert {:stop, :normal, %{driver: nil}} =
             Connection.Owner.handle_call({state.token, :open}, from, state)

    assert_receive {^tag, {:error, :deadline_exceeded}}, 1_000
  end

  test "a dead ready driver closes both dispatch and a pending reply" do
    {driver, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^driver, :normal}, 1_000

    state = isolated_callback_state(driver, :ready, nil, 60_000)
    dispatch_tag = make_ref()
    dispatch_from = {self(), dispatch_tag}

    assert {:noreply, %{op: :closing, from: nil}} =
             Connection.Owner.handle_call({state.token, :client_id}, dispatch_from, state)

    assert_receive {^dispatch_tag, {:error, :closed}}, 1_000

    reply_tag = make_ref()
    pending = %{state | op: :client_id, from: {self(), reply_tag}}

    assert {:noreply, %{op: :closing, from: nil}} =
             Connection.Owner.handle_info({:response, {:ok, "42"}}, pending)

    assert_receive {^reply_tag, {:error, :closed}}, 1_000
  end

  test "a pending client ID reply after the scope deadline kills its driver" do
    {driver, monitor} = isolated_callback_dummy()
    tag = make_ref()
    from = {self(), tag}
    state = isolated_callback_state(driver, :client_id, from, -1)

    assert {:noreply, %{op: :closing, from: nil}} =
             Connection.Owner.handle_info({:response, {:ok, "42"}}, state)

    assert_receive {^tag, {:error, :deadline_exceeded}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^driver, :killed}, 1_000
  end

  test "invalid calls leave a ready owner unchanged" do
    {driver, _observer} = isolated_callback_dummy()
    state = isolated_callback_state(driver, :ready, nil, 5_000)

    for request <- [{make_ref(), :close}, :malformed, {state.token, :unsupported}] do
      tag = make_ref()

      assert {:noreply, ^state, timeout} =
               Rediscl.Connection.Owner.handle_call(request, {self(), tag}, state)

      assert is_integer(timeout) and timeout > 0
      assert_received {^tag, {:error, :closed}}
      assert Process.alive?(driver)
    end
  end

  test "a close that cannot stop the dummy reports close failure" do
    {driver, observer} = isolated_callback_dummy()
    state = isolated_callback_state(driver, :ready, nil, 5_000)
    tag = make_ref()

    assert {:noreply, %{op: :closing, from: nil}} =
             Rediscl.Connection.Owner.handle_call({state.token, :close}, {self(), tag}, state)

    assert_received {^tag, {:error, :close_failed}}
    assert_receive {:DOWN, ^observer, :process, ^driver, :killed}, 1_000
  end

  test "owner termination consumes its own monitor notification" do
    {driver, observer} = isolated_callback_dummy()
    driver_ref = Process.monitor(driver)

    assert :ok =
             Rediscl.Connection.Owner.terminate(:normal, %{driver: driver, driver_ref: driver_ref})

    assert_receive {:DOWN, ^observer, :process, ^driver, :killed}, 1_000
    refute_received {:DOWN, ^driver_ref, :process, ^driver, _}
  end

  defp isolated_callback_state(driver, op, from, deadline_offset) do
    now = System.monotonic_time(:millisecond)
    deadline = now + deadline_offset

    %{
      driver: driver,
      op: op,
      from: from,
      until: deadline,
      deadline: deadline,
      token: make_ref(),
      caller: self()
    }
  end

  defp isolated_callback_dummy do
    test_pid = self()

    spawn_monitor(fn ->
      ref = Process.monitor(test_pid)

      receive do
        {:DOWN, ^ref, :process, ^test_pid, _} -> :ok
      end
    end)
  end

  test "owns one fresh socket per scope and rejects a second checkout" do
    start_isolated_supervisor()
    owner = self()
    entered = make_ref()

    assert {:ok, {conn, id}} =
             Connection.with_isolated(isolated_deadline(), fn conn ->
               assert self() == owner
               send(owner, entered)
               assert {:ok, id} = Connection.client_id(conn)
               assert is_binary(id)
               assert {:ok, nil} = Connection.get_name(conn)

               assert {:error, :busy} =
                        Connection.with_isolated(isolated_deadline(), fn _ ->
                          flunk("callback ran")
                        end)

               other = Task.async(fn -> Connection.set_name(conn, "rediscl-non-owner") end)
               assert Task.await(other, 2_000) == {:error, :not_owner}
               assert {:ok, nil} = Connection.get_name(conn)
               assert {:ok, "OK"} = Connection.set_name(conn, "rediscl-isolated-test")
               assert {:ok, "rediscl-isolated-test"} = Connection.get_name(conn)
               {conn, id}
             end)

    assert_received ^entered
    refute_received ^entered
    assert {:error, :closed} = Connection.client_id(conn)

    assert {:ok, :fresh} =
             Connection.with_isolated(isolated_deadline(), fn next ->
               assert {:ok, next_id} = Connection.client_id(next)
               assert next_id != id
               assert {:ok, nil} = Connection.get_name(next)
               :fresh
             end)
  end

  test "propagates raise, throw and exit while returning the slot" do
    start_isolated_supervisor()
    marker = make_ref()

    assert_raise RuntimeError, "scope failed", fn ->
      Connection.with_isolated(isolated_deadline(), fn _ -> raise "scope failed" end)
    end

    assert catch_throw(Connection.with_isolated(isolated_deadline(), fn _ -> throw(marker) end)) ==
             marker

    assert catch_exit(Connection.with_isolated(isolated_deadline(), fn _ -> exit(marker) end)) ==
             marker

    assert {:ok, :reused} = Connection.with_isolated(isolated_deadline(), fn _ -> :reused end)
  end

  test "reclaims the slot when the callback owner is killed" do
    supervisor = start_isolated_supervisor()
    test = self()
    gate = make_ref()

    {owner, owner_ref} =
      spawn_monitor(fn ->
        Connection.with_isolated(isolated_deadline(), fn _ ->
          send(test, {gate, :entered})

          receive do
            ^gate -> :released
          after
            5_000 -> exit(:test_gate_timeout)
          end
        end)
      end)

    try do
      assert_receive {^gate, :entered}, 2_000
      assert [{:undefined, child, _type, _modules}] = DynamicSupervisor.which_children(supervisor)
      child_ref = Process.monitor(child)

      # Fence the supervisor's EXIT handling, not just the child's DOWN.
      observe_exit = fn state, event, _extra ->
        case event do
          {:in, {:EXIT, ^child, _reason}} -> send(test, {gate, :removed})
          _ -> :ok
        end

        state
      end

      :ok = :sys.install(supervisor, {observe_exit, nil}, 2_000)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 2_000
      assert_receive {:DOWN, ^child_ref, :process, ^child, _reason}, 2_000
      assert_receive {^gate, :removed}, 2_000
      assert {:ok, :reused} = Connection.with_isolated(isolated_deadline(), fn _ -> :reused end)
    after
      Process.exit(owner, :kill)
    end
  end

  test "an isolated driver disconnect closes its scope without reconnecting" do
    supervisor = start_isolated_supervisor()
    caller = self()
    id_ref = make_ref()

    assert {:error, :closed} =
             Connection.with_isolated(isolated_deadline(), fn conn ->
               {owner, driver} = isolated_owner_and_driver(supervisor)
               owner_ref = Process.monitor(owner)
               driver_ref = Process.monitor(driver)

               assert {:ok, id} = Connection.client_id(conn)
               assert is_binary(id)
               send(caller, {id_ref, id})

               assert :ok = GenServer.stop(driver, :normal, 1_000)
               assert_receive {:DOWN, ^driver_ref, :process, ^driver, :normal}, 1_000
               assert_receive {:DOWN, ^owner_ref, :process, ^owner, :normal}, 1_000
               assert {:error, :closed} = Connection.get_name(conn)
               :ignored
             end)

    assert_receive {^id_ref, old_id}, 1_000
    refute healthy_isolated_id() == old_id
  end

  test "an isolated deadline kills the driver and releases the slot" do
    supervisor = start_isolated_supervisor()
    caller = self()
    deadline = System.monotonic_time(:millisecond) + 1_000

    assert {:error, :deadline_exceeded} =
             Connection.with_isolated([deadline: deadline], fn conn ->
               {owner, driver} = isolated_owner_and_driver(supervisor)
               owner_ref = Process.monitor(owner)
               driver_ref = Process.monitor(driver)

               assert_receive {:DOWN, ^driver_ref, :process, ^driver, :killed}, 2_000
               assert_receive {:DOWN, ^owner_ref, :process, ^owner, :normal}, 2_000
               assert Process.alive?(caller)
               assert {:error, :deadline_exceeded} = Connection.client_id(conn)
               :ignored
             end)

    healthy_isolated_id()
  end

  test "owner reports driver loss according to the pending operation" do
    start_isolated_supervisor()

    for {op, error} <- [
          connecting: :connection_failed,
          ping: :connection_failed,
          client_id: :outcome_unknown
        ] do
      tag = make_ref()

      {driver, ref} =
        spawn_monitor(fn ->
          receive do
            ^tag -> :ok
          end
        end)

      state = %{op: op, driver: driver, driver_ref: ref, from: {self(), tag}}
      send(driver, tag)

      assert_receive {:DOWN, ^ref, :process, ^driver, :normal} = down, 1_000
      assert {:stop, :normal, %{driver: nil}} = Connection.Owner.handle_info(down, state)
      assert_receive {^tag, {:error, ^error}}, 1_000
    end

    healthy_isolated_id()
  end

  test "client_id rejects a malformed connection handle" do
    start_isolated_supervisor()
    assert {:error, :closed} = Connection.client_id(%{})
    healthy_isolated_id()
  end

  defp isolated_owner_and_driver(supervisor) do
    assert [{:undefined, owner, _, _}] = DynamicSupervisor.which_children(supervisor)
    assert %{driver: driver} = :sys.get_state(owner)
    assert is_pid(driver)
    {owner, driver}
  end

  defp healthy_isolated_id do
    assert {:ok, id} =
             Connection.with_isolated(isolated_deadline(), fn conn ->
               assert {:ok, nil} = Connection.get_name(conn)
               assert {:ok, id} = Connection.client_id(conn)
               id
             end)

    assert is_binary(id)
    id
  end

  test "clearrediscldb refuses to run with or without options" do
    source = Path.expand("../lib/mix/tasks/cleardb.ex", __DIR__)

    # Do not give a regressed task access to this VM's project or Rediscl pool.
    child = ~S"""
    import ExUnit.Assertions

    [source] = System.argv()
    :ok = Mix.start()
    assert Mix.Project.get() == nil
    assert :code.which(Rediscl.Query) == :non_existing
    assert :code.where_is_file(String.to_charlist("rediscl.app")) == :non_existing

    Code.compile_file(source)
    task = Mix.Task.get("clearrediscldb")
    assert task == Mix.Tasks.Clearrediscldb

    for args <- [[], ["--force"]] do
      error = assert_raise Mix.Error, fn -> task.run(args) end
      assert Exception.message(error) =~ "mix clearrediscldb is disabled to prevent bulk deletion"
      assert Exception.message(error) =~ "Tests must delete only the keys they create"
    end
    """

    env = Enum.map(~w(ELIXIR_ERL_OPTIONS ERL_AFLAGS ERL_FLAGS ERL_LIBS ERL_ZFLAGS), &{&1, nil})

    {output, status} =
      System.cmd("elixir", ["--erl", "+S 2:2 +SDcpu 1 +SDio 1", "-e", child, "--", source],
        cd: System.tmp_dir!(),
        env: env,
        stderr_to_stdout: true
      )

    assert status == 0, "isolated clearrediscldb contract failed (exit #{status}):\n#{output}"
  end

  for scenario <- ~w(defaults legacy override) do
    @tag timeout: 20_000
    test "worker timeout wiring with #{scenario} settings" do
      run_timeout_case_in_fresh_vm!(unquote(scenario))
    end
  end

  defp run_timeout_case_in_fresh_vm!(scenario) do
    run_worker_case_in_fresh_vm!("timeout", scenario)
  end

  defp run_worker_case_in_fresh_vm!(check, scenario) do
    work_source = Work.module_info(:compile)[:source] |> List.to_string()

    ebin_args =
      Enum.flat_map([Rediscl, :poolboy], fn module ->
        path = :code.where_is_file(String.to_charlist("#{module}.beam"))
        ["-pa", path |> List.to_string() |> Path.dirname()]
      end)

    child = ~S"""
    ExUnit.start(autorun: false)
    [test_file, work_source, check, scenario] = System.argv()
    Code.require_file(test_file)
    case check do
      "timeout" -> RedisclTest.assert_worker_timeouts!(work_source, scenario)
      "lifecycle" -> RedisclTest.assert_worker_lifecycle!(work_source, scenario)
    end
    """

    {output, status} =
      System.cmd(
        "elixir",
        ebin_args ++ ["-e", child, "--", __ENV__.file, work_source, check, scenario],
        stderr_to_stdout: true
      )

    assert status == 0,
           "isolated #{scenario} worker contract failed (exit #{status}):\n#{output}"
  end

  @doc false
  def assert_worker_timeouts!(work_source, scenario) do
    {settings, {checkout, connect, command}} =
      case scenario do
        "defaults" ->
          {[], {15_000, 5_000, 5_000}}

        "legacy" ->
          {[timeout: 13_701], {13_701, 5_000, 5_000}}

        "override" ->
          {[
             timeout: 13_701,
             checkout_timeout: 12_301,
             connect_timeout: 4_203,
             command_timeout: 6_107
           ], {12_301, 4_203, 6_107}}
      end

    suffix = :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)
    socket = Path.join(System.tmp_dir!(), "rediscl-#{suffix}.sock")
    refute File.exists?(socket)
    address = {:local, String.to_charlist(socket)}
    Application.put_all_env(rediscl: [host: address, port: 0] ++ settings)

    assert :code.is_loaded(Work) == false
    compile_worker!(work_source)

    for {module, fun, arity} <- [
          {:poolboy, :transaction, 3},
          {GenServer, :call, 3},
          {Driver, :start_link, 3},
          {:gen_tcp, :connect, 4}
        ] do
      Code.ensure_loaded!(module)
      assert :erlang.trace_pattern({module, fun, arity}, true, []) == 1
    end

    vector = ["GET", "rediscl:timeout:" <> suffix]
    vectors = [vector]

    probe =
      Task.async(fn ->
        receive do
          :run -> run_worker_timeout_probe!(vector, vectors)
        end
      end)

    assert :erlang.trace(probe.pid, true, [:call, :set_on_spawn]) == 1
    send(probe.pid, :run)
    assert Task.await(probe, 5_000) == :ok

    assert_receive {:trace, _, :call, {:poolboy, :transaction, [Rediscl, _, ^checkout]}}
    assert_receive {:trace, _, :call, {:poolboy, :transaction, [Rediscl, _, ^checkout]}}
    assert_receive {:trace, _, :call, {GenServer, :call, [_, %{command: :query}, ^command]}}
    assert_receive {:trace, _, :call, {GenServer, :call, [_, %{command: :query_pipe}, ^command]}}
    endpoint = {:local, socket}

    # The first attempt and both calls dial again. None of them queues a command.
    for _ <- 1..3 do
      assert_receive {:trace, _, :call, {Driver, :start_link, [^endpoint, _, :owner_connect]}}
      assert_receive {:trace, _, :call, {:gen_tcp, :connect, [^endpoint, 0, _, budget]}}
      # The clock may advance between setting the deadline and dialing.
      assert budget in (connect - 1_000)..connect
    end
  end

  defp run_worker_timeout_probe!(vector, vectors) do
    {:ok, pool} =
      :poolboy.start_link(name: {:local, Rediscl}, worker_module: Work, size: 1, max_overflow: 0)

    try do
      assert Work.query(vector) == {:error, :no_connection}
      assert Work.query_pipe(vectors) == {:error, :no_connection}
    after
      GenServer.stop(pool)
    end

    :ok
  end

  for scenario <- ~w(invalid_database unreachable setup setup_failure reconnect connection_lost
                     command_timeout linked_shutdown normal_shutdown) do
    @tag timeout: 20_000
    test "worker lifecycle: #{scenario}" do
      run_worker_case_in_fresh_vm!("lifecycle", unquote(scenario))
    end
  end

  test "worker EXIT callback stops only for an abnormal active-client exit" do
    {former, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^former, :normal}, 2_000
    current = self()
    state = %{conn: current}

    assert Work.handle_info({:EXIT, current, :killed}, state) == {:stop, :killed, state}
    assert Work.handle_info({:EXIT, current, :normal}, state) == {:noreply, state}
    assert Work.handle_info({:EXIT, former, :killed}, state) == {:noreply, state}
  end

  @tag timeout: 5_000
  test "normal worker cleanup tolerates a dead or unresponsive owned process" do
    {dead, dead_monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^dead_monitor, :process, ^dead, :normal}, 2_000
    assert Work.terminate(:normal, %{conn: dead}) == :ok

    {blocked, blocked_monitor} =
      spawn_monitor(fn ->
        receive do
          :finish -> :ok
        end
      end)

    try do
      assert Work.terminate(:normal, %{conn: blocked}) == :ok
      assert_receive {:DOWN, ^blocked_monitor, :process, ^blocked, :shutdown}, 2_000
    after
      if Process.alive?(blocked), do: Process.exit(blocked, :kill)
    end
  end

  @doc false
  def assert_worker_lifecycle!(work_source, scenario) do
    # Keep the disposable test caller alive when its linked Worker exits.
    Process.flag(:trap_exit, true)
    Code.compiler_options(ignore_module_conflict: true)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listener)
    Application.put_all_env(rediscl: [host: String.to_charlist("127.0.0.1"), port: port])

    try do
      check_worker_lifecycle!(scenario, work_source, listener)
    after
      :gen_tcp.close(listener)
    end
  end

  defp check_worker_lifecycle!("invalid_database", source, _listener) do
    Application.put_env(:rediscl, :database, :invalid_database)
    assert_raise ArgumentError, ~r/:database/, fn -> compile_worker!(source) end
  end

  defp check_worker_lifecycle!("unreachable", source, listener) do
    :ok = :gen_tcp.close(listener)
    compile_worker!(source)
    assert {:ok, worker} = Work.start_link([])

    for command <- [:query, :query_pipe] do
      assert lifecycle_call(worker, command) == {:error, :no_connection}
      assert %{conn: nil} = :sys.get_state(worker)
    end

    assert :ok = GenServer.stop(worker, :normal)
  end

  defp check_worker_lifecycle!("setup", source, listener) do
    Application.put_all_env(rediscl: [password: "synthetic", database: 3])
    compile_worker!(source)
    assert {:ok, worker} = Work.start_link([])
    peer = lifecycle_accept(listener)
    serve(peer, "*2\r\n$4\r\nAUTH\r\n$9\r\nsynthetic\r\n", "+OK\r\n")
    serve(peer, "*2\r\n$6\r\nSELECT\r\n$1\r\n3\r\n", "+OK\r\n")
    call = Task.async(fn -> lifecycle_call(worker, :query) end)
    serve(peer, lifecycle_wire(), "$3\r\nraw\r\n")
    assert Task.await(call) == {:ok, "raw"}
    assert :ok = GenServer.stop(worker, :normal)
  end

  # A rejected setup never lets a command through on that connection.
  defp check_worker_lifecycle!("setup_failure", source, listener) do
    Application.put_env(:rediscl, :database, 3)
    compile_worker!(source)
    assert {:ok, worker} = Work.start_link([])
    select = "*2\r\n$6\r\nSELECT\r\n$1\r\n3\r\n"
    first = lifecycle_accept(listener)
    serve(first, select, "-ERR synthetic\r\n")
    assert {:error, :closed} = :gen_tcp.recv(first, 0, 2_000)

    call = Task.async(fn -> lifecycle_call(worker, :query) end)
    second = lifecycle_accept(listener)
    serve(second, select, "-ERR synthetic\r\n")
    assert Task.await(call) == {:error, :no_connection}
    assert {:error, :closed} = :gen_tcp.recv(second, 0, 2_000)
    assert :ok = GenServer.stop(worker, :normal)
  end

  defp check_worker_lifecycle!("reconnect", source, listener) do
    compile_worker!(source)

    with_lifecycle_worker(listener, fn worker, client, peer ->
      monitor = Process.monitor(client)
      assert :ok = Driver.close(client)
      assert_receive {:DOWN, ^monitor, :process, ^client, :normal}, 2_000
      assert {:error, :closed} = :gen_tcp.recv(peer, 0, 2_000)

      call = Task.async(fn -> lifecycle_call(worker, :query_pipe) end)
      next = lifecycle_accept(listener)
      serve(next, lifecycle_wire(), "$-1\r\n")
      assert Task.await(call) == [{:ok, :undefined}]
      assert %{conn: replacement} = :sys.get_state(worker)
      assert replacement != client and Process.alive?(replacement)
    end)
  end

  # The lost command is reported once and never sent on the next connection.
  defp check_worker_lifecycle!("connection_lost", source, listener) do
    compile_worker!(source)

    with_lifecycle_worker(listener, fn worker, _client, peer ->
      call = Task.async(fn -> lifecycle_call(worker, :query) end)
      serve(peer, lifecycle_wire(), "")
      :ok = :gen_tcp.close(peer)
      assert Task.await(call) == {:error, :tcp_closed}
      assert Process.alive?(worker)

      ping = %{command: :query, params: ["PING"]}
      call = Task.async(fn -> GenServer.call(worker, ping) end)
      next = lifecycle_accept(listener)
      serve(next, "*1\r\n$4\r\nPING\r\n", "+PONG\r\n")
      assert Task.await(call) == {:ok, "PONG"}
      assert {:error, :timeout} = :gen_tcp.recv(next, 0, 50)
    end)
  end

  defp check_worker_lifecycle!("command_timeout", source, listener) do
    Application.put_env(:rediscl, :command_timeout, 300)
    compile_worker!(source)

    with_lifecycle_worker(listener, fn worker, _client, peer ->
      monitor = Process.monitor(worker)
      call = Task.async(fn -> catch_exit(lifecycle_call(worker, :query)) end)
      serve(peer, lifecycle_wire(), "")
      assert {:timeout, {GenServer, :call, _}} = Task.await(call)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :timeout}, 2_000
      assert {:error, :closed} = :gen_tcp.recv(peer, 0, 2_000)
    end)
  end

  defp check_worker_lifecycle!("linked_shutdown", source, listener) do
    compile_worker!(source)

    with_lifecycle_worker(listener, fn worker, client, _peer ->
      monitor = Process.monitor(worker)
      Process.exit(client, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 2_000
    end)

    {:ok, supervisor} = Supervisor.start_link([Work], strategy: :one_for_one)

    try do
      lifecycle_accept(listener)
      [{_, worker, :worker, _}] = Supervisor.which_children(supervisor)
      %{conn: client} = :sys.get_state(worker)
      worker_monitor = Process.monitor(worker)
      client_monitor = Process.monitor(client)
      :ok = Supervisor.stop(supervisor, :shutdown)
      assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :shutdown}, 2_000
      assert_receive {:DOWN, ^client_monitor, :process, ^client, _reason}, 2_000
    after
      if Process.alive?(supervisor), do: Supervisor.stop(supervisor, :shutdown)
    end
  end

  defp check_worker_lifecycle!("normal_shutdown", source, listener) do
    compile_worker!(source)

    with_lifecycle_worker(listener, fn worker, client, peer ->
      monitor = Process.monitor(client)
      assert :ok = GenServer.stop(worker, :normal)
      assert_receive {:DOWN, ^monitor, :process, ^client, :normal}, 2_000
      assert {:error, :closed} = :gen_tcp.recv(peer, 0, 2_000)
    end)
  end

  # Owner parses the endpoint and Work reads the other settings at compile time.
  defp compile_worker!(work_source) do
    work_source
    |> Path.dirname()
    |> Path.join("connection/owner.ex")
    |> Code.compile_file()

    Code.compile_file(work_source)
  end

  defp with_lifecycle_worker(listener, check) do
    assert {:ok, worker} = Work.start_link([])
    peer = lifecycle_accept(listener)
    assert %{conn: client} = :sys.get_state(worker)
    assert is_pid(client) and Process.alive?(client)

    try do
      check.(worker, client, peer)
    after
      if Process.alive?(worker), do: GenServer.stop(worker, :normal)
      :gen_tcp.close(peer)
    end
  end

  defp lifecycle_accept(listener) do
    assert {:ok, peer} = :gen_tcp.accept(listener, 2_000)
    peer
  end

  defp serve(peer, wire, reply) do
    assert {:ok, ^wire} = :gen_tcp.recv(peer, byte_size(wire), 2_000)
    if reply != "", do: assert(:ok = :gen_tcp.send(peer, reply))
  end

  defp lifecycle_wire, do: "*2\r\n$3\r\nGET\r\n$27\r\nrediscl:lifecycle:read-only\r\n"

  defp lifecycle_call(worker, command) do
    vector = ["GET", "rediscl:lifecycle:read-only"]
    params = if command == :query, do: vector, else: [vector]
    GenServer.call(worker, %{command: command, params: params})
  end

  if System.get_env("REDISCL_CI_DISPOSABLE") == "1" and
       System.get_env("REDISCL_TEST_BACKEND") in ["valkey", "redis"] do
    alias Rediscl.Query

    # Require all three contracts; a partial selection must not pass.
    ExUnit.after_suite(fn %{total: total, failures: failures, excluded: excluded, skipped: skipped} ->
      if failures == 0 and (skipped > 0 or total - excluded != 3) do
        raise "all three backend contracts must run"
      end
    end)

    @tag backend_contract: true, timeout: 20_000
    test "the expected standalone backend honors Rediscl string and expiry contracts" do
      require_loopback_test_target!()

      case Application.ensure_all_started(:rediscl) do
        {:ok, _started} -> :ok
        {:error, _reason} -> flunk("Rediscl could not start in the CI test environment")
      end

      require_expected_backend!()

      key = "rediscl:ci:contract:" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      value = "rediscl-contract-value"
      ttl_seconds = 60

      assert {:error, :undefined} = Query.get(key)
      assert {:ok, "OK"} = Query.set_ex(key, ttl_seconds, value)
      assert {:ok, ^value} = Query.get(key)
      assert {:ok, ttl} = Query.command("TTL", key)
      assert {remaining, ""} = Integer.parse(ttl)
      assert remaining in 1..ttl_seconds
    end

    @tag backend_contract: true, timeout: 20_000
    test "an omitted database writes only to database 0" do
      run_database_case_in_fresh_vm!("omitted")
    end

    @tag backend_contract: true, timeout: 20_000
    test "an explicit database 15 writes only to database 15" do
      run_database_case_in_fresh_vm!("explicit-15")
    end

    defp run_database_case_in_fresh_vm!(database_case) do
      alias Mix.Project

      require_loopback_test_target!()

      # Only the child configures and recompiles Work; the Mix VM's pool and
      # compile-time settings are never changed.
      ebin_args =
        Project.build_path()
        |> Path.join("lib/*/ebin")
        |> Path.wildcard()
        |> Enum.flat_map(&["-pa", &1])

      child = ~S"""
      ExUnit.start(autorun: false)
      [test_file, database_case] = System.argv()
      Code.require_file(test_file)
      RedisclTest.run_database_contract!(database_case)
      """

      {output, status} =
        System.cmd("elixir", ebin_args ++ ["-e", child, "--", __ENV__.file, database_case],
          stderr_to_stdout: true
        )

      assert status == 0, "isolated database contract failed (#{database_case}, exit #{status})"
      assert output =~ "isolated database contract passed: #{database_case}"
    end

    @doc false
    def run_database_contract!(database_case) do
      host = String.to_charlist("127.0.0.1")
      Application.put_env(:rediscl, :host, host)
      Application.put_env(:rediscl, :port, 6379)

      {target, other} =
        case database_case do
          "omitted" ->
            assert Application.fetch_env(:rediscl, :database) == :error
            {0, 15}

          "explicit-15" ->
            Application.put_env(:rediscl, :database, 15)
            {15, 0}
        end

      require_loopback_test_target!()
      assert :code.is_loaded(Rediscl.Work) == false
      Code.compiler_options(ignore_module_conflict: true)
      compile_worker!("lib/rediscl/work.ex")
      assert {:ok, _} = Application.ensure_all_started(:poolboy)
      # Start the real application callback without loading the parent's .app
      # compile-env manifest, which describes the parent's unmodified build.
      assert {:ok, supervisor} = Rediscl.start(:normal, [])

      try do
        require_expected_backend!()

        with_reader(host, target, fn target_reader ->
          with_reader(host, other, fn other_reader ->
            assert_database_isolation!(database_case, target_reader, other_reader)
          end)
        end)
      after
        Supervisor.stop(supervisor)
      end

      IO.puts("isolated database contract passed: #{database_case}")
    end

    defp with_reader(host, database, check) do
      {:ok, ip} = :inet.parse_address(host)
      assert {:ok, reader} = Driver.start_link({ip, 6379}, reader_deadline())

      try do
        assert {:ok, "OK"} = read(reader, ["SELECT", database])
        check.(reader)
      after
        Driver.close(reader)
      end
    end

    defp read(reader, command), do: Driver.query(reader, command, reader_deadline())
    defp reader_deadline, do: System.monotonic_time(:millisecond) + 5_000

    defp assert_database_isolation!(database_case, target, other) do
      suffix = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      key = "rediscl:ci:database:#{database_case}:#{suffix}"
      value = "rediscl-database-contract:#{database_case}"
      ttl_seconds = 60
      assert {:ok, :undefined} = read(target, ["GET", key])
      assert {:ok, :undefined} = read(other, ["GET", key])
      assert {:ok, "OK"} = Query.set_ex(key, ttl_seconds, value)

      try do
        assert {:ok, ^value} = read(target, ["GET", key])
        assert {:ok, ttl} = read(target, ["TTL", key])
        assert {remaining, ""} = Integer.parse(ttl)
        assert remaining in 1..ttl_seconds
        assert {:ok, :undefined} = read(other, ["GET", key])
      after
        assert {:ok, "1"} = Query.command("DEL", key)
      end

      assert {:ok, :undefined} = read(target, ["GET", key])
    end

    defp require_expected_backend! do
      expected = System.fetch_env!("REDISCL_TEST_BACKEND")
      deadline = System.monotonic_time(:millisecond) + 10_000

      info =
        case wait_for_server(deadline) do
          {:ok, info} when is_binary(info) -> info
          _ -> flunk("backend did not return server information")
        end

      fields = String.split(info, ~r/\r?\n/)
      valkey_marker? = Enum.any?(fields, &String.starts_with?(&1, "valkey_version:"))

      {engine, version} =
        if valkey_marker? do
          {"valkey", server_version(fields, "valkey_version")}
        else
          {"redis", server_version(fields, "redis_version")}
        end

      expected_major = System.fetch_env!("REDISCL_TEST_BACKEND_MAJOR")
      matching_engine? = engine == expected
      matching_major? = is_binary(version) and String.starts_with?(version, expected_major <> ".")

      unless matching_engine? and matching_major? do
        flunk("server did not report the requested backend and major version")
      end
    end

    defp require_loopback_test_target! do
      loopback_hosts = ["127.0.0.1", String.to_charlist("127.0.0.1")]

      # Match the defaults in Rediscl.Work when no host or port is configured.
      host = Application.get_env(:rediscl, :host, "127.0.0.1")
      port = Application.get_env(:rediscl, :port, 6379)

      unless host in loopback_hosts and port === 6379 do
        flunk("test config must select the loopback service on port 6379")
      end
    end

    defp wait_for_server(deadline) do
      case Query.command("INFO", "server") do
        {:error, :no_connection} = error ->
          if System.monotonic_time(:millisecond) < deadline do
            Process.sleep(250)
            wait_for_server(deadline)
          else
            error
          end

        response ->
          response
      end
    end

    defp server_version(fields, name) do
      Enum.find_value(fields, fn field ->
        case String.split(field, ":", parts: 2) do
          [^name, version] ->
            if Regex.match?(~r/\A\d+\.\d+\.\d+[\w.+-]*\z/, version), do: version

          _ ->
            nil
        end
      end)
    end
  end
end
