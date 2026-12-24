defmodule Rediscl.RESP2 do
  @moduledoc false

  alias Rediscl.RESP2.Encoder

  @defaults %{
    max_header_bytes: 4096,
    max_bulk_bytes: 8_388_608,
    max_elements: 65_536,
    max_depth: 64,
    max_frame_bytes: 16_777_216
  }
  # Pool queries never had size limits. Keep the largest cheap integer here so
  # the shared parser and encoder arithmetic needs no separate unlimited path.
  @unbounded 576_460_752_303_423_487
  @query_limits %{
    max_header_bytes: @unbounded,
    max_bulk_bytes: @unbounded,
    max_elements: @unbounded,
    max_depth: @unbounded,
    max_frame_bytes: @unbounded,
    query: true
  }
  @min_integer -9_223_372_036_854_775_808
  @max_integer 9_223_372_036_854_775_807
  @invalid {:error, :invalid_frame}
  @limit {:error, :limit_exceeded}

  defstruct [
    :limits,
    :left,
    phase: :type,
    stack: [],
    depth: 0,
    elements: 0,
    integer_text: false
  ]

  @opaque state :: %__MODULE__{}
  @type value ::
          {:simple, binary()}
          | {:error, binary()}
          | {:integer, integer()}
          | {:bulk, binary() | nil}
          | {:array, [value()] | nil}

  # Each top-level reply starts with a fresh wire budget, independent of trailing bytes.
  @spec new(keyword()) :: state()
  def new(opts \\ []) do
    limits = limits!(opts, %{})
    %__MODULE__{limits: limits, left: limits.max_frame_bytes}
  end

  # Pool queries return the original integer text, including a sign or zeros.
  @doc false
  @spec new_query() :: state()
  def new_query do
    %__MODULE__{limits: @query_limits, left: @unbounded, integer_text: true}
  end

  defp limits!([], overrides), do: Map.merge(@defaults, overrides)

  defp limits!([{key, value} | rest], overrides)
       when is_map_key(@defaults, key) and not is_map_key(overrides, key) and
              is_integer(value) and value > 0 do
    limits!(rest, Map.put(overrides, key, value))
  end

  defp limits!(_, _), do: raise(ArgumentError, "expected unique positive RESP2 limits")

  # Keep payloads as iodata and count their wire bytes without flattening the command.
  @spec encode(term(), keyword()) ::
          {:ok, iodata()} | {:error, :invalid_command | :limit_exceeded}
  def encode(command, opts \\ []) do
    encode_frame(command, limits!(opts, %{}))
  end

  # Pool queries accept every argument type and size that the pool always took.
  @doc false
  @spec encode_query(term()) :: {:ok, iodata()} | {:error, :invalid_command}
  def encode_query(command), do: encode_frame(command, @query_limits)

  defp encode_frame(command, limits) do
    with {:ok, frame, _} <- Encoder.encode(command, limits, limits.max_frame_bytes),
         do: {:ok, frame}
  end

  # A server error is a complete value, including inside an array.
  @spec feed(state(), binary()) ::
          {:more, state()} | {:ok, value(), binary()} | {:error, :invalid_frame | :limit_exceeded}
  def feed(%__MODULE__{} = state, chunk) when is_binary(chunk), do: parse(state, chunk)

  @spec finish(state()) :: :ok | {:error, :truncated_frame}
  def finish(%__MODULE__{phase: :type, stack: []}), do: :ok
  def finish(%__MODULE__{}), do: {:error, :truncated_frame}

  # The phase holds only unfinished data, never the already consumed input buffer.
  defp parse(state, <<>>), do: {:more, state}

  # Match the actual reply, never the command. Keep complete/3 for remainder ownership.
  defp parse(%{phase: :type, stack: [], left: left} = state, <<"+OK\r\n", rest::binary>>)
       when left >= 5 and state.limits.max_header_bytes >= 2 do
    complete(%{state | left: left - 5}, rest, {:simple, "OK"})
  end

  defp parse(%{phase: :type} = state, <<type, rest::binary>>) do
    cond do
      type not in [?+, ?-, ?:, ?$, ?*] ->
        @invalid

      type == ?* and state.depth >= state.limits.max_depth ->
        @limit

      state.left < 3 ->
        @limit

      type in [?+, ?-] ->
        text(state, rest, type)

      state.left < 4 ->
        @limit

      type == ?: and state.integer_text ->
        line(%{state | left: state.left - 1}, rest, type, 0, {:text, :start, []})

      true ->
        line(%{state | left: state.left - 1}, rest, type, 0, :start)
    end
  end

  defp parse(%{phase: {:line, type, size, acc}} = state, chunk),
    do: line(state, chunk, type, size, acc)

  defp parse(%{phase: {:lf, type, acc}} = state, <<?\n, rest::binary>>),
    do: header(%{state | left: state.left - 1}, rest, type, acc)

  defp parse(%{phase: {:body, needed, blocks, parts, count}} = state, chunk),
    do: body(state, chunk, needed, blocks, parts, count)

  defp parse(%{phase: {:bulk_cr, data}} = state, <<?\r, rest::binary>>),
    do: parse(%{state | phase: {:bulk_lf, data}}, rest)

  defp parse(%{phase: {:bulk_lf, data}} = state, <<?\n, rest::binary>>),
    do: complete(state, rest, {:bulk, data})

  defp parse(_, _), do: @invalid

  # Scan a contiguous text line without building a byte list. At the boundary
  # inspect the delimiter first: a bare LF is invalid even at the exact limit.
  defp text(state, input, type) do
    limit = min(state.limits.max_header_bytes, state.left - 3)
    scan_text(input, input, state, type, 0, limit)
  end

  defp scan_text(<<"\r\n", rest::binary>>, input, state, type, size, _) do
    tag = if type == ?+, do: :simple, else: :error
    value = detach(binary_part(input, 0, size))
    complete(%{state | left: state.left - size - 3}, rest, {tag, value})
  end

  defp scan_text(<<>>, input, state, type, size, _) do
    bytes = :lists.reverse(:binary.bin_to_list(input))
    {:more, %{state | left: state.left - size - 1, phase: {:line, type, size, bytes}}}
  end

  defp scan_text("\r", input, state, type, size, _) do
    bytes = :lists.reverse(:binary.bin_to_list(input, 0, size))
    {:more, %{state | left: state.left - size - 2, phase: {:lf, type, bytes}}}
  end

  defp scan_text(<<byte, _::binary>>, _, _, _, _, _) when byte in [?\r, ?\n], do: @invalid
  defp scan_text(_, _, _, _, limit, limit), do: @limit

  defp scan_text(<<_, rest::binary>>, input, state, type, size, limit),
    do: scan_text(rest, input, state, type, size + 1, limit)

  # Parse numeric headers digit by digit. Neither an enormous decimal conversion nor
  # rescanning a partial line is necessary, even for a long run of leading zeroes.
  defp line(state, <<>>, type, size, acc),
    do: {:more, %{state | phase: {:line, type, size, acc}}}

  defp line(_, <<?\n, _::binary>>, _, _, _), do: @invalid

  defp line(state, <<?\r, rest::binary>>, type, _, acc) do
    if acc in [:start, :plus, :minus] or
         match?({:text, part, _} when part in [:start, :plus, :minus], acc) do
      @invalid
    else
      case rest do
        <<?\n, tail::binary>> -> header(%{state | left: state.left - 2}, tail, type, acc)
        <<>> -> {:more, %{state | left: state.left - 1, phase: {:lf, type, acc}}}
        _ -> @invalid
      end
    end
  end

  defp line(state, <<byte, rest::binary>>, type, size, acc) do
    if size >= state.limits.max_header_bytes or state.left < 3 do
      @limit
    else
      next = %{state | left: state.left - 1}

      case advance(type, acc, byte, next) do
        {:error, _} = error -> error
        value -> line(next, rest, type, size + 1, value)
      end
    end
  end

  defp advance(type, bytes, byte, _) when type in [?+, ?-], do: [byte | bytes]

  defp advance(?:, {:text, acc, bytes}, byte, state) do
    case advance(?:, acc, byte, state) do
      {:error, _} = error -> error
      next -> {:text, next, [byte | bytes]}
    end
  end

  defp advance(?:, :start, ?+, _), do: :plus
  defp advance(_, :start, ?-, _), do: :minus
  defp advance(type, :minus, ?1, _) when type in [?$, ?*], do: :null
  defp advance(type, :minus, _, _) when type in [?$, ?*], do: @invalid
  defp advance(_, :null, _, _), do: @invalid
  defp advance(_, _, byte, _) when byte not in ?0..?9, do: @invalid

  defp advance(?:, acc, byte, _) do
    {sign, number} =
      case acc do
        :minus -> {-1, 0}
        :plus -> {1, 0}
        :start -> {1, 0}
        pair -> pair
      end

    value = number * 10 + sign * (byte - ?0)
    if value < @min_integer or value > @max_integer, do: @invalid, else: {sign, value}
  end

  defp advance(type, acc, byte, state) do
    length = if acc == :start, do: byte - ?0, else: acc * 10 + byte - ?0
    available = state.left - 2

    case type do
      ?$ ->
        if length > state.limits.max_bulk_bytes or length + 2 > available,
          do: @limit,
          else: length

      ?* ->
        if state.elements + length > state.limits.max_elements or length * 3 > available,
          do: @limit,
          else: length
    end
  end

  defp header(state, rest, ?+, bytes),
    do: complete(state, rest, {:simple, :erlang.list_to_binary(Enum.reverse(bytes))})

  defp header(state, rest, ?-, bytes),
    do: complete(state, rest, {:error, :erlang.list_to_binary(Enum.reverse(bytes))})

  defp header(state, rest, ?:, {:text, _, bytes}),
    do: complete(state, rest, {:bulk, :erlang.list_to_binary(Enum.reverse(bytes))})

  defp header(state, rest, ?:, {_, number}), do: complete(state, rest, {:integer, number})
  defp header(state, rest, ?$, :null), do: complete(state, rest, {:bulk, nil})
  defp header(state, rest, ?*, :null), do: complete(state, rest, {:array, nil})
  defp header(state, rest, ?*, 0), do: complete(state, rest, {:array, []})

  defp header(state, rest, ?$, length) do
    # Charge the entire payload and its trailer before accepting any body bytes.
    body(%{state | left: state.left - length - 2}, rest, length, [], [], 0)
  end

  defp header(state, rest, ?*, length) do
    # Each future sibling needs at least a tag and CRLF. Reserve those bytes so a
    # nested bulk cannot consume the space needed to finish its enclosing arrays.
    next = %{
      state
      | stack: [{length, []} | state.stack],
        depth: state.depth + 1,
        elements: state.elements + length,
        left: state.left - (length - 1) * 3,
        phase: :type
    }

    parse(next, rest)
  end

  # Batch small fragments to bound list overhead for byte-at-a-time delivery.
  # A fragment is copied into at most one block before final assembly.
  defp body(state, chunk, needed, blocks, parts, _) when byte_size(chunk) >= needed do
    <<last::binary-size(needed), rest::binary>> = chunk

    data =
      if blocks == [] and parts == [] do
        detach(last)
      else
        :erlang.iolist_to_binary(:lists.reverse(blocks, :lists.reverse(parts, [last])))
      end

    case rest do
      <<"\r\n", tail::binary>> -> complete(state, tail, {:bulk, data})
      _ -> parse(%{state | phase: {:bulk_cr, data}}, rest)
    end
  end

  defp body(state, <<>>, needed, blocks, parts, count),
    do: {:more, %{state | phase: {:body, needed, blocks, parts, count}}}

  defp body(state, chunk, needed, blocks, parts, count) do
    remaining = needed - byte_size(chunk)

    if count == 255 do
      block = :erlang.iolist_to_binary(:lists.reverse(parts, [chunk]))
      body(state, <<>>, remaining, [block | blocks], [], 0)
    else
      body(state, <<>>, remaining, blocks, [detach(chunk) | parts], count + 1)
    end
  end

  # Only the outermost value consumes a reply slot. Unwind completed arrays in
  # tail position, releasing the reservation for each sibling as it becomes current.
  defp complete(%{stack: []}, rest, value), do: {:ok, value, detach(rest)}

  defp complete(%{stack: [{1, values} | stack]} = state, rest, value) do
    array = {:array, Enum.reverse([value | values])}
    complete(%{state | stack: stack, depth: state.depth - 1}, rest, array)
  end

  defp complete(%{stack: [{remaining, values} | stack]} = state, rest, value) do
    next = [{remaining - 1, [value | values]} | stack]
    parse(%{state | stack: next, phase: :type, left: state.left + 3}, rest)
  end

  # Keep a small value or remainder from pinning a large input binary. Copying
  # only after the slice shrinks by half also avoids repeatedly copying a long tail.
  defp detach(bytes) do
    if :binary.referenced_byte_size(bytes) > 2 * byte_size(bytes),
      do: :binary.copy(bytes),
      else: bytes
  end
end
