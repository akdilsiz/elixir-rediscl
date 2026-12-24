defmodule Rediscl.RESP2.Encoder do
  @moduledoc false

  # Only lengths are shared. Keys, values and whole commands never enter a cache.
  # Cover common command-name lengths without storing or trusting command names.
  @single_headers List.to_tuple(for n <- 0..32, do: "*1\r\n$#{n}\r\n")
  @max_cached_bulk 255
  @bulk_headers List.to_tuple(for n <- 0..@max_cached_bulk, do: "$#{n}\r\n")
  @array_headers List.to_tuple(for n <- 0..16, do: "*#{n}\r\n")
  @limit {:error, :limit_exceeded}
  @min_integer -9_223_372_036_854_775_808
  @max_integer 9_223_372_036_854_775_807

  @doc false
  @spec encode(term(), map(), pos_integer()) ::
          {:ok, iodata(), pos_integer()} | {:error, :invalid_command | :limit_exceeded}
  # With no arguments the array and bulk prefixes can be emitted together.
  # Seven prefix bytes are framing; only the remaining digits count as the header.
  def encode([name], limits, budget)
      when is_integer(budget) and budget > 0 and is_binary(name) and
             byte_size(name) < tuple_size(@single_headers) do
    size = byte_size(name)
    prefix = elem(@single_headers, size)
    total = byte_size(prefix) + size + 2
    field_fits = limits.max_elements >= 1 and size <= limits.max_bulk_bytes

    frame_fits =
      byte_size(prefix) - 7 <= limits.max_header_bytes and
        total <= min(budget, limits.max_frame_bytes)

    if field_fits and frame_fits do
      {:ok, [prefix, name, "\r\n"], total}
    else
      @limit
    end
  end

  # Dispatch on the complete command, never on a two-argument tail of a longer one.
  def encode([first, second], limits, budget)
      when is_integer(budget) and budget > 0 and is_binary(first) and is_binary(second) and
             byte_size(first) <= @max_cached_bulk and byte_size(second) <= @max_cached_bulk do
    first_header = elem(@bulk_headers, byte_size(first))
    second_header = elem(@bulk_headers, byte_size(second))
    largest = max(byte_size(first), byte_size(second))
    digits = max(byte_size(first_header), byte_size(second_header)) - 3

    # The array prefix costs four bytes and each payload needs a two-byte trailer.
    headers = byte_size(first_header) + byte_size(second_header)
    total = 8 + headers + byte_size(first) + byte_size(second)
    fields_fit = limits.max_elements >= 2 and largest <= limits.max_bulk_bytes

    frame_fits =
      digits <= limits.max_header_bytes and total <= min(budget, limits.max_frame_bytes)

    if fields_fit and frame_fits do
      {:ok, ["*2\r\n", first_header, first, "\r\n", second_header, second, "\r\n"], total}
    else
      @limit
    end
  end

  def encode(command, limits, budget) when is_integer(budget) and budget > 0 do
    args(command, limits, min(budget, limits.max_frame_bytes), 0, 0, [])
  end

  # The array count is known only at the end. Nested iodata keeps input order
  # without reversing the arguments or flattening their binary payloads.
  defp args([], limits, budget, count, used, parts) when count > 0 do
    header = if count <= 16, do: elem(@array_headers, count), else: "*#{count}\r\n"
    total = used + byte_size(header)

    if byte_size(header) - 3 > limits.max_header_bytes or total > budget do
      @limit
    else
      {:ok, [header, parts], total}
    end
  end

  defp args([_ | _], limits, _, count, _, _) when count >= limits.max_elements, do: @limit

  defp args([arg | rest], limits, budget, count, used, parts) when is_binary(arg) do
    size = byte_size(arg)
    header = if size <= @max_cached_bulk, do: elem(@bulk_headers, size), else: "$#{size}\r\n"
    total = used + byte_size(header) + size + 2

    # One prefix byte plus CRLF are not decimal digits. Reserve at least *1 CRLF.
    if size > limits.max_bulk_bytes or byte_size(header) - 3 > limits.max_header_bytes or
         total + 4 > budget do
      @limit
    else
      args(rest, limits, budget, count + 1, total, [parts, header, arg, "\r\n"])
    end
  end

  # Typed commands accept 64-bit integers only. Query conversions follow below.
  defp args([arg | rest], limits, budget, count, used, parts)
       when is_integer(arg) and arg >= @min_integer and arg <= @max_integer do
    args([Integer.to_string(arg) | rest], limits, budget, count, used, parts)
  end

  defp args([arg | rest], %{query: true} = limits, budget, count, used, parts) do
    case query_text(arg) do
      {:ok, text} -> args([text | rest], limits, budget, count, used, parts)
      :error -> {:error, :invalid_command}
    end
  end

  defp args(_, _, _, _, _, _), do: {:error, :invalid_command}

  # The wire bytes match what the pool has always sent for each Erlang type.
  defp query_text(arg) when is_list(arg) do
    {:ok, :erlang.list_to_binary(arg)}
  rescue
    ArgumentError -> :error
  end

  defp query_text(arg) when is_atom(arg), do: {:ok, Atom.to_string(arg)}
  defp query_text(arg) when is_integer(arg), do: {:ok, Integer.to_string(arg)}
  defp query_text(arg) when is_float(arg), do: {:ok, float_text(arg)}
  defp query_text(arg), do: {:ok, :erlang.term_to_binary(arg)}

  # Preserve byte-for-byte float spelling on both supported OTP lines.
  if String.to_integer(System.otp_release()) >= 25 do
    defp float_text(n), do: :erlang.float_to_binary(n, [:short])
  else
    defp float_text(n), do: :erlang.list_to_binary(:io_lib_format.fwrite_g(n))
  end
end
