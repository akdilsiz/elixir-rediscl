defmodule Rediscl.DriverTest do
  use ExUnit.Case, async: true

  alias Rediscl.Driver
  alias Rediscl.RESP2

  @wait 2_000
  @quiet 40
  @get "*2\r\n$3\r\nGET\r\n$5\r\nalpha\r\n"
  @incr "*2\r\n$4\r\nINCR\r\n$7\r\ncounter\r\n"

  test "exchanges independent wire vectors and returns typed replies on one connection" do
    {driver, peer, _listener} = open_connection()
    trace_driver(driver)

    raw = <<0, 255, 13, 10>>
    call = command(driver, ["SET", "alpha", raw])
    expect_wire(peer, "*3\r\n$3\r\nSET\r\n$5\r\nalpha\r\n$4\r\n" <> raw <> "\r\n")

    for byte <- ["$", "4", "\r", "\n", <<0>>, <<255>>, "\r", "\n", "\r"] do
      assert :ok = :gen_tcp.send(peer, byte)
      assert_receive {:trace, ^driver, :receive, {:tcp, _socket, ^byte}}, @wait
      refute_received {:command_result, ^call, _}
    end

    assert :ok = :gen_tcp.send(peer, "\n")
    expect_result(call, {:ok, {:bulk, raw}})

    call = command(driver, ["GET", "alpha"])
    expect_wire(peer, @get)
    assert :ok = :gen_tcp.send(peer, "-ERR example\r\n")
    expect_result(call, {:ok, {:error, "ERR example"}})

    call = command(driver, ["INCR", "counter"])
    expect_wire(peer, @incr)
    assert :ok = :gen_tcp.send(peer, ":2\r\n")
    expect_result(call, {:ok, {:integer, 2}})
    assert_no_wire(peer)
    assert :ok = Driver.close(driver)
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
  end

  test "connects to an owned Unix socket and leaves no automatic command on it" do
    path = <<0>> <> "rediscl-driver-#{System.pid()}-#{System.unique_integer([:positive])}"
    listener = listen({:local, path})
    assert {:ok, driver} = Driver.start_link({:local, path}, deadline())
    peer = accept(listener)
    assert_no_wire(peer)

    call = command(driver, ["GET", "alpha"])
    expect_wire(peer, @get)
    assert :ok = :gen_tcp.send(peer, "$-1\r\n")
    expect_result(call, {:ok, {:bulk, nil}})
    assert :ok = Driver.close(driver)
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
  end

  test "does not connect after an expired start deadline or to an absent Unix listener" do
    {listener, endpoint} = tcp_listener()
    assert Driver.start_link(endpoint, now() - 1) == {:error, :deadline_exceeded}
    assert_no_connection(listener)

    path = <<0>> <> "rediscl-absent-#{System.pid()}-#{System.unique_integer([:positive])}"
    assert Driver.start_link({:local, path}, deadline()) == {:error, :connection_failed}
  end

  test "rejects expired and invalid requests without sending bytes or retiring the connection" do
    {driver, peer, _listener} = open_connection()
    assert Driver.command(driver, ["INCR", "counter"], now() - 1) == {:error, :deadline_exceeded}
    assert Driver.command(driver, ["GET", :alpha], deadline()) == {:error, :invalid_command}

    oversized = :binary.copy(<<0>>, 8_388_609)

    assert Driver.command(driver, ["SET", "alpha", oversized], deadline()) ==
             {:error, :limit_exceeded}

    assert_no_wire(peer)
    call = command(driver, ["GET", "alpha"])
    expect_wire(peer, @get)
    assert :ok = :gen_tcp.send(peer, "+healthy\r\n")
    expect_result(call, {:ok, {:simple, "healthy"}})
    assert_no_wire(peer)
    assert :ok = Driver.close(driver)
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
  end

  test "rejects a concurrent command without writing or consuming the outstanding reply" do
    {driver, peer, _listener} = open_connection()
    first = command(driver, ["INCR", "counter"])
    expect_wire(peer, @incr)
    assert Driver.command(driver, ["GET", "alpha"], deadline()) == {:error, :busy}
    assert_no_wire(peer)
    assert :ok = :gen_tcp.send(peer, ":42\r\n")
    expect_result(first, {:ok, {:integer, 42}})

    next = command(driver, ["GET", "alpha"])
    expect_wire(peer, @get)
    assert :ok = :gen_tcp.send(peer, "+fresh\r\n")
    expect_result(next, {:ok, {:simple, "fresh"}})
    assert_no_wire(peer)
    assert :ok = Driver.close(driver)
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
  end

  test "retires an expired write without replay; a new connection gets its own reply" do
    {old, peer, listener} = open_connection()
    down = Process.monitor(old)
    write = command(old, ["INCR", "counter"], now() + 800)
    expect_wire(peer, @incr)
    expect_result(write, {:error, :outcome_unknown})
    assert_receive {:DOWN, ^down, :process, ^old, :normal}, @wait
    assert Driver.command(old, ["GET", "alpha"], deadline()) == {:error, :closed}

    assert :gen_tcp.send(peer, ":99\r\n") in [:ok, {:error, :closed}, {:error, :econnreset}]
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    assert_no_connection(listener)

    {:ok, port} = :inet.port(listener)
    assert {:ok, fresh} = Driver.start_link({{127, 0, 0, 1}, port}, deadline())
    new_peer = accept(listener)
    assert_no_wire(new_peer)
    read = command(fresh, ["GET", "alpha"])
    expect_wire(new_peer, @get)
    assert :ok = :gen_tcp.send(new_peer, "$3\r\nnew\r\n")
    expect_result(read, {:ok, {:bulk, "new"}})
    assert_no_wire(new_peer)
    assert :ok = Driver.close(fresh)
    assert {:error, :closed} = :gen_tcp.recv(new_peer, 0, @wait)
  end

  test "reports an unknown outcome and stops normally on EOF before a complete reply" do
    for reply <- ["", "$5\r\nabc"] do
      {driver, peer, listener} = open_connection()
      down = Process.monitor(driver)
      trace_driver(driver)
      call = command(driver, ["INCR", "counter"])
      expect_wire(peer, @incr)

      if reply != "" do
        assert :ok = :gen_tcp.send(peer, reply)
        assert_receive {:trace, ^driver, :receive, {:tcp, _socket, ^reply}}, @wait
        refute_received {:command_result, ^call, _}
      end

      assert :ok = :gen_tcp.close(peer)
      expect_result(call, {:error, :outcome_unknown})
      assert_receive {:DOWN, ^down, :process, ^driver, :normal}, @wait
      assert Driver.command(driver, ["INCR", "counter"], deadline()) == {:error, :closed}
      assert_no_connection(listener)
      assert :ok = :gen_tcp.close(listener)
    end
  end

  test "rejects invalid replies and surplus replies sent together" do
    for reply <- ["?", "+first\r\n+extra\r\n"] do
      {driver, peer, listener} = open_connection()
      down = Process.monitor(driver)
      call = command(driver, ["GET", "alpha"])
      expect_wire(peer, @get)
      assert :ok = :gen_tcp.send(peer, reply)
      expect_result(call, {:error, :protocol_error})
      assert_receive {:DOWN, ^down, :process, ^driver, :normal}, @wait
      assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
      assert_no_connection(listener)
      assert :ok = :gen_tcp.close(listener)
    end
  end

  test "retires a connection when the outstanding caller dies" do
    {driver, peer, listener} = open_connection()
    down = Process.monitor(driver)

    {caller, caller_down} =
      spawn_monitor(fn -> Driver.command(driver, ["INCR", "counter"], deadline()) end)

    expect_wire(peer, @incr)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^caller_down, :process, ^caller, :killed}, @wait
    assert_receive {:DOWN, ^down, :process, ^driver, _reason}, @wait
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    assert Driver.command(driver, ["GET", "alpha"], deadline()) == {:error, :closed}
    assert_no_connection(listener)
  end

  test "retires a connection when its owner dies" do
    {listener, endpoint} = tcp_listener()
    test = self()

    {owner, owner_down} =
      spawn_monitor(fn ->
        assert {:ok, driver} = Driver.start_link(endpoint, deadline())
        send(test, {:owner_ready, self(), driver})

        receive do
          :stop -> :ok
        after
          4 * @wait -> :ok
        end
      end)

    assert_receive {:owner_ready, ^owner, driver}, @wait
    peer = accept(listener)
    down = Process.monitor(driver)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_down, :process, ^owner, :killed}, @wait
    assert_receive {:DOWN, ^down, :process, ^driver, _reason}, @wait
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    assert Driver.command(driver, ["GET", "alpha"], deadline()) == {:error, :closed}
    assert_no_connection(listener)
  end

  test "close is idempotent and resolves an outstanding write as unknown" do
    {driver, peer, listener} = open_connection()
    down = Process.monitor(driver)
    call = command(driver, ["INCR", "counter"])
    expect_wire(peer, @incr)
    assert :ok = Driver.close(driver)
    expect_result(call, {:error, :outcome_unknown})
    assert_receive {:DOWN, ^down, :process, ^driver, :normal}, @wait
    assert :ok = Driver.close(driver)
    assert Driver.command(driver, ["INCR", "counter"], deadline()) == {:error, :closed}
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    assert_no_connection(listener)
  end

  test "rejects malformed or out-of-range endpoints without opening a connection" do
    {listener, {_ip, port}} = tcp_listener()

    for endpoint <- [
          {"localhost", port},
          {{127, 0, 0}, port},
          {{127, 0, 0, 256}, port},
          {{127, 0, 0, 1}, 65_536},
          {{0, 0, 0, 0, 0, 0, 0, 1}, 65_536},
          {:local, :not_a_path}
        ] do
      assert Driver.start_link(endpoint, deadline()) == {:error, :connection_failed}
    end

    assert_no_connection(listener)
    assert :ok = :gen_tcp.close(listener)
  end

  test "ignores a stale timer and events for another socket during an active request" do
    {driver, peer, listener} = open_connection()
    first = command(driver, ["GET", "alpha"])
    expect_wire(peer, @get)
    assert :ok = :gen_tcp.send(peer, "+first\r\n")
    expect_result(first, {:ok, {:simple, "first"}})

    active = command(driver, ["INCR", "counter"])
    expect_wire(peer, @incr)
    send(driver, {:timeout, make_ref(), :deadline})
    send(driver, {:tcp, peer, ":99\r\n"})
    send(driver, {:tcp_closed, peer})
    send(driver, {:tcp_error, peer, :econnreset})

    assert Driver.command(driver, ["GET", "alpha"], deadline()) == {:error, :busy}
    refute_received {:command_result, ^active, _}
    assert_no_wire(peer)
    assert :ok = :gen_tcp.send(peer, ":7\r\n")
    expect_result(active, {:ok, {:integer, 7}})
    assert :ok = Driver.close(driver)
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    assert_no_connection(listener)
  end

  test "applies each deadline when an earlier call left a shorter or longer timer" do
    for {first, second} <- [{100, 400}, {@wait, 200}] do
      {driver, peer, listener} = open_connection()
      down = Process.monitor(driver)

      answered = command(driver, ["GET", "alpha"], now() + first)
      expect_wire(peer, @get)
      assert :ok = :gen_tcp.send(peer, "+first\r\n")
      expect_result(answered, {:ok, {:simple, "first"}})

      expires_at = now() + second
      pending = command(driver, ["INCR", "counter"], expires_at)
      expect_wire(peer, @incr)
      expect_result(pending, {:error, :outcome_unknown})
      assert now() in expires_at..(expires_at + div(@wait, 2))
      assert_receive {:DOWN, ^down, :process, ^driver, :normal}, @wait
      assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
      assert_no_connection(listener)
    end
  end

  test "keeps one connection working beyond the deliveries of one arm" do
    {driver, peer, listener} = open_connection()
    down = Process.monitor(driver)

    for n <- 1..250 do
      call = command(driver, ["INCR", "counter"])
      expect_wire(peer, @incr)
      assert :ok = :gen_tcp.send(peer, ":#{n}\r\n")
      expect_result(call, {:ok, {:integer, n}})
    end

    assert :ok = :gen_tcp.close(peer)
    assert_receive {:DOWN, ^down, :process, ^driver, :normal}, @wait
    assert_no_connection(listener)
  end

  test "retires an idle connection on an unsolicited reply without a command" do
    {driver, peer, listener} = open_connection()
    down = Process.monitor(driver)
    assert_no_wire(peer)
    assert :ok = :gen_tcp.send(peer, "+unsolicited\r\n")
    assert_receive {:DOWN, ^down, :process, ^driver, :normal}, @wait
    assert Driver.command(driver, ["GET", "alpha"], deadline()) == {:error, :closed}
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    assert_no_connection(listener)
  end

  test "retires an idle connection after its owner exits normally" do
    {listener, endpoint} = tcp_listener()
    test = self()

    {owner, owner_down} =
      spawn_monitor(fn ->
        assert {:ok, driver} = Driver.start_link(endpoint, deadline())
        send(test, {:owner_ready, self(), driver})

        receive do
          :exit_normally -> :ok
        after
          4 * @wait -> exit(:owner_control_timeout)
        end
      end)

    assert_receive {:owner_ready, ^owner, driver}, @wait
    peer = accept(listener)
    down = Process.monitor(driver)
    send(owner, :exit_normally)
    assert_receive {:DOWN, ^owner_down, :process, ^owner, :normal}, @wait
    assert_receive {:DOWN, ^down, :process, ^driver, :normal}, @wait
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    assert Driver.command(driver, ["GET", "alpha"], deadline()) == {:error, :closed}
    assert_no_connection(listener)
  end

  test "reports an unknown outcome when the driver dies after writing the command" do
    {driver, peer, listener} = open_connection()
    Process.unlink(driver)
    down = Process.monitor(driver)
    call = command(driver, ["INCR", "counter"])
    expect_wire(peer, @incr)
    Process.exit(driver, :kill)
    expect_result(call, {:error, :outcome_unknown})
    assert_receive {:DOWN, ^down, :process, ^driver, :killed}, @wait
    assert Driver.command(driver, ["INCR", "counter"], deadline()) == {:error, :closed}
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    assert_no_connection(listener)
  end

  describe "pool queries" do
    test "send every accepted argument type with its established wire bytes" do
      {driver, peer, _listener} = open_connection()
      large = 123_456_789_012_345_678_901_234_567_890
      term = {:tuple, 1}

      cases = [
        {"text", "text"},
        {:atom, "atom"},
        {nil, "nil"},
        {-7, "-7"},
        {large, "123456789012345678901234567890"},
        {1.5, "1.5"},
        {[?a, "b", [0, 255]], <<"ab", 0, 255>>},
        {"", ""},
        {term, :erlang.term_to_binary(term)}
      ]

      for {argument, bytes} <- cases do
        command = ["SET", "alpha", argument]
        call = start_call(fn -> Driver.query(driver, command, deadline()) end)
        header = "*3\r\n$3\r\nSET\r\n$5\r\nalpha\r\n$#{byte_size(bytes)}\r\n"
        expect_wire(peer, header <> bytes <> "\r\n")
        assert :ok = :gen_tcp.send(peer, "+OK\r\n")
        expect_result(call, {:ok, "OK"})
      end

      assert :ok = Driver.close(driver)
    end

    test "return plain values for every reply type" do
      {driver, peer, _listener} = open_connection()

      cases = [
        {"+OK\r\n", {:ok, "OK"}},
        {":+007\r\n", {:ok, "+007"}},
        {"$-1\r\n", {:ok, :undefined}},
        {"*-1\r\n", {:ok, :undefined}},
        {"*0\r\n", {:ok, []}},
        {"-ERR synthetic\r\n", {:error, "ERR synthetic"}},
        {"*4\r\n:1\r\n$-1\r\n-ERR nested\r\n*1\r\n+in\r\n",
         {:ok, ["1", :undefined, "ERR nested", ["in"]]}}
      ]

      for {reply, expected} <- cases do
        call = start_call(fn -> Driver.query(driver, ["GET", "alpha"], deadline()) end)
        expect_wire(peer, @get)
        assert :ok = :gen_tcp.send(peer, reply)
        expect_result(call, expected)
      end

      assert :ok = Driver.close(driver)
    end

    test "accept a reply beyond the limits of typed commands" do
      {driver, peer, _listener} = open_connection()
      value = :binary.copy("x", 8_388_609)
      call = start_call(fn -> Driver.query(driver, ["GET", "alpha"], now() + 10_000) end)
      expect_wire(peer, @get)
      assert :ok = :gen_tcp.send(peer, ["$8388609\r\n", value, "\r\n"])
      assert_receive {:command_result, ^call, {:ok, received}}, 10_000
      assert received == value
      assert :ok = Driver.close(driver)
    end

    test "keep the order of a long pipeline across fragments" do
      {driver, peer, _listener} = open_connection()
      count = 1_000
      commands = for n <- 1..count, do: ["ECHO", n]
      call = start_call(fn -> Driver.query_pipe(driver, commands, now() + 10_000) end)

      wire =
        for n <- 1..count, into: "" do
          text = Integer.to_string(n)
          "*2\r\n$4\r\nECHO\r\n$#{byte_size(text)}\r\n#{text}\r\n"
        end

      expect_wire(peer, wire)
      replies = for n <- 1..count, into: "", do: "+#{n}\r\n"
      # Split inside a value so neither half is a complete status pipeline.
      <<first::binary-size(1_001), rest::binary>> = replies
      assert :ok = :gen_tcp.send(peer, first)
      assert :ok = :gen_tcp.send(peer, rest)
      expected = for n <- 1..count, do: {:ok, Integer.to_string(n)}
      assert_receive {:command_result, ^call, ^expected}, 10_000
      assert :ok = Driver.close(driver)
    end

    test "separate command errors from values in one pipeline" do
      {driver, peer, _listener} = open_connection()
      commands = [["PING"], ["GET", "alpha"], ["PING"]]
      call = start_call(fn -> Driver.query_pipe(driver, commands, deadline()) end)
      expect_wire(peer, "*1\r\n$4\r\nPING\r\n" <> @get <> "*1\r\n$4\r\nPING\r\n")
      assert :ok = :gen_tcp.send(peer, "+PONG\r\n-ERR synthetic\r\n+PONG\r\n")
      expect_result(call, [{:ok, "PONG"}, {:error, "ERR synthetic"}, {:ok, "PONG"}])
      assert :ok = Driver.close(driver)
    end

    test "return a pipeline of status replies that arrives in one piece" do
      {driver, peer, _listener} = open_connection()
      call = start_call(fn -> Driver.query_pipe(driver, [["PING"], ["PING"]], deadline()) end)
      expect_wire(peer, "*1\r\n$4\r\nPING\r\n*1\r\n$4\r\nPING\r\n")
      assert :ok = :gen_tcp.send(peer, "+PONG\r\n+PONG\r\n")
      expect_result(call, [{:ok, "PONG"}, {:ok, "PONG"}])
      assert :ok = Driver.close(driver)
    end

    test "retire the connection when a pipeline reply is malformed or has extra bytes" do
      for wire <- [":1\r\n?\r\n", ":1\r\n:2\r\n:3\r\n"] do
        {driver, peer, listener} = open_connection()
        down = Process.monitor(driver)
        commands = [["INCR", "counter"], ["INCR", "counter"]]
        call = start_call(fn -> Driver.query_pipe(driver, commands, deadline()) end)
        expect_wire(peer, @incr <> @incr)
        assert :ok = :gen_tcp.send(peer, wire)
        expect_result(call, {:error, :protocol_error})
        assert_receive {:DOWN, ^down, :process, ^driver, :normal}, @wait
        assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
        assert_no_connection(listener)
      end
    end

    test "reject an invalid command before any byte of its pipeline is sent" do
      {driver, peer, _listener} = open_connection()

      for invalid <- [[], :command, ["GET" | "alpha"], ["GET", [:not_iodata]]] do
        assert Driver.query(driver, invalid, deadline()) == {:error, :invalid_command}
        pipeline = [["INCR", "counter"], invalid]
        assert Driver.query_pipe(driver, pipeline, deadline()) == {:error, :invalid_command}
      end

      for pipeline <- [:command, [["PING"] | :command]] do
        assert Driver.query_pipe(driver, pipeline, deadline()) == {:error, :invalid_command}
      end

      assert Driver.query_pipe(driver, [], deadline()) == []
      assert_no_wire(peer)
      assert :ok = Driver.close(driver)
    end

    test "retire a connection with an unread reply before the next write" do
      {driver, peer, listener} = open_connection()
      down = Process.monitor(driver)
      trace_driver(driver)
      assert :ok = :sys.suspend(driver)
      call = start_call(fn -> Driver.query(driver, ["INCR", "counter"], deadline()) end)
      assert :ok = :gen_tcp.send(peer, "+stale\r\n")
      assert_receive {:trace, ^driver, :receive, {:tcp, _socket, "+stale\r\n"}}, @wait
      assert :ok = :sys.resume(driver)
      assert_receive {:command_result, ^call, {:error, :closed}}, @wait
      assert_receive {:DOWN, ^down, :process, ^driver, :normal}, @wait
      assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
      assert_no_connection(listener)
    end
  end

  describe "GenServer callbacks with controlled socket state" do
    test "never reports success for a command on a closed local socket" do
      for {value, reason} <- [{"1", :outcome_unknown}, {:binary.copy("x", 8_192), :closed}] do
        {state, peer} = callback_connection()
        assert :ok = :gen_tcp.close(state.socket)
        assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
        event = {:command, ["SET", "alpha", value], deadline()}

        assert {:stop, :normal, {:error, ^reason}, ^state} =
                 Driver.handle_call(event, {self(), make_ref()}, state)
      end
    end

    test "limits the time of a large write only" do
      test = self()

      for size <- [1, 8_192] do
        {state, peer} = callback_connection()

        send = fn socket, _data ->
          send(test, {:send_timeout, :inet.getopts(socket, [:send_timeout])})
          {:error, :timeout}
        end

        state = %{state | send: send}
        event = {:command, ["SET", "alpha", :binary.copy("x", size)], deadline()}

        assert {:stop, :normal, {:error, :outcome_unknown}, ^state} =
                 Driver.handle_call(event, {self(), make_ref()}, state)

        assert_received {:send_timeout, {:ok, [send_timeout: timeout]}}
        if size == 1, do: assert(timeout == :infinity), else: assert(timeout in 1..@wait)
        assert :ok = Driver.terminate(:normal, state)
        assert :ok = :gen_tcp.close(peer)
      end
    end

    test "does not send a queued command from a caller that already exited" do
      {state, peer} = callback_connection()
      {caller, down} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^down, :process, ^caller, :normal}, @wait

      event = {:command, ["INCR", "counter"], deadline()}

      assert {:stop, :normal, {:error, :closed}, ^state} =
               Driver.handle_call(event, {caller, make_ref()}, state)

      assert :ok = Driver.terminate(:normal, state)
      assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    end

    test "does not write when a socket event is already waiting" do
      {%{socket: socket} = state, peer} = callback_connection()

      for event <- [
            {:tcp, socket, "+stale\r\n"},
            {:tcp_closed, socket},
            {:tcp_error, socket, :econnreset}
          ] do
        send(self(), event)
        call = {:command, ["INCR", "counter"], deadline()}

        assert {:stop, :normal, {:error, :closed}, ^state} =
                 Driver.handle_call(call, {self(), make_ref()}, state)

        refute_received ^event
      end

      assert_no_wire(peer)
      assert :ok = Driver.terminate(:normal, state)
      assert :ok = :gen_tcp.close(peer)
    end

    test "takes a fragmented reply in single deliveries and then watches the idle socket" do
      {%{socket: socket} = state, peer} = callback_connection()
      assert :ok = :inet.setopts(socket, active: 100)
      tag = make_ref()
      call = {:command, ["GET", "alpha"], deadline()}
      assert {:noreply, pending} = Driver.handle_call(call, {self(), tag}, state)
      expect_wire(peer, @get)

      partial =
        for fragment <- ["$5\r\n", "val"], reduce: pending do
          current ->
            assert :ok = :gen_tcp.send(peer, fragment)
            assert_receive {:tcp, ^socket, ^fragment} = event, @wait
            assert {:noreply, next} = Driver.handle_info(event, current)
            assert :inet.getopts(socket, [:active]) == {:ok, [active: :once]}
            refute_received {^tag, _}
            next
        end

      assert :ok = :gen_tcp.send(peer, "ue\r\n")
      assert_receive {:tcp, ^socket, "ue\r\n"} = event, @wait
      assert {:noreply, %{request: nil} = idle} = Driver.handle_info(event, partial)
      assert_received {^tag, {:ok, {:bulk, "value"}}}
      assert :inet.getopts(socket, [:active]) == {:ok, [active: 100]}

      assert :ok = :gen_tcp.close(peer)
      assert_receive {:tcp_closed, ^socket} = closed, @wait
      assert {:stop, :normal, ^idle} = Driver.handle_info(closed, idle)
      assert :ok = Driver.terminate(:normal, idle)
    end

    test "arms the socket again when its deliveries are used up" do
      {%{socket: socket} = state, peer} = callback_connection()
      assert :ok = :inet.setopts(socket, active: 1)
      tag = make_ref()
      call = {:command, ["INCR", "counter"], deadline()}
      assert {:noreply, pending} = Driver.handle_call(call, {self(), tag}, state)
      expect_wire(peer, @incr)

      assert :ok = :gen_tcp.send(peer, ":2\r\n")
      assert_receive {:tcp, ^socket, ":2\r\n"} = reply, @wait
      assert_receive {:tcp_passive, ^socket} = passive, @wait
      assert {:noreply, idle} = Driver.handle_info(reply, pending)
      assert_received {^tag, {:ok, {:integer, 2}}}
      assert :inet.getopts(socket, [:active]) == {:ok, [active: false]}

      assert Driver.handle_info({:tcp_passive, peer}, idle) == {:noreply, idle}
      assert :inet.getopts(socket, [:active]) == {:ok, [active: false]}
      assert Driver.handle_info(passive, idle) == {:noreply, idle}
      assert :inet.getopts(socket, [:active]) == {:ok, [active: 100]}

      assert :ok = Driver.terminate(:normal, idle)
      assert Driver.handle_info(passive, idle) == {:stop, :normal, idle}
      assert :ok = :gen_tcp.close(peer)
    end

    test "keeps a timer that fires in time and replaces one that fires too late" do
      {%{socket: socket} = state, peer} = callback_connection()
      assert :ok = :inet.setopts(socket, active: 100)
      start = now()

      call = fn state, expires_at ->
        event = {:command, ["INCR", "counter"], expires_at}
        assert {:noreply, pending} = Driver.handle_call(event, {self(), make_ref()}, state)
        expect_wire(peer, @incr)
        pending
      end

      answer = fn pending ->
        assert :ok = :gen_tcp.send(peer, ":8\r\n")
        assert_receive {:tcp, ^socket, ":8\r\n"} = event, @wait
        assert {:noreply, %{request: nil} = idle} = Driver.handle_info(event, pending)
        idle
      end

      assert %{timer: {timer, _}} = first = call.(state, start + 20_000)
      assert %{timer: {^timer, _}} = second = call.(answer.(first), start + 30_000)

      # The kept timer fires early for this request, so it moves on.
      event = {:timeout, timer, :deadline}
      assert {:noreply, %{timer: {moved, _}} = second} = Driver.handle_info(event, second)
      assert moved != timer
      assert Process.read_timer(moved) in 20_001..30_000

      assert %{timer: {short, _}} = third = call.(answer.(second), start + 10_000)
      assert short != moved
      assert Process.read_timer(moved) == false
      assert Process.read_timer(short) in 1..10_000

      # A cancelled timer changes nothing. The current one ends without a request.
      idle = answer.(third)
      assert Driver.handle_info({:timeout, moved, :deadline}, idle) == {:noreply, idle}
      event = {:timeout, short, :deadline}
      assert {:noreply, %{timer: nil, request: nil}} = Driver.handle_info(event, idle)

      assert :ok = Driver.terminate(:normal, idle)
      assert :ok = :gen_tcp.close(peer)
    end

    test "discards an otherwise valid reply once a pending request has expired" do
      {idle, peer} = callback_connection()
      {pending, tag} = pending_callback(idle, now() - 1)

      assert {:stop, :normal, ^pending} =
               Driver.handle_info({:tcp, pending.socket, ":8\r\n"}, pending)

      refute_received {^tag, _}
      assert :ok = Driver.terminate(:normal, pending)
      assert_receive {^tag, {:error, :outcome_unknown}}, @wait
      assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    end

    test "retires a pending request on a socket error or a failed partial-reply rearm" do
      for failure <- [:socket_error, :rearm] do
        {idle, peer} = callback_connection()
        {pending, tag} = pending_callback(idle, now() + 20_000)

        event =
          case failure do
            :socket_error ->
              {:tcp_error, pending.socket, :econnreset}

            :rearm ->
              assert :ok = :gen_tcp.close(pending.socket)
              {:tcp, pending.socket, "$4\r\nab"}
          end

        assert {:stop, :normal, ^pending} = Driver.handle_info(event, pending)
        assert :ok = Driver.terminate(:normal, pending)
        assert_receive {^tag, {:error, :outcome_unknown}}, @wait
        refute_received {^tag, _}
        assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
      end
    end
  end

  describe "GenServer callbacks with per-state transport and clock functions" do
    test "closes a newly connected socket if the deadline expires before arming" do
      assert_connect_stop(:expired)
    end

    test "rejects a connection whose socket cannot be armed" do
      assert_connect_stop(:closed_socket)
    end

    test "maps a connect timeout to the deadline error without retrying" do
      {listener, {ip, port} = endpoint} = tcp_listener()
      {:ok, state} = Driver.init(self())
      {clock, tick} = scripted_clock([100])
      event = make_ref()
      test = self()

      connect = fn address, target_port, options, timeout ->
        send(test, {event, address, target_port, options, timeout})
        {:error, :timeout}
      end

      state = %{state | now: clock, connect: connect}

      assert {:stop, :normal, {:error, :deadline_exceeded}, ^state} =
               Driver.handle_call({:connect, endpoint, 110}, {self(), make_ref()}, state)

      assert_received {^event, ^ip, ^port, options, 10}
      assert :inet in options
      assert Keyword.get(options, :active) == false
      refute_received {^event, _, _, _, _}
      refute_received {^tick, _}
      assert_no_connection(listener)
      assert :ok = Driver.terminate(:normal, state)
      assert :ok = :gen_tcp.close(listener)
    end

    test "does not send when the deadline expires after encoding or before the first write" do
      for ticks <- [[100, 110], [100, 105, 110]] do
        {state, peer} = callback_connection()
        {clock, tick} = scripted_clock(ticks)
        no_send = fn _socket, _data -> flunk("a command was sent after its deadline") end
        state = %{state | now: clock, send: no_send}

        assert {:reply, {:error, :deadline_exceeded}, ^state} =
                 Driver.handle_call(
                   {:command, ["INCR", "counter"], 110},
                   {self(), make_ref()},
                   state
                 )

        refute_received {^tick, _}
        assert_no_wire(peer)
        assert :ok = Driver.terminate(:normal, state)
        assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
        assert :ok = :gen_tcp.close(peer)
      end
    end

    test "does not retry a write when the send reports failure after bytes may have reached the peer" do
      {state, peer} = callback_connection()
      {clock, tick} = scripted_clock([100, 101, 102])
      event = make_ref()
      test = self()
      socket = state.socket

      send_once = fn client, data ->
        send(test, {event, client, IO.iodata_to_binary(data)})
        assert :ok = :gen_tcp.send(client, data)
        {:error, :timeout}
      end

      state = %{state | now: clock, send: send_once}

      assert {:stop, :normal, {:error, :outcome_unknown}, ^state} =
               Driver.handle_call(
                 {:command, ["INCR", "counter"], 110},
                 {self(), make_ref()},
                 state
               )

      assert_received {^event, ^socket, @incr}
      refute_received {^event, _, _}
      refute_received {^tick, _}
      expect_wire(peer, @incr)
      assert :ok = Driver.terminate(:normal, state)
      assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
      assert :ok = :gen_tcp.close(peer)
    end

    test "never delivers a parsed reply after the deadline or after a late rearm" do
      for {ticks, active} <- [{[100, 110], false}, {[100, 105, 110], 100}] do
        {state, peer} = callback_connection()
        {clock, tick} = scripted_clock(ticks)
        {pending, tag} = pending_callback(%{state | now: clock}, 110)
        pending = put_in(pending.request[:single], true)

        assert {:stop, :normal, ^pending} =
                 Driver.handle_info({:tcp, pending.socket, ":8\r\n"}, pending)

        assert :inet.getopts(pending.socket, [:active]) == {:ok, [active: active]}
        refute_received {^tick, _}
        refute_received {^tag, _}
        assert :ok = Driver.terminate(:normal, pending)
        assert_receive {^tag, {:error, :outcome_unknown}}, @wait
        refute_received {^tag, _}
        assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
        assert :ok = :gen_tcp.close(peer)
      end
    end
  end

  test "returns closed when a command recipient exits normally without replying" do
    caller = self()
    request = ["INCR", "counter"]
    expires_at = deadline()

    {recipient, recipient_down} =
      spawn_monitor(fn ->
        receive do
          {:"$gen_call", {^caller, _tag}, {:command, ^request, ^expires_at}} ->
            send(caller, {:command_received, self(), request, expires_at})
        after
          @wait -> exit(:command_not_received)
        end
      end)

    assert Driver.command(recipient, request, expires_at) == {:error, :closed}
    assert_receive {:command_received, ^recipient, ^request, ^expires_at}, @wait
    assert_receive {:DOWN, ^recipient_down, :process, ^recipient, :normal}, @wait
  end

  defp assert_connect_stop(scenario) do
    {listener, {ip, port} = endpoint} = tcp_listener()
    {:ok, state} = Driver.init(self())
    {ticks, expected} = connect_stop_case(scenario)
    {clock, tick} = scripted_clock(ticks)
    event = make_ref()
    test = self()

    connect = fn address, target_port, options, timeout ->
      assert {address, target_port, timeout} == {ip, port, 10}
      assert {:ok, socket} = :gen_tcp.connect(address, target_port, options, timeout + @wait)
      if scenario == :closed_socket, do: assert(:ok = :gen_tcp.close(socket))
      send(test, {event, socket})
      {:ok, socket}
    end

    state = %{state | now: clock, connect: connect}

    assert {:stop, :normal, {:error, ^expected}, connected} =
             Driver.handle_call({:connect, endpoint, 110}, {self(), make_ref()}, state)

    assert_received {^event, socket}
    assert connected == %{state | socket: socket}
    refute_received {^event, _}
    refute_received {^tick, _}
    peer = accept(listener)
    assert :ok = Driver.terminate(:normal, connected)
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, @wait)
    assert_no_connection(listener)
    assert :ok = :gen_tcp.close(peer)
    assert :ok = :gen_tcp.close(listener)
  end

  defp connect_stop_case(:expired), do: {[100, 110], :deadline_exceeded}
  defp connect_stop_case(:closed_socket), do: {[100, 101], :connection_failed}

  defp scripted_clock(ticks) do
    ref = make_ref()
    for tick <- ticks, do: send(self(), {ref, tick})

    clock = fn ->
      receive do
        {^ref, tick} -> tick
      after
        0 -> flunk("unexpected clock read")
      end
    end

    {clock, ref}
  end

  defp callback_connection do
    {listener, {ip, port}} = tcp_listener()
    assert {:ok, socket} = :gen_tcp.connect(ip, port, [:binary, active: false], @wait)
    peer = accept(listener)
    assert :ok = :gen_tcp.close(listener)
    assert {:ok, state} = Driver.init(self())
    {%{state | socket: socket}, peer}
  end

  defp pending_callback(state, expires_at) do
    tag = make_ref()
    ref = Process.monitor(self())

    request = %{
      from: {self(), tag},
      ref: ref,
      deadline: expires_at,
      parser: RESP2.new()
    }

    {%{state | request: request}, tag}
  end

  defp open_connection do
    {listener, endpoint} = tcp_listener()
    assert {:ok, driver} = Driver.start_link(endpoint, deadline())
    {driver, accept(listener), listener}
  end

  defp tcp_listener do
    listener = listen({127, 0, 0, 1})
    assert {:ok, port} = :inet.port(listener)
    {listener, {{127, 0, 0, 1}, port}}
  end

  defp listen(address) do
    assert {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: address])
    listener
  end

  defp accept(listener) do
    assert {:ok, peer} = :gen_tcp.accept(listener, @wait)
    peer
  end

  defp trace_driver(driver) do
    assert 1 = :erlang.trace(driver, true, [:receive])
  end

  defp expect_wire(peer, wire) do
    assert :gen_tcp.recv(peer, byte_size(wire), @wait) == {:ok, wire}
  end

  defp assert_no_wire(peer), do: assert(:gen_tcp.recv(peer, 0, @quiet) == {:error, :timeout})

  defp assert_no_connection(listener) do
    assert :gen_tcp.accept(listener, @quiet) == {:error, :timeout}
  end

  defp command(driver, args, deadline \\ deadline()),
    do: start_call(fn -> Driver.command(driver, args, deadline) end)

  defp start_call(call) do
    test = self()
    ref = make_ref()
    spawn(fn -> send(test, {:command_result, ref, call.()}) end)
    ref
  end

  defp expect_result(ref, expected) do
    assert_receive {:command_result, ^ref, result}, @wait
    assert result == expected
    refute_received {:command_result, ^ref, _}
  end

  defp deadline, do: now() + @wait
  defp now, do: System.monotonic_time(:millisecond)
end
