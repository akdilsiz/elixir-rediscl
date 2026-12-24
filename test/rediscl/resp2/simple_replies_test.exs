defmodule Rediscl.RESP2.SimpleRepliesTest do
  use ExUnit.Case, async: true

  alias Rediscl.RESP2.SimpleReplies

  test "decodes a complete status pipeline in order" do
    longest = String.duplicate("x", 64)

    for values <- [
          ["OK"],
          ["OK", "OK"],
          ["", ""],
          ["PONG", "PONG", "OK", "QUEUED", "PONG"],
          [longest, longest]
        ] do
      expected = Enum.map(values, &{:simple, &1})
      assert SimpleReplies.decode(wire(values), length(values)) == {:ok, expected, ""}
    end
  end

  test "leaves every other buffer to the stateful parser" do
    for {chunk, count} <- [
          {"+OK\r\n", 2},
          {"+OK\r\n+LONG", 2},
          {"+OK\r\n-ERR synthetic\r\n", 2},
          {"+OK\r\n+OK\r\n+", 2},
          {"+PONG\r\n+PONG\r\n+", 2},
          {"+a\nb\r\n+OK\r\n", 2},
          {wire([String.duplicate("x", 65), "OK"]), 2}
        ] do
      assert SimpleReplies.decode(chunk, count) == :fallback
    end
  end

  test "does not keep the whole input alive through a short value" do
    input = wire(List.duplicate("synthetic", 1_000))
    assert {:ok, [{:simple, value} | _], ""} = SimpleReplies.decode(input, 1_000)
    assert value == "synthetic"
    # The exact size of a small binary differs between OTP releases.
    assert :binary.referenced_byte_size(value) < div(byte_size(input), 100)
  end

  defp wire(values), do: Enum.map_join(values, &"+#{&1}\r\n")
end
