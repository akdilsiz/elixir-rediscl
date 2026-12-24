defmodule Rediscl.RESP2.SimpleReplies do
  @moduledoc false

  @max_line 64

  # Decode a whole pipeline of short status replies from one buffer. A failed
  # match consumes nothing: the stateful parser still owns fragments, errors
  # and trailing data.
  @doc false
  @spec decode(binary(), pos_integer()) :: {:ok, list(), binary()} | :fallback
  def decode(chunk, count) when byte_size(chunk) >= 3 * count, do: take(chunk, count, [])
  def decode(_, _), do: :fallback

  # Match the actual values in order. Only exact exhaustion can return success.
  defp take(<<>>, 0, values), do: {:ok, Enum.reverse(values), <<>>}

  defp take(<<"+OK\r\n", rest::binary>>, count, values) when count > 0,
    do: take(rest, count - 1, [{:simple, "OK"} | values])

  defp take(<<?+, data::binary>>, count, values) when count > 0,
    do: line(data, data, 0, count, values)

  defp take(_, _, _), do: :fallback

  # A short value must not keep a large input buffer alive.
  defp line(<<"\r\n", rest::binary>>, data, size, count, values) do
    value = binary_part(data, 0, size)
    shared? = :binary.referenced_byte_size(value) > 2 * size
    value = if shared?, do: :binary.copy(value), else: value
    reply = {:simple, value}
    repeated(rest, count - 1, reply, [reply | values])
  end

  defp line(<<byte, rest::binary>>, data, size, count, values)
       when size < @max_line and byte not in [?\r, ?\n],
       do: line(rest, data, size + 1, count, values)

  defp line(_, _, _, _, _), do: :fallback

  # Reuse only the previous value of this buffer, after matching a whole frame.
  defp repeated(chunk, count, {:simple, value} = reply, values) when count > 0 do
    size = byte_size(value)

    case chunk do
      <<?+, ^value::binary-size(size), "\r\n", rest::binary>> ->
        repeated(rest, count - 1, reply, [reply | values])

      _ ->
        take(chunk, count, values)
    end
  end

  defp repeated(chunk, 0, _, values), do: take(chunk, 0, values)
end
