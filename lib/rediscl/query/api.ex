defmodule Rediscl.Query.Api do
  @moduledoc """
  Builds command vectors for the driver without contacting a server.

  The first element is the command name. The remaining elements are arguments,
  not a server reply. These builders do not validate command syntax, check
  server support or guarantee that a command will run.

      alias Rediscl.Query.Api
      Api.set_ex("color", 30, "blue") == ["SETEX", "color", 30, "blue"]

  JSON conversion is off by default. With `jsonable: true`, the fields named
  in each function's documentation go through `Rediscl.Query.Util.to_jstring/2`.
  `json_opts` supplies encoder options, not extra command arguments. Maps become
  JSON, but binaries and integers pass through. Lists are converted element by
  element, not encoded as a single JSON array. Encoding can raise.

  For example, with the default encoder, `set/3` converts a map value while
  leaving the key alone. To convert the key too, add `encode_key: true`.

      Api.set("item", %{id: 7}, jsonable: true) == ["SET", "item", ~s({"id":7})]

  Use a list wherever a builder appends multiple arguments with `++`. A
  non-list tail can produce an improper list rather than a single argument.
  """

  import Rediscl.Query.Util, only: [to_jstring: 2]

  @doc """
  Prepends the supplied command name to its arguments in order.

  By default a non-list argument is wrapped in a list. With `jsonable: true`,
  the converted result is appended directly, so pass a list even for one
  argument.

      Rediscl.Query.Api.command("ECHO", ["hello"]) ==
        ["ECHO", "hello"]
  """
  @spec command(String.t(), List.t(), Keyword.t()) :: List.t()
  def command(command, key_or_keys, opts \\ []) do
    [command] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key_or_keys, Keyword.get(opts, :json_opts, []))
      else
        if is_list(key_or_keys) do
          key_or_keys
        else
          [key_or_keys]
        end
      end
  end

  @doc """
  Builds a one-element vector for a command with no arguments.

      Rediscl.Query.Api.command("PING") ==
        ["PING"]
  """
  @spec command(String.t()) :: List.t()
  def command(command) do
    [command]
  end

  @doc """
  Builds `EXISTS` to check one key. A list stays in one argument slot.

  `jsonable: true` converts the key without requiring `:encode_key`.

      Rediscl.Query.Api.exists("item") ==
        ["EXISTS", "item"]
  """
  @spec exists(String.t() | List.t() | Map.t(), Keyword.t()) :: List.t()
  def exists(key, opts \\ []) do
    [
      "EXISTS",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  @doc """
  Builds `TTL` to get the remaining lifetime in seconds.
  `jsonable: true` encodes a map key without requiring `:encode_key`.

      Rediscl.Query.Api.ttl("sample:key") ==
        ["TTL", "sample:key"]
  """
  @spec ttl(binary() | map(), keyword()) :: list()
  def ttl(key, opts \\ []) do
    ["TTL", expiration_key(key, opts)]
  end

  @doc """
  Builds `PTTL` to get the remaining lifetime in milliseconds.
  `jsonable: true` encodes a map key without requiring `:encode_key`.

      Rediscl.Query.Api.pttl("sample:key") ==
        ["PTTL", "sample:key"]
  """
  @spec pttl(binary() | map(), keyword()) :: list()
  def pttl(key, opts \\ []) do
    ["PTTL", expiration_key(key, opts)]
  end

  @doc """
  Builds `PERSIST` to remove the expiration without deleting the key.
  `jsonable: true` encodes a map key without requiring `:encode_key`.

      Rediscl.Query.Api.persist("sample:key") ==
        ["PERSIST", "sample:key"]
  """
  @spec persist(binary() | map(), keyword()) :: list()
  def persist(key, opts \\ []) do
    ["PERSIST", expiration_key(key, opts)]
  end

  @doc """
  Builds `EXPIRE` to set a relative lifetime in seconds.
  `jsonable: true` encodes a map key without requiring `:encode_key`.

      Rediscl.Query.Api.expire("sample:key", 60) ==
        ["EXPIRE", "sample:key", 60]
  """
  @spec expire(binary() | map(), integer(), keyword()) :: list()
  def expire(key, seconds, opts \\ []) when is_integer(seconds) do
    ["EXPIRE", expiration_key(key, opts), seconds]
  end

  @doc """
  Builds `PEXPIRE` to set a relative lifetime in milliseconds.
  `jsonable: true` encodes a map key without requiring `:encode_key`.

      Rediscl.Query.Api.pexpire("sample:key", 1_500) ==
        ["PEXPIRE", "sample:key", 1_500]
  """
  @spec pexpire(binary() | map(), integer(), keyword()) :: list()
  def pexpire(key, milliseconds, opts \\ []) when is_integer(milliseconds) do
    ["PEXPIRE", expiration_key(key, opts), milliseconds]
  end

  @doc """
  Builds `EXPIREAT` to set an absolute Unix timestamp in seconds.
  `jsonable: true` encodes a map key without requiring `:encode_key`.

      Rediscl.Query.Api.expire_at("sample:key", 2_000_000_000) ==
        ["EXPIREAT", "sample:key", 2_000_000_000]
  """
  @spec expire_at(binary() | map(), integer(), keyword()) :: list()
  def expire_at(key, unix_seconds, opts \\ []) when is_integer(unix_seconds) do
    ["EXPIREAT", expiration_key(key, opts), unix_seconds]
  end

  @doc """
  Builds `PEXPIREAT` to set an absolute Unix timestamp in milliseconds.
  `jsonable: true` encodes a map key without requiring `:encode_key`.

      Rediscl.Query.Api.pexpire_at("sample:key", 2_000_000_000_000) ==
        ["PEXPIREAT", "sample:key", 2_000_000_000_000]
  """
  @spec pexpire_at(binary() | map(), integer(), keyword()) :: list()
  def pexpire_at(key, unix_milliseconds, opts \\ []) when is_integer(unix_milliseconds) do
    ["PEXPIREAT", expiration_key(key, opts), unix_milliseconds]
  end

  defp expiration_key(key, _opts) when is_binary(key), do: key

  defp expiration_key(key, opts) when is_map(key) do
    if Keyword.get(opts, :jsonable, false) do
      to_jstring(key, Keyword.get(opts, :json_opts, []))
    else
      key
    end
  end

  @doc """
  Builds `APPEND` with the key followed by the suffix to append.

  `jsonable: true` converts the value. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.append("title", "!") ==
        ["APPEND", "title", "!"]
  """
  @spec append(String.t() | List.t() | Map.t(), String.t() | List.t() | Map.t(), Keyword.t()) ::
          List.t()
  def append(key, value, opts \\ []) do
    [
      "APPEND",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `SET` with the key followed by one value. A list value stays in one
  slot.

  `jsonable: true` converts the value. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.set("color", "blue") ==
        ["SET", "color", "blue"]
  """
  @spec set(String.t() | List.t() | Map.t(), String.t() | List.t() | Map.t(), Keyword.t()) ::
          List.t()
  def set(key, value, opts \\ []) do
    [
      "SET",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `SETEX` with the lifetime in seconds between the key and value.

  `jsonable: true` converts the value. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.set_ex("color", 30, "blue") ==
        ["SETEX", "color", 30, "blue"]
  """
  @spec set_ex(
          String.t() | List.t() | Map.t(),
          Integer.t(),
          String.t() | List.t() | Map.t() | Integer.t(),
          Keyword.t()
        ) ::
          List.t()
  def set_ex(key, second, value, opts \\ []) do
    [
      "SETEX",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      second,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `SETNX` with a key and value for a write only if the key is absent.

  `jsonable: true` converts the value. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.set_nx("color", "blue") ==
        ["SETNX", "color", "blue"]
  """
  @spec set_nx(
          String.t() | List.t() | Map.t(),
          String.t() | List.t() | Map.t() | Integer.t(),
          Keyword.t()
        ) ::
          List.t()
  def set_nx(key, value, opts \\ []) do
    [
      "SETNX",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `SETRANGE` with the byte offset before the replacement value.

  `jsonable: true` converts the value. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.set_range("title", 2, "ab") ==
        ["SETRANGE", "title", 2, "ab"]
  """
  @spec set_range(
          String.t() | List.t() | Map.t(),
          Integer.t(),
          String.t() | List.t() | Map.t(),
          Keyword.t()
        ) ::
          List.t()
  def set_range(key, offset, value, opts \\ []) do
    [
      "SETRANGE",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      offset,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `PSETEX` with the lifetime in milliseconds between the key and value.

  `jsonable: true` converts the value. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.pset_ex("color", 500, "blue") ==
        ["PSETEX", "color", 500, "blue"]
  """
  @spec pset_ex(String.t(), Integer.t(), String.t() | Integer.t(), Keyword.t()) :: List.t()
  def pset_ex(key, milisecond, value, opts \\ []) do
    [
      "PSETEX",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      milisecond,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `GET` to read the string at a single key.

  `jsonable: true` converts the key without requiring `:encode_key`.

      Rediscl.Query.Api.get("color") ==
        ["GET", "color"]
  """
  @spec get(String.t(), Keyword.t()) :: List.t()
  def get(key, opts \\ []) do
    [
      "GET",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  @doc """
  Builds `GETRANGE` with the key and inclusive start and stop byte offsets.

  `jsonable: true` converts the key without requiring `:encode_key`.

      Rediscl.Query.Api.get_range("title", 0, 3) ==
        ["GETRANGE", "title", 0, 3]
  """
  @spec get_range(String.t(), Integer.t(), Integer.t(), Keyword.t()) :: List.t()
  def get_range(key, start, stop, opts \\ []) do
    [
      "GETRANGE",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      start,
      stop
    ]
  end

  @doc """
  Builds `GETSET` with the key and replacement value to request the previous
  value.

  `jsonable: true` converts the value. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.get_set("color", "red") ==
        ["GETSET", "color", "red"]
  """
  @spec get_set(String.t(), String.t(), Keyword.t()) :: List.t()
  def get_set(key, value, opts \\ []) do
    [
      "GETSET",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `STRLEN` to request the byte length of a string.

  `jsonable: true` converts the key without requiring `:encode_key`.

      Rediscl.Query.Api.strlen("color") ==
        ["STRLEN", "color"]
  """
  @spec strlen(String.t(), Keyword.t()) :: List.t()
  def strlen(key, opts \\ []) do
    [
      "STRLEN",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  @doc """
  Builds `INCR` to increase a counter by one, with no amount argument.

  `jsonable: true` converts the key without requiring `:encode_key`.

      Rediscl.Query.Api.incr("visits") ==
        ["INCR", "visits"]
  """
  @spec incr(String.t(), Keyword.t()) :: List.t()
  def incr(key, opts \\ []) do
    [
      "INCR",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  @doc """
  Builds `INCRBY` with the key followed by an integer increment, passed
  through unchanged.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.incr_by("visits", 3) ==
        ["INCRBY", "visits", 3]
  """
  @spec incr_by(String.t(), Integer.t(), Keyword.t()) :: List.t()
  def incr_by(key, value, opts \\ []) do
    [
      "INCRBY",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      value
    ]
  end

  @doc """
  Builds `INCRBYFLOAT` with the key followed by a floating-point increment,
  passed through unchanged.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.incr_by_float("price", "0.25") ==
        ["INCRBYFLOAT", "price", "0.25"]
  """
  @spec incr_by_float(String.t(), String.t(), Keyword.t()) :: List.t()
  def incr_by_float(key, value, opts \\ []) do
    [
      "INCRBYFLOAT",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      value
    ]
  end

  @doc """
  Builds `DECR` to decrease a counter by one, with no amount argument.

  `jsonable: true` converts the key without requiring `:encode_key`.

      Rediscl.Query.Api.decr("stock") ==
        ["DECR", "stock"]
  """
  @spec decr(String.t(), Keyword.t()) :: List.t()
  def decr(key, opts \\ []) do
    [
      "DECR",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  @doc """
  Builds `DECRBY` with the key followed by a decrement, passed through
  unchanged.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.decr_by("stock", 2) ==
        ["DECRBY", "stock", 2]
  """
  @spec decr_by(String.t(), Integer.t(), Keyword.t()) :: List.t()
  def decr_by(key, decrement, opts \\ []) do
    [
      "DECRBY",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      decrement
    ]
  end

  @doc """
  Builds `MSET` for a multi-key write. Supply a flat list of alternating keys
  and values.

  `jsonable: true` converts both keys and values element by element. The
  builder does not pair entries or check the list length.

      Rediscl.Query.Api.mset(["a", 1, "b", 2]) ==
        ["MSET", "a", 1, "b", 2]
  """
  @spec mset(List.t(), Keyword.t()) :: List.t()
  def mset(keys_and_values, opts \\ []) do
    ["MSET"] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys_and_values, Keyword.get(opts, :json_opts, []))
      else
        keys_and_values
      end
  end

  @doc """
  Builds `MSETNX` for a write only if all keys are absent. Supply a flat list
  of alternating keys and values.

  `jsonable: true` converts both keys and values element by element. The
  builder does not pair entries or check the list length.

      Rediscl.Query.Api.mset_nx(["a", 1, "b", 2]) ==
        ["MSETNX", "a", 1, "b", 2]
  """
  @spec mset_nx(List.t(), Keyword.t()) :: List.t()
  def mset_nx(keys_and_values, opts \\ []) do
    ["MSETNX"] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys_and_values, Keyword.get(opts, :json_opts, []))
      else
        keys_and_values
      end
  end

  @doc """
  Builds `MGET` with one argument per key in the requested read order.

  `jsonable: true` converts the key list element by element, without
  `:encode_key`.

      Rediscl.Query.Api.mget(["a", "b"]) ==
        ["MGET", "a", "b"]
  """
  @spec mget(List.t(), Keyword.t()) :: List.t()
  def mget(keys, opts \\ []) do
    ["MGET"] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `DEL` for one key or a list of keys. Each list entry becomes a
  separate argument.

  `jsonable: true` converts the single key or each list entry without
  `:encode_key`.

      Rediscl.Query.Api.del(["a", "b"]) ==
        ["DEL", "a", "b"]
  """
  @spec del(List.t() | Map.t() | String.t(), Keyword.t()) :: List.t()
  def del(keys, opts \\ []) do
    del_q(keys, opts)
  end

  defp del_q(keys, opts) when is_list(keys) do
    ["DEL"] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  defp del_q(key, opts) when not is_list(key) do
    [
      "DEL",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  @doc """
  Builds `LLEN` for a single list key.

      Rediscl.Query.Api.llen("sample:list") ==
        ["LLEN", "sample:list"]
  """
  @spec llen(binary() | map(), keyword()) :: list()
  def llen(key, opts \\ []) do
    ["LLEN", list_key(key, opts)]
  end

  @doc """
  Builds `LINDEX` with a zero-based index or negative offset.

      Rediscl.Query.Api.lindex("sample:list", -1) ==
        ["LINDEX", "sample:list", -1]
  """
  @spec lindex(binary() | map(), integer(), keyword()) :: list()
  def lindex(key, index, opts \\ []) when is_integer(index) do
    ["LINDEX", list_key(key, opts), index]
  end

  @doc """
  Builds `LPOP` without a count when it is `nil`.

      Rediscl.Query.Api.lpop("sample:list", 2) ==
        ["LPOP", "sample:list", 2]
  """
  @spec lpop(binary() | map(), integer() | nil, keyword()) :: list()
  def lpop(key, count \\ nil, opts \\ []) when is_nil(count) or is_integer(count) do
    ["LPOP", list_key(key, opts) | List.wrap(count)]
  end

  @doc """
  Builds `RPOP` without a count when it is `nil`.

      Rediscl.Query.Api.rpop("sample:list", 2) ==
        ["RPOP", "sample:list", 2]
  """
  @spec rpop(binary() | map(), integer() | nil, keyword()) :: list()
  def rpop(key, count \\ nil, opts \\ []) when is_nil(count) or is_integer(count) do
    ["RPOP", list_key(key, opts) | List.wrap(count)]
  end

  @doc """
  Builds `LTRIM` with inclusive start and stop indexes.

      Rediscl.Query.Api.ltrim("sample:list", 0, -2) ==
        ["LTRIM", "sample:list", 0, -2]
  """
  @spec ltrim(binary() | map(), integer(), integer(), keyword()) :: list()
  def ltrim(key, start, stop, opts \\ []) when is_integer(start) and is_integer(stop) do
    ["LTRIM", list_key(key, opts), start, stop]
  end

  @doc """
  Builds `LINSERT` before or after the first matching pivot.

      Rediscl.Query.Api.linsert("sample:list", :after, "a", "b") ==
        ["LINSERT", "sample:list", "AFTER", "a", "b"]
  """
  @spec linsert(
          binary() | map(),
          :before | :after,
          binary() | integer() | map(),
          binary() | integer() | map(),
          keyword()
        ) :: list()
  def linsert(key, position, pivot, value, opts \\ []) when position in [:before, :after] do
    direction = if position == :before, do: "BEFORE", else: "AFTER"

    ["LINSERT", list_key(key, opts), direction, list_member(pivot, opts), list_member(value, opts)]
  end

  @doc """
  Builds `LPOS` for the first matching member.

      Rediscl.Query.Api.lpos("sample:list", "b") ==
        ["LPOS", "sample:list", "b"]
  """
  @spec lpos(binary() | map(), binary() | integer() | map(), keyword()) :: list()
  def lpos(key, value, opts \\ []) do
    ["LPOS", list_key(key, opts), list_member(value, opts)]
  end

  defp list_key(key, _opts) when is_binary(key), do: key

  defp list_key(key, opts) when is_map(key) do
    if opts[:jsonable] == true and opts[:encode_key] == true do
      to_jstring(key, Keyword.get(opts, :json_opts, []))
    else
      raise ArgumentError, "map list keys require jsonable: true and encode_key: true"
    end
  end

  defp list_member(value, _opts) when is_binary(value) or is_integer(value), do: value

  defp list_member(value, opts) when is_map(value) do
    if opts[:jsonable] == true do
      to_jstring(value, Keyword.get(opts, :json_opts, []))
    else
      raise ArgumentError, "map list members require jsonable: true"
    end
  end

  @doc """
  Builds `LPUSH` for insertion at the head. Pass a list even for one item;
  entries follow the key in input order.

  `jsonable: true` converts the list entries. Add `encode_key: true` to
  convert the key too.

      Rediscl.Query.Api.lpush("queue", ["a", "b"]) ==
        ["LPUSH", "queue", "a", "b"]
  """
  @spec lpush(String.t(), List.t(), Keyword.t()) :: List.t()
  def lpush(key, values, opts \\ []) do
    [
      "LPUSH",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(values, Keyword.get(opts, :json_opts, []))
      else
        values
      end
  end

  @doc """
  Builds `RPUSH` for insertion at the tail. Pass a list even for one item;
  entries follow the key in input order.

  `jsonable: true` converts the list entries. Add `encode_key: true` to
  convert the key too.

      Rediscl.Query.Api.rpush("queue", ["a", "b"]) ==
        ["RPUSH", "queue", "a", "b"]
  """
  @spec rpush(String.t(), List.t(), Keyword.t()) :: List.t()
  def rpush(key, values, opts \\ []) do
    [
      "RPUSH",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(values, Keyword.get(opts, :json_opts, []))
      else
        values
      end
  end

  @doc """
  Builds `LSET` with the list key, index and replacement value.

  `jsonable: true` converts the value. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.lset("queue", 1, "job") ==
        ["LSET", "queue", 1, "job"]
  """
  @spec lset(String.t(), Integer.t(), String.t()) :: List.t()
  def lset(key, index, value, opts \\ []) do
    [
      "LSET",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      index,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `LRANGE` with the list key and inclusive start and stop indices.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.lrange("queue", 0, -1) ==
        ["LRANGE", "queue", 0, -1]
  """
  @spec lrange(
          String.t() | List.t() | Map.t(),
          Integer.t(),
          Integer.t(),
          Keyword.t()
        ) ::
          List.t()
  def lrange(key, start, stop, opts \\ []) do
    [
      "LRANGE",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      start,
      stop
    ]
  end

  @doc """
  Builds `LREM` with the signed removal count before the value to match.

  `jsonable: true` converts the value. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.lrem("queue", -1, "job") ==
        ["LREM", "queue", -1, "job"]
  """
  @spec lrem(String.t(), Integer.t(), String.t(), Keyword.t()) :: List.t()
  def lrem(key, count, value, opts \\ []) do
    [
      "LREM",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      count,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @typep hash_arg() :: binary() | integer() | map()

  @doc """
  Builds `HSET` for one field and value.

      Rediscl.Query.Api.hset("sample:hash", "color", "blue") ==
        ["HSET", "sample:hash", "color", "blue"]
  """
  @spec hset(binary() | map(), hash_arg(), hash_arg(), keyword()) :: list()
  def hset(key, field, value, opts \\ []) do
    ["HSET", hash_key(key, opts), hash_arg(field, opts), hash_arg(value, opts)]
  end

  @doc """
  Builds `HGET` for one field.

      Rediscl.Query.Api.hget("sample:hash", "color") ==
        ["HGET", "sample:hash", "color"]
  """
  @spec hget(binary() | map(), hash_arg(), keyword()) :: list()
  def hget(key, field, opts \\ []) do
    ["HGET", hash_key(key, opts), hash_arg(field, opts)]
  end

  @doc """
  Builds `HMGET` in field order, preserving duplicates.

      Rediscl.Query.Api.hmget("sample:hash", ["color", "size", "color"]) ==
        ["HMGET", "sample:hash", "color", "size", "color"]
  """
  @spec hmget(binary() | map(), nonempty_list(hash_arg()), keyword()) :: list()
  def hmget(key, [_ | _] = fields, opts \\ []) do
    ["HMGET", hash_key(key, opts) | Enum.map(fields, &hash_arg(&1, opts))]
  end

  @doc """
  Builds `HGETALL` for all fields and values.

      Rediscl.Query.Api.hgetall("sample:hash") ==
        ["HGETALL", "sample:hash"]
  """
  @spec hgetall(binary() | map(), keyword()) :: list()
  def hgetall(key, opts \\ []) do
    ["HGETALL", hash_key(key, opts)]
  end

  @doc """
  Builds `HDEL` for one field or a nonempty list of fields.

      Rediscl.Query.Api.hdel("sample:hash", ["color", "size"]) ==
        ["HDEL", "sample:hash", "color", "size"]
  """
  @spec hdel(binary() | map(), hash_arg() | nonempty_list(hash_arg()), keyword()) :: list()
  def hdel(key, field_or_fields, opts \\ [])

  def hdel(key, [_ | _] = fields, opts) do
    ["HDEL", hash_key(key, opts) | Enum.map(fields, &hash_arg(&1, opts))]
  end

  def hdel(key, field, opts) when not is_list(field) do
    ["HDEL", hash_key(key, opts), hash_arg(field, opts)]
  end

  @doc """
  Builds `HEXISTS` for one field.

      Rediscl.Query.Api.hexists("sample:hash", "size") ==
        ["HEXISTS", "sample:hash", "size"]
  """
  @spec hexists(binary() | map(), hash_arg(), keyword()) :: list()
  def hexists(key, field, opts \\ []) do
    ["HEXISTS", hash_key(key, opts), hash_arg(field, opts)]
  end

  @doc """
  Builds `HLEN` for a single hash key.

      Rediscl.Query.Api.hlen("sample:hash") ==
        ["HLEN", "sample:hash"]
  """
  @spec hlen(binary() | map(), keyword()) :: list()
  def hlen(key, opts \\ []) do
    ["HLEN", hash_key(key, opts)]
  end

  @doc """
  Builds `HKEYS` for a single hash key.

      Rediscl.Query.Api.hkeys("sample:hash") ==
        ["HKEYS", "sample:hash"]
  """
  @spec hkeys(binary() | map(), keyword()) :: list()
  def hkeys(key, opts \\ []) do
    ["HKEYS", hash_key(key, opts)]
  end

  @doc """
  Builds `HVALS` for a single hash key.

      Rediscl.Query.Api.hvals("sample:hash") ==
        ["HVALS", "sample:hash"]
  """
  @spec hvals(binary() | map(), keyword()) :: list()
  def hvals(key, opts \\ []) do
    ["HVALS", hash_key(key, opts)]
  end

  @doc """
  Builds `HINCRBY` with an integer increment.

      Rediscl.Query.Api.hincrby("sample:hash", "score", -2) ==
        ["HINCRBY", "sample:hash", "score", -2]
  """
  @spec hincrby(binary() | map(), hash_arg(), integer(), keyword()) :: list()
  def hincrby(key, field, increment, opts \\ []) when is_integer(increment) do
    ["HINCRBY", hash_key(key, opts), hash_arg(field, opts), increment]
  end

  @doc """
  Builds `HINCRBYFLOAT` with a decimal binary increment.

      Rediscl.Query.Api.hincrbyfloat("sample:hash", "score", "0.25") ==
        ["HINCRBYFLOAT", "sample:hash", "score", "0.25"]
  """
  @spec hincrbyfloat(binary() | map(), hash_arg(), binary(), keyword()) :: list()
  def hincrbyfloat(key, field, increment, opts \\ []) when is_binary(increment) do
    ["HINCRBYFLOAT", hash_key(key, opts), hash_arg(field, opts), increment]
  end

  @doc """
  Builds `HSETNX` to set a field only if absent.

      Rediscl.Query.Api.hsetnx("sample:hash", "color", "green") ==
        ["HSETNX", "sample:hash", "color", "green"]
  """
  @spec hsetnx(binary() | map(), hash_arg(), hash_arg(), keyword()) :: list()
  def hsetnx(key, field, value, opts \\ []) do
    ["HSETNX", hash_key(key, opts), hash_arg(field, opts), hash_arg(value, opts)]
  end

  @doc """
  Builds `HSCAN` for a cursor and optional scan arguments.

      Rediscl.Query.Api.hscan("sample:hash", ["0", "COUNT", 10]) ==
        ["HSCAN", "sample:hash", "0", "COUNT", 10]
  """
  @spec hscan(binary() | map(), nonempty_list(binary() | integer()), keyword()) :: list()
  def hscan(key, [cursor | args], opts \\ []) when is_binary(cursor) or is_integer(cursor) do
    unless Enum.all?(args, &(is_binary(&1) or is_integer(&1))) do
      raise ArgumentError, "HSCAN arguments must be binaries or integers"
    end

    ["HSCAN", hash_key(key, opts), cursor | args]
  end

  defp hash_key(key, _opts) when is_binary(key), do: key

  defp hash_key(key, opts) when is_map(key) do
    if opts[:jsonable] == true and opts[:encode_key] == true do
      to_jstring(key, Keyword.get(opts, :json_opts, []))
    else
      raise ArgumentError, "map hash keys require jsonable: true and encode_key: true"
    end
  end

  defp hash_arg(value, _opts) when is_binary(value) or is_integer(value), do: value

  defp hash_arg(value, opts) when is_map(value) do
    if opts[:jsonable] == true do
      to_jstring(value, Keyword.get(opts, :json_opts, []))
    else
      raise ArgumentError, "map hash fields and values require jsonable: true"
    end
  end

  @doc """
  Builds `SADD` for adding set members. Pass a list even for one item; entries
  follow the key in input order.

  `jsonable: true` converts the list entries. Add `encode_key: true` to
  convert the key too.

      Rediscl.Query.Api.sadd("tags", ["a", "b"]) ==
        ["SADD", "tags", "a", "b"]
  """
  @spec sadd(String.t() | List.t() | Map.t(), String.t() | List.t() | Map.t(), Keyword.t()) ::
          List.t()
  def sadd(key, values, opts \\ []) do
    [
      "SADD",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(values, Keyword.get(opts, :json_opts, []))
      else
        values
      end
  end

  @doc """
  Builds `SCARD` to request the number of members in a set.

  `jsonable: true` converts the key without requiring `:encode_key`.

      Rediscl.Query.Api.scard("tags") ==
        ["SCARD", "tags"]
  """
  @spec scard(String.t() | List.t() | Map.t(), Keyword.t()) :: List.t()
  def scard(key, opts \\ []) do
    [
      "SCARD",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  @doc """
  Builds `SDIFF` with the base set first, then the sets to subtract.

  `jsonable: true` converts the key list element by element, without
  `:encode_key`.

      Rediscl.Query.Api.sdiff(["a", "b"]) ==
        ["SDIFF", "a", "b"]
  """
  @spec sdiff(List.t(), Keyword.t()) :: List.t()
  def sdiff(keys, opts \\ []) do
    ["SDIFF"] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `SDIFFSTORE` with the destination, the base set and then the sets to
  subtract.

  `jsonable: true` converts the source keys. Add `encode_key: true` to convert
  the destination too.

      Rediscl.Query.Api.sdiffstore("out", ["a", "b"]) ==
        ["SDIFFSTORE", "out", "a", "b"]
  """
  @spec sdiffstore(String.t() | List.t() | Map.t(), List.t(), Keyword.t()) :: List.t()
  def sdiffstore(key, keys, opts \\ []) do
    [
      "SDIFFSTORE",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `SINTER` with the source keys for a set intersection.

  `jsonable: true` converts the key list element by element, without
  `:encode_key`.

      Rediscl.Query.Api.sinter(["a", "b"]) ==
        ["SINTER", "a", "b"]
  """
  @spec sinter(List.t(), Keyword.t()) :: List.t()
  def sinter(keys, opts \\ []) do
    ["SINTER"] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `SINTERSTORE` with the destination before the sets to intersect.

  `jsonable: true` converts the source keys. Add `encode_key: true` to convert
  the destination too.

      Rediscl.Query.Api.sinterstore("out", ["a", "b"]) ==
        ["SINTERSTORE", "out", "a", "b"]
  """
  @spec sinterstore(String.t() | Map.t() | List.t(), List.t(), Keyword.t()) :: List.t()
  def sinterstore(key, keys, opts \\ []) do
    [
      "SINTERSTORE",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `SISMEMBER` with the set key followed by the member to look up.

  `jsonable: true` converts the member. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.sismember("tags", "red") ==
        ["SISMEMBER", "tags", "red"]
  """
  @spec sismember(String.t() | List.t() | Map.t(), String.t(), Keyword.t()) :: List.t()
  def sismember(key, value, opts \\ []) do
    [
      "SISMEMBER",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `SMEMBERS` to request all members of a set.

  `jsonable: true` converts the key without requiring `:encode_key`.

      Rediscl.Query.Api.smembers("tags") ==
        ["SMEMBERS", "tags"]
  """
  @spec smembers(String.t() | List.t() | Map.t(), Keyword.t()) :: List.t()
  def smembers(key, opts \\ []) do
    [
      "SMEMBERS",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  @doc """
  Builds `SMOVE` with the source key, destination key and member in that
  order.

  `jsonable: true` converts the member. In that mode, use `:encode_key` for
  the source, `:encode_key_two` for the destination or `:encode_multiple_keys`
  for both. Set the chosen flags to `true`.

      Rediscl.Query.Api.smove("new", "done", "job") ==
        ["SMOVE", "new", "done", "job"]
  """
  @spec smove(
          String.t() | List.t() | Map.t(),
          String.t() | List.t() | Map.t(),
          String.t() | List.t() | Map.t(),
          Keyword.t()
        ) :: List.t()
  def smove(key_one, key_two, value, opts \\ []) do
    [
      "SMOVE",
      if Keyword.get(opts, :jsonable, false) and
           (Keyword.get(opts, :encode_key, false) or
              Keyword.get(opts, :encode_multiple_keys, false)) do
        to_jstring(key_one, Keyword.get(opts, :json_opts, []))
      else
        key_one
      end,
      if Keyword.get(opts, :jsonable, false) and
           (Keyword.get(opts, :encode_key_two, false) or
              Keyword.get(opts, :encode_multiple_keys, false)) do
        to_jstring(key_two, Keyword.get(opts, :json_opts, []))
      else
        key_two
      end,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `SPOP` to remove random members. The count follows the key unless
  omitted or `nil`.

  Pass `nil` as the second argument to supply options without a count.
  `jsonable: true` converts the key without requiring `:encode_key`.

      Rediscl.Query.Api.spop("tags", 2) ==
        ["SPOP", "tags", 2]
  """
  @spec spop(String.t() | List.t() | Map.t(), Integer.t() | nil, Keyword.t()) :: List.t()
  def spop(key, count \\ nil, opts \\ []) do
    spop(key, count, opts, :in)
  end

  defp spop(key, nil, opts, :in) do
    [
      "SPOP",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  defp spop(key, count, opts, :in) do
    [
      "SPOP",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      count
    ]
  end

  # @doc ""
  # @spec spop(String.t | List.t | Map.t, Keyword.t) :: List.t
  # def spop(key, opts \\ []) do
  # 	["SPOP", cond do
  # 		Keyword.get(opts, :jsonable, false) == true ->
  # 			@json_library.encode!(key, Keyword.get(opts, :json_opts, []))
  # 		true ->
  # 			key
  # 	end]
  # end

  @doc """
  Builds `SRANDMEMBER` to sample members without removal. The count follows
  the key unless omitted or `nil`.

  Pass `nil` as the second argument to supply options without a count.
  `jsonable: true` converts the key without requiring `:encode_key`.

      Rediscl.Query.Api.srandmember("tags", nil, jsonable: true) ==
        ["SRANDMEMBER", "tags"]
  """
  @spec srandmember(String.t() | List.t() | Map.t(), Integer.t() | nil, Keyword.t()) ::
          List.t()
  def srandmember(key, count \\ nil, opts \\ []) do
    srandmember_q(key, count, opts)
  end

  defp srandmember_q(key, count, opts) when is_nil(count) do
    [
      "SRANDMEMBER",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  defp srandmember_q(key, count, opts) do
    [
      "SRANDMEMBER",
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      count
    ]
  end

  @doc """
  Builds `SREM` for removing set members. Pass a list even for one item;
  entries follow the key in input order.

  `jsonable: true` converts the list entries. Add `encode_key: true` to
  convert the key too.

      Rediscl.Query.Api.srem("tags", ["a", "b"]) ==
        ["SREM", "tags", "a", "b"]
  """
  @spec srem(
          String.t() | List.t() | Map.t(),
          String.t() | List.t() | Map.t(),
          Keyword.t()
        ) ::
          List.t()
  def srem(key, value_or_values, opts \\ []) do
    [
      "SREM",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value_or_values, Keyword.get(opts, :json_opts, []))
      else
        value_or_values
      end
  end

  @doc """
  Builds `SSCAN` with the key followed by the supplied scan arguments. Put the
  cursor first in `values`, then any scan options.

  `jsonable: true` converts the argument list element by element. Add
  `encode_key: true` to convert the key. Integer keys always pass through.

      Rediscl.Query.Api.sscan("tags", [0, "COUNT", 5]) ==
        ["SSCAN", "tags", 0, "COUNT", 5]
  """
  @spec sscan(String.t() | Integer.t() | List.t() | Map.t(), List.t(), Keyword.t()) ::
          List.t()
  def sscan(key, values, opts \\ []) do
    [
      "SSCAN",
      if is_integer(key) do
        key
      else
        if Keyword.get(opts, :jsonable, false) and
             Keyword.get(opts, :encode_key, false) do
          to_jstring(key, Keyword.get(opts, :json_opts, []))
        else
          key
        end
      end
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(values, Keyword.get(opts, :json_opts, []))
      else
        values
      end
  end

  @doc """
  Builds `SUNION` with the source keys for a set union.

  `jsonable: true` converts the key list element by element, without
  `:encode_key`.

      Rediscl.Query.Api.sunion(["a", "b"]) ==
        ["SUNION", "a", "b"]
  """
  @spec sunion(List.t(), Keyword.t()) :: List.t()
  def sunion(keys, opts \\ []) do
    ["SUNION"] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `SUNIONSTORE` with the destination before the sets to combine.

  With `jsonable: true`, `encode_key: true` converts only the destination. Use
  `encode_multiple_keys: true` to convert both destination and sources.
  Neither is converted by `:jsonable` alone.

      Rediscl.Query.Api.sunionstore("out", ["a", "b"]) ==
        ["SUNIONSTORE", "out", "a", "b"]
  """
  @spec sunionstore(String.t() | List.t() | Map.t(), List.t(), Keyword.t()) :: List.t()
  def sunionstore(key, keys, opts \\ []) do
    [
      "SUNIONSTORE",
      if Keyword.get(opts, :jsonable, false) and
           (Keyword.get(opts, :encode_key, false) or
              Keyword.get(opts, :encode_multiple_keys, false)) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ] ++
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_multiple_keys, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `ZADD` with the sorted set key, score and one member.

  `jsonable: true` converts the member. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.zadd("scores", 8, "amy") ==
        ["ZADD", "scores", 8, "amy"]
  """
  @spec zadd(String.t(), Integer.t(), String.t(), Keyword.t()) :: List.t()
  def zadd(key, score, value, opts \\ []) do
    [
      "ZADD",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      score,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `ZCARD` to request the number of members in a sorted set.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zcard("scores") ==
        ["ZCARD", "scores"]
  """
  @spec zcard(String.t(), Keyword.t()) :: List.t()
  def zcard(key, opts \\ []) do
    [
      "ZCARD",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end
    ]
  end

  @doc """
  Builds `ZCOUNT` to count members between the lower and upper score bounds.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zcount("scores", 5, 10) ==
        ["ZCOUNT", "scores", 5, 10]
  """
  @spec zcount(String.t(), Integer.t(), Integer.t(), Keyword.t()) :: List.t()
  def zcount(key, min, max, opts \\ []) do
    [
      "ZCOUNT",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      min,
      max
    ]
  end

  @doc """
  Builds `ZINCRBY` with the score increment before the member.

  `jsonable: true` converts the member. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.zincrby("scores", 2, "amy") ==
        ["ZINCRBY", "scores", 2, "amy"]
  """
  @spec zincrby(String.t(), Integer.t(), String.t(), Keyword.t()) :: List.t()
  def zincrby(key, increment, value, opts \\ []) do
    [
      "ZINCRBY",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      increment,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `ZINTER` for a sorted set intersection. The builder inserts
  `length(keys)` before the source keys.

  `jsonable: true` converts the key list element by element, without
  `:encode_key`.

      Rediscl.Query.Api.zinter(["a", "b"]) ==
        ["ZINTER", 2, "a", "b"]
  """
  @spec zinter(List.t(), Keyword.t()) :: List.t()
  def zinter(keys, opts \\ []) do
    [
      "ZINTER",
      length(keys)
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `ZINTERSTORE` for a sorted set intersection. The destination comes
  first, then `length(keys)` and the source keys.

  `jsonable: true` converts the source keys. Add `encode_key: true` to convert
  the destination too.

      Rediscl.Query.Api.zinterstore("out", ["a", "b"]) ==
        ["ZINTERSTORE", "out", 2, "a", "b"]
  """
  @spec zinterstore(String.t() | List.t() | Map.t(), List.t(), Keyword.t()) :: List.t()
  def zinterstore(key, keys, opts \\ []) do
    [
      "ZINTERSTORE",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      length(keys)
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `ZLEXCOUNT` to count members between two lexicographic bounds. Supply
  any bound prefixes yourself.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zlexcount("names", "[a", "(d") ==
        ["ZLEXCOUNT", "names", "[a", "(d"]
  """
  @spec zlexcount(String.t(), String.t(), String.t(), Keyword.t()) :: List.t()
  def zlexcount(key, min, max, opts \\ []) do
    [
      "ZLEXCOUNT",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      min,
      max
    ]
  end

  @doc """
  Builds `ZRANGE` with the first and last ranks in ascending score order.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zrange("scores", 0, 4) ==
        ["ZRANGE", "scores", 0, 4]
  """
  @spec zrange(String.t(), Integer.t(), Integer.t(), Keyword.t()) :: List.t()
  def zrange(key, min, max, opts \\ []) do
    [
      "ZRANGE",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      min,
      max
    ]
  end

  @doc """
  Builds `ZRANGEBYLEX` with the lower then upper lexicographic bound,
  including any supplied prefixes.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zrangebylex("names", "[a", "(d") ==
        ["ZRANGEBYLEX", "names", "[a", "(d"]
  """
  @spec zrangebylex(String.t(), String.t(), String.t(), Keyword.t()) :: List.t()
  def zrangebylex(key, min, max, opts \\ []) do
    [
      "ZRANGEBYLEX",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      min,
      max
    ]
  end

  @doc """
  Builds `ZRANGEBYSCORE` with the minimum score before the maximum score.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zrangebyscore("scores", 5, 10) ==
        ["ZRANGEBYSCORE", "scores", 5, 10]
  """
  @spec zrangebyscore(String.t(), Integer.t(), Integer.t(), Keyword.t()) :: List.t()
  def zrangebyscore(key, min, max, opts \\ []) do
    [
      "ZRANGEBYSCORE",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      min,
      max
    ]
  end

  @doc """
  Builds `ZRANK` to request a member’s rank in ascending score order.

  `jsonable: true` converts the member. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.zrank("scores", "amy") ==
        ["ZRANK", "scores", "amy"]
  """
  @spec zrank(String.t(), String.t(), Keyword.t()) :: List.t()
  def zrank(key, value, opts \\ []) do
    [
      "ZRANK",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `ZREM` with one member to remove after the sorted set key.

  `jsonable: true` converts the member. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.zrem("scores", "amy") ==
        ["ZREM", "scores", "amy"]
  """
  @spec zrem(String.t(), String.t(), Keyword.t()) :: List.t()
  def zrem(key, value, opts \\ []) do
    [
      "ZREM",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `ZREMRANGEBYLEX` for removal between the supplied lower and upper
  lexicographic bounds.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zremrangebylex("names", "[a", "(d") ==
        ["ZREMRANGEBYLEX", "names", "[a", "(d"]
  """
  @spec zremrangebylex(String.t(), String.t(), String.t(), Keyword.t()) :: List.t()
  def zremrangebylex(key, min, max, opts \\ []) do
    [
      "ZREMRANGEBYLEX",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      min,
      max
    ]
  end

  @doc """
  Builds `ZREMRANGEBYRANK` for removal by rank, with the start index before
  the stop index.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zremrangebyrank("scores", 0, 4) ==
        ["ZREMRANGEBYRANK", "scores", 0, 4]
  """
  @spec zremrangebyrank(String.t(), Integer.t(), Integer.t(), Keyword.t()) :: List.t()
  def zremrangebyrank(key, min, max, opts \\ []) do
    [
      "ZREMRANGEBYRANK",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      min,
      max
    ]
  end

  @doc """
  Builds `ZREMRANGEBYSCORE` for removal by score, with the minimum before the
  maximum.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zremrangebyscore("scores", 5, 10) ==
        ["ZREMRANGEBYSCORE", "scores", 5, 10]
  """
  @spec zremrangebyscore(String.t(), Integer.t(), Integer.t(), Keyword.t()) :: List.t()
  def zremrangebyscore(key, min, max, opts \\ []) do
    [
      "ZREMRANGEBYSCORE",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      min,
      max
    ]
  end

  @doc """
  Builds `ZREVRANGE` with start and stop ranks in descending score order. The
  builder does not swap the indices.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zrevrange("scores", 0, 4) ==
        ["ZREVRANGE", "scores", 0, 4]
  """
  @spec zrevrange(String.t(), Integer.t(), Integer.t(), Keyword.t()) :: List.t()
  def zrevrange(key, min, max, opts \\ []) do
    [
      "ZREVRANGE",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      min,
      max
    ]
  end

  @doc """
  Builds `ZREVRANGEBYLEX` with the upper lexicographic bound first and the
  lower bound last.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zrevrangebylex("names", "(d", "[a") ==
        ["ZREVRANGEBYLEX", "names", "(d", "[a"]
  """
  @spec zrevrangebylex(String.t(), String.t(), String.t(), Keyword.t()) :: List.t()
  def zrevrangebylex(key, max, min, opts \\ []) do
    [
      "ZREVRANGEBYLEX",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      max,
      min
    ]
  end

  @doc """
  Builds `ZREVRANGEBYSCORE` with the maximum score first and the minimum score
  last.

  Key conversion requires both `jsonable: true` and `encode_key: true`.

      Rediscl.Query.Api.zrevrangebyscore("scores", 10, 5) ==
        ["ZREVRANGEBYSCORE", "scores", 10, 5]
  """
  @spec zrevrangebyscore(String.t(), Integer.t(), Integer.t(), Keyword.t()) :: List.t()
  def zrevrangebyscore(key, max, min, opts \\ []) do
    [
      "ZREVRANGEBYSCORE",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      max,
      min
    ]
  end

  @doc """
  Builds `ZREVRANK` to request a member’s rank in descending score order.

  `jsonable: true` converts the member. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.zrevrank("scores", "amy") ==
        ["ZREVRANK", "scores", "amy"]
  """
  @spec zrevrank(String.t(), String.t(), Keyword.t()) :: List.t()
  def zrevrank(key, value, opts \\ []) do
    [
      "ZREVRANK",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `ZSCORE` with the sorted set key and the member whose score to read.

  `jsonable: true` converts the member. Add `encode_key: true` to convert the
  key too.

      Rediscl.Query.Api.zscore("scores", "amy") ==
        ["ZSCORE", "scores", "amy"]
  """
  @spec zscore(String.t(), String.t(), Keyword.t()) :: List.t()
  def zscore(key, value, opts \\ []) do
    [
      "ZSCORE",
      if Keyword.get(opts, :jsonable, false) == true and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(value, Keyword.get(opts, :json_opts, []))
      else
        value
      end
    ]
  end

  @doc """
  Builds `ZUNION` for a sorted set union. The builder inserts `length(keys)`
  before the source keys.

  `jsonable: true` converts the key list element by element, without
  `:encode_key`.

      Rediscl.Query.Api.zunion(["a", "b"]) ==
        ["ZUNION", 2, "a", "b"]
  """
  @spec zunion(List.t(), Keyword.t()) :: List.t()
  def zunion(keys, opts \\ []) do
    [
      "ZUNION",
      length(keys)
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `ZUNIONSTORE` for a sorted set union. The destination comes first,
  then `length(keys)` and the source keys.

  `jsonable: true` converts the source keys. Add `encode_key: true` to convert
  the destination too.

      Rediscl.Query.Api.zunionstore("out", ["a", "b"]) ==
        ["ZUNIONSTORE", "out", 2, "a", "b"]
  """
  @spec zunionstore(String.t() | List.t() | Map.t(), List.t(), Keyword.t()) :: List.t()
  def zunionstore(key, keys, opts \\ []) do
    [
      "ZUNIONSTORE",
      if Keyword.get(opts, :jsonable, false) and
           Keyword.get(opts, :encode_key, false) do
        to_jstring(key, Keyword.get(opts, :json_opts, []))
      else
        key
      end,
      length(keys)
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(keys, Keyword.get(opts, :json_opts, []))
      else
        keys
      end
  end

  @doc """
  Builds `ZSCAN` with the key followed by the supplied scan arguments. Put the
  cursor first in `values`, then any scan options.

  `jsonable: true` converts the argument list element by element. Add
  `encode_key: true` to convert the key. Integer keys always pass through.

      Rediscl.Query.Api.zscan("tags", [0, "COUNT", 5]) ==
        ["ZSCAN", "tags", 0, "COUNT", 5]
  """
  @spec zscan(String.t() | Integer.t() | List.t() | Map.t(), List.t(), Keyword.t()) ::
          List.t()
  def zscan(key, values, opts \\ []) do
    [
      "ZSCAN",
      if is_integer(key) do
        key
      else
        if Keyword.get(opts, :jsonable, false) and
             Keyword.get(opts, :encode_key, false) do
          to_jstring(key, Keyword.get(opts, :json_opts, []))
        else
          key
        end
      end
    ] ++
      if Keyword.get(opts, :jsonable, false) do
        to_jstring(values, Keyword.get(opts, :json_opts, []))
      else
        values
      end
  end
end
