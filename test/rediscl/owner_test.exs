defmodule Rediscl.Connection.OwnerTest do
  use ExUnit.Case, async: false

  alias Rediscl.Connection
  alias Rediscl.Connection.Owner
  alias Rediscl.Driver

  @loopback {127, 0, 0, 1}
  @localhost String.to_charlist("localhost")
  @wait 2_000
  @limit 8_388_608
  @ping "*1\r\n$4\r\nPING\r\n"
  @set_name "*3\r\n$6\r\nCLIENT\r\n$7\r\nSETNAME\r\n"

  test "an oversized name closes both the public handle and its scope and frees the slot" do
    supervisor =
      start_supervised!(
        {DynamicSupervisor, name: Connection.Supervisor, strategy: :one_for_one, max_children: 1}
      )

    result =
      Connection.with_isolated([deadline: deadline()], fn conn ->
        assert {:error, :closed} = Connection.set_name(conn, :binary.copy("x", @limit + 1))
        assert {:error, :closed} = Connection.client_id(conn)
        :ignored
      end)

    assert result == {:error, :closed}
    assert [] == DynamicSupervisor.which_children(supervisor)

    assert {:ok, {:ok, nil}} =
             Connection.with_isolated([deadline: deadline()], &Connection.get_name/1)
  end

  test "only the Owner path resolves localhost and enables keepalive on its TCP socket" do
    {listener, port} = listen_tcp()
    assert {:error, :connection_failed} = Driver.start_link({@localhost, port}, deadline())
    assert {:error, :timeout} = :gen_tcp.accept(listener, 0)

    assert {:ok, direct} = Driver.start_link({@loopback, port}, deadline())
    assert {:ok, first} = :gen_tcp.accept(listener, @wait)
    assert_keepalive(direct, false)
    assert :ok = Driver.close(direct)
    assert {:error, :closed} = :gen_tcp.recv(first, 0, @wait)

    {:ok, driver} = GenServer.start_link(Driver, self())
    ref = Driver.request(driver, {:owner_connect, {@localhost, port}, deadline()})
    assert_receive {{Driver, ^driver, ^ref}, :ok}, @wait
    assert {:ok, second} = :gen_tcp.accept(listener, @wait)
    assert_keepalive(driver, true)
    assert :ok = Driver.close(driver)
    assert {:error, :closed} = :gen_tcp.recv(second, 0, @wait)
  end

  test "resolution and fallback consume one absolute opening budget" do
    {:ok, state} = Driver.init(self())
    clock = :atomics.new(1, [])
    now = fn -> :atomics.get(clock, 1) end

    refuse = fn address, _, options, left ->
      send(self(), {:dial, address, options, left})
      :atomics.add(clock, 1, 35)
      {:error, :econnrefused}
    end

    state = %{state | now: now, connect: refuse}

    open = fn until ->
      Driver.handle_call({:owner_connect, {@localhost, 0}, until}, {self(), make_ref()}, state)
    end

    assert {:stop, :normal, {:error, :connection_failed}, _} = open.(100)
    assert_received {:dial, {0, 0, 0, 0, 0, 0, 0, 1}, [:inet6, {:keepalive, true} | _], 100}
    assert_received {:dial, @loopback, [:inet, {:keepalive, true} | _], 65}
    refute_received {:dial, _, _, _}

    assert {:stop, :normal, {:error, :deadline_exceeded}, _} = open.(now.() + 20)
    assert_received {:dial, _, [:inet6 | _], 20}
    refute_received {:dial, _, _, _}
    Process.demonitor(state.owner_ref, [:flush])
  end

  test "a host name that cannot be resolved stops the Driver as a connection failure" do
    {:ok, driver} = GenServer.start_link(Driver, self())
    monitor = Process.monitor(driver)
    # The runtime rejects an unprintable name without asking a resolver.
    ref = Driver.request(driver, {:owner_connect, {[0], 6379}, deadline()})
    assert_receive {{Driver, ^driver, ^ref}, {:error, :connection_failed}}, @wait
    assert_receive {:DOWN, ^monitor, :process, ^driver, :normal}, @wait
  end

  test "an expired hostname request stops the Driver before dialing" do
    {listener, port} = listen_tcp()
    {:ok, driver} = GenServer.start_link(Driver, self())
    monitor = Process.monitor(driver)
    expired = System.monotonic_time(:millisecond) - 1
    ref = Driver.request(driver, {:owner_connect, {@localhost, port}, expired})
    assert_receive {{Driver, ^driver, ^ref}, {:error, :deadline_exceeded}}, @wait
    assert_receive {:DOWN, ^monitor, :process, ^driver, :normal}, @wait
    assert {:error, :timeout} = :gen_tcp.accept(listener, 0)
  end

  test "Unix Owner sockets do not enable TCP keepalive" do
    path = <<0>> <> "rediscl-owner-#{System.pid()}-#{System.unique_integer([:positive])}"
    endpoint = {:local, path}
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: endpoint])
    {:ok, driver} = GenServer.start_link(Driver, self())
    ref = Driver.request(driver, {:owner_connect, endpoint, deadline()})
    assert_receive {{Driver, ^driver, ^ref}, :ok}, @wait
    assert {:ok, peer} = :gen_tcp.accept(listener, @wait)
    assert_keepalive(driver, false)
    assert :ok = Driver.close(driver)
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
  end

  test "SETNAME one byte above the limit closes without sending even a header" do
    scope = ready_scope()
    name = :binary.copy("x", @limit + 1)
    assert {:error, :closed} = GenServer.call(scope.owner, {scope.token, {:set_name, name}})
    assert_closed(scope)
  end

  test "SETNAME preserves exactly eight MiB of binary data and accepts OK" do
    scope = ready_scope()
    name = :binary.copy(<<0, 255, 13, 10>>, div(@limit, 4))
    tag = set_name(scope, name)
    expect_wire(scope.peer, @set_name <> "$8388608\r\n")
    expect_wire(scope.peer, name)
    expect_wire(scope.peer, "\r\n")
    assert :ok = :gen_tcp.send(scope.peer, "+OK\r\n")
    assert_receive {^tag, {:ok, "OK"}}, @wait
    assert :ok = GenServer.call(scope.owner, {scope.token, :close})
    assert_closed(scope)
  end

  test "a pre-send Driver deadline is not an ambiguous write" do
    scope = ready_scope()

    :sys.replace_state(scope.driver, fn state ->
      %{state | now: fn -> scope.deadline end}
    end)

    tag = set_name(scope, "late")
    assert_receive {^tag, {:error, :deadline_exceeded}}, @wait
    assert_closed(scope)
  end

  test "a lost SETNAME reply is ambiguous and never causes a replay" do
    scope = ready_scope()
    tag = set_name(scope, "once")
    expect_wire(scope.peer, @set_name <> "$4\r\nonce\r\n")
    assert :ok = :gen_tcp.shutdown(scope.peer, :write)
    assert_receive {^tag, {:error, :outcome_unknown}}, @wait
    assert_closed(scope)
  end

  test "a stale tag, another PID and an untagged reply cannot complete a pending PING" do
    %{owner: owner, driver: driver, tag: tag} = scope = opening_scope(:ping)
    %{request: ref} = :sys.get_state(owner)
    pong = {:ok, {:simple, "PONG"}}
    foreign = Driver.request(driver, {:command, ["PING"], deadline()})
    assert %{request: %{from: {^owner, {Driver, ^driver, ^ref}}}} = :sys.get_state(driver)
    refute_received {{Driver, ^driver, ^foreign}, _}
    send(owner, {{Driver, driver, make_ref()}, pong})
    send(owner, {{Driver, self(), ref}, pong})
    send(owner, {:response, {:ok, "PONG"}})
    assert %{op: :ping, request: ^ref} = :sys.get_state(owner)
    refute_received {^tag, _}
    assert :ok = :gen_tcp.send(scope.peer, "+PONG\r\n")
    assert_receive {^tag, :ok}, @wait
    assert :ok = GenServer.call(owner, {scope.token, :close})
    assert_closed(scope)
  end

  test "cancellation during setup retires the Driver only for the current token" do
    scope = opening_scope(:ping)
    send(scope.owner, {:cancel, make_ref()})
    assert %{op: :ping} = :sys.get_state(scope.owner)
    send(scope.owner, {:cancel, scope.token})
    assert_closed(scope)
  end

  test "caller death during setup closes the pending socket" do
    caller = Task.async(fn -> receive do: (:finish -> :ok) end)
    scope = opening_scope(:ping, caller.pid)
    send(caller.pid, :finish)
    assert :ok = Task.await(caller)
    assert_closed(scope)
  end

  for step <- [:auth, :select, :ping] do
    test "#{step} rejection fails setup before the scope becomes ready" do
      %{tag: tag} = scope = opening_scope(unquote(step))
      assert :ok = :gen_tcp.send(scope.peer, "-ERR rejected\r\n")
      assert_receive {^tag, {:error, :connection_failed}}, @wait
      assert_closed(scope)
    end
  end

  for step <- [:auth, :select] do
    test "#{step} success still requires a valid PONG" do
      %{tag: tag} = scope = opening_scope(unquote(step))
      assert :ok = :gen_tcp.send(scope.peer, "+OK\r\n")
      expect_setup_ping(scope.peer)
      refute_received {^tag, _}
      assert :ok = :gen_tcp.send(scope.peer, "+PONG\r\n")
      assert_receive {^tag, :ok}, @wait
      assert :ok = GenServer.call(scope.owner, {scope.token, :close})
      assert_closed(scope)
    end
  end

  test "a late setup acknowledgement cannot restart the opening budget" do
    %{owner: owner, tag: tag} = scope = opening_scope(:select)
    :sys.replace_state(owner, &%{&1 | until: System.monotonic_time(:millisecond) - 1})
    assert :ok = :gen_tcp.send(scope.peer, "+OK\r\n")
    assert_receive {^tag, {:error, :connection_failed}}, @wait
    assert_closed(scope)
  end

  test "an invalid endpoint fails open without starting a Driver" do
    {owner, token} = new_owner(%{endpoint: {:error, :invalid_endpoint}})
    assert_open_failure(owner, token)
  end

  test "a zero connect budget retires the Driver before it can dial" do
    {listener, port} = listen_tcp()
    {owner, token} = new_owner(%{endpoint: {:ok, {@loopback, port}}, connect_timeout: 0})
    assert_open_failure(owner, token)
    assert {:error, :timeout} = :gen_tcp.accept(listener, 0)
  end

  test "open sends AUTH, SELECT and PING in order and waits for PONG" do
    {listener, port} = listen_tcp()

    {owner, token} =
      new_owner(%{endpoint: {:ok, {@loopback, port}}, password: &fixture_password/0, database: 3})

    tag = make_ref()
    send(owner, {:"$gen_call", {self(), tag}, {token, :open}})
    {:ok, peer} = :gen_tcp.accept(listener, @wait)
    {_, auth} = setup_command(:auth)
    {_, select} = setup_command(:select)
    expect_wire(peer, auth)
    assert %{op: :auth, driver: driver, until: budget} = :sys.get_state(owner)
    refute_received {^tag, _}
    assert :ok = :gen_tcp.send(peer, "+OK\r\n")
    expect_wire(peer, select)
    assert %{op: :select, driver: ^driver, until: ^budget} = :sys.get_state(owner)
    refute_received {^tag, _}
    assert :ok = :gen_tcp.send(peer, "+OK\r\n")
    expect_wire(peer, @ping)
    assert %{op: :ping, driver: ^driver, opening: nil} = :sys.get_state(owner)
    refute_received {^tag, _}
    assert :ok = :gen_tcp.send(peer, "+PONG\r\n")
    assert_receive {^tag, :ok}, @wait
    assert :ok = GenServer.call(owner, {token, :close})
    assert_closed(%{owner: owner, driver: driver, peer: peer, listener: listener})
  end

  test "terminate returns even when the Driver DOWN has already been consumed" do
    {:ok, driver} = GenServer.start_link(Driver, self())
    ref = Process.monitor(driver)
    assert :ok = GenServer.stop(driver)
    assert_receive {:DOWN, ^ref, :process, ^driver, :normal}, @wait
    assert :ok = Owner.terminate(:normal, %{driver: driver, driver_ref: ref})
    refute Process.alive?(driver)
  end

  defp fixture_password, do: "fixture"

  defp new_owner(settings) do
    token = make_ref()
    owner = start_supervised!({Owner, {self(), token, deadline()}})

    :sys.replace_state(owner, fn %{op: :new} = state ->
      %{state | opening: Map.merge(state.opening, settings)}
    end)

    {owner, token}
  end

  defp assert_open_failure(owner, token) do
    monitor = Process.monitor(owner)
    assert {:error, :connection_failed} = GenServer.call(owner, {token, :open}, @wait)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}, @wait
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 5_000

  defp listen_tcp do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: @loopback])
    {:ok, port} = :inet.port(listener)
    {listener, port}
  end

  defp assert_keepalive(driver, expected) do
    %{socket: socket} = :sys.get_state(driver)
    assert {:connected, ^driver} = Port.info(socket, :connected)
    assert {:ok, [keepalive: ^expected]} = :inet.getopts(socket, [:keepalive])
  end

  defp ready_scope do
    %{tag: tag} = scope = opening_scope(:ping)
    assert :ok = :gen_tcp.send(scope.peer, "+PONG\r\n")
    assert_receive {^tag, :ok}, @wait
    scope
  end

  # The configured endpoint is compiled into Owner. Start at one pending setup
  # command instead, with a real linked Driver and a private peer, never the DB.
  defp opening_scope(step, caller \\ self()) do
    {listener, port} = listen_tcp()
    token = make_ref()
    tag = make_ref()
    owner = start_supervised!({Owner, {caller, token, deadline()}})
    {command, wire} = setup_command(step)

    %{driver: driver, deadline: deadline} =
      :sys.replace_state(owner, fn state ->
        {:ok, driver} = GenServer.start_link(Driver, self())
        :ok = GenServer.call(driver, {:owner_connect, {@loopback, port}, state.until})
        request = Driver.request(driver, {:command, command, state.until})

        %{
          state
          | driver: driver,
            driver_ref: Process.monitor(driver),
            op: step,
            request: request,
            from: {caller, tag}
        }
      end)

    {:ok, peer} = :gen_tcp.accept(listener, @wait)
    expect_wire(peer, wire)

    %{
      owner: owner,
      driver: driver,
      token: token,
      tag: tag,
      peer: peer,
      listener: listener,
      deadline: deadline
    }
  end

  # A non-default database adds SELECT after AUTH. Never read application settings.
  defp expect_setup_ping(peer) do
    case :gen_tcp.recv(peer, 4, @wait) do
      {:ok, "*1\r\n"} ->
        expect_wire(peer, "$4\r\nPING\r\n")

      {:ok, "*2\r\n"} ->
        expect_wire(peer, "$6\r\nSELECT\r\n")
        :ok = :inet.setopts(peer, packet: :line)
        {:ok, "$" <> size} = :gen_tcp.recv(peer, 0, @wait)
        {:ok, database} = :gen_tcp.recv(peer, 0, @wait)
        assert {byte_size(database) - 2, "\r\n"} == Integer.parse(size)
        :ok = :inet.setopts(peer, packet: :raw)
        :ok = :gen_tcp.send(peer, "+OK\r\n")
        expect_wire(peer, @ping)
    end
  end

  defp setup_command(:ping), do: {["PING"], @ping}

  defp setup_command(:auth),
    do: {["AUTH", "fixture"], "*2\r\n$4\r\nAUTH\r\n$7\r\nfixture\r\n"}

  defp setup_command(:select), do: {["SELECT", "3"], "*2\r\n$6\r\nSELECT\r\n$1\r\n3\r\n"}

  # Keep the test process free to read the peer while the call is pending.
  defp set_name(scope, name) do
    tag = make_ref()
    send(scope.owner, {:"$gen_call", {self(), tag}, {scope.token, {:set_name, name}}})
    tag
  end

  defp expect_wire(peer, bytes) do
    assert {:ok, ^bytes} = :gen_tcp.recv(peer, byte_size(bytes), @wait)
  end

  defp assert_closed(scope) do
    for pid <- [scope.owner, scope.driver] do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, @wait
    end

    assert {:error, :closed} = :gen_tcp.recv(scope.peer, 0, @wait)
    assert {:error, :timeout} = :gen_tcp.accept(scope.listener, 0)
  end
end
