defmodule Rediscl.Query.PipeTest do
  use ExUnit.Case, async: true
  doctest Rediscl

  import Rediscl.Query.Pipe

  test "set operation names remain unsupported by the pipe builders" do
    opts = [
      cardinality: true,
      set_reads: true,
      sorted_set_reads: true,
      sorted_set_ranges: true,
      sorted_set_by_score_lex: true,
      set_sampling_and_scans: true,
      set_writes: true,
      sorted_set_writes: true,
      sorted_set_range_removals: true
    ]

    for name <- [:sdiff, :sinter, :sunion] do
      command = [{name, ["only-key"]}]

      assert_raise FunctionClauseError, fn -> build(command) end
      assert_raise FunctionClauseError, fn -> build_ordered(command) end
      assert_raise FunctionClauseError, fn -> build_ordered(command, opts) end
    end
  end

  test "begin defaults to an empty pipeline and keeps the last repeated GET" do
    assert begin() == []
    assert begin(get: "first") == [["GET", "first"]]
    assert begin(get: "first", get: "last") == [["GET", "last"]]
  end

  test "ordered builder handles empty and single entries" do
    assert build_ordered([]) == []
    assert build_ordered(get: "only-key") == [["GET", "only-key"]]
  end

  test "ordered builder preserves repeated commands for distinct targets" do
    commands = [set: ["first", "one"], get: "first", set: ["second", "two"], get: "second"]

    assert build_ordered(commands) == [
             ["SET", "first", "one"],
             ["GET", "first"],
             ["SET", "second", "two"],
             ["GET", "second"]
           ]
  end

  test "ordered builder keeps every position across more than 32 SET entries" do
    commands =
      Enum.flat_map(1..36, fn n ->
        set = {:set, ["same-key", "value-#{n}"]}

        if rem(n, 9) == 0, do: [set, set, {:get, "same-key"}], else: [set]
      end)

    expected =
      for n <- 1..36, reduce: [] do
        vectors ->
          set = ["SET", "same-key", "value-#{n}"]

          if rem(n, 9) == 0,
            do: [["GET", "same-key"], set, set | vectors],
            else: [set | vectors]
      end

    vectors = build_ordered(commands)
    assert length(vectors) == length(commands)
    assert vectors == Enum.reverse(expected)
  end

  test "ordered append keeps the supplied binary key and value" do
    assert build_ordered(append: ["append-key", "suffix"]) == [
             ["APPEND", "append-key", "suffix"]
           ]

    assert build_ordered(append: ["append-key", <<0, 255>>]) == [
             ["APPEND", "append-key", <<0, 255>>]
           ]
  end

  test "ordered append keeps integer values including zero" do
    assert build_ordered(append: ["append-key", 42], append: ["append-key", 0]) == [
             ["APPEND", "append-key", 42],
             ["APPEND", "append-key", 0]
           ]
  end

  test "ordered append rejects invalid shape, key and value" do
    for args <- [
          [],
          ["append-key"],
          ["append-key", "suffix", "extra"],
          "not a list",
          ["append-key" | "suffix"],
          [1, "suffix"],
          [%{}, 0],
          ["append-key", :invalid],
          ["append-key", 1.5],
          ["append-key", ["suffix"]]
        ] do
      assert_raise ArgumentError, "append given parameters not valid", fn ->
        build_ordered(append: args)
      end
    end
  end

  test "ordered cardinality preserves command order, duplicates, and binary keys" do
    raw = <<0, 255, 128>>
    commands = [scard: raw, append: ["k", "v"], zcard: "", scard: raw, zcard: raw, scard: ""]

    assert build_ordered(commands, cardinality: true) == [
             ["SCARD", raw],
             ["APPEND", "k", "v"],
             ["ZCARD", ""],
             ["SCARD", raw],
             ["ZCARD", raw],
             ["SCARD", ""]
           ]

    assert build_ordered([], cardinality: true) == []

    assert_raise FunctionClauseError, fn ->
      build_ordered([smembers: "k"], cardinality: true)
    end
  end

  test "cardinality remains unavailable on legacy paths" do
    commands = [append: ["k", "v"]]
    assert build_ordered(commands) == [["APPEND", "k", "v"]]

    for opts <- [[], [cardinality: false]] do
      assert build_ordered(commands, opts) == build_ordered(commands)
      assert build_ordered([], opts) == []
    end

    for name <- [:scard, :zcard] do
      commands = [{name, "k"}]
      assert_raise FunctionClauseError, fn -> build(commands) end
      assert_raise FunctionClauseError, fn -> build_ordered(commands) end

      for opts <- [[], [cardinality: false]] do
        assert_raise FunctionClauseError, fn -> build_ordered(commands, opts) end
      end
    end
  end

  test "ordered cardinality rejects invalid keys and options" do
    for name <- [:scard, :zcard], key <- [nil, 1, [107], <<1::1>>] do
      assert_raise ArgumentError, "scard and zcard require a binary key", fn ->
        build_ordered([{name, key}], cardinality: true)
      end
    end

    for opts <- [
          [:cardinality],
          [cardinality: "true"],
          [cardinality: true, cardinality: true],
          [unknown: true],
          [cardinality: true, unknown: false]
        ] do
      assert_raise ArgumentError, "expected only the :cardinality boolean option", fn ->
        build_ordered([append: ["k", "v"]], opts)
      end
    end
  end

  test "set reads preserve order and accept arbitrary binaries" do
    key = <<0, 255>>
    commands = [sismember: [key, ""], smembers: "", sismember: [key, key], smembers: ""]

    expected = [
      ["SISMEMBER", key, ""],
      ["SMEMBERS", ""],
      ["SISMEMBER", key, key],
      ["SMEMBERS", ""]
    ]

    cards = [scard: key, zcard: key]
    counts = [["SCARD", key], ["ZCARD", key]]

    assert build_ordered(commands, set_reads: true) == expected

    for opts <- [[set_reads: true, cardinality: true], [cardinality: true, set_reads: true]] do
      assert build_ordered(commands ++ cards, opts) == expected ++ counts
    end

    for opts <- [[set_reads: true, cardinality: false], [set_reads: false, cardinality: true]] do
      {input, output} = if opts[:set_reads], do: {commands, expected}, else: {cards, counts}

      for order <- [opts, Enum.reverse(opts)] do
        assert build_ordered(input, order) == output
      end
    end
  end

  test "set reads reject malformed commands and invalid options" do
    for command <- [
          smembers: ["k"],
          smembers: :k,
          sismember: ["k"],
          sismember: ["k", "m", "extra"],
          sismember: {"k", "m"},
          sismember: [:k, "m"],
          sismember: ["k", 1]
        ] do
      assert_raise ArgumentError, fn -> build_ordered([command], set_reads: true) end
    end

    for opts <- [
          [set_reads: true, set_reads: false],
          [cardinality: true, cardinality: true],
          [set_reads: :yes],
          [cardinality: 1],
          [unknown: true],
          [:set_reads],
          :set_reads
        ] do
      assert_raise ArgumentError, fn -> build_ordered([], opts) end
    end
  end

  test "set reads and cardinality require their own opt-ins" do
    for command <- [smembers: "k", sismember: ["k", "m"]] do
      assert_raise FunctionClauseError, fn -> build_ordered([command]) end
      assert_raise FunctionClauseError, fn -> build([command]) end

      for opts <- [[cardinality: true], [set_reads: false], [cardinality: true, set_reads: false]] do
        assert_raise FunctionClauseError, fn -> build_ordered([command], opts) end
      end
    end

    for opts <- [
          [set_reads: true],
          [set_reads: true, cardinality: false],
          [cardinality: false, set_reads: true]
        ] do
      assert_raise FunctionClauseError, fn -> build_ordered([scard: "k"], opts) end
    end
  end

  test "ordered sorted-set reads preserve order and binary arguments" do
    for {key, member} <- [{"", ""}, {<<0, 255>>, <<255, 0>>}] do
      commands = [
        zrank: [key, member],
        zrevrank: [key, member],
        zscore: [key, member],
        zrank: [key, member]
      ]

      assert build_ordered(commands, sorted_set_reads: true) ==
               Enum.map(~w(ZRANK ZREVRANK ZSCORE ZRANK), &[&1, key, member])
    end
  end

  test "each sorted-set read requires opt-in and exactly two binaries" do
    for op <- [:zrank, :zrevrank, :zscore] do
      commands = [{op, ["k", "m"]}]
      assert_raise FunctionClauseError, fn -> build(commands) end
      assert_raise FunctionClauseError, fn -> build_ordered(commands) end

      for opts <- [
            [cardinality: true],
            [set_reads: true],
            [cardinality: true, set_reads: true, sorted_set_reads: false]
          ] do
        assert_raise FunctionClauseError, fn -> build_ordered(commands, opts) end
      end

      for args <- [[], ["k"], ["k", "m", "extra"], [:key, "m"], ["k", 1], "k"] do
        assert_raise ArgumentError, "sorted set reads require [binary_key, binary_member]", fn ->
          build_ordered([{op, args}], sorted_set_reads: true)
        end
      end
    end
  end

  test "read options compose in either order and reject invalid options" do
    commands = [scard: "k", zrank: ["k", "m"], smembers: "k", zcard: "k"]
    opts = [cardinality: true, set_reads: true, sorted_set_reads: true]
    expected = [["SCARD", "k"], ["ZRANK", "k", "m"], ["SMEMBERS", "k"], ["ZCARD", "k"]]

    for flags <- [opts, Enum.reverse(opts)] do
      assert build_ordered(commands, flags) == expected
    end

    for {flag, _} <- opts, bad <- [[{flag, true}, {flag, false}], [{flag, :yes}]] do
      assert_raise ArgumentError, fn -> build_ordered(commands, bad) end
    end

    assert_raise ArgumentError, fn -> build_ordered(commands, unknown: true) end
  end

  test "builds sorted set ranges without changing arguments or order" do
    key = <<255, 0, 128>>

    commands = [
      zrange: [key, -3, -1],
      zcount: [key, "(1", "+inf"],
      zrevrange: [key, 0, -1],
      zcount: [key, "-inf", 2],
      zlexcount: [key, "[a", "(c"],
      zrange: [key, -3, -1]
    ]

    assert build_ordered(commands, sorted_set_ranges: true) == [
             ["ZRANGE", key, -3, -1],
             ["ZCOUNT", key, "(1", "+inf"],
             ["ZREVRANGE", key, 0, -1],
             ["ZCOUNT", key, "-inf", 2],
             ["ZLEXCOUNT", key, "[a", "(c"],
             ["ZRANGE", key, -3, -1]
           ]
  end

  test "combines independent read options in every option order" do
    opts = [sorted_set_ranges: true, cardinality: true, sorted_set_reads: true, set_reads: true]
    cmds = [zcard: "k", zrange: ["k", 0, -1], zscore: ["k", "a"], smembers: "k"]
    expected = [["ZCARD", "k"], ["ZRANGE", "k", 0, -1], ["ZSCORE", "k", "a"], ["SMEMBERS", "k"]]

    for a <- opts, b <- opts -- [a], c <- opts -- [a, b], d <- opts -- [a, b, c] do
      assert build_ordered(cmds, [a, b, c, d]) == expected
    end
  end

  test "rejects malformed range commands and options and requires opt-in" do
    cmds = [zrange: ["k", 0, -1]]

    for {name, args} <- [
          zrange: [:k, 0, -1],
          zrange: ["k", "0", -1],
          zrevrange: ["k", 0],
          zrevrange: ["k", 0, -1.0],
          zcount: ["k", 0.5, 2],
          zcount: ["k", 0, 2, 3],
          zlexcount: ["k", 0, "+"],
          zlexcount: ["k", "-"]
        ] do
      assert_raise ArgumentError, fn ->
        build_ordered([{name, args}], sorted_set_ranges: true)
      end
    end

    for opts <- [
          [sorted_set_ranges: :yes],
          [sorted_set_ranges: true, sorted_set_ranges: true],
          [sorted_set_ranges: true, unknown: true]
        ] do
      assert_raise ArgumentError, fn -> build_ordered(cmds, opts) end
    end

    assert_raise FunctionClauseError, fn -> build(cmds) end
    assert_raise FunctionClauseError, fn -> build_ordered(cmds) end

    assert_raise FunctionClauseError, fn ->
      build_ordered(cmds, cardinality: true, sorted_set_reads: true, set_reads: true)
    end
  end

  test "builds score and lex ranges with raw keys, unchanged bounds and repeats" do
    key = <<255, 0, 128>>

    commands = [
      zrangebyscore: [key, -9, "(-2"],
      zrevrangebylex: [key, "[d", "(b"],
      zrevrangebyscore: [key, "+inf", -9],
      zrangebylex: [key, "-", "[c"],
      zrangebyscore: [key, -9, "(-2"]
    ]

    assert build_ordered(commands, sorted_set_by_score_lex: true) == [
             ["ZRANGEBYSCORE", key, -9, "(-2"],
             ["ZREVRANGEBYLEX", key, "[d", "(b"],
             ["ZREVRANGEBYSCORE", key, "+inf", -9],
             ["ZRANGEBYLEX", key, "-", "[c"],
             ["ZRANGEBYSCORE", key, -9, "(-2"]
           ]
  end

  test "score and lex range opt-in is independent of the older read options" do
    range = {:zrangebyscore, ["k", -9, -2]}
    old_commands = [zcard: "k", smembers: "k", zscore: ["k", "a"], zrange: ["k", 0, -1]]

    old_opts = [
      cardinality: true,
      set_reads: true,
      sorted_set_reads: true,
      sorted_set_ranges: true
    ]

    opts = [{:sorted_set_by_score_lex, true} | old_opts]

    expected = [
      ["ZRANGEBYSCORE", "k", -9, -2],
      ["ZCARD", "k"],
      ["SMEMBERS", "k"],
      ["ZSCORE", "k", "a"],
      ["ZRANGE", "k", 0, -1]
    ]

    for flags <- [opts, Enum.reverse(opts)] do
      assert build_ordered([range | old_commands], flags) == expected
    end

    for command <- old_commands do
      assert_raise FunctionClauseError, fn ->
        build_ordered([command], sorted_set_by_score_lex: true)
      end
    end

    for command <- [
          zrangebyscore: ["k", -9, -2],
          zrevrangebyscore: ["k", -2, -9],
          zrangebylex: ["k", "-", "+"],
          zrevrangebylex: ["k", "+", "-"]
        ] do
      assert_raise FunctionClauseError, fn -> build([command]) end
      assert_raise FunctionClauseError, fn -> build_ordered([command]) end

      for flags <- [[], [sorted_set_by_score_lex: false], old_opts] do
        assert_raise FunctionClauseError, fn -> build_ordered([command], flags) end
      end
    end
  end

  test "rejects malformed score and lex range arguments and invalid options" do
    for command <- [
          zrangebyscore: [:k, -9, -2],
          zrangebyscore: ["k", -9.0, -2],
          zrevrangebyscore: ["k", -2, :min],
          zrevrangebyscore: ["k", -2],
          zrangebylex: ["k", 1, "+"],
          zrangebylex: ["k", "-", "+", "extra"],
          zrevrangebylex: ["k", "+", 1]
        ] do
      assert_raise ArgumentError, fn ->
        build_ordered([command], sorted_set_by_score_lex: true)
      end
    end

    commands = [zrangebyscore: ["k", -9, -2]]

    for opts <- [
          [sorted_set_by_score_lex: :yes],
          [sorted_set_by_score_lex: true, sorted_set_by_score_lex: false],
          [sorted_set_by_score_lex: true, sorted_set_ranges: :yes],
          [sorted_set_by_score_lex: true, unknown: true],
          %{sorted_set_by_score_lex: true}
        ] do
      assert_raise ArgumentError, fn -> build_ordered(commands, opts) end
    end
  end

  test "builds ordered sampling and one-page scans without changing argument bytes" do
    key = <<255, 0, 128>>
    pattern = <<128, 0, 42, 255>>

    commands = [
      srandmember: key,
      sscan: [key, [0]],
      zscan: [key, ["00042", "cOuNt", 7, "mAtCh", pattern]],
      srandmember: [key, -3],
      sscan: [key, [21, "MaTcH", pattern, "CoUnT", 3]],
      srandmember: [key, 0],
      zscan: [key, ["0", "MATCH", ""]],
      srandmember: [key, 2],
      sscan: [key, ["9", "count", 1]],
      srandmember: key
    ]

    assert build_ordered(commands, set_sampling_and_scans: true) == [
             ["SRANDMEMBER", key],
             ["SSCAN", key, 0],
             ["ZSCAN", key, "00042", "cOuNt", 7, "mAtCh", pattern],
             ["SRANDMEMBER", key, -3],
             ["SSCAN", key, 21, "MaTcH", pattern, "CoUnT", 3],
             ["SRANDMEMBER", key, 0],
             ["ZSCAN", key, "0", "MATCH", ""],
             ["SRANDMEMBER", key, 2],
             ["SSCAN", key, "9", "count", 1],
             ["SRANDMEMBER", key]
           ]
  end

  test "sampling and scans are opt-in and independent of the older read options" do
    commands = [srandmember: "k", sscan: ["k", [0]], zscan: ["k", ["0"]]]

    old_commands = [
      scard: "k",
      smembers: "k",
      zscore: ["k", "a"],
      zrange: ["k", 0, -1],
      zrangebyscore: ["k", "-inf", "+inf"]
    ]

    old_opts = [
      cardinality: true,
      set_reads: true,
      sorted_set_reads: true,
      sorted_set_ranges: true,
      sorted_set_by_score_lex: true
    ]

    opts = [{:set_sampling_and_scans, true} | old_opts]

    expected = [
      ["SRANDMEMBER", "k"],
      ["SSCAN", "k", 0],
      ["ZSCAN", "k", "0"],
      ["SCARD", "k"],
      ["SMEMBERS", "k"],
      ["ZSCORE", "k", "a"],
      ["ZRANGE", "k", 0, -1],
      ["ZRANGEBYSCORE", "k", "-inf", "+inf"]
    ]

    for flags <- [opts, Enum.reverse(opts)] do
      assert build_ordered(commands ++ old_commands, flags) == expected
    end

    for command <- old_commands do
      assert_raise FunctionClauseError, fn ->
        build_ordered([command], set_sampling_and_scans: true)
      end
    end

    for {name, args} = command <- commands do
      assert_raise FunctionClauseError, fn ->
        Macro.expand_once(quote(do: begin(unquote([command]))), __ENV__)
      end

      assert_raise FunctionClauseError, fn -> build([command]) end
      assert_raise FunctionClauseError, fn -> build(name, args) end
      assert_raise FunctionClauseError, fn -> build_ordered([command]) end

      for flags <- [[set_sampling_and_scans: false], old_opts] do
        assert_raise FunctionClauseError, fn -> build_ordered([command], flags) end
      end
    end
  end

  test "rejects malformed sampling arguments, scan cursors and scan options" do
    for args <- [:k, [[?k], 1], ["k"], ["k", nil], ["k", "1"], ["k", 1.0], ["k", 1, 2]] do
      assert_raise ArgumentError, fn ->
        build_ordered([srandmember: args], set_sampling_and_scans: true)
      end
    end

    for name <- [:sscan, :zscan], args <- ["k", ["k", 0], [:k, [0]], ["k", []], ["k", [0], 1]] do
      assert_raise ArgumentError, fn ->
        build_ordered([{name, args}], set_sampling_and_scans: true)
      end
    end

    invalid_pages = [
      [-1],
      [0.0],
      [""],
      ["-1"],
      ["+1"],
      ["1 "],
      ["1x"],
      ["١"],
      [<<255>>],
      [0, "MATCH"],
      [0, "MATCH", :pattern],
      [0, "MATCH", "*", "match", "a*"],
      [0, "COUNT"],
      [0, "COUNT", 0],
      [0, "COUNT", -1],
      [0, "COUNT", "1"],
      [0, "COUNT", 1.0],
      [0, "count", 1, "COUNT", 2],
      [0, "TYPE", "set"],
      [0, :match, "*"],
      [0, ["MATCH", "*"]],
      [0, "MATCH", "*", "COUNT", 1, "extra"]
    ]

    for name <- [:sscan, :zscan], page <- invalid_pages do
      assert_raise ArgumentError, fn ->
        build_ordered([{name, ["k", page]}], set_sampling_and_scans: true)
      end
    end
  end

  test "rejects invalid sampling and scan opt-in options" do
    commands = [srandmember: "k"]

    for opts <- [
          [set_sampling_and_scans: :yes],
          [set_sampling_and_scans: true, set_sampling_and_scans: false],
          [set_sampling_and_scans: true, sorted_set_by_score_lex: :yes],
          [set_sampling_and_scans: true, unknown: true],
          %{set_sampling_and_scans: true}
        ] do
      assert_raise ArgumentError, fn -> build_ordered(commands, opts) end
    end
  end

  test "builds ordered set writes without changing member bytes, order or repeats" do
    key = <<255, 0, 128>>
    member = <<128, 0, 255>>

    commands = [
      sadd: [key, member],
      sadd: [key, ["b", "", member, "b"]],
      srem: [key, ""],
      spop: key,
      srem: [key, [member, "b", member]],
      spop: [key, 0],
      spop: [key, 2],
      sadd: [key, ""],
      srem: [key, member],
      spop: key,
      sadd: ["", ""],
      spop: ""
    ]

    assert build_ordered(commands, set_writes: true) == [
             ["SADD", key, member],
             ["SADD", key, "b", "", member, "b"],
             ["SREM", key, ""],
             ["SPOP", key],
             ["SREM", key, member, "b", member],
             ["SPOP", key, 0],
             ["SPOP", key, 2],
             ["SADD", key, ""],
             ["SREM", key, member],
             ["SPOP", key],
             ["SADD", "", ""],
             ["SPOP", ""]
           ]
  end

  test "set writes are opt-in and independent of the older options" do
    commands = [sadd: ["k", "a"], srem: ["k", ["a"]], spop: "k"]

    old_commands = [
      scard: "k",
      smembers: "k",
      zscore: ["k", "a"],
      zrange: ["k", 0, -1],
      zrangebyscore: ["k", "-inf", "+inf"],
      srandmember: "k"
    ]

    old_opts = [
      cardinality: true,
      set_reads: true,
      sorted_set_reads: true,
      sorted_set_ranges: true,
      sorted_set_by_score_lex: true,
      set_sampling_and_scans: true
    ]

    opts = [{:set_writes, true} | old_opts]

    expected = [
      ["SADD", "k", "a"],
      ["SREM", "k", "a"],
      ["SPOP", "k"],
      ["SCARD", "k"],
      ["SMEMBERS", "k"],
      ["ZSCORE", "k", "a"],
      ["ZRANGE", "k", 0, -1],
      ["ZRANGEBYSCORE", "k", "-inf", "+inf"],
      ["SRANDMEMBER", "k"]
    ]

    for flags <- [opts, Enum.reverse(opts)] do
      assert build_ordered(commands ++ old_commands, flags) == expected
    end

    for command <- old_commands do
      assert_raise FunctionClauseError, fn -> build_ordered([command], set_writes: true) end
    end

    for {name, args} = command <- commands do
      assert_raise FunctionClauseError, fn ->
        Macro.expand_once(quote(do: begin(unquote([command]))), __ENV__)
      end

      assert_raise FunctionClauseError, fn -> build([command]) end
      assert_raise FunctionClauseError, fn -> build(name, args) end
      assert_raise FunctionClauseError, fn -> build_ordered([command]) end

      for flags <- [[set_writes: false], old_opts, old_opts ++ [set_writes: false]] do
        assert_raise FunctionClauseError, fn -> build_ordered([command], flags) end
      end
    end
  end

  test "rejects malformed set write arguments" do
    invalid_member_args = [
      "k",
      ["k"],
      ["k", "a", "b"],
      ["k", "a" | :tail],
      [:k, "a"],
      [[?k], "a"],
      ["k", :a],
      ["k", []],
      ["k", [["a"]]],
      ["k", ["a", 1]],
      ["k", ["a" | "b"]]
    ]

    for name <- [:sadd, :srem], args <- invalid_member_args do
      assert_raise ArgumentError, fn -> build_ordered([{name, args}], set_writes: true) end
    end

    for args <- [:k, ["k"], [:k, 0], ["k", -1], ["k", "0"], ["k", 1.0], ["k", 1, 2]] do
      assert_raise ArgumentError, fn -> build_ordered([spop: args], set_writes: true) end
    end
  end

  test "rejects invalid set write opt-in options" do
    commands = [sadd: ["k", "a"]]

    for opts <- [
          [set_writes: :yes],
          [set_writes: true, set_writes: false],
          [set_writes: true, set_reads: :yes],
          [set_writes: true, unknown: true],
          %{set_writes: true}
        ] do
      assert_raise ArgumentError, fn -> build_ordered(commands, opts) end
    end
  end

  test "ordered sorted-set writes preserve raw bytes, order, and repeats" do
    key = <<255, 0, 128>>
    member = <<128, 0, 255>>

    commands = [
      zadd: [key, -7, member],
      zincrby: [key, -2, member],
      zincrby: [key, -2, member],
      zadd: [key, 0, ""],
      zincrby: [key, 0, ""],
      zrem: [key, member],
      zadd: ["", 1, ""],
      zincrby: ["", 0, member],
      zrem: ["", ""],
      zrem: [key, member]
    ]

    assert build_ordered(commands, sorted_set_writes: true) == [
             ["ZADD", key, -7, member],
             ["ZINCRBY", key, -2, member],
             ["ZINCRBY", key, -2, member],
             ["ZADD", key, 0, ""],
             ["ZINCRBY", key, 0, ""],
             ["ZREM", key, member],
             ["ZADD", "", 1, ""],
             ["ZINCRBY", "", 0, member],
             ["ZREM", "", ""],
             ["ZREM", key, member]
           ]
  end

  test "sorted-set writes are opt-in and independent of the older options" do
    commands = [zadd: ["k", 1, "a"], zincrby: ["k", -1, "a"], zrem: ["k", "a"]]

    old_commands = [
      scard: "k",
      smembers: "k",
      zscore: ["k", "a"],
      zrange: ["k", 0, -1],
      zrangebyscore: ["k", "-inf", "+inf"],
      srandmember: "k",
      sadd: ["k", "a"]
    ]

    old_opts = [
      cardinality: true,
      set_reads: true,
      sorted_set_reads: true,
      sorted_set_ranges: true,
      sorted_set_by_score_lex: true,
      set_sampling_and_scans: true,
      set_writes: true
    ]

    opts = [{:sorted_set_writes, true} | old_opts]

    expected = [
      ["ZADD", "k", 1, "a"],
      ["ZINCRBY", "k", -1, "a"],
      ["ZREM", "k", "a"],
      ["SCARD", "k"],
      ["SMEMBERS", "k"],
      ["ZSCORE", "k", "a"],
      ["ZRANGE", "k", 0, -1],
      ["ZRANGEBYSCORE", "k", "-inf", "+inf"],
      ["SRANDMEMBER", "k"],
      ["SADD", "k", "a"]
    ]

    for flags <- [opts, Enum.reverse(opts)] do
      assert build_ordered(commands ++ old_commands, flags) == expected
    end

    for command <- old_commands do
      assert_raise FunctionClauseError, fn ->
        build_ordered([command], sorted_set_writes: true)
      end
    end

    for {name, args} = command <- commands do
      assert_raise FunctionClauseError, fn ->
        Macro.expand_once(quote(do: begin(unquote([command]))), __ENV__)
      end

      assert_raise FunctionClauseError, fn -> build([command]) end
      assert_raise FunctionClauseError, fn -> build(name, args) end
      assert_raise FunctionClauseError, fn -> build_ordered([command]) end

      for flags <- [[sorted_set_writes: false], old_opts, old_opts ++ [sorted_set_writes: false]] do
        assert_raise FunctionClauseError, fn -> build_ordered([command], flags) end
      end
    end
  end

  test "rejects malformed sorted-set write arguments" do
    invalid_scored_args = [
      "k",
      ["k", 1],
      ["k", 1, "a", "b"],
      ["k", 1, "a" | :tail],
      [:k, 1, "a"],
      [[?k], 1, "a"],
      ["k", 1.0, "a"],
      ["k", "1", "a"],
      ["k", :one, "a"],
      ["k", 1, :a],
      ["k", 1, ["a"]]
    ]

    for name <- [:zadd, :zincrby], args <- invalid_scored_args do
      assert_raise ArgumentError, fn -> build_ordered([{name, args}], sorted_set_writes: true) end
    end

    for args <- ["k", ["k"], ["k", "a", "b"], ["k", "a" | :tail], [:k, "a"], ["k", ["a"]]] do
      assert_raise ArgumentError, fn -> build_ordered([zrem: args], sorted_set_writes: true) end
    end
  end

  test "rejects invalid sorted-set write opt-in options" do
    commands = [zadd: ["k", 1, "a"]]

    for opts <- [
          [sorted_set_writes: :yes],
          [sorted_set_writes: true, sorted_set_writes: false],
          [sorted_set_writes: true, set_writes: :yes],
          [sorted_set_writes: true, unknown: true],
          %{sorted_set_writes: true}
        ] do
      assert_raise ArgumentError, fn -> build_ordered(commands, opts) end
    end
  end

  test "ordered sorted-set range removals preserve bytes, order, and repeats" do
    key = <<255, 0, 128>>
    bound = <<?[, 128, 0, 255>>

    commands = [
      zremrangebyrank: [key, -3, -1],
      zremrangebyscore: [key, "-inf", "(1.5"],
      zremrangebylex: [key, bound, "+"],
      zremrangebyrank: [key, -3, -1],
      zremrangebyscore: [key, -4, "+inf"],
      zremrangebyscore: [key, "(2", 7],
      zremrangebyscore: [key, -9, 0],
      zremrangebylex: ["", "-", "(z"],
      zremrangebyscore: [key, "not-a-score", ""],
      zremrangebylex: [key, bound, "+"]
    ]

    assert build_ordered(commands, sorted_set_range_removals: true) == [
             ["ZREMRANGEBYRANK", key, -3, -1],
             ["ZREMRANGEBYSCORE", key, "-inf", "(1.5"],
             ["ZREMRANGEBYLEX", key, bound, "+"],
             ["ZREMRANGEBYRANK", key, -3, -1],
             ["ZREMRANGEBYSCORE", key, -4, "+inf"],
             ["ZREMRANGEBYSCORE", key, "(2", 7],
             ["ZREMRANGEBYSCORE", key, -9, 0],
             ["ZREMRANGEBYLEX", "", "-", "(z"],
             ["ZREMRANGEBYSCORE", key, "not-a-score", ""],
             ["ZREMRANGEBYLEX", key, bound, "+"]
           ]
  end

  test "sorted-set range removals are opt-in and independent of the older options" do
    commands = [
      zremrangebyrank: ["k", 0, -1],
      zremrangebyscore: ["k", 0, 1],
      zremrangebylex: ["k", "-", "+"]
    ]

    old_commands = [
      scard: "k",
      smembers: "k",
      zscore: ["k", "a"],
      zrange: ["k", 0, -1],
      zrangebyscore: ["k", "-inf", "+inf"],
      srandmember: "k",
      sadd: ["k", "a"],
      zrem: ["k", "a"]
    ]

    old_opts = [
      cardinality: true,
      set_reads: true,
      sorted_set_reads: true,
      sorted_set_ranges: true,
      sorted_set_by_score_lex: true,
      set_sampling_and_scans: true,
      set_writes: true,
      sorted_set_writes: true
    ]

    enabled = [sorted_set_range_removals: true] ++ old_opts
    disabled = [sorted_set_range_removals: false]

    expected = [
      ["ZREMRANGEBYRANK", "k", 0, -1],
      ["ZREMRANGEBYSCORE", "k", 0, 1],
      ["ZREMRANGEBYLEX", "k", "-", "+"],
      ["SCARD", "k"],
      ["SMEMBERS", "k"],
      ["ZSCORE", "k", "a"],
      ["ZRANGE", "k", 0, -1],
      ["ZRANGEBYSCORE", "k", "-inf", "+inf"],
      ["SRANDMEMBER", "k"],
      ["SADD", "k", "a"],
      ["ZREM", "k", "a"]
    ]

    for opts <- [enabled, Enum.reverse(enabled)] do
      assert build_ordered(commands ++ old_commands, opts) == expected
    end

    for command <- old_commands do
      assert_raise FunctionClauseError, fn ->
        build_ordered([command], sorted_set_range_removals: true)
      end
    end

    for {name, args} = command <- commands do
      assert_raise FunctionClauseError, fn ->
        Macro.expand_once(quote(do: begin(unquote([command]))), __ENV__)
      end

      assert_raise FunctionClauseError, fn -> build([command]) end
      assert_raise FunctionClauseError, fn -> build(name, args) end
      assert_raise FunctionClauseError, fn -> build_ordered([command]) end

      for opts <- [disabled, old_opts, old_opts ++ disabled] do
        assert_raise FunctionClauseError, fn -> build_ordered([command], opts) end
      end
    end
  end

  test "rejects malformed sorted-set range removal arguments" do
    for {name, lower, upper, invalid_bounds} <- [
          {:zremrangebyrank, -1, 0, ["-1", 1.0, :one]},
          {:zremrangebyscore, "-inf", "+inf", [1.0, :one, [?1]]},
          {:zremrangebylex, "-", "+", [0, 1.0, :one, [?a]]}
        ] do
      wrong_bounds = Enum.flat_map(invalid_bounds, &[["k", &1, upper], ["k", lower, &1]])

      for args <-
            [
              "k",
              ["k", lower],
              ["k", lower, upper, "extra"],
              ["k", lower, upper | :tail],
              [:k, lower, upper],
              [["k", "other"], lower, upper]
            ] ++ wrong_bounds do
        assert_raise ArgumentError, fn ->
          build_ordered([{name, args}], sorted_set_range_removals: true)
        end
      end
    end
  end

  test "rejects invalid sorted-set range removal opt-in options" do
    commands = [zremrangebyrank: ["k", 0, -1]]

    for opts <- [
          [sorted_set_range_removals: :yes],
          [sorted_set_range_removals: true, sorted_set_range_removals: false],
          [sorted_set_range_removals: true, sorted_set_ranges: :yes],
          [sorted_set_range_removals: true, sorted_set_writes: :yes],
          [sorted_set_range_removals: true, unknown: true],
          %{sorted_set_range_removals: true}
        ] do
      assert_raise ArgumentError, fn -> build_ordered(commands, opts) end
    end
  end

  test "legacy begin and build keep their repeated-command and append vectors" do
    assert begin(set: ["first", "one"], set: ["second", "two"]) == [["SET", "second", "two"]]
    assert build(set: ["first", "one"], set: ["second", "two"]) == [["SET", "second", "two"]]
    assert begin(append: ["append-key", "suffix"]) == [["APPEND", "append-key", "append-key"]]
    assert build(append: ["append-key", "suffix"]) == [["APPEND", "append-key", "append-key"]]
    assert build(:append, ["append-key", "suffix"]) == ["APPEND", "append-key", "append-key"]
  end

  test "generate pipe query" do
    query =
      begin(
        set: ["key:10", "1"],
        mset: ["key:11", "value2", "key:12", "value3"],
        del: ["key:10", "key:11"],
        lpush: ["key:13", ["-1", "-2", "-3"]],
        rpush: ["key:14", ["1", "2", "3"]],
        lset: ["key:14", 0, "0"],
        lrange: ["key:13", 0, "-1"],
        lrem: ["key:13", 1, "-1"]
      )

    assert Enum.count(query) == 8
  end

  test "generate pipe query other commands" do
    query =
      begin(
        set: ["key:10", "1"],
        mset: ["key:11", "value2", "key:12", "value3"],
        append: ["key:10", " 2"],
        exists: "key:10",
        setex: ["setex:1", 100, "value"],
        setnx: ["key:14", "0"],
        setrange: ["key:13", 10, "value"],
        psetex: ["key:13", 1000, "-1"],
        getrange: ["key:13", 0, 4],
        getset: ["key:10", "10"],
        strlen: "key:13",
        incr: "key:10",
        incrby: ["key:10", 4],
        incrbyfloat: ["key:10", "1.1"],
        decr: "key:10",
        decrby: ["key:10", 9],
        msetnx: ["key:21", "value", "key:22", "value"]
      )

    assert query
  end

  test "generate pipe query with get methods" do
    query =
      begin(
        get: "key:1",
        mget: ["key:2", "key:3"]
      )

    assert Enum.at(query, 0) == ["GET", "key:1"]
    assert Enum.at(query, 1) == ["MGET", "key:2", "key:3"]
  end

  test "doesnt generate with invalid build append parameters" do
    assert_raise ArgumentError, fn ->
      build(:append, [1])
    end
  end

  test "doesnt generate with invalid build set parameters" do
    assert_raise ArgumentError, fn ->
      build(:set, ["key:16"])
    end
  end

  test "doesnt genreate with invalid build setex parameters" do
    assert_raise ArgumentError, fn ->
      build(:setex, [1, "a1", false])
    end
  end

  test "doesnt genreate with invalid build setnx parameters" do
    assert_raise ArgumentError, fn ->
      build(:setnx, [1, false])
    end
  end

  test "doesnt genreate with invalid build setrange parameters" do
    assert_raise ArgumentError, fn ->
      build(:setrange, [1, "a1", false])
    end
  end

  test "doesnt genreate with invalid build psetex parameters" do
    assert_raise ArgumentError, fn ->
      build(:psetex, [1, false, false])
    end
  end

  test "doesnt genreate with invalid build getrange parameters" do
    assert_raise ArgumentError, fn ->
      build(:getrange, [false, "a1", "a2"])
    end
  end

  test "doesnt genreate with invalid build getset parameters" do
    assert_raise ArgumentError, fn ->
      build(:getset, [1, false])
    end
  end

  test "doesnt generate with invalid build mset parameteres" do
    assert_raise ArgumentError, fn ->
      build(:mset, ["key:123"])
    end
  end

  test "doesnt generate with invalid build mget parameters" do
    assert_raise ArgumentError, fn ->
      build(:mget, ["key:123"])
    end
  end

  test "doesnt generate with is list build del if not valid types" do
    assert_raise ArgumentError, fn ->
      build(:del, [1, 3])
    end
  end

  test "doesnt generate with invalid build lpush parameters" do
    assert_raise ArgumentError, fn ->
      build(:lpush, [1, 2])
    end
  end

  test "doesnt generate with invalid build rpush parameters" do
    assert_raise ArgumentError, fn ->
      build(:rpush, [1, 2])
    end
  end

  test "doesnt generate with invalid build lset parameters" do
    assert_raise ArgumentError, fn ->
      build(:lset, [1, 2])
    end
  end

  test "doesnt generate with invalid build lrem parameters" do
    assert_raise ArgumentError, fn ->
      build(:lrem, [1, 2])
    end
  end

  test "doesnt generate with invalid build lrange parameters" do
    assert_raise ArgumentError, fn ->
      build(:lrange, ["key:1", 0])
    end
  end

  test "doesnt genreate with invalid build incrby parameters" do
    assert_raise ArgumentError, fn ->
      build(:incrby, [1, false])
    end
  end

  test "doesnt genreate with invalid build incrbyfloat parameters" do
    assert_raise ArgumentError, fn ->
      build(:incrbyfloat, [false, false])
    end
  end

  test "doesnt genreate with invalid build decrby parameters" do
    assert_raise ArgumentError, fn ->
      build(:decrby, [1, false])
    end
  end

  test "encodes ordered expiration commands with integer times and binary keys" do
    key = <<0, 255>>

    assert build_ordered(
             [
               ttl: key,
               pttl: key,
               expire: [key, -2],
               pexpire: [key, 0],
               expireat: [key, 1_800_000_123],
               pexpireat: [key, 1_800_000_123_456],
               persist: key,
               ttl: key
             ],
             expiration: true
           ) == [
             ["TTL", <<0, 255>>],
             ["PTTL", <<0, 255>>],
             ["EXPIRE", <<0, 255>>, -2],
             ["PEXPIRE", <<0, 255>>, 0],
             ["EXPIREAT", <<0, 255>>, 1_800_000_123],
             ["PEXPIREAT", <<0, 255>>, 1_800_000_123_456],
             ["PERSIST", <<0, 255>>],
             ["TTL", <<0, 255>>]
           ]
  end

  test "encodes ordered list commands without changing raw list members" do
    assert build_ordered(
             [
               llen: "list",
               lindex: ["list", -1],
               lpop: "list",
               rpop: ["list", 2],
               ltrim: ["list", 0, -2],
               linsert: ["list", :before, <<0, 255>>, "null"],
               lpos: ["list", <<0, 255>>],
               linsert: ["list", :after, "null", ""],
               lpop: ["list", 0],
               rpop: "list"
             ],
             list_commands: true
           ) == [
             ["LLEN", "list"],
             ["LINDEX", "list", -1],
             ["LPOP", "list"],
             ["RPOP", "list", 2],
             ["LTRIM", "list", 0, -2],
             ["LINSERT", "list", "BEFORE", <<0, 255>>, "null"],
             ["LPOS", "list", <<0, 255>>],
             ["LINSERT", "list", "AFTER", "null", ""],
             ["LPOP", "list", 0],
             ["RPOP", "list"]
           ]
  end

  test "encodes ordered hash commands with raw fields, values and ordered field lists" do
    assert build_ordered(
             [
               hset: ["hash", <<0, 255>>, "null"],
               hget: ["hash", <<0, 255>>],
               hmget: ["hash", [<<0, 255>>, "", <<0, 255>>]],
               hgetall: "hash",
               hdel: ["hash", ""],
               hdel: ["hash", [<<0, 255>>, "", <<0, 255>>]],
               hexists: ["hash", ""],
               hlen: "hash",
               hkeys: "hash",
               hvals: "hash",
               hincrby: ["hash", "counter", -3],
               hincrbyfloat: ["hash", "counter", "-0.250"],
               hsetnx: ["hash", "", <<0, 255>>],
               hscan: ["hash", [0]],
               hscan: [<<0, 255>>, ["0007", "cOuNt", 3, "mAtCh", <<255, 42>>]],
               hscan: ["hash", [2, "MaTcH", "", "CoUnT", 1]]
             ],
             hash_commands: true
           ) == [
             ["HSET", "hash", <<0, 255>>, "null"],
             ["HGET", "hash", <<0, 255>>],
             ["HMGET", "hash", <<0, 255>>, "", <<0, 255>>],
             ["HGETALL", "hash"],
             ["HDEL", "hash", ""],
             ["HDEL", "hash", <<0, 255>>, "", <<0, 255>>],
             ["HEXISTS", "hash", ""],
             ["HLEN", "hash"],
             ["HKEYS", "hash"],
             ["HVALS", "hash"],
             ["HINCRBY", "hash", "counter", -3],
             ["HINCRBYFLOAT", "hash", "counter", "-0.250"],
             ["HSETNX", "hash", "", <<0, 255>>],
             ["HSCAN", "hash", 0],
             ["HSCAN", <<0, 255>>, "0007", "cOuNt", 3, "mAtCh", <<255, 42>>],
             ["HSCAN", "hash", 2, "MaTcH", "", "CoUnT", 1]
           ]
  end

  test "preserves repeated commands and mixes new options with existing ordered commands" do
    commands = [
      get: "value",
      ttl: "hash",
      hget: ["hash", "field"],
      lpop: ["list", 0],
      sadd: ["set", "one"],
      ttl: "hash",
      lpop: "list",
      hget: ["hash", "field"],
      get: "value"
    ]

    expected = [
      ["GET", "value"],
      ["TTL", "hash"],
      ["HGET", "hash", "field"],
      ["LPOP", "list", 0],
      ["SADD", "set", "one"],
      ["TTL", "hash"],
      ["LPOP", "list"],
      ["HGET", "hash", "field"],
      ["GET", "value"]
    ]

    opts = [hash_commands: true, set_writes: true, expiration: true, list_commands: true]
    assert build_ordered(commands, opts) == expected
    assert build_ordered(commands, Enum.reverse(opts)) == expected

    assert build_ordered([get: "value", get: "value"], expiration: false) == [
             ["GET", "value"],
             ["GET", "value"]
           ]
  end

  test "every new ordered command requires its own explicit opt-in" do
    families = [
      expiration: [
        ttl: "key",
        pttl: "key",
        persist: "key",
        expire: ["key", 10],
        pexpire: ["key", 10],
        expireat: ["key", 10],
        pexpireat: ["key", 10]
      ],
      list_commands: [
        llen: "list",
        lindex: ["list", 0],
        lpop: "list",
        rpop: "list",
        ltrim: ["list", 0, 1],
        linsert: ["list", :after, "pivot", "item"],
        lpos: ["list", "item"]
      ],
      hash_commands: [
        hset: ["hash", "field", "value"],
        hget: ["hash", "field"],
        hmget: ["hash", ["field"]],
        hgetall: "hash",
        hdel: ["hash", "field"],
        hexists: ["hash", "field"],
        hlen: "hash",
        hkeys: "hash",
        hvals: "hash",
        hincrby: ["hash", "field", 1],
        hincrbyfloat: ["hash", "field", "1.0"],
        hsetnx: ["hash", "field", "value"],
        hscan: ["hash", [0]]
      ]
    ]

    for {flag, commands} <- families, command <- commands do
      other_flags = for {other, _} <- families, other != flag, do: {other, true}

      assert_raise FunctionClauseError, fn -> build_ordered([command]) end
      assert_raise FunctionClauseError, fn -> build_ordered([command], other_flags) end

      assert_raise FunctionClauseError, fn ->
        build_ordered([command], [{flag, false} | other_flags])
      end
    end
  end

  test "rejects malformed enabled expiration, list and hash arguments" do
    invalid = [
      expiration: [
        ttl: ["key"],
        pttl: :key,
        persist: 1,
        expire: ["key", "1"],
        pexpire: ["key", 1.0],
        expireat: [:key, 1],
        pexpireat: ["key", 1, 2]
      ],
      list_commands: [
        llen: ["list"],
        lindex: ["list", "0"],
        lpop: ["list", -1],
        rpop: ["list", "1"],
        ltrim: ["list", 0],
        linsert: ["list", "BEFORE", "pivot", "item"],
        linsert: ["list", :after, "pivot", %{raw: "item"}],
        lpos: ["list", :member]
      ],
      hash_commands: [
        hset: ["hash", "field", %{raw: "value"}],
        hget: ["hash", :field],
        hmget: ["hash", []],
        hmget: ["hash", "field"],
        hmget: ["hash", ["one", :two]],
        hgetall: ["hash"],
        hdel: ["hash", []],
        hdel: ["hash", ["one", :two]],
        hexists: ["hash", 0],
        hlen: :hash,
        hkeys: ["hash"],
        hvals: ["hash"],
        hincrby: ["hash", "field", "1"],
        hincrbyfloat: ["hash", "field", 1.0],
        hsetnx: ["hash", "field", :value],
        hscan: ["hash", []],
        hscan: ["hash", "0"],
        hscan: ["hash", [-1]],
        hscan: ["hash", ["-1"]],
        hscan: ["hash", [0, "MATCH"]],
        hscan: ["hash", [0, "MATCH", :pattern]],
        hscan: ["hash", [0, "COUNT", 0]],
        hscan: ["hash", [0, "COUNT", 2, "count", 3]],
        hscan: ["hash", [0, "MATCH", "a*", "match", "b*"]],
        hscan: ["hash", [0, "NOVALUES"]]
      ]
    ]

    for {flag, commands} <- invalid, command <- commands do
      assert_raise ArgumentError, fn -> build_ordered([command], [{flag, true}]) end
    end
  end

  test "rejects invalid or duplicate ordered expiration, list and hash options" do
    for flag <- [:expiration, :list_commands, :hash_commands] do
      for value <- [nil, 0, "true", :enabled] do
        assert_raise ArgumentError, fn -> build_ordered([get: "key"], [{flag, value}]) end
      end

      assert_raise ArgumentError, fn ->
        build_ordered([get: "key"], [{flag, true}, {flag, true}])
      end

      assert_raise ArgumentError, fn ->
        build_ordered([get: "key"], [{flag, false}, {flag, true}])
      end
    end
  end

  test "ordered list opt-ins do not enable multi-key commands" do
    opts = [expiration: true, list_commands: true, hash_commands: true]

    for command <- [
          lmove: ["source", "destination", :left, :right],
          rpoplpush: ["source", "destination"],
          blpop: ["source", "destination", 0],
          lmpop: [2, "source", "destination", :left]
        ] do
      assert_raise FunctionClauseError, fn -> build_ordered([command], opts) end
    end
  end
end
