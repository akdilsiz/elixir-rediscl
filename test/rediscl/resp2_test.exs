defmodule Rediscl.RESP2Test do
  use ExUnit.Case, async: true

  alias Rediscl.RESP2

  test "encodes binary and signed integer arguments as bulk strings" do
    assert encoded(["SET", <<0, 255, 13, 10>>, ""]) ==
             "*3\r\n$3\r\nSET\r\n$4\r\n" <> <<0, 255, 13, 10>> <> "\r\n$0\r\n\r\n"

    assert encoded(["N", -9_223_372_036_854_775_808, 0, 9_223_372_036_854_775_807]) ==
             "*4\r\n$1\r\nN\r\n$20\r\n-9223372036854775808\r\n$1\r\n0\r\n" <>
               "$19\r\n9223372036854775807\r\n"
  end

  test "rejects empty, improper and non-binary or non-integer commands" do
    for command <- [
          [],
          "GET",
          ["GET" | "key"],
          ["GET" | :key],
          ["GET", ["key"]],
          ["GET", <<1::1>>],
          ["GET", nil],
          ["GET", 1.0],
          ["GET", 9_223_372_036_854_775_808],
          ["GET", -9_223_372_036_854_775_809]
        ] do
      assert RESP2.encode(command) == {:error, :invalid_command}
    end
  end

  test "decodes independent vectors at every byte boundary and one byte at a time" do
    binary = <<0, 255, 13, 10, 42>>

    vectors = [
      {"+OK\r\n", {:simple, "OK"}},
      {"+\r\n", {:simple, ""}},
      {"+" <> <<0, 255>> <> "\r\n", {:simple, <<0, 255>>}},
      {"-ERR denied\r\n", {:error, "ERR denied"}},
      {"-\r\n", {:error, ""}},
      {":+9223372036854775807\r\n", {:integer, 9_223_372_036_854_775_807}},
      {":-9223372036854775808\r\n", {:integer, -9_223_372_036_854_775_808}},
      {":-0\r\n", {:integer, 0}},
      {":00009\r\n", {:integer, 9}},
      {"$5\r\n" <> binary <> "\r\n", {:bulk, binary}},
      {"$0\r\n\r\n", {:bulk, ""}},
      {"$-1\r\n", {:bulk, nil}},
      {"*0\r\n", {:array, []}},
      {"*-1\r\n", {:array, nil}},
      {"*4\r\n+OK\r\n*2\r\n-ERR nested\r\n$-1\r\n:-1\r\n*0\r\n",
       {:array,
        [
          {:simple, "OK"},
          {:array, [{:error, "ERR nested"}, {:bulk, nil}]},
          {:integer, -1},
          {:array, []}
        ]}}
    ]

    for {wire, expected} <- vectors do
      assert RESP2.feed(RESP2.new(), wire) == {:ok, expected, ""}

      for split <- 0..(byte_size(wire) - 1) do
        <<prefix::binary-size(split), suffix::binary>> = wire
        assert {:more, state} = RESP2.feed(RESP2.new(), prefix)
        assert RESP2.feed(state, suffix) == {:ok, expected, ""}
      end

      assert feed_bytes(wire) == {:ok, expected, ""}
    end
  end

  test "returns exactly one reply and leaves all trailing bytes untouched" do
    next = "$3\r\nabc\r\n"
    incomplete = "*2\r\n:1\r\n+"
    tail = next <> incomplete

    assert {:ok, {:error, "ERR"}, ^tail} = RESP2.feed(RESP2.new(), "-ERR\r\n" <> tail)
    assert {:ok, {:bulk, "abc"}, ^incomplete} = RESP2.feed(RESP2.new(), tail)
    assert {:more, state} = RESP2.feed(RESP2.new(), incomplete)
    assert RESP2.finish(state) == {:error, :truncated_frame}

    bytes = <<255, 0, 10>>
    assert RESP2.feed(RESP2.new(), "+OK\r\n" <> bytes) == {:ok, {:simple, "OK"}, bytes}
  end

  test "reports truncation at EOF for every nonempty proper prefix" do
    wire = "*3\r\n$4\r\na\r\nb\r\n*1\r\n:42\r\n+OK\r\n"
    state = RESP2.new()
    assert RESP2.finish(state) == :ok
    assert RESP2.feed(state, "") == {:more, state}

    for size <- 1..(byte_size(wire) - 1) do
      assert {:more, continuation} = RESP2.feed(state, binary_part(wire, 0, size))
      assert RESP2.feed(continuation, "") == {:more, continuation}
      assert RESP2.finish(continuation) == {:error, :truncated_frame}
    end

    assert RESP2.feed(state, wire) ==
             {:ok, {:array, [{:bulk, "a\r\nb"}, {:array, [{:integer, 42}]}, {:simple, "OK"}]}, ""}
  end

  test "rejects malformed headers, lengths and trailers" do
    for wire <- [
          "?OK\r\n",
          "+bad\n",
          "+bad\rX",
          ":\r\n",
          ":+\r\n",
          ":-\r\n",
          ": 1\r\n",
          ":1.0\r\n",
          ":1\n",
          ":1\rX",
          "$\r\n",
          "$+1\r\n",
          "$-0\r\n",
          "$-2\r\n",
          "$-10\r\n",
          "$1\n",
          "$1\rX",
          "$1\r\nx\n",
          "$1\r\nx\rX",
          "*\r\n",
          "*+1\r\n",
          "*-01\r\n",
          "*1x\r\n",
          "*1\r\n?"
        ] do
      assert RESP2.feed(RESP2.new(), wire) == {:error, :invalid_frame}
    end
  end

  test "keeps the original integer text for pool queries" do
    for text <- ["0", "+007", "-12"], split <- 1..(byte_size(text) + 2) do
      <<first::binary-size(split), rest::binary>> = ":" <> text <> "\r\n"
      assert {:more, state} = RESP2.feed(RESP2.new_query(), first)
      assert RESP2.feed(state, rest) == {:ok, {:bulk, text}, ""}
    end

    for wire <- [":\r\n", ":+\r\n", ":-\r\n", ":1x\r\n", ":9223372036854775808\r\n"] do
      assert RESP2.feed(RESP2.new_query(), wire) == {:error, :invalid_frame}
    end
  end

  test "rejects signed int64 overflow before the line terminator" do
    for {partial, offending_digit} <- [
          {":922337203685477580", "8"},
          {":+922337203685477580", "8"},
          {":-922337203685477580", "9"}
        ] do
      assert {:more, state} = RESP2.feed(RESP2.new(), partial)
      assert RESP2.feed(state, offending_digit) == {:error, :invalid_frame}
    end
  end

  test "requires unique, recognized, positive integer limits for both entry points" do
    limits = [:max_header_bytes, :max_bulk_bytes, :max_elements, :max_depth, :max_frame_bytes]

    invalid =
      [nil, %{}, [:max_depth], [max_unknown: 1], [{:max_depth, 1} | :bad]] ++
        Enum.flat_map(limits, fn key ->
          [[{key, 1}, {key, 2}] | for(value <- [0, -1, true, 1.0, "1"], do: [{key, value}])]
        end)

    for opts <- invalid do
      assert_raise ArgumentError, fn -> RESP2.new(opts) end
      assert_raise ArgumentError, fn -> RESP2.encode(["PING"], opts) end
    end

    opts = [max_header_bytes: 2, max_bulk_bytes: 4, max_elements: 1, max_depth: 1]
    assert encoded(["PING"], opts) == "*1\r\n$4\r\nPING\r\n"

    assert RESP2.feed(RESP2.new(opts), "*1\r\n$4\r\nPING\r\n") ==
             {:ok, {:array, [{:bulk, "PING"}]}, ""}
  end

  test "enforces header byte limits independently of bulk and frame budgets" do
    for {wire, value} <- [
          {"+ab\r\n", {:simple, "ab"}},
          {"-abc\r\n", {:error, "abc"}},
          {":+12\r\n", {:integer, 12}},
          {"$000\r\n\r\n", {:bulk, ""}},
          {"*001\r\n+\r\n", {:array, [{:simple, ""}]}}
        ] do
      assert decoded(wire, max_header_bytes: 3) == {:ok, value, ""}
    end

    for prefix <- ["+abcd", "-abcd", ":+123", "$0000", "*0000"] do
      assert decoded(prefix, max_header_bytes: 3) == {:error, :limit_exceeded}
    end

    arg = "123456789"
    assert encoded([arg], max_header_bytes: 1) == "*1\r\n$9\r\n123456789\r\n"
    assert RESP2.encode([arg <> "0"], max_header_bytes: 1) == {:error, :limit_exceeded}

    nine_empty = List.duplicate("", 9)
    assert encoded(nine_empty, max_header_bytes: 1) == "*9\r\n" <> :binary.copy("$0\r\n\r\n", 9)
    assert RESP2.encode(["" | nine_empty], max_header_bytes: 1) == {:error, :limit_exceeded}
  end

  test "enforces bulk payload size below, at and above the configured limit" do
    assert decoded("$2\r\nab\r\n", max_bulk_bytes: 3) == {:ok, {:bulk, "ab"}, ""}
    assert decoded("$3\r\nabc\r\n", max_bulk_bytes: 3) == {:ok, {:bulk, "abc"}, ""}
    assert decoded("$4", max_bulk_bytes: 3) == {:error, :limit_exceeded}

    assert encoded(["ab"], max_bulk_bytes: 3) == "*1\r\n$2\r\nab\r\n"
    assert encoded(["abc"], max_bulk_bytes: 3) == "*1\r\n$3\r\nabc\r\n"
    assert RESP2.encode(["abcd"], max_bulk_bytes: 3) == {:error, :limit_exceeded}
  end

  test "counts all declared array elements across nesting, not just the outer array" do
    assert decoded("*1\r\n*1\r\n+\r\n", max_elements: 3) ==
             {:ok, {:array, [{:array, [{:simple, ""}]}]}, ""}

    assert decoded("*2\r\n*1\r\n+\r\n*-1\r\n", max_elements: 3) ==
             {:ok, {:array, [{:array, [{:simple, ""}]}, {:array, nil}]}, ""}

    assert decoded("*2\r\n*2", max_elements: 3) == {:error, :limit_exceeded}
    assert decoded("*4", max_elements: 3) == {:error, :limit_exceeded}

    assert encoded(["a"], max_elements: 2) == "*1\r\n$1\r\na\r\n"
    assert encoded(["a", "b"], max_elements: 2) == "*2\r\n$1\r\na\r\n$1\r\nb\r\n"
    assert RESP2.encode(["a", "b", "c"], max_elements: 2) == {:error, :limit_exceeded}
  end

  test "counts array depth independently and releases it between siblings" do
    assert decoded("*1\r\n+\r\n", max_depth: 2) == {:ok, {:array, [{:simple, ""}]}, ""}

    assert decoded("*2\r\n*0\r\n*-1\r\n", max_depth: 2) ==
             {:ok, {:array, [{:array, []}, {:array, nil}]}, ""}

    assert decoded("*1\r\n*1\r\n*", max_depth: 2) == {:error, :limit_exceeded}
    assert encoded(["a", "b"], max_depth: 1) == "*2\r\n$1\r\na\r\n$1\r\nb\r\n"
  end

  test "charges the complete wire frame but never the remainder" do
    assert decoded("+a\r\n", max_frame_bytes: 5) == {:ok, {:simple, "a"}, ""}
    assert decoded("+ab\r\n", max_frame_bytes: 5) == {:ok, {:simple, "ab"}, ""}
    assert decoded("+abc", max_frame_bytes: 5) == {:error, :limit_exceeded}
    assert decoded("+", max_frame_bytes: 2) == {:error, :limit_exceeded}
    assert decoded(":", max_frame_bytes: 3) == {:error, :limit_exceeded}

    reply = "*2\r\n$3\r\nabc\r\n+\r\n"
    tail = ":1234567890123456\r\n" <> :binary.copy("+OK\r\n", 20)

    assert decoded(reply <> tail, max_frame_bytes: 16) ==
             {:ok, {:array, [{:bulk, "abc"}, {:simple, ""}]}, tail}

    assert {:more, state} = decoded("*2\r\n$", max_frame_bytes: 15)
    assert RESP2.feed(state, "3") == {:error, :limit_exceeded}
    assert decoded("*5", max_frame_bytes: 18) == {:error, :limit_exceeded}

    assert encoded(["abc"], max_frame_bytes: 14) == "*1\r\n$3\r\nabc\r\n"
    assert encoded(["abc"], max_frame_bytes: 13) == "*1\r\n$3\r\nabc\r\n"
    assert RESP2.encode(["abc"], max_frame_bytes: 12) == {:error, :limit_exceeded}
  end

  test "preserves a fragmented bulk across multiple 256-part batches" do
    payload = :binary.copy(<<255, 0, 13, 10>>, 150) <> <<42>>
    wire = "$601\r\n" <> payload <> "\r\n"
    assert feed_bytes(wire) == {:ok, {:bulk, payload}, ""}
  end

  test "detaches a small bulk payload from a carrier with a large second frame" do
    payload = :binary.copy(<<0, 255, 13, 10>>, 128)
    next_payload = :binary.copy(<<14, 0, 255, 9>>, 16_384)
    tail = IO.iodata_to_binary(["$65536\r\n", next_payload, "\r\n"])
    frame = IO.iodata_to_binary(["$512\r\n", payload, "\r\n", tail])
    view = binary_part(frame, 6, 512)

    assert view == payload
    assert :binary.referenced_byte_size(view) > 2 * byte_size(payload)

    assert {:ok, {:bulk, decoded}, remainder} = RESP2.feed(RESP2.new(), frame)
    assert decoded == payload
    assert remainder == tail
    assert :binary.referenced_byte_size(decoded) == byte_size(payload)
    assert {:ok, {:bulk, ^next_payload}, ""} = RESP2.feed(RESP2.new(), remainder)
  end

  test "detaches a small trailing frame from a carrier with a large first bulk" do
    payload = :binary.copy(<<14, 0, 255, 9>>, 16_384)
    next_payload = :binary.copy(<<0, 255, 13, 10>>, 128)
    tail = IO.iodata_to_binary(["$512\r\n", next_payload, "\r\n"])
    frame = IO.iodata_to_binary(["$65536\r\n", payload, "\r\n", tail])
    view = binary_part(frame, byte_size(frame) - byte_size(tail), byte_size(tail))

    assert view == tail
    assert :binary.referenced_byte_size(view) > 2 * byte_size(tail)

    assert {:ok, {:bulk, decoded}, remainder} = RESP2.feed(RESP2.new(), frame)
    assert decoded == payload
    assert remainder == tail
    assert :binary.referenced_byte_size(remainder) == byte_size(tail)
    assert {:ok, {:bulk, ^next_payload}, ""} = RESP2.feed(RESP2.new(), remainder)
  end

  defp encoded(command, opts \\ []) do
    assert {:ok, iodata} = RESP2.encode(command, opts)
    IO.iodata_to_binary(iodata)
  end

  defp decoded(wire, opts), do: RESP2.feed(RESP2.new(opts), wire)

  defp feed_bytes(wire) do
    initial_size = byte_size(wire) - 1
    <<initial::binary-size(initial_size), last::binary>> = wire

    state =
      for <<byte <- initial>>, reduce: RESP2.new() do
        state ->
          assert {:more, next} = RESP2.feed(state, <<byte>>)
          next
      end

    RESP2.feed(state, last)
  end
end
