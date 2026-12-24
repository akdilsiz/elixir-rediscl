defmodule Rediscl.QueryTest do
  use ExUnit.Case, [async: true]
  doctest Rediscl

  alias Jason.DecodeError
  alias Rediscl.Driver
  alias Rediscl.Error.InvalidResponseError
  alias Rediscl.Query
  alias Rediscl.Query.Pipe
  alias Rediscl.Query.Pipe.Result
  alias Rediscl.Query.Util
  alias Rediscl.Work

  setup do
    prefix = "rediscl:query-test:" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    Process.put({__MODULE__, :prefix}, prefix)
    :ok
  end

  defp key(value) do
    registered = {__MODULE__, :key, value}

    case Process.get(registered) do
      nil ->
        owned = namespaced_key(value, Process.get({__MODULE__, :prefix}))
        encoded = owned |> Util.to_jstring() |> to_string()
        on_exit({__MODULE__, encoded}, fn -> delete_test_key!(encoded) end)
        Process.put(registered, owned)
        owned

      owned ->
        owned
    end
  end

  defp namespaced_key(value, prefix) when is_binary(value), do: prefix <> ":" <> value
  defp namespaced_key(value, prefix) when is_map(value), do: Map.put(value, :test_namespace, prefix)

  defp namespaced_key(value, _prefix) when is_integer(value) do
    <<number::unsigned-64>> = :crypto.strong_rand_bytes(8)
    number
  end

  defp delete_test_key!(key) do
    assert {:ok, count} = Query.del(key)
    assert count in ["0", "1"]
  end

  test "run_pipe/1" do
    query =
      Pipe.build(
        set: [key("key:10"), "1"],
        set: [key("key:1234"), "1234"],
        mset: [key("key:11"), "value2", key("key:12"), "value3"],
        lpush: [key("key:13"), ["-1", "-2", "-3"]],
        rpush: [key("key:14"), ["1", "2", "3"]],
        lrange: [key("key:13"), 0, "-1"],
        lrem: [key("key:13"), 1, "-1"]
      )

    assert {:ok, _results} = Query.run_pipe(query)
  end

  test "run_pipe/1 preserves ordered writes and reads on one key" do
    owned = key("ordered-pipe")

    assert_raise ArgumentError, "append given parameters not valid", fn ->
      Query.run_pipe(
        Pipe.build_ordered(set: [owned, "must-not-write"], append: [owned, :invalid])
      )
    end

    assert {:error, :undefined} = Query.get(owned)

    vectors =
      Pipe.build_ordered(
        set: [owned, "before"],
        get: owned,
        set: [owned, "after"],
        append: [owned, "-tail"],
        get: owned
      )

    assert length(vectors) == 5
    assert {:ok, ["OK", "before", "OK", "10", "after-tail"]} = Query.run_pipe(vectors)
    assert {:ok, "after-tail"} = Query.get(owned)
  end

  test "from_driver/1 distinguishes transport errors from command reply slots" do
    assert Result.from_driver({:error, :no_connection}) == {:error, :no_connection}
    assert Result.from_driver({:error, :tcp_closed}) == {:error, :tcp_closed}

    message = "same reply bytes"
    replies = [{:error, message}, {:ok, :undefined}, {:ok, message}]
    assert Result.from_driver(replies) == {:ok, replies}
  end

  test "lrange/3 retains the WRONGTYPE prefix in a single-command error" do
    owned = key("lrange:wrongtype")
    value = "not-a-list"
    assert {:ok, "OK"} = Query.set(owned, value)
    assert {:error, "WRONGTYPE " <> _message} = Query.lrange(owned, 0, -1)
    assert {:ok, ^value} = Query.get(owned)
  end

  test "list commands share the physical JSON key and return ordered raw element bytes" do
    owned = key(%{"list" => "json-key-contract"})
    physical = Jason.encode!(owned)
    opts = [jsonable: true, encode_key: true]
    alpha = %{"item" => "alpha"}
    beta = %{"item" => "beta"}
    json_alpha = ~s({"item":"alpha"})
    json_beta = ~s({"item":"beta"})
    raw = <<128, 0, 254>>

    assert Query.lpush(owned, [alpha, raw, alpha, beta], opts) == {:ok, "4"}
    assert Query.lrange(physical, 0, -1) == {:ok, [json_beta, json_alpha, raw, json_alpha]}

    assert Query.rpush(owned, [raw, beta, raw], opts) == {:ok, "7"}
    expected = [json_beta, json_alpha, raw, json_alpha, raw, json_beta, raw]
    assert Query.lrange(owned, 0, -1, opts) == {:ok, expected}
    assert Query.lrange(owned, 1, -2, opts) == {:ok, [json_alpha, raw, json_alpha, raw, json_beta]}
    assert Query.lrange(physical, 0, -1) == {:ok, expected}
    assert Query.lrange(physical, 3, 5) == {:ok, [json_alpha, raw, json_beta]}
  end

  test "list commands preserve raw binary key and element bytes across JSON options" do
    alpha = <<128, 0, 254>>
    beta = <<253, 0, 129>>
    gamma = <<0, 255>>

    for {opts, index} <-
          Enum.with_index([
            [],
            [encode_key: true],
            [jsonable: true],
            [jsonable: true, encode_key: false],
            [jsonable: true, encode_key: true]
          ]) do
      owned = key(<<255, 0, 128, index>>)

      assert Query.lpush(owned, [alpha, beta, alpha, gamma], opts) == {:ok, "4"}
      assert Query.lrange(owned, 0, -1) == {:ok, [gamma, alpha, beta, alpha]}

      assert Query.rpush(owned, [beta, gamma, beta], opts) == {:ok, "7"}
      expected = [gamma, alpha, beta, alpha, beta, gamma, beta]
      assert Query.lrange(owned, 0, -1, opts) == {:ok, expected}
      assert Query.lrange(owned, 1, -2, opts) == {:ok, [alpha, beta, alpha, beta, gamma]}
      assert Query.lrange(owned, 0, -1) == {:ok, expected}
      assert Query.lrange(owned, 3, 5) == {:ok, [alpha, beta, gamma]}
    end
  end

  test "lset replaces a negative index on the JSON key and leaves the list intact on error" do
    owned = key(%{"list" => "lset-json-contract"})
    physical = Jason.encode!(owned)
    opts = [jsonable: true, encode_key: true]
    raw = <<128, 0, 254>>

    assert Query.rpush(physical, ["head", "old", raw]) == {:ok, "3"}
    assert Query.lset(owned, -2, %{"item" => "new"}, opts) == {:ok, "OK"}

    expected = ["head", ~s({"item":"new"}), raw]
    assert Query.lrange(physical, 0, -1) == {:ok, expected}

    for index <- [-4, 3] do
      assert Query.lset(owned, index, %{"item" => "rejected"}, opts) ==
               {:error, "index out of range"}

      assert Query.lrange(physical, 0, -1) == {:ok, expected}
    end
  end

  test "lrem removes JSON elements from the head, tail or all positions by count" do
    owned = key(%{"list" => "lrem-json-contract"})
    physical = Jason.encode!(owned)
    opts = [jsonable: true, encode_key: true]
    item = %{"item" => "match"}
    json_item = ~s({"item":"match"})
    raw = <<128, 0, 254>>
    initial = [json_item, "a", json_item, "b", json_item, raw, json_item, json_item, "d"]

    assert Query.rpush(physical, initial) == {:ok, "9"}
    assert Query.lrem(owned, 1, item, opts) == {:ok, "1"}

    assert Query.lrange(physical, 0, -1) ==
             {:ok, ["a", json_item, "b", json_item, raw, json_item, json_item, "d"]}

    assert Query.lrem(owned, -2, item, opts) == {:ok, "2"}
    assert Query.lrange(physical, 0, -1) == {:ok, ["a", json_item, "b", json_item, raw, "d"]}

    assert Query.lrem(owned, 0, item, opts) == {:ok, "2"}
    assert Query.lrange(physical, 0, -1) == {:ok, ["a", "b", raw, "d"]}
  end

  test "lset and lrem preserve binary keys and exact element bytes with JSON options" do
    owned = key(<<255, 0, 128>>)
    item = <<128, 0, 254>>
    other = <<128, 0, 255>>
    opts = [jsonable: true, encode_key: true]

    assert Query.rpush(owned, [item, other, "old", "tail"]) == {:ok, "4"}
    assert Query.lset(owned, -2, item, opts) == {:ok, "OK"}
    assert Query.lrange(owned, 0, -1) == {:ok, [item, other, item, "tail"]}

    assert Query.lrem(owned, 0, item, opts) == {:ok, "2"}
    assert Query.lrange(owned, 0, -1) == {:ok, [other, "tail"]}
  end

  test "past dispatch deadlines leave owned keys untouched" do
    single = key("deadline:single")
    piped = key("deadline:piped")
    deadline = System.monotonic_time(:millisecond) - 1
    vectors = Pipe.build_ordered(incr: piped, get: piped)

    assert Query.incr(single, deadline: deadline) == {:error, :deadline_exceeded}
    assert Query.pipe_results([], deadline: deadline) == {:ok, []}
    assert Query.pipe_results(vectors, deadline: deadline) == {:error, :deadline_exceeded}
    assert Query.get(single) == {:error, :undefined}
    assert Query.get(piped) == {:error, :undefined}

    error = assert_raise InvalidResponseError, fn -> Query.get!(single, deadline: deadline) end
    assert error.message == :deadline_exceeded
  end

  test "worker rejects an expired message before inspecting its connection" do
    state = %{conn: self()}
    deadline = System.monotonic_time(:millisecond) - 1
    vector = ["INCR", "rediscl:deadline:callback"]

    for {command, params} <- [query: vector, query_pipe: [vector]] do
      call = %{command: command, params: params, deadline: deadline}

      assert Work.handle_call(call, {self(), make_ref()}, state) ==
               {:reply, {:error, :deadline_exceeded}, state}
    end
  end

  test "a fresh deadline admits a tagged pipeline and nil preserves the legacy paths" do
    owned = key("deadline:fresh")
    assert Query.set(owned, "9", deadline: nil) == {:ok, "OK"}
    assert Query.get!(owned, deadline: nil) == "9"
    vectors = Pipe.build_ordered(incr: owned, get: owned)
    deadline = System.monotonic_time(:millisecond) + 5_000

    assert Query.pipe_results(vectors, deadline: deadline) == {:ok, [{:ok, "10"}, {:ok, "10"}]}

    assert Query.pipe_results(Pipe.build_ordered(get: owned), deadline: nil) ==
             {:ok, [{:ok, "10"}]}

    assert Query.pipe(Pipe.build_ordered(get: owned)) == {:ok, ["10"]}
    assert Query.get(owned) == {:ok, "10"}
  end

  test "a fresh deadline admits a single write readable through the legacy Worker API" do
    owned = key("deadline:fresh-single")
    deadline = System.monotonic_time(:millisecond) + 5_000

    assert Query.incr(owned, deadline: deadline) == {:ok, "1"}
    assert Work.query(["GET", owned]) == {:ok, "1"}
  end

  test "a Worker reconnects and dispatches a live deadline after its client closes normally" do
    owned = key("deadline:reconnect")
    assert Query.set(owned, "41") == {:ok, "OK"}
    assert {:ok, worker} = Work.start_link([])

    try do
      assert %{conn: client} = :sys.get_state(worker)
      monitor = Process.monitor(client)
      assert :ok = Driver.close(client)
      assert_receive {:DOWN, ^monitor, :process, ^client, :normal}, 2_000

      deadline = System.monotonic_time(:millisecond) + 5_000
      vectors = Pipe.build_ordered(incr: owned, get: owned)
      call = %{command: :query_pipe, params: vectors, deadline: deadline}
      assert GenServer.call(worker, call) == [{:ok, "42"}, {:ok, "42"}]
      assert %{conn: replacement} = :sys.get_state(worker)
      assert replacement != client and Process.alive?(replacement)
      assert Query.get(owned) == {:ok, "42"}
    after
      if Process.alive?(worker), do: GenServer.stop(worker, :normal)
    end
  end

  test "invalid dispatch deadline raises before a write" do
    owned = key("deadline:invalid")
    vectors = Pipe.build_ordered(incr: owned)
    message = "deadline must be an absolute monotonic timestamp in milliseconds"

    assert_raise ArgumentError, message, fn -> Query.incr(owned, deadline: :soon) end
    assert_raise ArgumentError, message, fn -> Query.pipe_results(vectors, deadline: 2.5) end
    assert Query.get(owned) == {:error, :undefined}
  end

  test "ordered cardinality pipelines preserve counts and exact wrong-type errors" do
    set = key("ordered_cardinality_set")
    sorted = key("ordered_cardinality_sorted")
    missing = key("ordered_cardinality_missing")

    assert {:ok, "2"} = Query.sadd(set, ["a", "b"])

    for {score, member} <- [{1, "a"}, {2, "b"}, {3, "c"}] do
      assert {:ok, "1"} = Query.zadd(sorted, score, member)
    end

    assert {:error, set_wrongtype} = Query.zcard(set)
    assert <<"WRONGTYPE ", _::binary>> = set_wrongtype
    assert {:error, sorted_wrongtype} = Query.scard(sorted)
    assert <<"WRONGTYPE ", _::binary>> = sorted_wrongtype

    assert {:ok, [{:ok, "2"}, {:error, ^set_wrongtype}, {:ok, "2"}]} =
             Query.pipe_results(
               Pipe.build_ordered([scard: set, zcard: set, scard: set], cardinality: true)
             )

    assert {:ok, [{:ok, "3"}, {:error, ^sorted_wrongtype}, {:ok, "3"}]} =
             Query.pipe_results(
               Pipe.build_ordered([zcard: sorted, scard: sorted, zcard: sorted], cardinality: true)
             )

    assert {:ok, [{:ok, "0"}, {:ok, "0"}]} =
             Query.pipe_results(
               Pipe.build_ordered([scard: missing, zcard: missing], cardinality: true)
             )
  end

  test "set read pipelines preserve reply order and handle missing keys" do
    owned = key("set-reads")
    assert Query.sadd(owned, ["a", "b"]) == {:ok, "2"}

    commands = [
      sismember: [owned, "a"],
      smembers: owned,
      sismember: [owned, "c"],
      sismember: [owned, "b"]
    ]

    assert {:ok, [{:ok, "1"}, {:ok, members}, {:ok, "0"}, {:ok, "1"}]} =
             Query.pipe_results(Pipe.build_ordered(commands, set_reads: true))

    assert Enum.sort(members) == ["a", "b"]

    missing = key("set-reads-missing")
    commands = [smembers: missing, sismember: [missing, "a"]]

    assert Query.pipe_results(Pipe.build_ordered(commands, set_reads: true)) ==
             {:ok, [{:ok, []}, {:ok, "0"}]}
  end

  test "set read pipelines preserve full wrong-type errors" do
    owned = key("set-reads-wrong-type")
    assert {:ok, "OK"} = Query.set(owned, "text")
    assert {:error, members_error} = Query.smembers(owned)
    assert <<"WRONGTYPE ", _::binary>> = members_error
    assert {:error, member_error} = Query.sismember(owned, "a")
    assert <<"WRONGTYPE ", _::binary>> = member_error
    commands = [smembers: owned, sismember: [owned, "a"]]

    assert {:ok, [{:error, ^members_error}, {:error, ^member_error}]} =
             Query.pipe_results(Pipe.build_ordered(commands, set_reads: true))
  end

  test "ordered sorted-set reads return ranks, scores, and tagged missing values" do
    owned = key("sorted-set-reads")

    for {score, member} <- [{-7, "low"}, {2, "mid"}, {11, "high"}] do
      assert Query.zadd(owned, score, member) == {:ok, "1"}
    end

    commands = [
      zrank: [owned, "low"],
      zrevrank: [owned, "low"],
      zscore: [owned, "low"],
      zcard: owned,
      zrank: [owned, "low"],
      zrank: [owned, "missing"],
      zrevrank: [owned, "missing"],
      zscore: [owned, "missing"]
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_reads: true, cardinality: true)

    assert Query.pipe_results(vectors) ==
             {:ok,
              [
                ok: "0",
                ok: "2",
                ok: "-7",
                ok: "3",
                ok: "0",
                ok: :undefined,
                ok: :undefined,
                ok: :undefined
              ]}

    absent = key("absent-sorted-set")
    commands = [zrank: [absent, "low"], zrevrank: [absent, "low"], zscore: [absent, "low"]]

    assert Query.pipe_results(Pipe.build_ordered(commands, sorted_set_reads: true)) ==
             {:ok, [ok: :undefined, ok: :undefined, ok: :undefined]}
  end

  test "ordered sorted-set reads preserve exact wrong-type errors" do
    owned = key("sorted-set-wrong-type")
    assert {:ok, "OK"} = Query.set(owned, "text")
    assert {:error, rank_error} = Query.zrank(owned, "member")
    assert {:error, reverse_error} = Query.zrevrank(owned, "member")
    assert {:error, score_error} = Query.zscore(owned, "member")

    for error <- [rank_error, reverse_error, score_error] do
      assert <<"WRONGTYPE ", _::binary>> = error
    end

    commands = [zrank: [owned, "member"], zrevrank: [owned, "member"], zscore: [owned, "member"]]

    assert {:ok, [{:error, ^rank_error}, {:error, ^reverse_error}, {:error, ^score_error}]} =
             Query.pipe_results(Pipe.build_ordered(commands, sorted_set_reads: true))
  end

  test "reads ranked members and score counts in pipeline order" do
    owned = key("ranked")
    assert Query.zadd(owned, 1, "a") == {:ok, "1"}
    assert Query.zadd(owned, 2, "b") == {:ok, "1"}
    assert Query.zadd(owned, 3, "c") == {:ok, "1"}

    cmds = [
      zrange: [owned, 0, -1],
      zcount: [owned, "(1", "+inf"],
      zrevrange: [owned, 0, -1],
      zrange: [owned, -2, -1],
      zcount: [owned, 1, 2],
      zrange: [owned, 0, -1]
    ]

    assert Query.pipe_results(Pipe.build_ordered(cmds, sorted_set_ranges: true)) ==
             {:ok,
              [
                {:ok, ["a", "b", "c"]},
                {:ok, "2"},
                {:ok, ["c", "b", "a"]},
                {:ok, ["b", "c"]},
                {:ok, "2"},
                {:ok, ["a", "b", "c"]}
              ]}
  end

  test "counts equal-score members by lex bounds and returns empty results for a missing key" do
    owned = key("lex")

    for member <- ["a", "b", "c"] do
      assert Query.zadd(owned, 1, member) == {:ok, "1"}
    end

    cmds = [zlexcount: [owned, "[a", "(c"], zlexcount: [owned, "-", "+"]]

    assert Query.pipe_results(Pipe.build_ordered(cmds, sorted_set_ranges: true)) ==
             {:ok, [{:ok, "2"}, {:ok, "3"}]}

    missing = key("missing")

    cmds = [
      zrange: [missing, 0, -1],
      zrevrange: [missing, 0, -1],
      zcount: [missing, "-inf", "+inf"],
      zlexcount: [missing, "-", "+"]
    ]

    assert Query.pipe_results(Pipe.build_ordered(cmds, sorted_set_ranges: true)) ==
             {:ok, [{:ok, []}, {:ok, []}, {:ok, "0"}, {:ok, "0"}]}
  end

  test "returns the exact same wrong-type errors as individual queries" do
    owned = key("wrong-type")
    assert Query.set(owned, "text") == {:ok, "OK"}
    error = {:error, "WRONGTYPE Operation against a key holding the wrong kind of value"}

    assert Query.zrange(owned, 0, -1) == error
    assert Query.zrevrange(owned, 0, -1) == error
    assert Query.zcount(owned, 0, 2) == error
    assert Query.zlexcount(owned, "-", "+") == error

    cmds = [
      zrange: [owned, 0, -1],
      zrevrange: [owned, 0, -1],
      zcount: [owned, 0, 2],
      zlexcount: [owned, "-", "+"]
    ]

    assert Query.pipe_results(Pipe.build_ordered(cmds, sorted_set_ranges: true)) ==
             {:ok, [error, error, error, error]}
  end

  test "reads asymmetric score ranges in both directions and preserves repeats" do
    owned = key("ordered-score-range")

    for {score, member} <- [{-9, "low"}, {-5, "middle"}, {-2, "high"}, {4, "positive"}] do
      assert Query.zadd(owned, score, member) == {:ok, "1"}
    end

    commands = [
      zrangebyscore: [owned, -9, -2],
      zrevrangebyscore: [owned, "(-2", -9],
      zrangebyscore: [owned, "(-9", "+inf"],
      zrevrangebyscore: [owned, "+inf", "-inf"],
      zrangebyscore: [owned, -9, -2]
    ]

    assert Query.pipe_results(Pipe.build_ordered(commands, sorted_set_by_score_lex: true)) ==
             {:ok,
              [
                {:ok, ["low", "middle", "high"]},
                {:ok, ["middle", "low"]},
                {:ok, ["middle", "high", "positive"]},
                {:ok, ["positive", "high", "middle", "low"]},
                {:ok, ["low", "middle", "high"]}
              ]}
  end

  test "reads both lex range directions over equal-score members" do
    owned = key("ordered-lex-range")

    for member <- ["c", "a", "d", "b"] do
      assert Query.zadd(owned, 7, member) == {:ok, "1"}
    end

    commands = [
      zrangebylex: [owned, "[a", "(c"],
      zrevrangebylex: [owned, "[d", "(b"],
      zrangebylex: [owned, "-", "+"],
      zrevrangebylex: [owned, "+", "-"]
    ]

    assert Query.pipe_results(Pipe.build_ordered(commands, sorted_set_by_score_lex: true)) ==
             {:ok,
              [
                {:ok, ["a", "b"]},
                {:ok, ["d", "c"]},
                {:ok, ["a", "b", "c", "d"]},
                {:ok, ["d", "c", "b", "a"]}
              ]}
  end

  test "labels each score and lex range reply for a missing key and then a wrong type" do
    owned = key("ordered-score-lex-reply")

    commands = [
      zrangebyscore: [owned, "-inf", "+inf"],
      zrevrangebyscore: [owned, "+inf", "-inf"],
      zrangebylex: [owned, "-", "+"],
      zrevrangebylex: [owned, "+", "-"]
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_by_score_lex: true)
    assert Query.pipe_results(vectors) == {:ok, [{:ok, []}, {:ok, []}, {:ok, []}, {:ok, []}]}

    assert Query.set(owned, "not-a-sorted-set") == {:ok, "OK"}
    assert Query.get(owned) == {:ok, "not-a-sorted-set"}
    error = {:error, "WRONGTYPE Operation against a key holding the wrong kind of value"}
    assert Query.pipe_results(vectors) == {:ok, [error, error, error, error]}
  end

  test "samples a singleton without removing it, with or without a count" do
    owned = key("ordered-srandmember")
    assert Query.sadd(owned, "singleton") == {:ok, "1"}

    commands = [
      srandmember: owned,
      srandmember: [owned, -3],
      srandmember: [owned, 0],
      srandmember: [owned, 2],
      srandmember: owned
    ]

    assert Query.pipe_results(Pipe.build_ordered(commands, set_sampling_and_scans: true)) ==
             {:ok,
              [
                {:ok, "singleton"},
                {:ok, ["singleton", "singleton", "singleton"]},
                {:ok, []},
                {:ok, ["singleton"]},
                {:ok, "singleton"}
              ]}

    assert Query.smembers(owned) == {:ok, ["singleton"]}
  end

  test "scans a small set page with and without a match filter" do
    owned = key("ordered-sscan")
    assert Query.sadd(owned, ["12", "19", "24"]) == {:ok, "3"}

    commands = [
      sscan: [owned, [0]],
      sscan: [owned, ["0", "cOuNt", 100, "mAtCh", "1*"]]
    ]

    assert {:ok, [{:ok, ["0", all_members]}, {:ok, ["0", matched_members]}]} =
             Query.pipe_results(Pipe.build_ordered(commands, set_sampling_and_scans: true))

    assert Enum.sort(all_members) == ["12", "19", "24"]
    assert Enum.sort(matched_members) == ["12", "19"]
  end

  test "scans a small sorted set page and keeps each member paired with its score" do
    owned = key("ordered-zscan")

    for {member, score} <- [{"keep:low", -9}, {"keep:high", 2}, {"other", 7}] do
      assert Query.zadd(owned, score, member) == {:ok, "1"}
    end

    commands = [
      zscan: [owned, [0]],
      zscan: [owned, ["0", "mAtCh", "keep:*", "cOuNt", 100]]
    ]

    assert {:ok, [{:ok, ["0", all_entries]}, {:ok, ["0", matched_entries]}]} =
             Query.pipe_results(Pipe.build_ordered(commands, set_sampling_and_scans: true))

    assert Enum.sort(Enum.chunk_every(all_entries, 2)) == [
             ["keep:high", "2"],
             ["keep:low", "-9"],
             ["other", "7"]
           ]

    assert Enum.sort(Enum.chunk_every(matched_entries, 2)) == [["keep:high", "2"], ["keep:low", "-9"]]
  end

  test "labels sampling and scan replies for a missing key and then a wrong type" do
    owned = key("ordered-set-sampling-scans-reply")

    commands = [
      srandmember: owned,
      sscan: [owned, [0]],
      srandmember: [owned, -2],
      zscan: [owned, ["0"]]
    ]

    vectors = Pipe.build_ordered(commands, set_sampling_and_scans: true)

    assert Query.pipe_results(vectors) ==
             {:ok, [{:ok, :undefined}, {:ok, ["0", []]}, {:ok, []}, {:ok, ["0", []]}]}

    assert Query.set(owned, "not-a-set") == {:ok, "OK"}
    assert Query.get(owned) == {:ok, "not-a-set"}
    assert {:ok, [sample, set_scan, counted_sample, sorted_scan]} = Query.pipe_results(vectors)

    for reply <- [sample, set_scan, counted_sample, sorted_scan] do
      assert {:error, "WRONGTYPE " <> _message} = reply
    end
  end

  test "ordered set adds and removals report changes and preserve the exact members" do
    owned = key("ordered-sadd-srem")
    raw = <<255, 0, 128>>
    assert Query.exists(owned) == {:ok, "0"}

    commands = [
      sadd: [owned, raw],
      sadd: [owned, [raw, "", "remove-me", "keep-me", "remove-me"]],
      smembers: owned,
      srem: [owned, ""],
      srem: [owned, ["remove-me", "missing", "remove-me"]],
      srem: [owned, "removed-already"],
      sadd: [owned, "keep-me"]
    ]

    vectors = Pipe.build_ordered(commands, set_writes: true, set_reads: true)

    assert {:ok,
            [
              {:ok, "1"},
              {:ok, "3"},
              {:ok, added},
              {:ok, "1"},
              {:ok, "1"},
              {:ok, "0"},
              {:ok, "0"}
            ]} = Query.pipe_results(vectors)

    assert Enum.sort(added) == ["", "keep-me", "remove-me", raw]
    assert {:ok, remaining} = Query.smembers(owned)
    assert Enum.sort(remaining) == ["keep-me", raw]
  end

  test "ordered pop without a count removes and returns the only member" do
    owned = key("ordered-spop-single")
    member = <<0, 255, 128>>
    assert Query.sadd(owned, member) == {:ok, "1"}

    vectors = Pipe.build_ordered([spop: owned, spop: owned], set_writes: true)

    assert Query.pipe_results(vectors) == {:ok, [{:ok, member}, {:ok, :undefined}]}
    assert Query.exists(owned) == {:ok, "0"}
  end

  test "ordered counted pop leaves the full set for zero and removes exactly the returned members" do
    owned = key("ordered-spop-counted")
    original = ["", "counted:a", "counted:b", <<255, 0>>]
    assert Query.sadd(owned, original) == {:ok, "4"}

    commands = [spop: [owned, 0], smembers: owned, spop: [owned, 2]]
    vectors = Pipe.build_ordered(commands, set_writes: true, set_reads: true)

    assert {:ok, [{:ok, []}, {:ok, after_zero}, {:ok, [_, _] = popped}]} =
             Query.pipe_results(vectors)

    assert Enum.sort(after_zero) == original
    assert {:ok, [_, _] = remaining} = Query.smembers(owned)
    assert Enum.sort(popped ++ remaining) == original
  end

  test "ordered set writes preserve missing replies and label wrong types in place" do
    owned = key("ordered-set-writes-replies")
    commands = [spop: owned, spop: [owned, 2], spop: [owned, 0]]
    vectors = Pipe.build_ordered(commands, set_writes: true)

    assert Query.pipe_results(vectors) == {:ok, [{:ok, :undefined}, {:ok, []}, {:ok, []}]}
    assert Query.exists(owned) == {:ok, "0"}
    assert Query.set(owned, "not-a-set") == {:ok, "OK"}

    commands = [sadd: [owned, "new"], srem: [owned, "old"]] ++ commands ++ [get: owned]
    vectors = Pipe.build_ordered(commands, set_writes: true)

    assert {:ok, [add, remove, single, counted, zero, {:ok, "not-a-set"}]} =
             Query.pipe_results(vectors)

    for reply <- [add, remove, single, counted, zero] do
      assert {:error, "WRONGTYPE " <> _message} = reply
    end

    assert Query.get(owned) == {:ok, "not-a-set"}
  end

  test "ordered ZADD inserts members and updates the exact score" do
    owned = key("ordered-zadd")
    raw = <<255, 0, 128>>
    assert Query.exists(owned) == {:ok, "0"}

    commands = [
      zadd: [owned, -7, raw],
      zadd: [owned, 0, ""],
      zscore: [owned, raw],
      zadd: [owned, 11, raw],
      zscore: [owned, raw]
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_writes: true, sorted_set_reads: true)

    assert Query.pipe_results(vectors) == {:ok, [ok: "1", ok: "1", ok: "-7", ok: "0", ok: "11"]}
    assert Query.zrange(owned, 0, -1) == {:ok, ["", raw]}
    assert Query.zscore(owned, "") == {:ok, "0"}
    assert Query.zscore(owned, raw) == {:ok, "11"}
  end

  test "ordered ZINCRBY applies each repeated increment exactly once" do
    owned = key("ordered-zincrby")
    member = <<0, 128, 255>>
    assert Query.zadd(owned, 3, member) == {:ok, "1"}
    assert Query.zadd(owned, 8, "untouched") == {:ok, "1"}

    commands = [
      zincrby: [owned, -4, member],
      zincrby: [owned, 0, member],
      zincrby: [owned, -4, member],
      zincrby: [owned, 2, member]
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_writes: true)

    assert Query.pipe_results(vectors) == {:ok, [ok: "-1", ok: "-1", ok: "-5", ok: "-3"]}
    assert Query.zrange(owned, 0, -1) == {:ok, [member, "untouched"]}
    assert Query.zscore(owned, member) == {:ok, "-3"}
    assert Query.zscore(owned, "untouched") == {:ok, "8"}
  end

  test "ordered ZREM reports missing and present members without changing the survivor" do
    owned = key("ordered-zrem")
    raw = <<128, 0, 255>>
    assert Query.exists(owned) == {:ok, "0"}

    commands = [
      zrem: [owned, raw],
      zadd: [owned, -1, raw],
      zadd: [owned, 5, ""],
      zrem: [owned, "missing"],
      zrem: [owned, raw],
      zrem: [owned, raw]
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_writes: true)

    assert Query.pipe_results(vectors) == {:ok, [ok: "0", ok: "1", ok: "1", ok: "0", ok: "1", ok: "0"]}
    assert Query.zrange(owned, 0, -1) == {:ok, [""]}
    assert Query.zscore(owned, raw) == {:error, :undefined}
    assert Query.zscore(owned, "") == {:ok, "5"}
  end

  test "ordered sorted-set writes label WRONGTYPE replies in place" do
    owned = key("ordered-sorted-set-writes-wrong-type")
    assert Query.set(owned, "not-a-sorted-set") == {:ok, "OK"}

    commands = [
      zadd: [owned, 1, "member"],
      get: owned,
      zincrby: [owned, -1, "member"],
      zrem: [owned, "member"]
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_writes: true)

    assert {:ok, [add, {:ok, "not-a-sorted-set"}, increment, remove]} = Query.pipe_results(vectors)

    for reply <- [add, increment, remove] do
      assert {:error, "WRONGTYPE " <> _message} = reply
    end

    assert Query.get(owned) == {:ok, "not-a-sorted-set"}
  end

  test "ordered ZREMRANGEBYRANK removes shifted ranks and accepts negative indices" do
    owned = key("ordered-zremrangebyrank")

    for {score, member} <- [{-5, "a"}, {-2, "b"}, {1, "c"}, {4, "d"}, {8, "e"}, {10, "f"}] do
      assert Query.zadd(owned, score, member) == {:ok, "1"}
    end

    commands = [
      zremrangebyrank: [owned, 1, 1],
      zremrangebyrank: [owned, 1, 1],
      zremrangebyrank: [owned, -1, -1],
      zremrangebyrank: [owned, 9, 10]
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_range_removals: true)

    assert Query.pipe_results(vectors) == {:ok, [ok: "1", ok: "1", ok: "1", ok: "0"]}
    assert Query.zrange(owned, 0, -1) == {:ok, ["a", "d", "e"]}
    assert Query.zscore(owned, "a") == {:ok, "-5"}
    assert Query.zscore(owned, "d") == {:ok, "4"}
    assert Query.zscore(owned, "e") == {:ok, "8"}
    assert Query.zscore(owned, "c") == {:error, :undefined}
  end

  test "ordered ZREMRANGEBYSCORE handles open and infinite bounds" do
    owned = key("ordered-zremrangebyscore")

    for {score, member} <- [
          {-8, "low"},
          {-2, "lower-edge"},
          {0, "middle"},
          {3, "upper-edge"},
          {9, "high"}
        ] do
      assert Query.zadd(owned, score, member) == {:ok, "1"}
    end

    commands = [
      zremrangebyscore: [owned, "-inf", "(-2"],
      zremrangebyscore: [owned, "(3", "+inf"],
      zremrangebyscore: [owned, 0, 0],
      zremrangebyscore: [owned, "-inf", "(-2"]
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_range_removals: true)

    assert Query.pipe_results(vectors) == {:ok, [ok: "1", ok: "1", ok: "1", ok: "0"]}
    assert Query.zrange(owned, 0, -1) == {:ok, ["lower-edge", "upper-edge"]}
    assert Query.zscore(owned, "lower-edge") == {:ok, "-2"}
    assert Query.zscore(owned, "upper-edge") == {:ok, "3"}
    assert Query.zscore(owned, "middle") == {:error, :undefined}
  end

  test "ordered ZREMRANGEBYLEX removes equal-score members within raw bounds" do
    owned = key("ordered-zremrangebylex")
    raw = <<128, 0, 255>>
    after_raw = raw <> <<0>>
    edge = <<255>>

    for member <- ["a", "b", raw, after_raw, edge] do
      assert Query.zadd(owned, 6, member) == {:ok, "1"}
    end

    commands = [
      zremrangebylex: [owned, "[b", "(" <> raw],
      zremrangebylex: [owned, "(" <> raw, "(" <> edge],
      zremrangebylex: [owned, "[b", "(" <> raw]
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_range_removals: true)

    assert Query.pipe_results(vectors) == {:ok, [ok: "1", ok: "1", ok: "0"]}
    assert Query.zrange(owned, 0, -1) == {:ok, ["a", raw, edge]}
    assert Query.zscore(owned, "a") == {:ok, "6"}
    assert Query.zscore(owned, raw) == {:ok, "6"}
    assert Query.zscore(owned, edge) == {:ok, "6"}
    assert Query.zscore(owned, after_raw) == {:error, :undefined}
  end

  test "ordered sorted-set range removals return zero for a missing key" do
    owned = key("ordered-sorted-set-range-removals-missing")
    assert Query.exists(owned) == {:ok, "0"}

    commands = [
      zremrangebyrank: [owned, 0, -1],
      zremrangebyscore: [owned, "-inf", "+inf"],
      zremrangebylex: [owned, "-", "+"]
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_range_removals: true)

    assert Query.pipe_results(vectors) == {:ok, [ok: "0", ok: "0", ok: "0"]}
    assert Query.exists(owned) == {:ok, "0"}
    assert Query.zrange(owned, 0, -1) == {:ok, []}
    assert Query.zscore(owned, "missing") == {:error, :undefined}
  end

  test "ordered sorted-set range removals label WRONGTYPE replies in place" do
    owned = key("ordered-sorted-set-range-removals-wrong-type")
    assert Query.set(owned, "not-a-sorted-set") == {:ok, "OK"}
    error = {:error, "WRONGTYPE Operation against a key holding the wrong kind of value"}

    commands = [
      zremrangebyrank: [owned, 0, -1],
      get: owned,
      zremrangebyscore: [owned, "-inf", "+inf"],
      zremrangebylex: [owned, "-", "+"],
      get: owned
    ]

    vectors = Pipe.build_ordered(commands, sorted_set_range_removals: true)

    assert Query.pipe_results(vectors) ==
             {:ok, [error, {:ok, "not-a-sorted-set"}, error, error, {:ok, "not-a-sorted-set"}]}

    assert Query.get(owned) == {:ok, "not-a-sorted-set"}
  end

  test "pipe_results/1 returns an empty reply list for no commands" do
    assert Query.pipe_results([]) == {:ok, []}
  end

  test "pipe_results/1 preserves missing, failed and successful replies in order" do
    owned = key("pipe-results:mixed")

    vectors =
      Pipe.build_ordered(
        get: owned,
        set: [owned, "text"],
        incr: owned,
        get: owned,
        append: [owned, "-suffix"],
        get: owned
      )

    assert {:ok,
            [
              {:ok, :undefined},
              {:ok, "OK"},
              {:error, message},
              {:ok, "text"},
              {:ok, "11"},
              {:ok, "text-suffix"}
            ]} = Query.pipe_results(vectors)

    assert is_binary(message) and byte_size(message) > 0
    assert {:ok, "text-suffix"} = Query.get(owned)
  end

  test "pipe_results/1 distinguishes an error from a success with the same reply bytes" do
    owned = key("pipe-results:identical-bytes")
    assert {:ok, "OK"} = Query.set(owned, "text")
    assert [{:error, message}] = Work.query_pipe(Pipe.build_ordered(incr: owned))
    assert is_binary(message) and byte_size(message) > 0

    vectors = Pipe.build_ordered(incr: owned, set: [owned, message], get: owned)

    assert {:ok, [{:error, ^message}, {:ok, "OK"}, {:ok, ^message}]} = Query.pipe_results(vectors)
    assert {:ok, ^message} = Query.get(owned)
  end

  test "pipe/1 and run_pipe/1 still return flat replies in order" do
    owned = key("pipe-results:legacy")
    assert {:ok, "OK"} = Query.set(owned, "text")
    assert [{:error, message}] = Work.query_pipe(Pipe.build_ordered(incr: owned))
    assert is_binary(message) and byte_size(message) > 0

    vectors =
      Pipe.build_ordered(del: [owned], get: owned, set: [owned, "text"], incr: owned, get: owned)

    expected = {:ok, ["1", :undefined, "OK", message, "text"]}

    assert Query.pipe(vectors) == expected
    assert Query.run_pipe(vectors) == expected
    assert {:ok, "text"} = Query.get(owned)
  end

  test "run_pipe/1 other commands" do
    query =
      Pipe.build(
        set: [key("key:10"), 10],
        mset: [key("key:11"), "value2", key("key:12"), "value3"],
        append: [key("key:11"), "value2"],
        exists: key("key:10"),
        setex: [key("setex:1"), 100, "value"],
        setnx: [key("key:14"), "0"],
        setrange: [key("key:13"), 10, "value"],
        psetex: [key("key:13"), 1000, "-1"],
        getrange: [key("key:13"), 0, 4],
        get: key("key:10"),
        getset: [key("key:10"), 11],
        strlen: key("key:13"),
        incr: key("key:10"),
        incrby: [key("key:10"), 4],
        incrbyfloat: [key("key:10"), "1.1"],
        decr: key("key:10"),
        decrby: [key("key:10"), 1],
        msetnx: [key("key:21"), "value", key("key:22"), "value"]
      )

    assert {:ok, _results} = Query.run_pipe(query)
  end

  test "command/1 test" do
    command = Query.command("INFO")

    assert {:ok, _response} = command
  end

  test "command/2 test" do
    owned = key("keys:match:one")
    unrelated = key("keys:unrelated")
    assert {:ok, "OK"} = Query.set(owned, "matched")
    assert {:ok, "OK"} = Query.set(unrelated, "preserved")

    assert {:ok, [^owned]} = Query.command("KEYS", owned <> "*")
    delete_test_key!(owned)
    assert {:error, :undefined} = Query.get(owned)
    assert {:ok, "preserved"} = Query.get(unrelated)
  end

  test "command/2 keys is list" do
    {:ok, "OK"} = Query.set(key("keys:1"), "value:1")

    command = Query.command("EXPIRE", [key("keys:1"), 16_000])

    assert {:ok, "1"} = command
  end

  test "standalone command sends no arguments or preserves exact GET arguments" do
    mapped = key(%{command: "mapped"})
    physical = Jason.encode!(mapped)
    raw = key(<<"command:raw:", 0, 255>>)
    missing = key("command:missing")
    raw_value = <<0, 254, "raw">>

    assert {:ok, "OK"} = Query.set(physical, "mapped-value")
    assert {:ok, "OK"} = Query.set(raw, raw_value)

    assert {:ok, "PONG"} = Query.command("PING")
    assert {:ok, "mapped-value"} = Query.command("GET", physical)
    assert {:ok, "mapped-value"} = Query.command("GET", [mapped], jsonable: true)
    assert {:ok, ^raw_value} = Query.command("GET", [raw], jsonable: true)
    assert {:error, :undefined} = Query.command("GET", [missing])
  end

  test "command/1 unknown commant test" do
    command = Query.command("UNKNOWN")

    assert {:error, _} = command
  end

  test "exists/1" do
    {:ok, "OK"} = Query.set(key("exists"), "1")

    exists = Query.exists(key("exists"))

    assert {:ok, "1"} == exists
  end

  test "exists/1 with jsonable" do
    {:ok, "OK"} = Query.set(key(%{key: 1}), %{value: 1}, [{:jsonable, true}, {:encode_key, true}])

    exists = Query.exists(key(%{key: 1}), [{:jsonable, true}])

    assert {:ok, "1"} == exists
  end

  test "SET, GET and EXISTS address the same map key as its JSON binary" do
    owned = key(%{})
    json_key = Jason.encode!(owned)
    opts = [jsonable: true, encode_key: true]

    assert Query.set(owned, "map-key-value", opts) == {:ok, "OK"}
    assert Query.get(owned, opts) == {:ok, "map-key-value"}
    assert Query.exists(owned, opts) == {:ok, "1"}
    assert Query.get(json_key) == {:ok, "map-key-value"}
  end

  test "SET, GET and EXISTS keep the raw binary key with both JSON key options" do
    owned = key("json-contract:raw:" <> <<255, 0, 128>>)
    opts = [jsonable: true, encode_key: true]

    assert Query.set(owned, "raw-key-value", opts) == {:ok, "OK"}
    assert Query.get(owned, opts) == {:ok, "raw-key-value"}
    assert Query.exists(owned, opts) == {:ok, "1"}
    assert Query.get(owned) == {:ok, "raw-key-value"}
  end

  test "APPEND and STRLEN count UTF-8 bytes rather than characters" do
    owned = key("append-utf8-bytes")

    assert {:ok, "OK"} = Query.set(owned, "é")
    assert {:ok, "2"} = Query.strlen(owned)
    assert {:ok, "6"} = Query.append(owned, "🙂")
    assert {:ok, "6"} = Query.strlen(owned)
    assert {:ok, "é🙂"} = Query.get(owned)
  end

  test "APPEND preserves null bytes and invalid UTF-8 bytes on readback" do
    owned = key("append-raw-bytes")

    assert {:ok, "OK"} = Query.set(owned, "seed")
    assert {:ok, "7"} = Query.append(owned, <<0, 255, 128>>)
    assert {:ok, "7"} = Query.strlen(owned)
    assert {:ok, <<"seed", 0, 255, 128>>} = Query.get(owned)
  end

  test "STRLEN leaves a missing key absent and APPEND creates it" do
    owned = key("strlen-missing-append-creates")

    assert {:ok, "0"} = Query.strlen(owned)
    assert {:ok, "0"} = Query.exists(owned)
    assert {:ok, "3"} = Query.append(owned, "é!")
    assert {:ok, "é!"} = Query.get(owned)
  end

  test "SETRANGE overwrites bytes in place and zero-fills a gap beyond the end" do
    owned = key("setrange-overwrite-and-pad")

    assert {:ok, "OK"} = Query.set(owned, "abcdef")
    assert {:ok, "6"} = Query.set_range(owned, 2, "XY")
    assert {:ok, "abXYef"} = Query.get(owned)

    assert {:ok, "9"} = Query.set_range(owned, 8, "Z")
    assert {:ok, <<"abXYef", 0, 0, "Z">>} = Query.get(owned)
  end

  test "SETRANGE creates a missing key with zero bytes before the offset" do
    owned = key("setrange-missing-with-offset")

    assert {:ok, "0"} = Query.exists(owned)
    assert {:ok, "4"} = Query.set_range(owned, 2, "é")
    assert {:ok, <<0, 0, "é">>} = Query.get(owned)
  end

  test "APPEND, STRLEN, and SETRANGE return WRONGTYPE without changing a set" do
    owned = key("string-commands-wrongtype-set")

    assert {:ok, "1"} = Query.sadd(owned, "member")

    assert {:error, "WRONGTYPE " <> _} = Query.append(owned, "suffix")
    assert {:ok, ["member"]} = Query.smembers(owned)

    assert {:error, "WRONGTYPE " <> _} = Query.strlen(owned)
    assert {:ok, ["member"]} = Query.smembers(owned)

    assert {:error, "WRONGTYPE " <> _} = Query.set_range(owned, 1, "X")
    assert {:ok, ["member"]} = Query.smembers(owned)
  end

  test "append/2 with given key and value" do
    {:ok, "OK"} = Query.set(key("append"), "Hello")

    {:ok, "11"} = Query.append(key("append"), " World")
  end

  test "append/2 with given key and value and jsonable" do
    {:ok, "OK"} = Query.set(key(%{key: 1}), "Hello", [{:jsonable, true}, {:encode_key, true}])

    {:ok, "11"} = Query.append(key(%{key: 1}), " World", [{:jsonable, true}, {:encode_key, true}])
  end

  test "set/2 query with given key and value" do
    set = Query.set(key("test:1"), 1)

    assert {:ok, "OK"} = set
  end

  test "sets relative expirations in seconds and milliseconds on the target only" do
    owned = key("relative-expiration")
    control = key("relative-expiration-control")
    assert {:ok, "OK"} = Query.set(owned, "target")
    assert {:ok, "OK"} = Query.set(control, "control")

    assert {:ok, "1"} = Query.expire(owned, 300)
    assert {:ok, remaining} = Query.command("PTTL", owned)
    assert String.to_integer(remaining) in 240_000..300_000
    assert {:ok, ttl} = Query.ttl(owned)
    assert String.to_integer(ttl) in 240..300

    assert {:ok, "1"} = Query.pexpire(owned, 180_123)
    assert {:ok, remaining} = Query.command("PTTL", owned)
    assert String.to_integer(remaining) in 120_000..180_123
    assert {:ok, pttl} = Query.pttl(owned, json_response: true)
    assert pttl in 120_000..180_123

    assert {:ok, "target"} = Query.get(owned)
    assert {:ok, "control"} = Query.get(control)
    assert {:ok, "-1"} = Query.command("PTTL", control)
  end

  test "sets absolute expirations in Unix seconds and milliseconds on the target only" do
    owned = key("absolute-expiration")
    control = key("absolute-expiration-control")
    assert {:ok, "OK"} = Query.set(owned, "target")
    assert {:ok, "OK"} = Query.set(control, "control")

    assert {:ok, "1"} = Query.expire_at(owned, System.system_time(:second) + 300)
    assert {:ok, remaining} = Query.command("PTTL", owned)
    assert String.to_integer(remaining) in 240_000..300_000

    expires_at_ms = System.system_time(:millisecond) + 180_321
    assert {:ok, "1"} = Query.pexpire_at(owned, expires_at_ms)
    assert {:ok, remaining} = Query.command("PTTL", owned)
    assert String.to_integer(remaining) in 120_000..182_000

    assert {:ok, "target"} = Query.get(owned)
    assert {:ok, "control"} = Query.get(control)
    assert {:ok, "-1"} = Query.command("PTTL", control)
  end

  test "persists an expiring key once without changing its value" do
    owned = key("persist-expiration")
    assert {:ok, "OK"} = Query.set(owned, "target")
    assert {:ok, "-1"} = Query.pttl(owned)

    assert {:ok, 1} = Query.expire(owned, 300, json_response: true)
    assert {:ok, remaining} = Query.command("PTTL", owned)
    assert String.to_integer(remaining) in 240_000..300_000

    assert {:ok, "1"} = Query.persist(owned)
    assert {:ok, "-1"} = Query.command("PTTL", owned)
    assert {:ok, "-1"} = Query.ttl(owned)
    assert {:ok, 0} = Query.persist(owned, json_response: true)
    assert {:ok, "-1"} = Query.command("PTTL", owned)
    assert {:ok, "target"} = Query.get(owned)
  end

  test "reports a missing key without creating it" do
    owned = key("missing-expiration")
    now_ms = System.system_time(:millisecond)

    assert {:ok, "-2"} = Query.ttl(owned)
    assert {:ok, "-2"} = Query.pttl(owned)
    assert {:ok, -2} = Query.ttl(owned, json_response: true)
    assert {:ok, "0"} = Query.persist(owned)
    assert {:ok, "0"} = Query.expire(owned, 300)
    assert {:ok, "0"} = Query.pexpire(owned, 180_123)
    assert {:ok, "0"} = Query.expire_at(owned, div(now_ms, 1_000) + 300)
    assert {:ok, "0"} = Query.pexpire_at(owned, now_ms + 180_321)
    assert {:ok, "-2"} = Query.command("PTTL", owned)
  end

  test "removes the key immediately for zero durations and past timestamps" do
    owned = key("immediate-expiration")
    now_ms = System.system_time(:millisecond)

    for {expire, time} <- [
          {&Query.expire/2, 0},
          {&Query.pexpire/2, 0},
          {&Query.expire_at/2, div(now_ms, 1_000) - 300},
          {&Query.pexpire_at/2, now_ms - 300_000}
        ] do
      assert {:ok, "OK"} = Query.set(owned, "target")
      assert {:ok, "-1"} = Query.command("PTTL", owned)
      assert {:ok, "1"} = expire.(owned, time)
      assert {:ok, "-2"} = Query.command("PTTL", owned)
    end
  end

  test "addresses a map key by its independently encoded JSON bytes" do
    owned = key(%{"id" => "json-expiration"})
    physical = Jason.encode!(owned)
    assert {:ok, "OK"} = Query.set(physical, "v")
    assert {:ok, "-1"} = Query.ttl(owned, jsonable: true)

    assert {:ok, "1"} = Query.pexpire(owned, 180_123, jsonable: true)
    assert {:ok, remaining} = Query.command("PTTL", physical)
    assert String.to_integer(remaining) in 120_000..180_123
    assert {:ok, "v"} = Query.get(physical)
  end

  test "preserves NUL and non-UTF-8 bytes in binary keys with JSON enabled" do
    owned = key(<<"binary-expiration", 0, 255>>)
    assert {:ok, "OK"} = Query.set(owned, "v")
    assert {:ok, "-1"} = Query.pttl(owned, jsonable: true)

    assert {:ok, "1"} = Query.pexpire(owned, 180_123, jsonable: true)
    assert {:ok, remaining} = Query.command("PTTL", owned)
    assert String.to_integer(remaining) in 120_000..180_123
    assert {:ok, "v"} = Query.get(owned)
  end

  test "SETEX and PSETEX replace both the value and the expiration in their own units" do
    owned = key("expiration-units")

    assert Query.set_ex(owned, 60, "a") == {:ok, "OK"}
    assert Query.get(owned) == {:ok, "a"}
    assert {:ok, setex_ttl} = Query.command("PTTL", owned)
    assert String.to_integer(setex_ttl) in 30_000..60_000

    assert Query.pset_ex(owned, 120_000, "b") == {:ok, "OK"}
    assert Query.get(owned) == {:ok, "b"}
    assert {:ok, psetex_ttl} = Query.command("PTTL", owned)
    assert String.to_integer(psetex_ttl) in 90_000..120_000

    assert Query.set_ex(owned, 60, "c") == {:ok, "OK"}
    assert Query.get(owned) == {:ok, "c"}
    assert {:ok, replaced_ttl} = Query.command("PTTL", owned)
    assert String.to_integer(replaced_ttl) in 30_000..60_000
  end

  test "SETEX and PSETEX reject nonpositive durations without changing the value or expiration" do
    owned = key("invalid-expiration")
    assert Query.pset_ex(owned, 120_000, "original") == {:ok, "OK"}

    for setter <- [&Query.set_ex/3, &Query.pset_ex/3], duration <- [0, -1] do
      assert {:ok, before_ttl} = Query.command("PTTL", owned)
      assert {:error, message} = setter.(owned, duration, "replacement")
      assert String.starts_with?(message, "invalid expire time")
      assert Query.get(owned) == {:ok, "original"}

      assert {:ok, after_ttl} = Query.command("PTTL", owned)
      after_ms = String.to_integer(after_ttl)
      assert after_ms in 90_000..120_000
      assert after_ms <= String.to_integer(before_ttl)
    end
  end

  test "SETNX inserts once and preserves an existing expiring value and its TTL" do
    owned = key("setnx-once")
    assert Query.set_nx(owned, "first") == {:ok, "1"}
    assert Query.set_nx(owned, "second") == {:ok, "0"}
    assert Query.get(owned) == {:ok, "first"}

    expiring = key("setnx-expiring")
    assert Query.set_ex(expiring, 60, "original") == {:ok, "OK"}
    assert {:ok, before_ttl} = Query.command("PTTL", expiring)

    assert Query.set_nx(expiring, "replacement") == {:ok, "0"}
    assert Query.get(expiring) == {:ok, "original"}
    assert {:ok, after_ttl} = Query.command("PTTL", expiring)
    after_ms = String.to_integer(after_ttl)
    assert after_ms > 0
    assert after_ms <= String.to_integer(before_ttl)
  end

  test "stores JSON values under the raw JSON key when both encoding options are enabled" do
    owned = key(%{"case" => "json-writes"})
    opts = [jsonable: true, encode_key: true]
    raw_key = Jason.encode!(owned)
    first = %{"payload" => "setnx"}
    second = %{"payload" => "setex"}
    third = %{"payload" => "psetex"}

    assert Query.set_nx(owned, first, opts) == {:ok, "1"}
    assert Query.get(raw_key) == {:ok, Jason.encode!(first)}

    assert Query.set_ex(owned, 60, second, opts) == {:ok, "OK"}
    assert Query.get(raw_key) == {:ok, Jason.encode!(second)}

    assert Query.pset_ex(owned, 120_000, third, opts) == {:ok, "OK"}
    assert Query.get(raw_key) == {:ok, Jason.encode!(third)}
  end

  test "set_ex/3 with given key, seconds and value" do
    {:ok, "OK"} = Query.set_ex(key("setex"), 10, "value")
  end

  test "set_ex/3 with given key, seconds and value with jsonable" do
    {:ok, "OK"} =
      Query.set_ex(key(%{key: 1}), 10, %{value: 1}, [{:jsonable, true}, {:encode_key, true}])
  end

  test "set_nx/2 with given key and value" do
    {:ok, "1"} = Query.set_nx(key("setnx"), "value")
  end

  test "set_nx/2 with given key and value and jsonable" do
    {:ok, "1"} = Query.set_nx(key(%{setnx: 1}), %{value: 1}, [{:jsonable, true}, {:encode_key, true}])
  end

  test "set_range/3 with given key, offset and value" do
    {:ok, "15"} = Query.set_range(key("setrange"), 10, "value")
  end

  test "set_range/3 with given key, offset and value and jsonable" do
    {:ok, "21"} =
      Query.set_range(key(%{key: :setrange}), 10, %{value: 1}, [{:jsonable, true}, {:encode_key, true}])
  end

  test "pset_ex/3 with given key, miliseconds and value" do
    {:ok, "OK"} = Query.pset_ex(key("psetex"), 1000, "value")
  end

  test "pset_ex/3 with given key, miliseconds and value and jsonable" do
    {:ok, "OK"} =
      Query.pset_ex(key(%{key: :psetex}), 1000, "value", [{:jsonable, true}, {:encode_key, true}])
  end

  test "every set method stores the exact bytes of each value type" do
    bytes = for n <- 0..255, into: <<>>, do: <<n>>
    big = 123_456_789_012_345_678_901_234_567_890

    values = [
      {"text", "text"},
      {bytes, bytes},
      {:binary.copy(bytes, 1_024), :binary.copy(bytes, 1_024)},
      {-42, "-42"},
      {big, "123456789012345678901234567890"},
      {1.5, "1.5"},
      {:value, "value"},
      {["a", [?b], "c"], "abc"}
    ]

    for {name, write} <- set_methods(), {{value, stored}, index} <- Enum.with_index(values) do
      owned = key("set-types:#{name}:#{index}")
      assert write.(owned, value, []) == set_reply(name, stored)
      assert Query.get(owned) == {:ok, stored}
    end
  end

  test "set methods store an empty value, except SETRANGE on a missing key" do
    for {name, write} <- set_methods() do
      owned = key("set-empty:#{name}")
      assert write.(owned, "", []) == set_reply(name, "")
      expected = if name == :set_range, do: {:error, :undefined}, else: {:ok, ""}
      assert Query.get(owned) == expected
    end
  end

  test "every set method stores a map as JSON under its encoded key" do
    value = %{"id" => 7}
    json = Jason.encode!(value)

    for {name, write} <- set_methods() do
      owned = key(%{"set-json" => name})
      assert write.(owned, value, jsonable: true, encode_key: true) == set_reply(name, json)
      assert Query.get(Jason.encode!(owned), json_response: true) == {:ok, value}
    end
  end

  test "set methods keep or drop an existing lifetime as documented" do
    for {name, write} <- set_methods() do
      owned = key("set-lifetime:#{name}")
      assert Query.set_ex(owned, 600, "original") == {:ok, "OK"}
      write.(owned, "replaced", [])
      assert {:ok, ttl} = Query.ttl(owned)

      case name do
        name when name in [:set, :get_set, :mset] -> assert ttl == "-1"
        name when name in [:set_ex, :pset_ex] -> assert String.to_integer(ttl) in 1..60
        _ -> assert String.to_integer(ttl) in 61..600
      end

      kept? = name in [:set_nx, :mset_nx]
      assert Query.get(owned) == {:ok, if(kept?, do: "original", else: "replaced")}
    end
  end

  test "set methods replace, skip or reject a key that holds a set" do
    for {name, write} <- set_methods() do
      owned = key("set-other-type:#{name}")
      assert Query.sadd(owned, "member") == {:ok, "1"}
      reply = write.(owned, "replaced", [])

      cond do
        name in [:set, :set_ex, :pset_ex, :mset] ->
          assert reply == {:ok, "OK"}
          assert Query.get(owned) == {:ok, "replaced"}

        name in [:set_nx, :mset_nx] ->
          assert reply == {:ok, "0"}
          assert Query.smembers(owned) == {:ok, ["member"]}

        true ->
          assert {:error, "WRONGTYPE " <> _} = reply
          assert Query.smembers(owned) == {:ok, ["member"]}
      end
    end
  end

  test "set methods write nothing after an expired deadline" do
    for {name, write} <- set_methods() do
      owned = key("set-expired:#{name}")
      expired = System.monotonic_time(:millisecond) - 1
      assert write.(owned, "value", deadline: expired) == {:error, :deadline_exceeded}
      assert Query.exists(owned) == {:ok, "0"}
    end
  end

  test "SETEX and PSETEX reject a duration that is not a number" do
    owned = key("set-text-duration")
    assert Query.set(owned, "original") == {:ok, "OK"}

    for write <- [&Query.set_ex/3, &Query.pset_ex/3] do
      assert {:error, "value is not an integer" <> _} = write.(owned, "soon", "replaced")
      assert Query.get(owned) == {:ok, "original"}
    end
  end

  test "SETRANGE rejects a negative or oversized offset without changing the value" do
    owned = key("setrange-limits")
    assert Query.set(owned, "original") == {:ok, "OK"}
    assert {:error, "offset is out of range"} = Query.set_range(owned, -1, "x")
    assert {:error, "string exceeds maximum" <> _} = Query.set_range(owned, 536_870_912, "x")
    assert Query.get(owned) == {:ok, "original"}
  end

  test "MSET and MSETNX reject an incomplete pair and write nothing" do
    first = key("mset-odd:first")
    second = key("mset-odd:second")

    for write <- [&Query.mset/1, &Query.mset_nx/1] do
      assert {:error, "wrong number of arguments" <> _} = write.([first, "value", second])
      assert Query.mget([first, second]) == {:ok, [:undefined, :undefined]}
    end
  end

  test "MSET writes many pairs in order" do
    pairs = for n <- 1..200, do: {key("mset-many:#{n}"), "value #{n}"}
    assert Query.mset(Enum.flat_map(pairs, &Tuple.to_list/1)) == {:ok, "OK"}
    assert Query.mget(Enum.map(pairs, &elem(&1, 0))) == {:ok, Enum.map(pairs, &elem(&1, 1))}
  end

  test "only one of many concurrent SETNX calls wins" do
    owned = key("setnx-race")

    replies =
      1..32
      |> Enum.map(&Task.async(fn -> {&1, Query.set_nx(owned, &1)} end))
      |> Enum.map(&Task.await/1)

    assert [{winner, _}] = Enum.filter(replies, &(elem(&1, 1) == {:ok, "1"}))
    assert Enum.count(replies, &(elem(&1, 1) == {:ok, "0"})) == 31
    assert Query.get(owned) == {:ok, Integer.to_string(winner)}
  end

  defp set_methods do
    [
      set: &Query.set/3,
      set_ex: &Query.set_ex(&1, 60, &2, &3),
      pset_ex: &Query.pset_ex(&1, 60_000, &2, &3),
      set_nx: &Query.set_nx/3,
      get_set: &Query.get_set/3,
      set_range: &Query.set_range(&1, 0, &2, &3),
      mset: &Query.mset([&1, &2], &3),
      mset_nx: &Query.mset_nx([&1, &2], &3)
    ]
  end

  # The reply for a key that did not exist before the call.
  defp set_reply(name, _) when name in [:set_nx, :mset_nx], do: {:ok, "1"}
  defp set_reply(:set_range, stored), do: {:ok, Integer.to_string(byte_size(stored))}
  defp set_reply(:get_set, _), do: {:error, :undefined}
  defp set_reply(_, _), do: {:ok, "OK"}

  test "get query with given key" do
    set = Query.set(key("test:2"), %{value: 2}, [{:jsonable, true}])

    assert {:ok, "OK"} = set

    get = Query.get(key("test:2"), [{:json_response, true}, {:json_response_opts, [{:keys, :atoms!}]}])

    assert {:ok, %{value: 2}} = get
  end

  test "get! query with given key" do
    set = Query.set(key("test:2"), 2)

    assert {:ok, "OK"} = set

    get = Query.get!(key("test:2"))

    assert "2" == get
  end

  test "should be InvalidResponseError get! query with given key if key " <>
         "does not exists" do
    error_raise =
      assert_raise Rediscl.Error.InvalidResponseError, fn ->
        Query.get!(key("test:999_999_999"))
      end

    assert error_raise.message == :undefined
  end

  test "undefined get query with given key" do
    {:error, :undefined} = Query.get(key("undefinedkey:1"))
  end

  test "get and get! distinguish a missing key from JSON null" do
    missing = key("get-contract:missing")
    owned = key("get-contract:json-null")
    assert {:ok, "OK"} = Query.set(owned, "null")

    assert {:error, :undefined} = Query.get(missing)
    assert {:error, :undefined} = Query.get(missing, json_response: true)

    error =
      assert_raise InvalidResponseError, fn ->
        Query.get!(missing, json_response: true)
      end

    assert error.status == :error
    assert error.message == :undefined

    assert {:ok, nil} = Query.get(owned, json_response: true)
    assert is_nil(Query.get!(owned, json_response: true))
  end

  test "get and get! return an empty binary as a successful value" do
    owned = key("get-contract:empty")
    assert {:ok, "OK"} = Query.set(owned, "")

    assert {:ok, ""} = Query.get(owned)
    assert Query.get!(owned) == ""
  end

  test "get and get! return malformed JSON unchanged unless decoding is requested" do
    owned = key("get-contract:malformed-json")
    raw = "{"
    assert {:ok, "OK"} = Query.set(owned, raw)

    assert {:ok, ^raw} = Query.get(owned)
    assert Query.get!(owned) == raw

    assert_raise Jason.DecodeError, fn ->
      Query.get(owned, json_response: true)
    end

    assert_raise Jason.DecodeError, fn ->
      Query.get!(owned, json_response: true)
    end
  end

  test "get and get! preserve the WRONGTYPE reason when reading a set" do
    owned = key("get-contract:wrong-type")
    assert {:ok, "1"} = Query.sadd(owned, "member")

    assert {:error, reason} = Query.get(owned)
    assert "WRONGTYPE " <> _ = reason

    error =
      assert_raise InvalidResponseError, fn ->
        Query.get!(owned)
      end

    assert error.status == :error
    assert error.message == reason
  end

  test "get_range/3 with given key, start and stop " do
    {:ok, "OK"} = Query.set(key("get_range"), "Hello World")

    {:ok, "Hello"} = Query.get_range(key("get_range"), 0, 4)
  end

  test "get_range/3 with given key, start and stop and jsonable" do
    {:ok, "OK"} =
      Query.set(key(%{key: :getrange}), "Hello World", [{:jsonable, true}, {:encode_key, true}])

    {:ok, "Hello"} = Query.get_range(key(%{key: :getrange}), 0, 4, [{:jsonable, true}])
  end

  test "get_range uses zero-based inclusive byte offsets, including negative offsets" do
    owned = key("get_range_utf8_bytes")
    assert Query.set(owned, "aéz") == {:ok, "OK"}

    assert Query.get_range(owned, 0, 1) == {:ok, <<?a, 0xC3>>}
    assert Query.get_range(owned, -2, -1) == {:ok, <<0xA9, ?z>>}
  end

  test "get_range returns an empty binary when the start is past the end" do
    owned = key("get_range_past_end")
    assert Query.set(owned, "a") == {:ok, "OK"}

    assert Query.get_range(owned, 1, 2) == {:ok, ""}
  end

  test "get_range returns an empty binary without creating a missing key" do
    owned = key("get_range_missing")
    assert Query.exists(owned) == {:ok, "0"}

    assert Query.get_range(owned, 0, -1) == {:ok, ""}
    assert Query.exists(owned) == {:ok, "0"}
  end

  test "get_set/2 with given key and value" do
    {:ok, "OK"} = Query.set(key("get_set"), 1)

    {:ok, "1"} = Query.get(key("get_set"))

    {:ok, "1"} = Query.get_set(key("get_set"), 2)

    {:ok, "2"} = Query.get(key("get_set"))
  end

  test "get_set/2 with given key and value and jsonable" do
    {:ok, "OK"} = Query.set(key(%{key: :getset}), 1, [{:jsonable, true}, {:encode_key, true}])

    {:ok, "1"} = Query.get(key(%{key: :getset}), [{:jsonable, true}])

    {:ok, "1"} = Query.get_set(key(%{key: :getset}), 2, [{:jsonable, true}, {:encode_key, true}])

    {:ok, "2"} = Query.get(key(%{key: :getset}), [{:jsonable, true}])
  end

  test "get_set stores the new value even when the old value is undefined" do
    owned = key("get_set_missing")
    assert Query.exists(owned) == {:ok, "0"}

    assert Query.get_set(owned, "new") == {:error, :undefined}
    assert Query.get(owned) == {:ok, "new"}
    assert Query.exists(owned) == {:ok, "1"}
  end

  test "get_set returns an empty old value and stores the replacement" do
    owned = key("get_set_empty")
    assert Query.set(owned, "") == {:ok, "OK"}

    assert Query.get_set(owned, "replacement") == {:ok, ""}
    assert Query.get(owned) == {:ok, "replacement"}
  end

  test "get_range and get_set reject a set without changing its members" do
    owned = key("range_and_get_set_wrongtype")
    assert Query.sadd(owned, "member") == {:ok, "1"}

    assert {:error, "WRONGTYPE " <> _} = Query.get_range(owned, 0, -1)
    assert Query.smembers(owned) == {:ok, ["member"]}

    assert {:error, "WRONGTYPE " <> _} = Query.get_set(owned, "replacement")
    assert Query.smembers(owned) == {:ok, ["member"]}
  end

  test "strlen/1 with given key" do
    {:ok, "OK"} = Query.set(key("strlen"), "Hello")

    {:ok, "5"} = Query.strlen(key("strlen"))
  end

  test "strlen/1 with given key and jsonable" do
    {:ok, "OK"} = Query.set(key(%{key: :strlen}), "Hello", [{:jsonable, true}, {:encode_key, true}])

    {:ok, "5"} = Query.strlen(key(%{key: :strlen}), [{:jsonable, true}])
  end

  test "INCR and DECR start missing counters at zero" do
    assert Query.incr(key("counter-missing-incr")) == {:ok, "1"}
    assert Query.decr(key("counter-missing-decr")) == {:ok, "-1"}
  end

  test "INCRBY and DECRBY apply negative steps to missing counters" do
    assert Query.incr_by(key("counter-negative-incrby"), -3) == {:ok, "-3"}
    assert Query.decr_by(key("counter-negative-decrby"), -3) == {:ok, "3"}
  end

  test "a JSON map counter can be read by its raw encoded key" do
    owned = key(%{"counter" => "json-counter-raw-read"})

    assert Query.incr_by(owned, 5, jsonable: true, encode_key: true) == {:ok, "5"}
    assert Query.decr(owned, jsonable: true) == {:ok, "4"}
    assert Query.get(Jason.encode!(owned)) == {:ok, "4"}
  end

  test "a counter reaches the signed 64-bit maximum and rejects overflow" do
    owned = key("counter-int64-maximum")
    maximum = "9223372036854775807"

    assert Query.set(owned, "9223372036854775805") == {:ok, "OK"}
    assert Query.incr_by(owned, 2) == {:ok, maximum}
    assert Query.incr(owned) == {:error, "increment or decrement would overflow"}
    assert Query.get(owned) == {:ok, maximum}
  end

  test "a counter reaches the signed 64-bit minimum and rejects underflow" do
    owned = key("counter-int64-minimum")
    minimum = "-9223372036854775808"

    assert Query.set(owned, "-9223372036854775806") == {:ok, "OK"}
    assert Query.decr_by(owned, 2) == {:ok, minimum}
    assert Query.decr(owned) == {:error, "increment or decrement would overflow"}
    assert Query.get(owned) == {:ok, minimum}
  end

  test "a counter operation leaves a non-integer string unchanged" do
    owned = key("counter-non-integer")

    assert Query.set(owned, "not an integer") == {:ok, "OK"}
    assert Query.incr(owned) == {:error, "value is not an integer or out of range"}
    assert Query.get(owned) == {:ok, "not an integer"}
  end

  test "a counter operation returns WRONGTYPE and leaves a set unchanged" do
    owned = key("counter-wrongtype-set")

    assert Query.sadd(owned, "member") == {:ok, "1"}
    assert {:error, "WRONGTYPE " <> _} = Query.decr_by(owned, 1)
    assert Query.smembers(owned) == {:ok, ["member"]}
  end

  test "incr/1 with given key" do
    {:ok, "OK"} = Query.set(key("incr"), 1)

    {:ok, "2"} = Query.incr(key("incr"))
  end

  test "incr/1 with given key and jsonable" do
    {:ok, "OK"} = Query.set(key(%{key: :incr}), 1, [{:jsonable, true}, {:encode_key, true}])

    {:ok, "2"} = Query.incr(key(%{key: :incr}), [{:jsonable, true}])
  end

  test "incr_by/2 with given key and value" do
    {:ok, "OK"} = Query.set(key("incr_by"), 1)

    {:ok, "6"} = Query.incr_by(key("incr_by"), 5)
  end

  test "incr_by/2 with given key and value and jsonable" do
    {:ok, "OK"} = Query.set(key(%{key: :incr_by}), 1, [{:jsonable, true}, {:encode_key, true}])

    {:ok, "6"} = Query.incr_by(key(%{key: :incr_by}), 5, [{:jsonable, true}, {:encode_key, true}])
  end

  test "incr_by_float starts a missing key at zero and accepts negative and zero steps" do
    owned = key("incr-by-float-missing-negative-zero")
    assert Query.exists(owned) == {:ok, "0"}

    assert Query.incr_by_float(owned, "1.5") == {:ok, "1.5"}
    assert Query.get(owned) == {:ok, "1.5"}

    assert Query.incr_by_float(owned, "-0.25") == {:ok, "1.25"}
    assert Query.get(owned) == {:ok, "1.25"}

    assert Query.incr_by_float(owned, "0") == {:ok, "1.25"}
    assert Query.get(owned) == {:ok, "1.25"}
  end

  test "incr_by_float updates the existing value at the JSON-encoded map key" do
    owned = key(%{"case" => "incr-by-float-encoded-key"})
    encoded = Jason.encode!(owned)

    assert Query.set(encoded, "1.5") == {:ok, "OK"}

    assert Query.incr_by_float(owned, "-0.25", jsonable: true, encode_key: true) ==
             {:ok, "1.25"}

    assert Query.get(encoded) == {:ok, "1.25"}
  end

  test "incr_by_float rejects an invalid step without changing the stored number" do
    owned = key("incr-by-float-invalid-step")
    assert Query.set(owned, "1.5") == {:ok, "OK"}

    assert Query.incr_by_float(owned, "invalid") == {:error, "value is not a valid float"}
    assert Query.get(owned) == {:ok, "1.5"}
  end

  test "incr_by_float rejects a nonnumeric value without changing it" do
    owned = key("incr-by-float-nonnumeric-value")
    assert Query.set(owned, "raw") == {:ok, "OK"}

    assert Query.incr_by_float(owned, "1.5") == {:error, "value is not a valid float"}
    assert Query.get(owned) == {:ok, "raw"}
  end

  test "incr_by_float returns WRONGTYPE without changing the set" do
    owned = key("incr-by-float-wrongtype-set")
    assert Query.sadd(owned, "member") == {:ok, "1"}

    assert {:error, "WRONGTYPE " <> _} = Query.incr_by_float(owned, "1.5")
    assert Query.smembers(owned) == {:ok, ["member"]}
  end

  test "incr_by_float/2 with given key and value" do
    {:ok, "OK"} = Query.set(key("incr_by_float"), "1.1")

    {:ok, "1.2"} = Query.incr_by_float(key("incr_by_float"), "0.1")
  end

  test "incr_by_float/2 with given key and value and jsonable" do
    {:ok, "OK"} =
      Query.set(key(%{key: :incr_by_float}), "1.1", [{:jsonable, true}, {:encode_key, true}])

    {:ok, "1.2"} =
      Query.incr_by_float(key(%{key: :incr_by_float}), "0.1", [{:jsonable, true}, {:encode_key, true}])
  end

  test "decr/1 with given key" do
    {:ok, "OK"} = Query.set(key("decr"), 1)

    {:ok, "0"} = Query.decr(key("decr"))
  end

  test "decr/1 with given key with jsonable" do
    {:ok, "OK"} = Query.set(key(%{key: :decr}), 1, [{:jsonable, true}, {:encode_key, true}])

    {:ok, "0"} = Query.decr(key(%{key: :decr}), [{:jsonable, true}])
  end

  test "decr_by/2 with given key and decrement value" do
    {:ok, "OK"} = Query.set(key("decr_by"), 2)

    {:ok, "1"} = Query.decr_by(key("decr_by"), 1)
  end

  test "decr_by/2 with given key and decrement value and jsonable" do
    {:ok, "OK"} = Query.set(key(%{key: :decr_by}), 2, [{:jsonable, true}, {:encode_key, true}])

    {:ok, "1"} = Query.decr_by(key(%{key: :decr_by}), 1, [{:jsonable, true}, {:encode_key, true}])
  end

  test "mget/2 is list with given keys" do
    {:ok, "OK"} = Query.set(key("test:3"), "test3value")
    {:ok, "OK"} = Query.set(key("test:4"), "test4value")

    mget = Query.mget([key("test:3"), key("test:4")])

    assert {:ok, ["test3value", "test4value"]} = mget
  end

  test "mget and mget_json preserve positions and duplicates for mixed values" do
    raw_empty = key("mget-contract-raw-empty")
    json_empty = key("mget-contract-json-empty")
    json_null = key("mget-contract-json-null")
    missing = key("mget-contract-missing")
    set_key = key("mget-contract-set")

    assert Query.set(raw_empty, "") == {:ok, "OK"}
    assert Query.set(json_empty, ~s("")) == {:ok, "OK"}
    assert Query.set(json_null, "null") == {:ok, "OK"}
    assert Query.sadd(set_key, "member") == {:ok, "1"}

    keys = [json_empty, missing, raw_empty, json_null, set_key, raw_empty, json_empty, missing]

    assert Query.mget(keys) ==
             {:ok, [~s(""), :undefined, "", "null", :undefined, "", ~s(""), :undefined]}

    assert Query.mget_json(keys) ==
             {:ok,
              [
                {:ok, ""},
                {:error, :undefined},
                {:error, :invalid_json},
                {:ok, nil},
                {:error, :undefined},
                {:error, :invalid_json},
                {:ok, ""},
                {:error, :undefined}
              ]}

    assert Query.get(raw_empty) == {:ok, ""}
    assert Query.get(json_empty) == {:ok, ~s("")}
    assert Query.get(json_null) == {:ok, "null"}
    assert Query.exists(missing) == {:ok, "0"}
    assert Query.smembers(set_key) == {:ok, ["member"]}
  end

  test "mget_json/1 keeps result slots for missing, invalid, null and repeated keys" do
    valid = key("mget-json:valid")
    missing = key("mget-json:missing")
    invalid = key("mget-json:invalid")
    null = key("mget-json:null")
    list = key("mget-json:list")
    last = key("mget-json:last")

    assert {:ok, "OK"} = Query.set(valid, ~s({"answer":42}))
    assert {:ok, "OK"} = Query.set(invalid, "[")
    assert {:ok, "OK"} = Query.set(null, "null")
    assert {:ok, "1"} = Query.rpush(list, ["preserved"])
    assert {:ok, "OK"} = Query.set(last, "false")

    assert Query.mget_json([valid, missing, invalid, null, list, valid, last]) ==
             {:ok,
              [
                {:ok, %{"answer" => 42}},
                {:error, :undefined},
                {:error, :invalid_json},
                {:ok, nil},
                {:error, :undefined},
                {:ok, %{"answer" => 42}},
                {:ok, false}
              ]}

    assert {:ok, ~s({"answer":42})} = Query.get(valid)
    assert {:error, :undefined} = Query.get(missing)
    assert {:ok, "["} = Query.get(invalid)
    assert {:ok, "null"} = Query.get(null)
    assert {:ok, ["preserved"]} = Query.lrange(list, 0, -1)
    assert {:ok, "false"} = Query.get(last)
  end

  test "mget_json/2 preserves map key encoding and decodes once with response options" do
    mapped = key(%{key: :mget_json})
    literal = key("mget-json:quoted-number")
    encoded_key = Util.to_jstring(mapped)

    assert {:ok, "OK"} = Query.set(mapped, %{value: "123"}, jsonable: true, encode_key: true)
    assert {:ok, "OK"} = Query.set(literal, ~s("123"))
    assert {:ok, ~s({"value":"123"})} = Query.get(encoded_key)
    assert {:ok, ~s("123")} = Query.get(literal)

    assert Query.mget_json([literal, mapped, literal],
             jsonable: true,
             json_response: true,
             json_response_opts: [keys: :atoms!]
           ) == {:ok, [{:ok, "123"}, {:ok, %{value: "123"}}, {:ok, "123"}]}
  end

  test "mget_json/1 returns an empty result for no keys" do
    assert Query.mget_json([]) == {:ok, []}
  end

  test "legacy mget retains raw slots and still raises on missing or invalid JSON" do
    valid = key("mget-legacy:valid")
    missing = key("mget-legacy:missing")
    invalid = key("mget-legacy:invalid")
    assert {:ok, "OK"} = Query.set(valid, "null")
    assert {:ok, "OK"} = Query.set(invalid, "[")

    assert Query.mget([valid, missing, invalid, valid]) ==
             {:ok, ["null", :undefined, "[", "null"]}

    assert Query.mget([valid], json_response: true) == {:ok, [nil]}
    assert {:error, message} = Query.mget([])
    assert is_binary(message) and byte_size(message) > 0

    assert_raise ArgumentError, fn ->
      Query.mget([valid, missing], json_response: true)
    end

    assert_raise DecodeError, fn ->
      Query.mget([invalid, valid], json_response: true)
    end

    assert {:ok, "null"} = Query.get(valid)
    assert {:error, :undefined} = Query.get(missing)
    assert {:ok, "["} = Query.get(invalid)
  end

  test "mset/1 with given keys and values" do
    mset = Query.mset([key("test:5"), "test5value", key("test:6"), "test6value"])

    assert {:ok, "OK"} = mset
  end

  test "mset_nx/1 with given keys and values" do
    {:ok, "1"} = Query.mset_nx([key("msetnx:2"), "value", key("msetnx:3"), "value"])
  end

  test "mset_nx/1 with given keys and values and jsonable" do
    {:ok, "1"} =
      Query.mset_nx(
        [key(%{key: :msetnx1}), %{value: 1}, key(%{key: :msetnx2}), %{value: 1}],
        [{:jsonable, true}]
      )
  end

  test "MSET overwrites an existing key and creates a new key without changing value bytes" do
    owned = key("mset-overwrite-existing")
    fresh = key("mset-create-fresh")
    raw_value = <<0, 255, 13, 10>>

    assert Query.set(owned, "old") == {:ok, "OK"}
    assert Query.exists(fresh) == {:ok, "0"}

    assert Query.mset([owned, "replacement", fresh, raw_value]) == {:ok, "OK"}
    assert Query.get(owned) == {:ok, "replacement"}
    assert Query.get(fresh) == {:ok, raw_value}
  end

  test "MSETNX writes every pair when all keys are missing" do
    first = key("msetnx-missing-first")
    last = key("msetnx-missing-last")

    assert Query.exists(first) == {:ok, "0"}
    assert Query.exists(last) == {:ok, "0"}

    assert Query.mset_nx([first, "first value", last, "last value"]) == {:ok, "1"}
    assert Query.get(first) == {:ok, "first value"}
    assert Query.get(last) == {:ok, "last value"}
  end

  test "MSETNX leaves both neighbors missing when the middle key exists" do
    first = key("msetnx-conflict-first")
    owned = key("msetnx-conflict-middle")
    last = key("msetnx-conflict-last")

    assert Query.set(owned, "old") == {:ok, "OK"}

    pairs = [first, "first candidate", owned, "middle candidate", last, "last candidate"]
    assert Query.mset_nx(pairs) == {:ok, "0"}

    assert Query.get(first) == {:error, :undefined}
    assert Query.get(owned) == {:ok, "old"}
    assert Query.get(last) == {:error, :undefined}
  end

  test "MSETNX with jsonable stores maps as JSON and preserves binary bytes" do
    owned = key(%{})
    binary_key = key("msetnx-jsonable-binary")
    map_value = %{"value" => "json payload"}
    binary_value = <<255, 0, 13, 10>>

    pairs = [owned, map_value, binary_key, binary_value]
    assert Query.mset_nx(pairs, jsonable: true) == {:ok, "1"}

    assert Query.get(Jason.encode!(owned)) == {:ok, Jason.encode!(map_value)}
    assert Query.get(binary_key) == {:ok, binary_value}
  end

  test "del/1 with given key" do
    {:ok, "OK"} = Query.set(key("test:7"), "test7value")

    del = Query.del(key("test:7"))

    assert {:ok, "1"} = del
  end

  test "del/1 with given key and jsonable" do
    {:ok, "OK"} = Query.set(key(%{key: :del7}), "test7value", [{:jsonable, true}, {:encode_key, true}])

    del = Query.del(key(%{key: :del7}), [{:jsonable, true}])

    assert {:ok, "1"} = del
  end

  test "del/1 with given keys" do
    {:ok, "OK"} = Query.mset([key("test:8"), "test8value", key("test:9"), "test9value"])

    del = Query.del([key("test:8"), key("test:9")])

    assert {:ok, "2"} = del
  end

  test "standalone DEL returns zero for a missing key and for a second deletion" do
    owned = key("del-single:target")
    missing = key("del-single:missing")

    assert {:ok, "0"} = Query.del(missing)
    assert {:error, :undefined} = Query.get(missing)
    assert {:ok, "OK"} = Query.set(owned, "single payload")
    assert {:ok, "single payload"} = Query.get(owned)

    assert {:ok, "1"} = Query.del(owned)
    assert {:error, :undefined} = Query.get(owned)
    assert {:ok, "0"} = Query.del(owned)
  end

  test "standalone DEL counts distinct existing keys in an explicit list" do
    first = key("del-list:first")
    second = key("del-list:second")
    missing = key("del-list:missing")
    control = key("del-list:control")

    assert {:ok, "OK"} = Query.set(first, "first payload")
    assert {:ok, "OK"} = Query.set(second, "second payload")
    assert {:ok, "OK"} = Query.set(control, "control payload")
    assert {:ok, "first payload"} = Query.get(first)
    assert {:ok, "second payload"} = Query.get(second)
    assert {:error, :undefined} = Query.get(missing)

    keys = [first, missing, second, first]
    assert {:ok, "2"} = Query.del(keys)
    assert {:error, :undefined} = Query.get(first)
    assert {:error, :undefined} = Query.get(second)
    assert {:error, :undefined} = Query.get(missing)
    assert {:ok, "0"} = Query.del(keys)
    assert {:ok, "control payload"} = Query.get(control)
  end

  test "standalone DEL with jsonable encodes map keys and preserves raw binary keys" do
    mapped = key(%{key: :del_mixed})
    encoded = Jason.encode!(mapped)
    raw = key("del-mixed:raw:" <> <<255, 0, 128>>)
    missing = key("del-mixed:missing")
    control = key("del-mixed:control")
    raw_value = <<128, 10, 0, 255>>

    assert {:ok, "OK"} =
             Query.set(mapped, %{"value" => "map payload"}, jsonable: true, encode_key: true)
    assert {:ok, "OK"} = Query.set(raw, raw_value)
    assert {:ok, "OK"} = Query.set(control, "untouched payload")
    assert {:ok, ~s({"value":"map payload"})} = Query.get(encoded)
    assert {:ok, ^raw_value} = Query.get(raw)
    assert {:error, :undefined} = Query.get(missing)

    keys = [raw, mapped, missing, mapped]
    assert {:ok, "2"} = Query.del(keys, jsonable: true)
    assert {:error, :undefined} = Query.get(encoded)
    assert {:error, :undefined} = Query.get(raw)
    assert {:error, :undefined} = Query.get(missing)
    assert {:ok, "0"} = Query.del(keys, jsonable: true)
    assert {:ok, "untouched payload"} = Query.get(control)
  end

  test "reads repeated members and trims only the selected list using negative bounds" do
    owned = key("list-trim")
    control = key("list-trim-control")
    assert {:ok, "5"} = Query.rpush(owned, ["a", "b", "a", "c", "d"])
    assert {:ok, "2"} = Query.rpush(control, ["a", "control"])

    assert {:ok, "5"} = Query.llen(owned)
    assert {:ok, "d"} = Query.lindex(owned, -1)
    assert {:error, :undefined} = Query.lindex(owned, -6)
    assert {:ok, "0"} = Query.lpos(owned, "a")
    assert {:error, :undefined} = Query.lpos(owned, "absent")

    assert {:ok, "OK"} = Query.ltrim(owned, 1, -2)
    assert {:ok, ["b", "a", "c"]} = Query.lrange(owned, 0, -1)
    assert {:ok, "3"} = Query.command("LLEN", owned)
    assert {:ok, "1"} = Query.lpos(owned, "a")
    assert {:ok, ["a", "control"]} = Query.lrange(control, 0, -1)
  end

  test "pops from each end in order and distinguishes zero count from a missing list" do
    owned = key("list-pop")
    control = key("list-pop-control")
    assert {:ok, "8"} = Query.rpush(owned, ["a", "b", "a", "c", "d", "e", "f", "g"])
    assert {:ok, "1"} = Query.rpush(control, ["control"])

    assert {:ok, []} = Query.lpop(owned, 0)
    assert {:ok, []} = Query.rpop(owned, 0)
    assert {:ok, "a"} = Query.lpop(owned)
    assert {:ok, "g"} = Query.rpop(owned)
    assert {:ok, ["b", "a"]} = Query.lpop(owned, 2)
    assert {:ok, ["f", "e"]} = Query.rpop(owned, 2)
    assert {:ok, ["c", "d"]} = Query.lrange(owned, 0, -1)
    assert {:ok, ["d", "c"]} = Query.rpop(owned, 10)

    assert {:error, :undefined} = Query.lpop(owned)
    assert {:error, :undefined} = Query.rpop(owned)
    assert {:error, :undefined} = Query.lpop(owned, 2)
    assert {:error, :undefined} = Query.rpop(owned, 2)
    assert {:ok, "0"} = Query.command("LLEN", owned)
    assert {:ok, ["control"]} = Query.lrange(control, 0, -1)
  end

  test "inserts around the first matching pivot and distinguishes absent pivots and lists" do
    owned = key("list-insert")
    missing = key("list-insert-missing")
    assert {:ok, "4"} = Query.rpush(owned, ["a", "p", "p", "z"])

    assert {:ok, "5"} = Query.linsert(owned, :before, "p", "left")
    assert {:ok, "6"} = Query.linsert(owned, :after, "p", "right")
    assert {:ok, "-1"} = Query.linsert(owned, :after, "absent", "unused")
    assert {:ok, ["a", "left", "p", "right", "p", "z"]} = Query.lrange(owned, 0, -1)

    assert {:ok, "0"} = Query.linsert(missing, :before, "p", "unused")
    assert {:ok, "OK"} = Query.ltrim(missing, 0, -1)
    assert {:ok, "0"} = Query.llen(missing)
    assert {:error, :undefined} = Query.lindex(missing, 0)
    assert {:error, :undefined} = Query.lpos(missing, "p")
    assert {:ok, []} = Query.lrange(missing, 0, -1)
  end

  test "addresses JSON list keys and members without changing raw binary bytes" do
    owned = key(%{"id" => "list-json"})
    physical = Jason.encode!(owned)
    raw_key = key(<<"list-raw", 0, 255>>)
    raw = <<"member", 0, 255>>
    pivot = %{"pivot" => 1}
    member = %{"member" => 2}
    pivot_bytes = Jason.encode!(pivot)
    member_bytes = Jason.encode!(member)
    opts = [jsonable: true, encode_key: true]

    assert {:ok, "2"} = Query.rpush(physical, [raw, pivot_bytes])
    assert {:ok, "1"} = Query.rpush(raw_key, [raw])
    assert {:ok, "1"} = Query.lpos(owned, pivot, opts)
    assert {:ok, "0"} = Query.lpos(owned, raw, opts)
    assert {:ok, "3"} = Query.linsert(owned, :after, pivot, member, opts)
    assert {:ok, [^raw, ^pivot_bytes, ^member_bytes]} = Query.lrange(physical, 0, -1)

    assert {:ok, "2"} = Query.linsert(raw_key, :before, raw, member, opts)
    assert {:ok, [^member_bytes, ^raw]} = Query.lrange(raw_key, 0, -1)
  end

  test "lpush/2 with given key and values" do
    lpush = Query.lpush(key("list:1"), ["value1", "value2"])

    {:ok, "2"} = lpush
  end

  test "lpush/2 with given key and values and jsonable" do
    lpush =
      Query.lpush(key(%{key: :list1}), [%{value: 1}, %{value: 2}], [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "2"} = lpush
  end

  test "lpush/2 with given key and value" do
    lpush = Query.lpush(key("list:2"), "value1")

    {:ok, "1"} = lpush
  end

  test "lpush/2 with given key and value and jsonable" do
    lpush = Query.lpush(key(%{key: :list2}), "value2", [{:jsonable, true}, {:encode_key, true}])

    {:ok, "1"} = lpush
  end

  test "rpush/2 with given key and values" do
    rpush = Query.rpush(key("list:4"), ["value1", "value2"])

    {:ok, "2"} = rpush
  end

  test "rpush/2 with given key and value" do
    rpush = Query.rpush(key("list:5"), "value2")

    {:ok, "1"} = rpush
  end

  test "lrange/3 with given key and start,stop index" do
    lpush = Query.lpush(key("list:7"), ["value1", "value2", "value3"])

    {:ok, "3"} = lpush

    lrange = Query.lrange(key("list:7"), 0, 1)

    assert {:ok, ["value3", "value2"]} = lrange
  end

  test "lrange/3 with given key and start,stop index and json response" do
    lpush = Query.lpush(key("list:7"), [%{value: 1}, %{value: 2}, %{value: 3}], [{:jsonable, true}])

    {:ok, "3"} = lpush

    lrange =
      Query.lrange(key("list:7"), 0, 1, [
        {:json_response, true},
        {:json_response_opts, [{:keys, :atoms!}]}
      ])

    assert {:ok, [%{value: 3}, %{value: 2}]} = lrange
  end

  test "lset/3 with given key and index and value" do
    lpush = Query.lpush(key("list:8"), ["value1", "value2", "value3"])

    {:ok, "3"} = lpush

    lset = Query.lset(key("list:8"), 0, "value4")

    assert {:ok, "OK"} = lset

    lrange = Query.lrange(key("list:8"), 0, 1)

    assert {:ok, ["value4", "value2"]} = lrange
  end

  test "lrem/3 with given key and value count and value" do
    lpush = Query.lpush(key("list:9"), ["value1", "value2", "value3"])

    assert {:ok, "3"} = lpush

    lrem = Query.lrem(key("list:9"), 1, "value3")

    assert {:ok, "1"} = lrem

    lrange = Query.lrange(key("list:9"), 0, 1)

    assert {:ok, ["value2", "value1"]} = lrange
  end

  test "lrem/3 with given key and value count and value and jsonable" do
    lpush =
      Query.lpush(key(%{key: :list9}), ["value1", "value2", "value3"], [
        {:jsonable, true},
        {:encode_key, true}
      ])

    assert {:ok, "3"} = lpush

    lrem = Query.lrem(key(%{key: :list9}), 1, "value3", [{:jsonable, true}, {:encode_key, true}])

    assert {:ok, "1"} = lrem

    lrange = Query.lrange(key(%{key: :list9}), 0, 1, [{:jsonable, true}, {:encode_key, true}])

    assert {:ok, ["value2", "value1"]} = lrange
  end

  test "reads updated hash values and preserves HMGET order, duplicates, and missing slots" do
    owned = key("hash-read")
    control = key("hash-read-control")
    assert {:ok, "1"} = Query.hset(control, "a", "control")
    assert {:ok, "1"} = Query.hset(owned, "a", "old")
    assert {:ok, "0"} = Query.hset(owned, "a", "new")
    assert {:ok, "1"} = Query.hset(owned, "b", "other")

    assert {:ok, "new"} = Query.hget(owned, "a")

    assert {:ok, ["other", :undefined, "new", "other"]} =
             Query.hmget(owned, ["b", "absent", "a", "b"])

    assert {:ok, "1"} = Query.hexists(owned, "a")
    assert {:ok, "0"} = Query.hexists(owned, "absent")
    assert {:ok, "2"} = Query.hlen(owned)
    assert {:ok, "2"} = Query.command("HLEN", owned)

    assert {:ok, pairs} = Query.hgetall(owned)
    assert Enum.sort(Enum.chunk_every(pairs, 2)) == [["a", "new"], ["b", "other"]]
    assert {:ok, fields} = Query.hkeys(owned)
    assert Enum.sort(fields) == ["a", "b"]
    assert {:ok, values} = Query.hvals(owned)
    assert Enum.sort(values) == ["new", "other"]
    assert {:ok, ["a", "control"]} = Query.command("HGETALL", control)
  end

  test "sets a field only once and deletes single or multiple fields from the selected hash" do
    owned = key("hash-delete")
    control = key("hash-delete-control")
    assert {:ok, "1"} = Query.hset(control, "b", "control")
    assert {:ok, "1"} = Query.hsetnx(owned, "a", "original")
    assert {:ok, "0"} = Query.hsetnx(owned, "a", "replacement")
    assert {:ok, "original"} = Query.hget(owned, "a")
    assert {:ok, "1"} = Query.hset(owned, "b", "second")
    assert {:ok, "1"} = Query.hset(owned, "c", "keep")

    assert {:ok, "1"} = Query.hdel(owned, "a")
    assert {:error, :undefined} = Query.hget(owned, "a")
    assert {:ok, "1"} = Query.hdel(owned, ["b", "absent", "b"])
    assert {:ok, "0"} = Query.hdel(owned, ["a", "b"])
    assert {:ok, ["c", "keep"]} = Query.command("HGETALL", owned)
    assert {:ok, ["b", "control"]} = Query.command("HGETALL", control)
  end

  test "increments integer and decimal fields without changing other fields" do
    owned = key("hash-increment")
    assert {:ok, "1"} = Query.hset(owned, "keep", "v")

    assert {:ok, "10"} = Query.hincrby(owned, "integer", 10)
    assert {:ok, "7"} = Query.hincrby(owned, "integer", -3)
    assert {:ok, "1.25"} = Query.hincrbyfloat(owned, "decimal", "1.25")
    assert {:ok, "0.75"} = Query.hincrbyfloat(owned, "decimal", "-0.5")

    assert {:ok, pairs} = Query.command("HGETALL", owned)

    assert Enum.sort(Enum.chunk_every(pairs, 2)) ==
             [["decimal", "0.75"], ["integer", "7"], ["keep", "v"]]
  end

  test "returns flat hash scan pages and follows the cursor to completion" do
    owned = key("hash-scan")
    assert {:ok, "1"} = Query.hset(owned, "scan:a", "one")
    assert {:ok, "1"} = Query.hset(owned, "scan:b", "two")
    assert {:ok, "1"} = Query.hset(owned, "skip:c", "three")

    result =
      Enum.reduce_while(1..32, {"0", []}, fn _, {cursor, seen} ->
        assert {:ok, [next, flat]} =
                 Query.hscan(owned, [cursor, "MATCH", "scan:*", "COUNT", "16"])

        assert is_binary(next)
        assert is_list(flat)
        assert rem(length(flat), 2) == 0

        pairs = Enum.chunk_every(flat, 2) ++ seen
        if next == "0", do: {:halt, {:done, pairs}}, else: {:cont, {next, pairs}}
      end)

    assert {:done, pairs} = result
    assert Enum.sort(Enum.uniq(pairs)) == [["scan:a", "one"], ["scan:b", "two"]]
  end

  test "distinguishes a missing hash field from empty collection replies" do
    owned = key("hash-missing")
    assert {:error, :undefined} = Query.hget(owned, "a")
    assert {:ok, [:undefined, :undefined]} = Query.hmget(owned, ["a", "a"])
    assert {:ok, []} = Query.hgetall(owned)
    assert {:ok, []} = Query.hkeys(owned)
    assert {:ok, []} = Query.hvals(owned)
    assert {:ok, "0"} = Query.hexists(owned, "a")
    assert {:ok, "0"} = Query.hlen(owned)
    assert {:ok, "0"} = Query.hdel(owned, "a")
    assert {:ok, ["0", []]} = Query.hscan(owned, ["0"])
    assert {:ok, "0"} = Query.command("HLEN", owned)
  end

  test "stores JSON hash arguments at their encoded bytes and preserves raw binary bytes" do
    owned = key(%{"id" => "hash-json"})
    physical = Jason.encode!(owned)
    raw_key = key(<<"hash-raw", 0, 255>>)
    field = %{"field" => 1}
    value = %{"value" => 2}
    field_bytes = Jason.encode!(field)
    value_bytes = Jason.encode!(value)
    raw_field = <<"field", 0, 255>>
    raw_value = <<"value", 255, 0>>
    opts = [jsonable: true, encode_key: true]

    assert {:ok, "1"} = Query.hset(owned, field, value, opts)
    assert {:ok, [^field_bytes, ^value_bytes]} = Query.command("HGETALL", physical)
    assert {:ok, ^value_bytes} = Query.hget(owned, field, opts)

    assert {:ok, "1"} = Query.hset(raw_key, raw_field, raw_value, opts)
    assert {:ok, [^raw_field, ^raw_value]} = Query.command("HGETALL", raw_key)
    assert {:ok, ^raw_value} = Query.hget(raw_key, raw_field, opts)
  end

  test "sadd/2 with given key and value" do
    assert {:ok, "1"} == Query.sadd(key("key:1"), ["value1"])
  end

  test "sadd/2 with given key and value and jsonable" do
    assert {:ok, "1"} ==
             Query.sadd(key(%{key: :sadd}), ["value1"], [{:jsonable, true}, {:encode_key, true}])
  end

  test "sadd/2 with given key and value and jsonable and custom struct" do
    struct = %Rediscl.QueryTestStruct{
      key: 1,
      value: "value"
    }

    assert {:ok, "1"} ==
             Query.sadd(key(%{key: :sadd}), [struct], [{:jsonable, true}, {:encode_key, true}])
  end

  test "scard/1 with given key" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])

    assert {:ok, "2"} == Query.scard(key("key:1"))
  end

  test "scard/1 with given key wit and jsonable" do
    {:ok, "2"} =
      Query.sadd(key(%{key: :scard}), ["value1", "value2"], [{:jsonable, true}, {:encode_key, true}])

    assert {:ok, "2"} ==
             Query.scard(key(%{key: :scard}), [{:jsonable, true}])
  end

  test "SADD, SMEMBERS and SCARD address the same map key as its JSON binary" do
    owned = key(%{})
    json_key = Jason.encode!(owned)
    opts = [jsonable: true, encode_key: true]
    members = ["map-alpha", "map-beta"]

    assert Query.sadd(owned, members, opts) == {:ok, "2"}

    for read_opts <- [[jsonable: true], [jsonable: true, encode_key: false], opts] do
      assert {:ok, actual} = Query.smembers(owned, read_opts)
      assert Enum.sort(actual) == members
      assert Query.scard(owned, read_opts) == {:ok, "2"}
    end

    assert {:ok, actual} = Query.smembers(json_key)
    assert Enum.sort(actual) == members
    assert Query.scard(json_key) == {:ok, "2"}
  end

  test "SADD, SMEMBERS and SCARD preserve the raw binary key with both JSON key options" do
    owned = key("set-json-contract:raw:" <> <<255, 0, 128>>)
    opts = [jsonable: true, encode_key: true]
    members = ["raw-alpha", "raw-beta", "raw-gamma"]

    assert Query.sadd(owned, members, opts) == {:ok, "3"}

    for read_opts <- [opts, []] do
      assert {:ok, actual} = Query.smembers(owned, read_opts)
      assert Enum.sort(actual) == members
      assert Query.scard(owned, read_opts) == {:ok, "3"}
    end
  end

  test "direct set operations preserve input sets, SDIFF order and repeated keys" do
    a = key("set-operations:a")
    b = key("set-operations:b")
    assert {:ok, "2"} = Query.sadd(a, ["a", "shared"])
    assert {:ok, "2"} = Query.sadd(b, ["b", "shared"])

    assert {:ok, ["a"]} = Query.sdiff([a, b])
    assert {:ok, ["b"]} = Query.sdiff([b, a])
    assert {:ok, []} = Query.sdiff([a, a])
    assert {:ok, ["shared"]} = Query.sinter([a, b])
    assert {:ok, union} = Query.sunion([a, b])
    assert Enum.sort(union) == ["a", "b", "shared"]

    assert {:ok, a_members} = Query.smembers(a)
    assert Enum.sort(a_members) == ["a", "shared"]
    assert {:ok, b_members} = Query.smembers(b)
    assert Enum.sort(b_members) == ["b", "shared"]
  end

  test "direct set operations treat absent keys as empty without creating them" do
    present = key("set-operations:present")
    missing = key("set-operations:missing")
    assert {:ok, "2"} = Query.sadd(present, ["a", "shared"])
    assert {:ok, "0"} = Query.exists(missing)

    assert {:ok, []} = Query.sdiff([missing, present])
    assert {:ok, difference} = Query.sdiff([present, missing])
    assert Enum.sort(difference) == ["a", "shared"]
    assert {:ok, []} = Query.sinter([present, missing])
    assert {:ok, union} = Query.sunion([missing, present])
    assert Enum.sort(union) == ["a", "shared"]
    assert {:ok, []} = Query.sunion([missing])

    assert {:ok, members} = Query.smembers(present)
    assert Enum.sort(members) == ["a", "shared"]
    assert {:ok, "0"} = Query.exists(missing)
  end

  test "direct set operations retain WRONGTYPE with a populated set and a string" do
    set = key("set-operations:set")
    string = key("set-operations:string")
    assert {:ok, "2"} = Query.sadd(set, ["a", "shared"])
    assert {:ok, "OK"} = Query.set(string, "not-a-set")

    for keys <- [[set, string], [string, set]] do
      assert {:error, "WRONGTYPE " <> _} = Query.sdiff(keys)
      assert {:error, "WRONGTYPE " <> _} = Query.sinter(keys)
      assert {:error, "WRONGTYPE " <> _} = Query.sunion(keys)
    end

    assert {:ok, members} = Query.smembers(set)
    assert Enum.sort(members) == ["a", "shared"]
    assert {:ok, "not-a-set"} = Query.get(string)
  end

  test "direct set stores replace destinations and preserve input sets and SDIFFSTORE order" do
    a = key("set-store:a")
    b = key("set-store:b")
    difference = key("set-store:difference")
    reverse = key("set-store:reverse")
    intersection = key("set-store:intersection")
    union = key("set-store:union")
    assert {:ok, "2"} = Query.sadd(a, ["a", "shared"])
    assert {:ok, "2"} = Query.sadd(b, ["b", "shared"])

    for destination <- [difference, reverse, intersection, union] do
      assert {:ok, "1"} = Query.sadd(destination, ["old"])
    end

    assert {:ok, "1"} = Query.sdiffstore(difference, [a, b])
    assert {:ok, ["a"]} = Query.smembers(difference)
    assert {:ok, "1"} = Query.sdiffstore(reverse, [b, a])
    assert {:ok, ["b"]} = Query.smembers(reverse)
    assert {:ok, "1"} = Query.sinterstore(intersection, [a, b])
    assert {:ok, ["shared"]} = Query.smembers(intersection)
    assert {:ok, "3"} = Query.sunionstore(union, [a, b])
    assert {:ok, members} = Query.smembers(union)
    assert Enum.sort(members) == ["a", "b", "shared"]

    assert {:ok, a_members} = Query.smembers(a)
    assert Enum.sort(a_members) == ["a", "shared"]
    assert {:ok, b_members} = Query.smembers(b)
    assert Enum.sort(b_members) == ["b", "shared"]
  end

  test "direct set stores remove prefilled destinations when the result is empty" do
    present = key("set-store:present")
    missing = key("set-store:missing")
    difference = key("set-store:difference")
    intersection = key("set-store:intersection")
    union = key("set-store:union")
    assert {:ok, "2"} = Query.sadd(present, ["a", "shared"])
    assert {:ok, "0"} = Query.exists(missing)

    for destination <- [difference, intersection, union] do
      assert {:ok, "1"} = Query.sadd(destination, ["old"])
    end

    assert {:ok, "0"} = Query.sdiffstore(difference, [present, present])
    assert {:ok, "0"} = Query.exists(difference)
    assert {:ok, "0"} = Query.sinterstore(intersection, [present, missing])
    assert {:ok, "0"} = Query.exists(intersection)
    assert {:ok, "0"} = Query.sunionstore(union, [missing])
    assert {:ok, "0"} = Query.exists(union)

    assert {:ok, members} = Query.smembers(present)
    assert Enum.sort(members) == ["a", "shared"]
    assert {:ok, "0"} = Query.exists(missing)
  end

  test "direct set stores retain WRONGTYPE and preserve prefilled destinations" do
    set = key("set-store:set")
    string = key("set-store:string")
    difference = key("set-store:difference")
    intersection = key("set-store:intersection")
    union = key("set-store:union")
    assert {:ok, "2"} = Query.sadd(set, ["a", "shared"])
    assert {:ok, "OK"} = Query.set(string, "not-a-set")

    for destination <- [difference, intersection, union] do
      assert {:ok, "2"} = Query.sadd(destination, ["old-a", "old-b"])
    end

    for keys <- [[set, string], [string, set]] do
      assert {:error, "WRONGTYPE " <> _} = Query.sdiffstore(difference, keys)
      assert {:ok, difference_members} = Query.smembers(difference)
      assert Enum.sort(difference_members) == ["old-a", "old-b"]

      assert {:error, "WRONGTYPE " <> _} = Query.sinterstore(intersection, keys)
      assert {:ok, intersection_members} = Query.smembers(intersection)
      assert Enum.sort(intersection_members) == ["old-a", "old-b"]

      assert {:error, "WRONGTYPE " <> _} = Query.sunionstore(union, keys)
      assert {:ok, union_members} = Query.smembers(union)
      assert Enum.sort(union_members) == ["old-a", "old-b"]
    end

    assert {:ok, members} = Query.smembers(set)
    assert Enum.sort(members) == ["a", "shared"]
    assert {:ok, "not-a-set"} = Query.get(string)
  end

  test "sdiff/1 with given keys" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])
    {:ok, "1"} = Query.sadd(key("key:2"), ["value1"])

    sdiff = Query.sdiff([key("key:1"), key("key:2")])

    assert {:ok, ["value2"]} == sdiff
  end

  test "sdiff/1 with given keys and jsonable" do
    {:ok, "2"} =
      Query.sadd(key(%{key: 1}), ["value1", "value2"], [{:jsonable, true}, {:encode_key, true}])

    {:ok, "1"} = Query.sadd(key("key:2"), ["value1"])

    sdiff =
      Query.sdiff(
        [key(%{key: 1}), key("key:2")],
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, ["value2"]} == sdiff
  end

  test "sdiffstore/2 with given keys" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])
    {:ok, "1"} = Query.sadd(key("key:2"), ["value1"])

    {:ok, "1"} = Query.sdiffstore(key("key:3"), [key("key:1"), key("key:2")])

    assert {:ok, ["value2"]} == Query.smembers(key("key:3"))
  end

  test "sdiffstore/2 with given keys and jsonable" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])
    {:ok, "1"} = Query.sadd(key("key:2"), ["value1"])

    {:ok, "1"} =
      Query.sdiffstore(key(%{key: :sdiffstore}), [key("key:1"), key("key:2")], [
        {:jsonable, true},
        {:encode_key, true}
      ])

    assert {:ok, ["value2"]} ==
             Query.smembers(key(%{key: :sdiffstore}), [{:jsonable, true}])
  end

  test "sinter/1 with given keys" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])
    {:ok, "1"} = Query.sadd(key("key:2"), ["value1"])

    sinter = Query.sinter([key("key:1"), key("key:2")])

    assert {:ok, ["value1"]} == sinter
  end

  test "sinter/1 with given keys and jsonable" do
    {:ok, "2"} =
      Query.sadd(key(%{key: 1}), ["value1", "value2"], [{:jsonable, true}, {:encode_key, true}])

    {:ok, "1"} = Query.sadd(key("key:2"), ["value1"])

    sinter =
      Query.sinter(
        [key(%{key: 1}), key("key:2")],
        [{:jsonable, true}]
      )

    assert {:ok, ["value1"]} == sinter
  end

  test "sinterstore/2 with given keys" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])
    {:ok, "1"} = Query.sadd(key("key:2"), ["value1"])

    {:ok, "1"} = Query.sinterstore(key("key:3"), [key("key:1"), key("key:2")])

    assert {:ok, ["value1"]} == Query.smembers(key("key:3"))
  end

  test "sinterstore/2 with given keys and jsonable" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])
    {:ok, "1"} = Query.sadd(key("key:2"), ["value1"])

    {:ok, "1"} =
      Query.sinterstore(key(%{key: :sinterstore}), [key("key:1"), key("key:2")], [
        {:jsonable, true},
        {:encode_key, true}
      ])

    assert {:ok, ["value1"]} ==
             Query.smembers(key(%{key: :sinterstore}), [{:jsonable, true}])
  end

  test "sismember/2 with given key and value" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])

    assert {:ok, "1"} == Query.sismember(key("key:1"), "value1")
  end

  test "sismember/2 with given key and value and jsonable" do
    {:ok, "2"} =
      Query.sadd(key(%{key: :sismember}), ["value1", "value2"], [
        {:jsonable, true},
        {:encode_key, true}
      ])

    assert {:ok, "1"} ==
             Query.sismember(key(%{key: :sismember}), "value1", [
               {:jsonable, true},
               {:encode_key, true}
             ])
  end

  test "standalone SISMEMBER reports exact membership for distinct sets and a missing key" do
    left = key("sismember:left")
    right = key("sismember:right")
    missing = key("sismember:missing")
    left_members = ["left-only", "shared"]
    right_members = ["right-only", "shared"]

    assert Query.sadd(left, left_members) == {:ok, "2"}
    assert Query.sadd(right, right_members) == {:ok, "2"}

    assert Query.sismember(left, "left-only") == {:ok, "1"}
    assert Query.sismember(right, "left-only") == {:ok, "0"}
    assert Query.sismember(right, "right-only") == {:ok, "1"}
    assert Query.sismember(left, "right-only") == {:ok, "0"}
    assert Query.sismember(left, "neither") == {:ok, "0"}
    assert Query.sismember(missing, "shared") == {:ok, "0"}

    assert {:ok, actual_left} = Query.smembers(left)
    assert {:ok, actual_right} = Query.smembers(right)
    assert Enum.sort(actual_left) == left_members
    assert Enum.sort(actual_right) == right_members
    assert Query.smembers(missing) == {:ok, []}
  end

  test "standalone SISMEMBER addresses a map key as its JSON binary" do
    map_key = key(%{kind: "sismember"})
    json_key = Jason.encode!(map_key)
    opts = [jsonable: true, encode_key: true]

    assert Query.sadd(json_key, ["present"]) == {:ok, "1"}

    assert Query.sismember(json_key, "present") == {:ok, "1"}
    assert Query.sismember(map_key, "present", opts) == {:ok, "1"}
    assert Query.sismember(json_key, "absent") == {:ok, "0"}
    assert Query.sismember(map_key, "absent", opts) == {:ok, "0"}
    assert Query.smembers(json_key) == {:ok, ["present"]}
  end

  test "standalone SISMEMBER compares a map member with its JSON binary" do
    owned = key("sismember:json-member")
    present = %{member: "present"}
    absent = %{member: "absent"}
    json_present = Jason.encode!(present)
    json_absent = Jason.encode!(absent)
    opts = [jsonable: true]

    assert Query.sadd(owned, [json_present]) == {:ok, "1"}

    assert Query.sismember(owned, json_present) == {:ok, "1"}
    assert Query.sismember(owned, present, opts) == {:ok, "1"}
    assert Query.sismember(owned, json_absent) == {:ok, "0"}
    assert Query.sismember(owned, absent, opts) == {:ok, "0"}
    assert Query.smembers(owned) == {:ok, [json_present]}
  end

  test "standalone SISMEMBER preserves raw key and member bytes with JSON options" do
    owned = key("sismember:raw:" <> <<255, 0, 128>>)
    missing = key("sismember:raw:" <> <<255, 0, 129>>)
    present = <<254, 0, 128>>
    absent = <<254, 0, 129>>
    opts = [jsonable: true, encode_key: true]

    assert Query.sadd(owned, [present]) == {:ok, "1"}

    for read_opts <- [[], opts] do
      assert Query.sismember(owned, present, read_opts) == {:ok, "1"}
      assert Query.sismember(owned, absent, read_opts) == {:ok, "0"}
      assert Query.sismember(missing, present, read_opts) == {:ok, "0"}
    end

    assert Query.smembers(owned) == {:ok, [present]}
    assert Query.smembers(missing) == {:ok, []}
  end

  test "smembers/1 with given key" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])

    assert {:ok, values} = Query.smembers(key("key:1"))
    assert Enum.count(values)
  end

  test "smove/3 with given keys and value" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])
    {:ok, "1"} = Query.sadd(key("key:2"), ["value3"])

    {:ok, "1"} = Query.smove(key("key:2"), key("key:1"), "value3")

    assert {:ok, values} = Query.smembers(key("key:1"))
    assert Enum.count(values) == 3
  end

  test "smove/3 with given keys and value and jsonable" do
    {:ok, "2"} =
      Query.sadd(key(%{key: 1}), ["value1", "value2"], [{:jsonable, true}, {:encode_key, true}])

    {:ok, "1"} = Query.sadd(key(%{key: 2}), ["value3"], [{:jsonable, true}, {:encode_key, true}])

    {:ok, "1"} =
      Query.smove(key(%{key: 2}), key(%{key: 1}), "value3", [
        {:jsonable, true},
        {:encode_multiple_keys, true}
      ])

    assert {:ok, values} = Query.smembers(key(%{key: 1}), [{:jsonable, true}])

    assert Enum.count(values) == 3
  end

  test "direct SMOVE transfers a member between two nonempty sets" do
    source = key("smove:source")
    destination = key("smove:destination")
    assert {:ok, "3"} = Query.sadd(source, ["move", "source-a", "source-b"])
    assert {:ok, "2"} = Query.sadd(destination, ["destination-a", "destination-b"])

    assert {:ok, "1"} = Query.smove(source, destination, "move")

    assert {:ok, source_members} = Query.smembers(source)
    assert Enum.sort(source_members) == ["source-a", "source-b"]
    assert {:ok, destination_members} = Query.smembers(destination)
    assert Enum.sort(destination_members) == ["destination-a", "destination-b", "move"]
  end

  test "direct SMOVE removes the source member even when it already exists at the destination" do
    source = key("smove:source")
    destination = key("smove:destination")
    assert {:ok, "2"} = Query.sadd(source, ["shared", "source-only"])
    assert {:ok, "2"} = Query.sadd(destination, ["destination-only", "shared"])

    assert {:ok, "1"} = Query.smove(source, destination, "shared")

    assert {:ok, ["source-only"]} = Query.smembers(source)
    assert {:ok, destination_members} = Query.smembers(destination)
    assert Enum.sort(destination_members) == ["destination-only", "shared"]
  end

  test "direct SMOVE leaves both sides unchanged when the source key is missing" do
    source = key("smove:missing-source")
    destination = key("smove:destination")
    assert {:ok, "0"} = Query.exists(source)
    assert {:ok, "2"} = Query.sadd(destination, ["destination-a", "destination-b"])

    assert {:ok, "0"} = Query.smove(source, destination, "absent")

    assert {:ok, "0"} = Query.exists(source)
    assert {:ok, destination_members} = Query.smembers(destination)
    assert Enum.sort(destination_members) == ["destination-a", "destination-b"]
  end

  test "direct SMOVE leaves both sets unchanged when the member is missing" do
    source = key("smove:source")
    destination = key("smove:destination")
    assert {:ok, "2"} = Query.sadd(source, ["source-a", "source-b"])
    assert {:ok, "2"} = Query.sadd(destination, ["destination-a", "destination-b"])

    assert {:ok, "0"} = Query.smove(source, destination, "absent")

    assert {:ok, source_members} = Query.smembers(source)
    assert Enum.sort(source_members) == ["source-a", "source-b"]
    assert {:ok, destination_members} = Query.smembers(destination)
    assert Enum.sort(destination_members) == ["destination-a", "destination-b"]
  end

  test "direct SMOVE deletes an exhausted source and creates a missing destination" do
    source = key("smove:source")
    destination = key("smove:missing-destination")
    assert {:ok, "1"} = Query.sadd(source, ["last"])
    assert {:ok, "0"} = Query.exists(destination)

    assert {:ok, "1"} = Query.smove(source, destination, "last")

    assert {:ok, "0"} = Query.exists(source)
    assert {:ok, ["last"]} = Query.smembers(destination)
  end

  test "direct SMOVE preserves both sides when either key has the wrong type" do
    set = key("smove:set")
    string = key("smove:string")
    assert {:ok, "2"} = Query.sadd(set, ["keep", "move"])
    assert {:ok, "OK"} = Query.set(string, "not-a-set")

    for {source, destination} <- [{string, set}, {set, string}] do
      assert {:error, "WRONGTYPE " <> _} = Query.smove(source, destination, "move")

      assert {:ok, members} = Query.smembers(set)
      assert Enum.sort(members) == ["keep", "move"]
      assert {:ok, "not-a-set"} = Query.get(string)
    end
  end

  test "spop/2 wih given key and count value" do
    {:ok, "3"} = Query.sadd(key("key:1"), ["value1", "value2", "value3"])

    assert {:ok, _value} = Query.spop(key("key:1"), 1)

    assert {:ok, _values} = Query.smembers(key("key:1"))
  end

  test "spop/2 wih given key and count value and jsonable" do
    {:ok, "3"} =
      Query.sadd(key(%{key: :spop}), ["value1", "value2", "value3"], [
        {:jsonable, true},
        {:encode_key, true}
      ])

    assert {:ok, _value} = Query.spop(key(%{key: :spop}), 1, [{:jsonable, true}])

    assert {:ok, values} = Query.smembers(key(%{key: :spop}), [{:jsonable, true}])

    assert Enum.count(values) == 2
  end

  test "spop/1 with given key" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])

    assert {:ok, _value} = Query.spop(key("key:1"))
  end

  test "spop/1 with given key and jsonable" do
    {:ok, "2"} =
      Query.sadd(key(%{key: 1}), ["value1", "value2"], [{:jsonable, true}, {:encode_key, true}])

    assert {:ok, value} = Query.spop(key(%{key: 1}), nil, [{:jsonable, true}])
    assert is_binary(value)
  end

  test "srandmember/2 with given key and count value" do
    {:ok, "3"} = Query.sadd(key("key:1"), ["value1", "value2", "value3"])

    assert {:ok, values} = Query.srandmember(key("key:1"), 2)
    assert Enum.count(values) == 2
  end

  test "srandmember/2 with given key and count value and jsonable" do
    {:ok, "3"} =
      Query.sadd(key(%{key: 1}), ["value1", "value2", "value3"], [
        {:jsonable, true},
        {:encode_key, true}
      ])

    assert {:ok, values} =
             Query.srandmember(key(%{key: 1}), 2, [{:jsonable, true}, {:encode_key, true}])

    assert Enum.count(values) == 2
  end

  test "srandmember/1 with given key" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])

    assert {:ok, value} = Query.srandmember(key("key:1"))
    assert is_binary(value)
  end

  test "srandmember/1 with given key and jsonable" do
    {:ok, "2"} =
      Query.sadd(key(%{key: 1}), ["value1", "value2"], [{:jsonable, true}, {:encode_key, true}])

    assert {:ok, value} = Query.srandmember(key(%{key: 1}), nil, [{:jsonable, true}])
    assert is_binary(value)
  end

  test "srem/2 with given key and value" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])

    assert {:ok, "1"} == Query.srem(key("key:1"), "value1")
    assert {:ok, ["value2"]} == Query.smembers(key("key:1"))
  end

  test "srem/2 with given key and value and jsonable" do
    {:ok, "2"} =
      Query.sadd(key(%{key: 1}), ["value1", %{value: 2}], [{:jsonable, true}, {:encode_key, true}])

    assert {:ok, "1"} ==
             Query.srem(key(%{key: 1}), %{value: 2}, [{:jsonable, true}, {:encode_key, true}])

    assert {:ok, ["value1"]} ==
             Query.smembers(key(%{key: 1}), [{:jsonable, true}])
  end

  test "srem/2 with given key and values" do
    {:ok, "2"} = Query.sadd(key("key:1"), ["value1", "value2"])

    assert {:ok, "2"} == Query.srem(key("key:1"), ["value1", "value2"])
    assert {:ok, []} == Query.smembers(key("key:1"))
  end

  test "srem/2 with given key and values and jsonable" do
    {:ok, "2"} =
      Query.sadd(key(%{key: 1}), [%{value: 1}, "value2"], [{:jsonable, true}, {:encode_key, true}])

    assert {:ok, "2"} ==
             Query.srem(key(%{key: 1}), [%{value: 1}, "value2"], [
               {:jsonable, true},
               {:encode_key, true}
             ])

    assert {:ok, []} ==
             Query.smembers(
               key(%{key: 1}),
               [{:jsonable, true}]
             )
  end

  test "sscan/2 with given key and values" do
    {:ok, "4"} = Query.sadd(key("key:1"), ["value1", "value2", "oldvalue1", "anohter1"])

    assert {:ok, ["0", ["anohter1"]]} ==
             Query.sscan(key("key:1"), [0, "match", "anohter*"])
  end

  test "sscan/2 with given key and values if key is intger" do
    {:ok, "4"} = Query.sadd(key(10_000), ["value1", "value2", "oldvalue1", "anohter1"])

    assert {:ok, ["0", ["anohter1"]]} ==
             Query.sscan(key(10_000), [0, "match", "anohter*"])
  end

  test "sscan/2 with given key and values and jsonable" do
    {:ok, "4"} =
      Query.sadd(key(%{key: 1}), ["value1", "value2", "oldvalue1", "anohter1"], [
        {:jsonable, true},
        {:encode_key, true}
      ])

    assert {:ok, ["0", ["anohter1"]]} ==
             Query.sscan(key(%{key: 1}), [0, "match", "anohter*"], [
               {:jsonable, true},
               {:encode_key, true}
             ])
  end

  test "standalone SPOP removes exactly one raw member without a count" do
    raw = key(<<"spop:raw:", 0, 255>>)
    missing = key("spop:single:missing")
    original = MapSet.new([<<0, 255>>, <<0, 254>>, "keep-or-pop"])

    assert {:ok, "3"} = Query.sadd(raw, MapSet.to_list(original))
    assert {:ok, popped} = Query.spop(raw, nil, jsonable: true)
    assert is_binary(popped)
    assert MapSet.member?(original, popped)

    assert {:ok, remaining} = Query.smembers(raw)
    assert length(remaining) == 2
    assert MapSet.new(remaining) == MapSet.delete(original, popped)
    assert {:error, :undefined} = Query.spop(missing)
  end

  test "standalone SPOP with a count partitions a JSON-keyed set" do
    mapped = key(%{spop: "counted"})
    missing = key(%{spop: "missing"})
    physical = Jason.encode!(mapped)
    original = MapSet.new([Jason.encode!(%{pop: "json"}), "counted-a", "counted-b"])

    assert {:ok, "3"} = Query.sadd(physical, MapSet.to_list(original))
    assert {:ok, popped} = Query.spop(mapped, 2, jsonable: true)
    assert length(popped) == 2
    assert {:ok, remaining} = Query.smembers(physical)
    assert length(remaining) == 1

    popped_set = MapSet.new(popped)
    remaining_set = MapSet.new(remaining)
    assert MapSet.disjoint?(popped_set, remaining_set)
    assert MapSet.union(popped_set, remaining_set) == original
    assert {:ok, []} = Query.spop(missing, 2, jsonable: true)
  end

  test "standalone SRANDMEMBER returns one or distinct positive samples without mutation" do
    mapped = key(%{srandmember: "positive"})
    physical = Jason.encode!(mapped)
    original = MapSet.new([Jason.encode!(%{pick: "json"}), "sample-a", "sample-b"])

    assert {:ok, "3"} = Query.sadd(physical, MapSet.to_list(original))
    assert {:ok, sampled} = Query.srandmember(mapped, nil, jsonable: true)
    assert is_binary(sampled)
    assert MapSet.member?(original, sampled)

    assert {:ok, samples} = Query.srandmember(mapped, 2, jsonable: true)
    assert length(samples) == 2
    distinct = MapSet.new(samples)
    assert MapSet.size(distinct) == 2
    assert MapSet.subset?(distinct, original)

    assert {:ok, all} = Query.srandmember(mapped, 5, jsonable: true)
    assert length(all) == 3
    assert MapSet.new(all) == original
    assert {:ok, remaining} = Query.smembers(physical)
    assert length(remaining) == 3
    assert MapSet.new(remaining) == original
  end

  test "standalone SRANDMEMBER repeats a raw singleton for negative count and handles absence" do
    raw = key(<<"srandmember:raw:", 0, 255>>)
    missing = key("srandmember:missing")
    member = <<0, 253, "singleton">>

    assert {:ok, "1"} = Query.sadd(raw, [member])
    assert {:ok, [^member, ^member, ^member]} = Query.srandmember(raw, -3, jsonable: true)
    assert {:ok, [^member]} = Query.smembers(raw)
    assert {:error, :undefined} = Query.srandmember(missing)
    assert {:ok, []} = Query.srandmember(missing, 2)
    assert {:ok, []} = Query.srandmember(missing, -2)
  end

  test "standalone SREM counts duplicate and missing members only when actually removed" do
    mapped = key(%{srem: "mapped"})
    physical = Jason.encode!(mapped)
    raw = key(<<"srem:raw:", 0, 255>>)
    missing = key("srem:missing")
    mapped_member = %{remove: "json"}
    raw_member = <<0, 252, "remove">>
    kept_raw = <<0, 251, "keep">>
    opts = [jsonable: true, encode_key: true]

    assert {:ok, "3"} = Query.sadd(physical, [Jason.encode!(mapped_member), "keep-a", "keep-b"])
    assert {:ok, "2"} = Query.sadd(raw, [raw_member, kept_raw])

    assert {:ok, "1"} = Query.srem(mapped, [mapped_member, mapped_member, "missing"], opts)
    assert {:ok, "0"} = Query.srem(mapped, mapped_member, opts)
    assert {:ok, members} = Query.smembers(physical)
    assert Enum.sort(members) == ["keep-a", "keep-b"]
    assert {:ok, raw_members} = Query.smembers(raw)
    assert Enum.sort(raw_members) == Enum.sort([raw_member, kept_raw])

    assert {:ok, "1"} = Query.srem(raw, [raw_member, raw_member, "missing"], opts)
    assert {:ok, [^kept_raw]} = Query.smembers(raw)
    assert {:ok, members} = Query.smembers(physical)
    assert Enum.sort(members) == ["keep-a", "keep-b"]
    assert {:ok, "0"} = Query.srem(missing, [raw_member])
  end

  test "standalone SSCAN follows the returned cursor with MATCH and a COUNT hint" do
    mapped = key(%{sscan: "mapped"})
    raw = key(<<"sscan:raw:", 0, 255>>)
    missing = key("sscan:missing")
    opts = [jsonable: true, encode_key: true]
    ignored = for index <- 1..150, do: "other:#{index}"

    fixtures = [
      {mapped, Jason.encode!(mapped), ["match:mapped-a", "match:mapped-b"]},
      {raw, raw, [<<"match:raw:", 0, 255>>, "match:raw-b"]}
    ]

    for {target, physical, matches} <- fixtures do
      members = matches ++ ignored
      count = Integer.to_string(length(members))
      expected = MapSet.new(matches)
      assert {:ok, ^count} = Query.sadd(physical, members)

      scan =
        Enum.reduce_while(1..256, {"0", MapSet.new()}, fn _, {cursor, seen} ->
          assert {:ok, [next, page]} =
                   Query.sscan(target, [cursor, "MATCH", "match:*", "COUNT", 8], opts)

          assert is_binary(next)
          assert {position, ""} = Integer.parse(next)
          assert position >= 0
          assert is_list(page)
          found = MapSet.new(page)
          assert MapSet.subset?(found, expected)
          seen = MapSet.union(seen, found)

          if next == "0", do: {:halt, {:complete, seen}}, else: {:cont, {next, seen}}
        end)

      assert scan == {:complete, expected}
      assert {:ok, remaining} = Query.smembers(physical)
      assert Enum.sort(remaining) == Enum.sort(members)
    end

    assert {:ok, ["0", []]} = Query.sscan(missing, [0, "MATCH", "match:*", "COUNT", 8])
  end

  test "sunion/1 with given keys" do
    {:ok, "3"} = Query.sadd(key("key:1"), ["value1", "value2", "value3"])
    {:ok, "2"} = Query.sadd(key("key:2"), ["value3", "value4"])

    assert {:ok, values} = Query.sunion([key("key:1"), key("key:2")])
    assert Enum.sort(values) == ["value1", "value2", "value3", "value4"]
  end

  test "sunion/1 with given keys and jsonable" do
    {:ok, "3"} =
      Query.sadd(key(%{key: 1}), ["value1", "value2", "value3"], [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "2"} = Query.sadd(key("key:2"), ["value3", "value4"])

    assert {:ok, values} =
             Query.sunion(
               [key(%{key: 1}), key("key:2")],
               [{:jsonable, true}, {:encode_multiple_keys, true}]
             )

    assert Enum.sort(values) == ["value1", "value2", "value3", "value4"]
  end

  test "sunionstore/2 with given keys" do
    {:ok, "3"} = Query.sadd(key("key:1"), ["value1", "value2", "value3"])
    {:ok, "2"} = Query.sadd(key("key:2"), ["value3", "value4"])

    assert {:ok, "4"} ==
             Query.sunionstore(key("key:3"), [key("key:1"), key("key:2")])

    assert {:ok, values} = Query.smembers(key("key:3"))
    assert Enum.sort(values) == ["value1", "value2", "value3", "value4"]
  end

  test "sunionstore/2 with given keys and jsonable" do
    {:ok, "3"} = Query.sadd(key("key:1"), ["value1", "value2", "value3"])
    {:ok, "2"} = Query.sadd(key("key:2"), ["value3", "value4"])

    assert {:ok, "4"} ==
             Query.sunionstore(key(%{key: :sunionstore}), [key("key:1"), key("key:2")], [
               {:jsonable, true},
               {:encode_key, true}
             ])

    assert {:ok, values} =
             Query.smembers(
               key(%{key: :sunionstore}),
               [{:jsonable, true}]
             )

    assert Enum.sort(values) == ["value1", "value2", "value3", "value4"]
  end

  test "sunionstore/2 with given keys and jsonable multiple key" do
    first = key(%{key: :union_left})
    destination = key(%{key: :sunionstore})
    assert {:ok, "3"} =
             Query.sadd(first, ["value1", "value2", "value3"],
               jsonable: true,
               encode_key: true
             )
    {:ok, "2"} = Query.sadd(key("key:2"), ["value3", "value4"])

    assert {:ok, "4"} ==
             Query.sunionstore(destination, [first, key("key:2")], [
               {:jsonable, true},
               {:encode_multiple_keys, true}
             ])

    assert {:ok, values} =
             Query.smembers(
               destination,
               [{:jsonable, true}]
             )

    assert Enum.sort(values) == ["value1", "value2", "value3", "value4"]
  end

  test "zadd/3 with given key and score and value" do
    assert {:ok, "1"} = Query.zadd(key("key:1"), 1, "value1")
  end

  test "zadd/3 with given key and score and value and jsonable" do
    assert {:ok, "1"} =
             Query.zadd(key(%{key: :key}), 1, %{value: :value}, [
               {:jsonable, true},
               {:encode_key, true}
             ])
  end

  test "zcard/1 with given key" do
    {:ok, "1"} = Query.zadd(key("key:1"), 1, "value1")

    assert {:ok, "1"} = Query.zcard(key("key:1"))
  end

  test "zcard/1 with given key and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 1, %{value: :value}, [{:jsonable, true}, {:encode_key, true}])

    assert {:ok, "1"} = Query.zcard(key(%{key: :key}), [{:jsonable, true}, {:encode_key, true}])
  end

  test "sorted set commands share the physical JSON key and preserve member score order" do
    owned = key(%{})
    json_key = Jason.encode!(owned)
    opts = [jsonable: true, encode_key: true]
    high = %{"member" => "map-alpha"}
    low = %{"member" => "map-zeta"}
    json_high = ~s({"member":"map-alpha"})
    json_low = ~s({"member":"map-zeta"})

    assert Query.exists(json_key) == {:ok, "0"}
    assert Query.zadd(owned, 4, high, opts) == {:ok, "1"}
    assert Query.zadd(owned, -2, low, opts) == {:ok, "1"}

    assert Query.zrange(owned, 0, -1, opts) == {:ok, [json_low, json_high]}
    assert Query.zscore(owned, low, opts) == {:ok, "-2"}
    assert Query.zscore(owned, high, opts) == {:ok, "4"}
    assert Query.zcard(owned, opts) == {:ok, "2"}

    assert Query.zrange(json_key, 0, -1) == {:ok, [json_low, json_high]}
    assert Query.zscore(json_key, json_low) == {:ok, "-2"}
    assert Query.zscore(json_key, json_high) == {:ok, "4"}
    assert Query.zcard(json_key) == {:ok, "2"}
  end

  test "sorted set commands preserve raw binary key and member bytes with both JSON options" do
    owned = key("sorted-set-json-contract:raw:" <> <<255, 0, 128>>)
    opts = [jsonable: true, encode_key: true]
    high = <<0, 255, 128>>
    low = <<255, 0, 254>>

    assert Query.exists(owned) == {:ok, "0"}
    assert Query.zadd(owned, 7, high, opts) == {:ok, "1"}
    assert Query.zadd(owned, 1, low, opts) == {:ok, "1"}

    for read_opts <- [opts, []] do
      assert Query.zrange(owned, 0, -1, read_opts) == {:ok, [low, high]}
      assert Query.zscore(owned, low, read_opts) == {:ok, "1"}
      assert Query.zscore(owned, high, read_opts) == {:ok, "7"}
      assert Query.zcard(owned, read_opts) == {:ok, "2"}
    end
  end

  test "zcount/3 with given key and min and max" do
    {:ok, "1"} = Query.zadd(key("key:1"), 1, "value1")
    {:ok, "1"} = Query.zadd(key("key:1"), 2, "value2")

    assert {:ok, "2"} = Query.zcount(key("key:1"), 1, 2)
  end

  test "zcount/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 1, %{value: :value1}, [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 2, %{value: :value2}, [
        {:jsonable, true},
        {:encode_key, true}
      ])

    assert {:ok, "2"} =
             Query.zcount(key(%{key: :key}), 1, 2, [
               {:jsonable, true},
               {:encode_key, true}
             ])
  end

  test "zincrby/3 with given key and increment and value" do
    {:ok, "1"} = Query.zadd(key("key:1"), 1, "value1")
    assert {:ok, "6"} = Query.zincrby(key("key:1"), 5, "value1")
  end

  test "zincrby/3 with given key and increment and value and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 1, %{value: :value}, [
        {:jsonable, true},
        {:encode_key, true}
      ])

    assert {:ok, "6"} =
             Query.zincrby(key(%{key: :key}), 5, %{value: :value}, [
               {:jsonable, true},
               {:encode_key, true}
             ])
  end

  test "zinter/1 with given keys" do
    {:ok, "1"} = Query.zadd(key("key:1"), 1, "value1")
    {:ok, "1"} = Query.zadd(key("key:2"), 1, "value1")
    {:ok, "1"} = Query.zadd(key("key:2"), 2, "value2")

    zinter = Query.zinter([key("key:1"), key("key:2")])

    assert {:ok, ["value1"]} == zinter
  end

  test "zinter/1 with given keys and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key1}), 1, "value1", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key2}), 1, "value1", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key2}), 2, "value2", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zinter =
      Query.zinter(
        [key(%{key: :key1}), key(%{key: :key2})],
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, ["value1"]} == zinter
  end

  test "zinterstore/2 with given keys" do
    {:ok, "1"} = Query.zadd(key("key:1"), 1, "value1")
    {:ok, "1"} = Query.zadd(key("key:2"), 1, "value1")
    {:ok, "1"} = Query.zadd(key("key:2"), 2, "value2")

    zinterstore = Query.zinterstore(key("out"), [key("key:1"), key("key:2")])

    assert {:ok, "1"} == zinterstore
  end

  test "zinterstore/2 with given keys and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key1}), 1, %{value: :value1}, [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key2}), 1, %{value: :value1}, [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key2}), 2, %{value: :value2}, [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zinterstore =
      Query.zinterstore(
        key(%{key: :out}),
        [key(%{key: :key1}), key(%{key: :key2})],
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, "1"} == zinterstore
  end

  test "zlexcount/3 with given key and min and max" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, "3"} = Query.zlexcount(key("key:1"), "[a", "[c")
  end

  test "zlexcount/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zlexcount =
      Query.zlexcount(
        [key(%{key: :key})],
        "[a",
        "[c",
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, "3"} == zlexcount
  end

  test "zrange/3 with given key and min and max" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, ["a", "b", "c"]} = Query.zrange(key("key:1"), 0, -1)
  end

  test "zrange/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zrange =
      Query.zrange(
        [key(%{key: :key})],
        0,
        -1,
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, ["a", "b", "c"]} == zrange
  end

  test "zrangebylex/3 with given key and min and max" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, ["a", "b", "c"]} = Query.zrangebylex(key("key:1"), "[a", "[c")
  end

  test "zrangebylex/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zrangebylex =
      Query.zrangebylex(
        [key(%{key: :key})],
        "[a",
        "[c",
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, ["a", "b", "c"]} == zrangebylex
  end

  test "zrangebyscore/3 with given key and min and max" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, ["a", "b", "c"]} = Query.zrangebyscore(key("key:1"), 0, 0)
  end

  test "zrangebyscore/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zrangebyscore =
      Query.zrangebyscore(
        [key(%{key: :key})],
        0,
        0,
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, ["a", "b", "c"]} == zrangebyscore
  end

  test "zrank/3 with given key and value" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, "0"} = Query.zrank(key("key:1"), "a")
  end

  test "zrank/3 with given key and value and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zrank =
      Query.zrank(
        [key(%{key: :key})],
        "b",
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, "1"} == zrank
  end

  test "zrem/3 with given key and value" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")

    {:ok, "1"} = Query.zrem(key("key:1"), "a")
  end

  test "zrem/3 with given key and value and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zrem =
      Query.zrem(
        [key(%{key: :key})],
        "a",
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, "1"} == zrem
  end

  test "zremrangebylex/3 with given key and min and max" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, "3"} = Query.zremrangebylex(key("key:1"), "[a", "[c")
  end

  test "zremrangebylex/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zremrangebylex =
      Query.zremrangebylex(
        [key(%{key: :key})],
        "[a",
        "[c",
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, "3"} == zremrangebylex
  end

  test "zremrangebyrank/3 with given key and min and max" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, "3"} = Query.zremrangebyrank(key("key:1"), 0, 2)
  end

  test "zremrangebyrank/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zremrangebyrank =
      Query.zremrangebyrank(
        [key(%{key: :key})],
        0,
        2,
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, "3"} == zremrangebyrank
  end

  test "zremrangebyscore/3 with given key and min and max" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, "3"} = Query.zremrangebyscore(key("key:1"), 0, 0)
  end

  test "zremrangebyscore/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zremrangebyscore =
      Query.zremrangebyscore(
        [key(%{key: :key})],
        0,
        0,
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, "3"} == zremrangebyscore
  end

  test "zrevrange/3 with given key and min and max" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, ["c", "b", "a"]} = Query.zrevrange(key("key:1"), 0, -1)
  end

  test "zrevrange/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zrevrange =
      Query.zrevrange(
        [key(%{key: :key})],
        0,
        -1,
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, ["c", "b", "a"]} == zrevrange
  end

  test "zrevrangebylex/3 with given key and max and min" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, ["c", "b", "a"]} = Query.zrevrangebylex(key("key:1"), "[c", "[a")
  end

  test "zrevrangebylex/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zrevrangebylex =
      Query.zrevrangebylex(
        [key(%{key: :key})],
        "[c",
        "[a",
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, ["c", "b", "a"]} == zrevrangebylex
  end

  test "zrevrangebyscore/3 with given key and min and max" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, ["c", "b", "a"]} = Query.zrevrangebyscore(key("key:1"), 0, 0)
  end

  test "zrevrangebyscore/3 with given key and min and max and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zrevrangebyscore =
      Query.zrevrangebyscore(
        [key(%{key: :key})],
        0,
        0,
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, ["c", "b", "a"]} == zrevrangebyscore
  end

  test "zrevrank/3 with given key and value" do
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "a")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "b")
    {:ok, "1"} = Query.zadd(key("key:1"), 0, "c")

    {:ok, "2"} = Query.zrevrank(key("key:1"), "a")
  end

  test "zrevrank/3 with given key and value and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "b", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 0, "c", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zrevrank =
      Query.zrevrank(
        [key(%{key: :key})],
        "a",
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, "2"} == zrevrank
  end

  test "zscore/3 with given key and value" do
    {:ok, "1"} = Query.zadd(key("key:1"), 4, "a")

    {:ok, "4"} = Query.zscore(key("key:1"), "a")
  end

  test "zscore/3 with given key and value and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :key}), 4, "a", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zscore =
      Query.zscore(
        [key(%{key: :key})],
        "a",
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, "4"} == zscore
  end

  test "zunion/1 with given keys" do
    {:ok, "1"} = Query.zadd(key("keyz:1"), 1, "value1")
    {:ok, "1"} = Query.zadd(key("keyz:2"), 1, "value1")
    {:ok, "1"} = Query.zadd(key("keyz:2"), 2, "value2")

    zunion = Query.zunion([key("keyz:1"), key("keyz:2")])

    assert {:ok, ["value1", "value2"]} == zunion
  end

  test "zunion/1 with given keys and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :keyzz1}), 1, "value1", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :keyzz2}), 1, "value1", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :keyzz2}), 2, "value2", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zunion =
      Query.zunion(
        [key(%{key: :keyzz1}), key(%{key: :keyzz2})],
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, ["value1", "value2"]} == zunion
  end

  test "direct ZINTER returns only common members in summed-score and byte order" do
    [{left, left_entries}, {right, right_entries}] = sorted_set_sources()

    assert {:ok, ["z", "B", "a"]} = Query.zinter([left, right])
    assert_sorted_set(left, left_entries)
    assert_sorted_set(right, right_entries)
  end

  test "direct ZUNION returns all members in summed-score and byte order" do
    [{left, left_entries}, {right, right_entries}] = sorted_set_sources()

    assert {:ok, ["z", "left-only", "B", "a", "right-only"]} = Query.zunion([left, right])
    assert_sorted_set(left, left_entries)
    assert_sorted_set(right, right_entries)
  end

  test "direct ZINTER and ZUNION treat a missing key as an empty sorted set" do
    source = key("sorted-set-present")
    missing = key("sorted-set-missing")
    assert {:ok, "1"} = Query.zadd(source, -2, "kept")

    assert {:ok, []} = Query.zinter([source, missing])
    assert_sorted_set(source, [{"kept", -2}])
    assert {:ok, "0"} = Query.exists(missing)

    assert {:ok, ["kept"]} = Query.zunion([missing, source])
    assert_sorted_set(source, [{"kept", -2}])
    assert {:ok, "0"} = Query.exists(missing)
  end

  test "direct ZINTER and ZUNION reject a wrong type without changing either source" do
    source = key("sorted-set-present")
    wrong = key("sorted-set-string")
    assert {:ok, "1"} = Query.zadd(source, -2, "kept")
    assert {:ok, "OK"} = Query.set(wrong, "not-a-sorted-set")

    assert {:error, "WRONGTYPE" <> _} = Query.zinter([source, wrong])
    assert_sorted_set(source, [{"kept", -2}])
    assert {:ok, "not-a-sorted-set"} = Query.get(wrong)

    assert {:error, "WRONGTYPE" <> _} = Query.zunion([source, wrong])
    assert_sorted_set(source, [{"kept", -2}])
    assert {:ok, "not-a-sorted-set"} = Query.get(wrong)
  end

  defp sorted_set_sources do
    # Each source is listed in its own score order; shared sums are z=-7, B=2, a=2.
    sources = [
      {key("sorted-set-left"), [{"left-only", -4}, {"a", -3}, {"z", -2}, {"B", 8}]},
      {key("sorted-set-right"), [{"B", -6}, {"z", -5}, {"right-only", 3}, {"a", 5}]}
    ]

    for {source, entries} <- sources, {member, score} <- entries do
      assert {:ok, "1"} = Query.zadd(source, score, member)
    end

    sources
  end

  defp assert_sorted_set(source, entries) do
    assert {:ok, Enum.map(entries, &elem(&1, 0))} == Query.zrange(source, 0, -1)

    for {member, score} <- entries do
      assert {:ok, Integer.to_string(score)} == Query.zscore(source, member)
    end
  end

  test "direct ZINTERSTORE replaces the destination with summed common members in order" do
    [{left, left_entries}, {right, right_entries}] = sorted_set_sources()
    destination = key("zinterstore-destination")
    assert {:ok, "1"} = Query.zadd(destination, 10, "stale")
    assert {:ok, "1"} = Query.zadd(destination, 20, "z")

    assert {:ok, "3"} = Query.zinterstore(destination, [left, right])
    assert_sorted_set(destination, [{"z", -7}, {"B", 2}, {"a", 2}])
    assert_sorted_set(left, left_entries)
    assert_sorted_set(right, right_entries)
  end

  test "direct ZINTERSTORE removes a populated destination when sources are disjoint" do
    left = key("zinterstore-left")
    right = key("zinterstore-right")
    destination = key("zinterstore-empty-destination")
    assert {:ok, "1"} = Query.zadd(left, -2, "left-only")
    assert {:ok, "1"} = Query.zadd(right, 3, "right-only")
    assert {:ok, "1"} = Query.zadd(destination, 10, "stale")

    assert {:ok, "0"} = Query.zinterstore(destination, [left, right])
    assert {:ok, "0"} = Query.exists(destination)
    assert_sorted_set(left, [{"left-only", -2}])
    assert_sorted_set(right, [{"right-only", 3}])
  end

  test "direct ZINTERSTORE rejects a wrong-type source without changing destination or inputs" do
    source = key("zinterstore-source")
    wrong = key("zinterstore-string")
    destination = key("zinterstore-kept-destination")
    assert {:ok, "1"} = Query.zadd(source, -2, "source-member")
    assert {:ok, "OK"} = Query.set(wrong, "not-a-sorted-set")
    assert {:ok, "1"} = Query.zadd(destination, 10, "destination-member")

    assert {:error, "WRONGTYPE" <> _} = Query.zinterstore(destination, [source, wrong])
    assert_sorted_set(destination, [{"destination-member", 10}])
    assert_sorted_set(source, [{"source-member", -2}])
    assert {:ok, "not-a-sorted-set"} = Query.get(wrong)
  end

  test "direct ZUNIONSTORE replaces the destination with all members and summed scores in order" do
    [{left, left_entries}, {right, right_entries}] = sorted_set_sources()
    destination = key("zunionstore-destination")
    assert {:ok, "1"} = Query.zadd(destination, 10, "stale")
    assert {:ok, "1"} = Query.zadd(destination, 20, "z")

    assert {:ok, "5"} = Query.zunionstore(destination, [left, right])
    assert_sorted_set(destination, [
      {"z", -7},
      {"left-only", -4},
      {"B", 2},
      {"a", 2},
      {"right-only", 3}
    ])
    assert_sorted_set(left, left_entries)
    assert_sorted_set(right, right_entries)
  end

  test "direct ZUNIONSTORE removes a populated destination when both sources are missing" do
    left = key("zunionstore-missing-left")
    right = key("zunionstore-missing-right")
    destination = key("zunionstore-empty-destination")
    assert {:ok, "1"} = Query.zadd(destination, 10, "stale")

    assert {:ok, "0"} = Query.zunionstore(destination, [left, right])
    assert {:ok, "0"} = Query.exists(destination)
    assert {:ok, "0"} = Query.exists(left)
    assert {:ok, "0"} = Query.exists(right)
  end

  test "direct ZUNIONSTORE rejects a wrong-type source without changing destination or inputs" do
    source = key("zunionstore-source")
    wrong = key("zunionstore-string")
    destination = key("zunionstore-kept-destination")
    assert {:ok, "1"} = Query.zadd(source, -2, "source-member")
    assert {:ok, "OK"} = Query.set(wrong, "not-a-sorted-set")
    assert {:ok, "1"} = Query.zadd(destination, 10, "destination-member")

    assert {:error, "WRONGTYPE" <> _} = Query.zunionstore(destination, [source, wrong])
    assert_sorted_set(destination, [{"destination-member", 10}])
    assert_sorted_set(source, [{"source-member", -2}])
    assert {:ok, "not-a-sorted-set"} = Query.get(wrong)
  end

  test "zunionstore/2 with given keys" do
    {:ok, "1"} = Query.zadd(key("keyzzz:1"), 1, "value1")
    {:ok, "1"} = Query.zadd(key("keyzzz:2"), 1, "value1")
    {:ok, "1"} = Query.zadd(key("keyzzz:2"), 2, "value2")

    zunionstore = Query.zunionstore(key("out"), [key("keyzzz:1"), key("keyzzz:2")])

    assert {:ok, "2"} == zunionstore
  end

  test "zunionstore/2 with given keys and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: :keyy1}), 1, %{value: :value1}, [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :keyy2}), 1, %{value: :value1}, [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: :keyy2}), 2, %{value: :value2}, [
        {:jsonable, true},
        {:encode_key, true}
      ])

    zunionstore =
      Query.zunionstore(
        key(%{key: :out}),
        [key(%{key: :keyy1}), key(%{key: :keyy2})],
        [{:jsonable, true}, {:encode_key, true}]
      )

    assert {:ok, "2"} == zunionstore
  end

  test "zscan/2 with given key and values" do
    {:ok, "1"} = Query.zadd(key("keysc:1"), 1, "value1")
    {:ok, "1"} = Query.zadd(key("keysc:1"), 1, "value2")
    {:ok, "1"} = Query.zadd(key("keysc:1"), 1, "oldvalue1")
    {:ok, "1"} = Query.zadd(key("keysc:1"), 1, "anohter1")

    assert {:ok, ["0", ["anohter1", "1"]]} ==
             Query.zscan(key("keysc:1"), [0, "match", "anohter*"])
  end

  test "zscan/2 with given key and values if key is integer" do
    {:ok, "1"} = Query.zadd(key(10_000), 1, "value1")
    {:ok, "1"} = Query.zadd(key(10_000), 1, "value2")
    {:ok, "1"} = Query.zadd(key(10_000), 1, "oldvalue1")
    {:ok, "1"} = Query.zadd(key(10_000), 1, "anohter1")

    assert {:ok, ["0", ["anohter1", "1"]]} ==
             Query.zscan(key(10_000), [0, "match", "anohter*"])
  end

  test "zscan/2 with given key and values and jsonable" do
    {:ok, "1"} =
      Query.zadd(key(%{key: 123}), 1, "value1", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: 123}), 1, "value2", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: 123}), 1, "oldvalue1", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    {:ok, "1"} =
      Query.zadd(key(%{key: 123}), 1, "anohter1", [
        {:jsonable, true},
        {:encode_key, true}
      ])

    assert {:ok, ["0", ["anohter1", "1"]]} ==
             Query.zscan(key(%{key: 123}), [0, "match", "anohter*"], [
               {:jsonable, true},
               {:encode_key, true}
             ])
  end

  test "pipe/1 with given queries" do
    owned = key("pipe")
    {:ok, pipe} = Query.pipe([["SET", owned, 1], ["GET", owned]])

    assert ["OK", "1"] == pipe
  end
end
