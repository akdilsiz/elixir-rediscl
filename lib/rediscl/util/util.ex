defmodule Rediscl.Query.Util do
  @moduledoc """
  Converts command arguments and decodes JSON replies locally.

  The `:rediscl` application selects `:json_library` at compile time (default:
  `Jason`). Pass library options directly as `opts` to these helpers.
  """

  @json_library Application.compile_env(:rediscl, :json_library, Jason)

  @doc """
  Prepares a value or list of arguments for a command.

  A map, including a struct, goes to `encode!/2`. In a list, binaries and
  integers pass through and every other entry is encoded separately. All other
  top-level inputs pass through unchanged. The encoder can raise.

      Rediscl.Query.Util.to_jstring(["id", 7, true]) == ["id", 7, "true"]
      Rediscl.Query.Util.to_jstring(true) == true
  """
  @spec to_jstring(Any.t(), Keyword.t()) :: Any.t()
  def to_jstring(params, opts \\ []) do
    jstring(params, opts)
  end

  defp jstring(params, opts) when is_list(params) do
    Enum.map(
      params,
      &cond do
        is_binary(&1) ->
          &1

        is_integer(&1) ->
          &1

        true ->
          @json_library.encode!(&1, opts)
      end
    )
  end

  defp jstring(params, opts) when is_map(params) do
    @json_library.encode!(params, opts)
  end

  defp jstring(params, _opts) do
    params
  end

  @doc false
  @spec decode_json_result(:undefined | binary(), keyword()) ::
          {:ok, term()} | {:error, :undefined | :invalid_json}
  def decode_json_result(:undefined, _opts), do: {:error, :undefined}

  def decode_json_result(value, opts) when is_binary(value) do
    case @json_library.decode(value, opts) do
      {:ok, _decoded} = result -> result
      {:error, _reason} -> {:error, :invalid_json}
    end
  end

  @doc """
  Decodes one JSON input or a list of separate JSON inputs with `decode!/2`.

  A list is decoded entry by entry, in order. Invalid input can raise, so a
  plain binary preserved by `to_jstring/2` need not round-trip.

      Rediscl.Query.Util.to_any(["7", "true"]) == [7, true]
      Rediscl.Query.Util.to_any("[7, true]") == [7, true]
  """
  @spec to_any(Any.t(), Keyword.t()) :: Any.t()
  def to_any(params, opts \\ []) do
    any(params, opts)
  end

  defp any(params, opts) when is_list(params) do
    Enum.map(
      params,
      &@json_library.decode!(&1, opts)
    )
  end

  defp any(params, opts) do
    @json_library.decode!(params, opts)
  end
end
