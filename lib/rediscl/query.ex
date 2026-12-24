defmodule Rediscl.Query do
  @moduledoc """
  Commands for standalone Valkey and Redis servers.

  ## Options

  Commands accept these options in their last argument:

    * `:jsonable` - `true` encodes maps as JSON. Binaries and integers are sent
      as they are. Default: `false`.
    * `:encode_key` - `true` also encodes a map key. Each function says whether
      it needs this option. Default: `false`.
    * `:json_opts` - options for the JSON encoder.
    * `:json_response` - `true` decodes the reply as JSON. Invalid JSON raises.
      Default: `false`.
    * `:json_response_opts` - options for the JSON decoder.
    * `:deadline` - see below.

  ## Results

  A command returns `{:ok, value}` or `{:error, reason}`. Integer replies are
  binaries, for example `{:ok, "1"}`. The reason is one of these:

    * `:undefined` - the server returned no value, for example for a missing key
    * a binary - the server's error message, without a leading `"ERR "`
    * `:no_authentication_password` - the server requires a password
    * `:invalid_command` - an argument cannot be sent. Nothing was sent.
    * `:no_connection` - no connection could be opened. Nothing was sent.
    * `:closed` - the connection was no longer usable. Nothing was sent.
    * `:tcp_closed` - the connection was lost before the reply arrived
    * `:protocol_error` - the reply was malformed
    * `:deadline_exceeded` - the `:deadline` passed before the command was sent
    * `:busy` - every worker is in use (`try_command/2` and `try_pipe_results/2`)

  After `:tcp_closed` and `:protocol_error`, a write may have taken effect. If no
  worker becomes free or no reply arrives within the configured timeout, the
  calling process exits.

  ## Optional dispatch deadline

  Single commands that accept options and `pipe_results/2` accept `:deadline`,
  an absolute timestamp in this VM's monotonic milliseconds. For example:

      deadline = System.monotonic_time(:millisecond) + 250
      Rediscl.Query.incr("visits", deadline: deadline)

  Checkout and worker waits are capped by the remaining budget. The worker
  checks it again before handing commands to the driver. An observed expiry
  before dispatch returns `{:error, :deadline_exceeded}` (`get!` raises).
  Existing call timeouts still exit. A timeout is not proof of cancellation:
  after driver handoff a write may have taken effect. No command is retried.
  Without `:deadline` the existing timeouts and result shapes are unchanged.
  """

  import Rediscl.Query.Util, only: [decode_json_result: 2, to_any: 2]

  alias Rediscl.Query.Api
  alias Rediscl.Query.Pipe.Result
  alias Rediscl.Work

  @typedoc "A key: a binary, or a map with the JSON options of the function."
  @type key :: term()

  @typedoc "A value, member or field. Maps need `jsonable: true`."
  @type argument :: term()

  @typedoc "A score, an increment or a score bound, such as `10` or `\"(10\"`."
  @type score :: Api.score()

  @typedoc "The options listed in the module documentation."
  @type options :: keyword()

  @typedoc "The result of one command. See the module documentation for the reasons."
  @type reply :: {:ok, term()} | {:error, term()}

  @doc """
  Runs a prebuilt command without joining the pool's FIFO queue when full.
  Returns `{:error, :busy}` on saturation. Checkout and overflow worker startup
  may take time. No retries are made; timeout exits propagate unchanged.
  `:deadline` is an absolute `System.monotonic_time(:millisecond)` timestamp.
  Only vector shape is validated; arguments are not JSON encoded.
  """
  @spec try_command(nonempty_list(term()), keyword()) :: {:ok, term()} | {:error, term()}
  def try_command(vector, opts \\ [])

  def try_command([name | _] = vector, opts)
      when is_binary(name) and byte_size(name) > 0 and length(vector) > 0 do
    parse_response(Work.try_perform(:query, vector, Keyword.get(opts, :deadline)), opts)
  end

  def try_command(_, _),
    do: raise(ArgumentError, "expected a proper list starting with a non-empty binary")

  @doc """
  Runs prebuilt command vectors without joining the pool's FIFO queue when full.
  Returns `{:error, :busy}` on saturation and `{:ok, []}` for an empty pipeline.
  Checkout and overflow worker startup may take time. No retries are made;
  timeout exits propagate unchanged. Replies keep their order and error tags.
  `:deadline` is an absolute `System.monotonic_time(:millisecond)` timestamp.
  Only vector shapes are validated; arguments are not JSON encoded.
  """
  @spec try_pipe_results([nonempty_list(term())], keyword()) ::
          {:ok, [Result.reply()]} | {:error, term()}
  def try_pipe_results(vectors, opts \\ [])
  def try_pipe_results([], _opts), do: {:ok, []}

  def try_pipe_results([_ | _] = vectors, opts) do
    if List.improper?(vectors), do: invalid_vectors!()

    Enum.each(vectors, fn
      [name | _] = vector when is_binary(name) and byte_size(name) > 0 and length(vector) > 0 ->
        :ok

      _ ->
        raise ArgumentError, "expected a proper list starting with a non-empty binary"
    end)

    Result.from_driver(Work.try_perform(:query_pipe, vectors, Keyword.get(opts, :deadline)))
  end

  def try_pipe_results(_, _), do: invalid_vectors!()

  defp invalid_vectors!,
    do: raise(ArgumentError, "expected a proper list of command vectors")

  @doc """
  Runs a command with one argument or a list of arguments in server order.
  The command name is separate from the arguments. Returns `{:ok, value}`
  or `{:error, reason}`. A missing GET returns `{:error, :undefined}`.

  With `jsonable: true`, always pass a list, even for one argument. Each
  binary or integer passes through unchanged. Other elements, including map
  keys, are JSON encoded without requiring `encode_key: true`. Use
  `json_response: true` separately to decode a JSON reply.

  ## Examples

  Suppose `"message"` contains `"blue"`:

      Rediscl.Query.command("GET", "message")              # => {:ok, "blue"}
      Rediscl.Query.command("GETRANGE", ["message", 0, 1]) # => {:ok, "bl"}
      Rediscl.Query.command("GET", ["message"], jsonable: true)
      # => {:ok, "blue"}
  """
  @spec command(binary(), argument() | [argument()], options()) :: reply()
  def command(command, key, opts \\ []),
    do: query(Api.command(command, key, opts), opts)

  @doc """
  Runs a command without arguments. Use `command/2` or `command/3` to
  supply arguments.

  ## Examples

      Rediscl.Query.command("PING") # => {:ok, "PONG"}
  """
  @spec command(binary()) :: reply()
  def command(command), do: query(Api.command(command))

  @doc """
  Checks whether a key exists. By default, an existing key returns
  `{:ok, "1"}` and a missing key returns `{:ok, "0"}`.

  With `jsonable: true`, EXISTS encodes a map key as JSON even when
  `encode_key: false`. Binary keys pass through unchanged.

  ## Examples

  Suppose SET stores a value using both options:

      key = %{"item" => 42}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.set(key, "blue", opts) # => {:ok, "OK"}
      Rediscl.Query.exists(key, opts)      # => {:ok, "1"}
  """
  @spec exists(key(), options()) :: reply()
  def exists(key, opts \\ []), do: query(Api.exists(key, opts), opts)

  @doc """
  Returns the remaining lifetime in seconds as a decimal binary by default.
  A missing key returns `{:ok, "-2"}`; a key without an expiration returns
  `{:ok, "-1"}`.

  Binary keys pass through unchanged. For map keys, use `jsonable: true`
  and the original `:json_opts`. `:encode_key` is not required.

  ## Examples

  With `"sample:missing"` absent:

      Rediscl.Query.ttl("sample:missing") # => {:ok, "-2"}
  """
  @spec ttl(key(), options()) :: reply()
  def ttl(key, opts \\ []), do: query(Api.ttl(key, opts), opts)

  @doc """
  Returns the remaining lifetime in milliseconds as a decimal binary by default.
  A missing key returns `{:ok, "-2"}`; a key without an expiration returns
  `{:ok, "-1"}`.

  Binary keys pass through unchanged. For map keys, use `jsonable: true`
  and the original `:json_opts`. `:encode_key` is not required.

  ## Examples

  With `"sample:persistent"` stored without an expiration:

      Rediscl.Query.pttl("sample:persistent") # => {:ok, "-1"}
  """
  @spec pttl(key(), options()) :: reply()
  def pttl(key, opts \\ []), do: query(Api.pttl(key, opts), opts)

  @doc """
  Removes the expiration from a key without changing its value.
  By default, returns `{:ok, "1"}` if the expiration was removed or
  `{:ok, "0"}` if the key is missing or already persistent.

  Binary keys pass through unchanged. For map keys, use `jsonable: true`
  and the original `:json_opts`. `:encode_key` is not required.

  ## Examples

  With `"sample:temporary"` set to expire:

      Rediscl.Query.persist("sample:temporary") # => {:ok, "1"}
      Rediscl.Query.ttl("sample:temporary")     # => {:ok, "-1"}
  """
  @spec persist(key(), options()) :: reply()
  def persist(key, opts \\ []), do: query(Api.persist(key, opts), opts)

  @doc """
  Sets a relative lifetime in seconds.
  A zero or negative lifetime deletes an existing key immediately.
  By default, returns `{:ok, "1"}` if applied or `{:ok, "0"}` for a missing key.

  Binary keys pass through unchanged. For map keys, use `jsonable: true`
  and the original `:json_opts`. `:encode_key` is not required.

  ## Examples

  With `"sample:key"` present:

      Rediscl.Query.expire("sample:key", 60) # => {:ok, "1"}
  """
  @spec expire(key(), integer(), options()) :: reply()
  def expire(key, seconds, opts \\ []),
    do: query(Api.expire(key, seconds, opts), opts)

  @doc """
  Sets a relative lifetime in milliseconds.
  A zero or negative lifetime deletes an existing key immediately.
  By default, returns `{:ok, "1"}` if applied or `{:ok, "0"}` for a missing key.

  Binary keys pass through unchanged. For map keys, use `jsonable: true`
  and the original `:json_opts`. `:encode_key` is not required.

  ## Examples

  With `"sample:key"` present:

      Rediscl.Query.pexpire("sample:key", 1_500) # => {:ok, "1"}
  """
  @spec pexpire(key(), integer(), options()) :: reply()
  def pexpire(key, milliseconds, opts \\ []),
    do: query(Api.pexpire(key, milliseconds, opts), opts)

  @doc """
  Sets an expiration using a Unix timestamp in seconds.
  This is wall-clock time, not the monotonic time used by `:deadline`.
  A timestamp at or before the server's current time deletes the key immediately.
  By default, returns `{:ok, "1"}` if applied or `{:ok, "0"}` for a missing key.

  Binary keys pass through unchanged. For map keys, use `jsonable: true`
  and the original `:json_opts`. `:encode_key` is not required.

  ## Examples

  With `"sample:key"` present:

      at = System.system_time(:second) + 60
      Rediscl.Query.expire_at("sample:key", at) # => {:ok, "1"}
  """
  @spec expire_at(key(), integer(), options()) :: reply()
  def expire_at(key, unix_seconds, opts \\ []),
    do: query(Api.expire_at(key, unix_seconds, opts), opts)

  @doc """
  Sets an expiration using a Unix timestamp in milliseconds.
  This is wall-clock time, not the monotonic time used by `:deadline`.
  A timestamp at or before the server's current time deletes the key immediately.
  By default, returns `{:ok, "1"}` if applied or `{:ok, "0"}` for a missing key.

  Binary keys pass through unchanged. For map keys, use `jsonable: true`
  and the original `:json_opts`. `:encode_key` is not required.

  ## Examples

  With `"sample:key"` present:

      at = System.system_time(:millisecond) + 60_000
      Rediscl.Query.pexpire_at("sample:key", at) # => {:ok, "1"}
  """
  @spec pexpire_at(key(), integer(), options()) :: reply()
  def pexpire_at(key, unix_milliseconds, opts \\ []),
    do: query(Api.pexpire_at(key, unix_milliseconds, opts), opts)

  @doc """
  Appends `value` to the string at `key`. By default, the reply contains
  the new total byte length as a binary. A missing key starts as an empty
  string. If the key holds a non-string value, APPEND returns a `WRONGTYPE`
  error without changing it.

  Use `jsonable: true` and `encode_key: true` together to encode a map key.
  Binary keys and values pass through unchanged.

  ## Examples

  Assuming `"message"` contains `"Hello"`:

      Rediscl.Query.append("message", " world") # => {:ok, "11"}
      Rediscl.Query.get("message")              # => {:ok, "Hello world"}
  """
  @spec append(key(), argument(), options()) :: reply()
  def append(key, value, opts \\ []),
    do: query(Api.append(key, value, opts), opts)

  @doc """
  Gets the value stored at a key.

  With `jsonable: true`, GET encodes a map key as JSON even when
  `encode_key: false`. Binary keys pass through unchanged.
  `:json_response` controls reply decoding, not key encoding.

  Returns `{:ok, value}` on success or `{:error, reason}` for an error reply.
  A missing key returns `{:error, :undefined}`. `WRONGTYPE` errors retain
  their original message. An empty binary returns `{:ok, ""}` by default.

  With `json_response: true`, the JSON library selected at compile time
  (Jason by default) decodes the reply using `decode!`. JSON `null` returns
  `{:ok, nil}`, and invalid JSON raises the decoder's original exception.

  ## Examples

  Suppose SET stores the raw binary `"blue"`. GET returns it by default:

      key = %{"item" => 42}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.set(key, "blue", opts) # => {:ok, "OK"}
      Rediscl.Query.get(key, opts)         # => {:ok, "blue"}
  """
  @spec get(key(), options()) :: reply()
  def get(key, opts \\ []), do: query(Api.get(key, opts), opts)

  @doc """
  Gets the value stored at a key, returning the value directly on success.

  Accepts the same options as `get/2`. For `{:error, reason}` replies,
  raises `Rediscl.Error.InvalidResponseError` with `status: :error` and
  `message: reason`. The message can be an atom such as `:undefined` for
  a missing key or the original `WRONGTYPE` error string.

  An empty raw reply returns `""`. With `json_response: true`, JSON `null`
  returns `nil` and JSON decoding exceptions propagate unchanged.

  ## Examples

      Rediscl.Query.set("color", "blue") # => {:ok, "OK"}
      Rediscl.Query.get("color")         # => {:ok, "blue"}
      Rediscl.Query.get!("color")        # => "blue"

  If the key is missing:

      Rediscl.Query.get("missing")  # => {:error, :undefined}
      Rediscl.Query.get!("missing") # raises Rediscl.Error.InvalidResponseError
  """
  @spec get!(key(), options()) :: term()
  def get!(key, opts \\ []), do: query!(Api.get(key, opts), opts)

  @doc """
  Returns the bytes from `start` to `stop` using GETRANGE.

  Offsets are zero-based and inclusive. `-1` refers to the last byte.
  A range may split a UTF-8 character. A missing key or a start offset
  past the end of the value returns `{:ok, ""}` by default.

  Use `jsonable: true` to encode map keys. Binary keys remain unchanged.
  Responses are raw by default. Use `json_response: true` only if the
  returned bytes form a complete JSON value.

  ## Examples

  Assuming `"greeting"` contains `"hello"` and `"missing"` does not exist:

      Rediscl.Query.get_range("greeting", 0, 1)   # => {:ok, "he"}
      Rediscl.Query.get_range("greeting", -2, -1) # => {:ok, "lo"}
      Rediscl.Query.get_range("greeting", 10, 20) # => {:ok, ""}
      Rediscl.Query.get_range("missing", 0, -1)   # => {:ok, ""}
  """
  @spec get_range(key(), integer() | binary(), integer() | binary(), options()) :: reply()
  def get_range(key, start, stop, opts \\ []),
    do: query(Api.get_range(key, start, stop, opts), opts)

  @doc """
  Atomically sets `key` to `value` and returns its previous value using GETSET.

  If the key did not exist, Rediscl returns `{:error, :undefined}` even though
  the new value was written. Do not retry the write for this response.
  A `WRONGTYPE` error leaves the existing value unchanged.

  Use `jsonable: true` and `encode_key: true` together to encode map keys.
  Binary inputs remain unchanged. Responses are raw by default.
  Use `json_response: true` to decode the previous value as JSON.

  ## Examples

  Assuming `"status"` does not exist initially:

      Rediscl.Query.get_set("status", "pending") # => {:error, :undefined}
      Rediscl.Query.get("status")                # => {:ok, "pending"}
      Rediscl.Query.get_set("status", "ready")   # => {:ok, "pending"}
      Rediscl.Query.get("status")                # => {:ok, "ready"}
  """
  @spec get_set(key(), argument(), options()) :: reply()
  def get_set(key, value, opts \\ []),
    do: query(Api.get_set(key, value, opts), opts)

  @doc """
  Returns the byte length of the string at `key`, not its character count.
  By default, the length is a binary. A missing key returns `{:ok, "0"}`.
  If the key holds a non-string value, STRLEN returns a `WRONGTYPE` error.

  Use `jsonable: true` to encode a map key. Binary keys pass through unchanged.

  ## Examples

  Assuming `"word"` contains the UTF-8 string `"café"` and `"missing"` does not exist:

      Rediscl.Query.strlen("word")    # => {:ok, "5"}
      Rediscl.Query.strlen("missing") # => {:ok, "0"}
  """
  @spec strlen(key(), options()) :: reply()
  def strlen(key, opts \\ []), do: query(Api.strlen(key, opts), opts)

  @doc """
  Increments the integer at `key` by one, starting from zero if the key
  is missing. By default, the reply contains the new value as a binary.

  Values must fit in a signed 64-bit integer. Invalid integers, overflow
  and `WRONGTYPE` errors leave the stored data unchanged.

  Use `jsonable: true` to encode a map key. Binary keys pass through unchanged.

  ## Examples

  Starting with a missing key:

      Rediscl.Query.incr("visits") # => {:ok, "1"}
  """
  @spec incr(key(), options()) :: reply()
  def incr(key, opts \\ []), do: query(Api.incr(key, opts), opts)

  @doc """
  Adds `value` to the number at `key` using `INCRBYFLOAT`. A missing key
  starts at zero. Pass the decimal increment as a binary. It can be negative
  or zero. By default, the reply contains the new value as a binary.

  An invalid increment, an invalid stored number or a `WRONGTYPE` error
  leaves the stored data unchanged.

  Use `jsonable: true` and `encode_key: true` together to encode a map key.
  Binary keys pass through unchanged.

  ## Examples

  Starting with a missing key:

      Rediscl.Query.incr_by_float("balance", "1.5")   # => {:ok, "1.5"}
      Rediscl.Query.incr_by_float("balance", "-0.25") # => {:ok, "1.25"}
      Rediscl.Query.incr_by_float("balance", "0")     # => {:ok, "1.25"}
      Rediscl.Query.get("balance")                   # => {:ok, "1.25"}
  """
  @spec incr_by_float(key(), score(), options()) :: reply()
  def incr_by_float(key, value, opts \\ []),
    do: query(Api.incr_by_float(key, value, opts), opts)

  @doc """
  Adds `value` to the integer at `key`, starting from zero if the key is
  missing. A negative increment decreases the counter. By default, the
  reply contains the new value as a binary.

  Values must fit in a signed 64-bit integer. Invalid integers, overflow
  and `WRONGTYPE` errors leave the stored data unchanged.

  Use `jsonable: true` and `encode_key: true` together to encode a map key.
  Binary keys pass through unchanged.

  ## Examples

  Starting with a missing key:

      Rediscl.Query.incr_by("balance", -5) # => {:ok, "-5"}
  """
  @spec incr_by(key(), integer() | binary(), options()) :: reply()
  def incr_by(key, value, opts \\ []),
    do: query(Api.incr_by(key, value, opts), opts)

  @doc """
  Decrements the integer at `key` by one, starting from zero if the key
  is missing. By default, the reply contains the new value as a binary.

  Values must fit in a signed 64-bit integer. Invalid integers, overflow
  and `WRONGTYPE` errors leave the stored data unchanged.

  Use `jsonable: true` to encode a map key. Binary keys pass through unchanged.

  ## Examples

  Starting with a missing key:

      Rediscl.Query.decr("stock") # => {:ok, "-1"}
  """
  @spec decr(key(), options()) :: reply()
  def decr(key, opts \\ []), do: query(Api.decr(key, opts), opts)

  @doc """
  Subtracts `decrement` from the integer at `key`, starting from zero if
  the key is missing. A negative decrement increases the counter. By
  default, the reply contains the new value as a binary.

  Values must fit in a signed 64-bit integer. Invalid integers, overflow
  and `WRONGTYPE` errors leave the stored data unchanged.

  Use `jsonable: true` and `encode_key: true` together to encode a map key.
  Binary keys pass through unchanged.

  ## Examples

  Starting with a missing key:

      Rediscl.Query.decr_by("credits", -5) # => {:ok, "5"}
  """
  @spec decr_by(key(), integer() | binary(), options()) :: reply()
  def decr_by(key, decrement, opts \\ []),
    do: query(Api.decr_by(key, decrement, opts), opts)

  @doc """
  Reads values in key order, including repeated keys. Sends one `MGET`
  command to a standalone server without Cluster routing.

  By default, each result is a raw binary or `:undefined` for a missing key
  or a key holding a non-string value. An empty key list sends `MGET` without
  arguments and returns a server error.

  With `jsonable: true`, map keys are JSON-encoded and binary keys are unchanged.
  The `json_response: true` option uses `decode!` on each reply and can raise
  on missing or invalid JSON values. Use `mget_json/2` for per-key errors.

  ## Examples

  Suppose `"raw"` holds an empty binary, `"text"` holds the two quotes of a
  JSON empty string, `"null"` holds JSON `null` and `"missing"` does not exist:

      Rediscl.Query.mget(["raw", "text", "null", "missing", "text"])
      # => {:ok, ["", ~s(""), "null", :undefined, ~s("")]}
  """
  @spec mget([key()], options()) :: reply()
  def mget(keys, opts \\ []) when is_list(keys),
    do: query(Api.mget(keys, opts), opts)

  @doc """
  Reads JSON values in key order, keeping one result per key, including repeats.
  An empty key list returns `{:ok, []}` locally. Otherwise, this uses one
  `MGET` command on a standalone server without Cluster routing.

  A missing key or a non-string value yields `{:error, :undefined}` in its slot.
  JSON `null` returns `{:ok, nil}`. A decoder error returns `{:error, :invalid_json}`
  without discarding the other replies. A failed MGET returns its error directly.

  Key encoding follows `mget/2`. Values are always decoded, regardless of
  `:json_response`. The configured JSON library must provide `decode/2` with
  tagged results and receives `:json_response_opts`.

  ## Examples

  As in `mget/2`, `"raw"` holds an empty binary, `"text"` holds a JSON empty
  string, `"null"` holds JSON `null` and `"missing"` does not exist. The empty
  binary is not valid JSON, but the two quotes decode to an empty string:

      Rediscl.Query.mget_json(["raw", "text", "null", "missing", "text"])
      # => {:ok, [{:error, :invalid_json}, {:ok, ""}, {:ok, nil},
      #           {:error, :undefined}, {:ok, ""}]}
  """
  @spec mget_json(list(), keyword()) ::
          {:ok, [{:ok, term()} | {:error, :undefined | :invalid_json}]} | {:error, term()}
  def mget_json(keys, opts \\ [])
  def mget_json([], _opts), do: {:ok, []}

  def mget_json(keys, opts) when is_list(keys) do
    with {:ok, values} <- mget(keys, Keyword.delete(opts, :json_response)) do
      decode_opts = Keyword.get(opts, :json_response_opts, [])
      {:ok, Enum.map(values, &decode_json_result(&1, decode_opts))}
    end
  end

  @doc """
  Stores a single value at a key.

  SET requires both `jsonable: true` and `encode_key: true` to encode a map
  key as JSON. Binary keys and values pass through unchanged, without JSON
  string quoting.

  ## Examples

  Suppose you store the raw binary `"blue"` and reuse the same options
  for GET and EXISTS. With the default replies:

      key = %{"item" => 42}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.set(key, "blue", opts) # => {:ok, "OK"}
      Rediscl.Query.get(key, opts)         # => {:ok, "blue"}
      Rediscl.Query.exists(key, opts)      # => {:ok, "1"}
  """
  @spec set(key(), argument(), options()) :: reply()
  def set(key, value, opts \\ []), do: query(Api.set(key, value, opts), opts)

  @doc """
  Sets the value and expiration of a key in one `SETEX` command.

  The expiration must be a positive integer in seconds. The command replaces
  both the existing value and its expiration. An invalid expiration leaves
  the previous value unchanged.

  Use `jsonable: true` and `encode_key: true` together to encode a map key.
  Map values need only `jsonable: true`. Binary keys and values are preserved.

  ## Examples

      Rediscl.Query.set_ex("session", 60, "active") # => {:ok, "OK"}
  """
  @spec set_ex(key(), integer() | binary(), argument(), options()) :: reply()
  def set_ex(key, second, value, opts \\ []),
    do: query(Api.set_ex(key, second, value, opts), opts)

  @doc """
  Uses `SETNX` to set a value only if the key does not exist.

  By default, a successful write returns `{:ok, "1"}` and creates a key
  without an expiration. If the key already exists, the command returns
  `{:ok, "0"}` and leaves both its value and expiration unchanged.

  Use `jsonable: true` and `encode_key: true` together to encode a map key.
  Map values need only `jsonable: true`. Binary keys and values are preserved.

  ## Examples

  Starting with a missing key:

      Rediscl.Query.set_nx("status", "pending") # => {:ok, "1"}
      Rediscl.Query.set_nx("status", "ready")   # => {:ok, "0"}
      Rediscl.Query.get("status")               # => {:ok, "pending"}
  """
  @spec set_nx(key(), argument(), options()) :: reply()
  def set_nx(key, value, opts \\ []),
    do: query(Api.set_nx(key, value, opts), opts)

  @doc """
  Overwrites bytes at the zero-based byte `offset` without shifting existing
  bytes. By default, the reply contains the resulting byte length as a binary.

  A missing key starts as an empty string. Writing a non-empty `value` beyond
  the current length fills the gap with zero bytes. If the key holds a
  non-string value, SETRANGE returns a `WRONGTYPE` error without changing it.

  Use `jsonable: true` and `encode_key: true` together to encode a map key.
  Binary keys and values pass through unchanged.

  ## Examples

  Assuming `"text"` contains `"Hello"` and `"buffer"` does not exist:

      Rediscl.Query.set_range("text", 1, "a")    # => {:ok, "5"}
      Rediscl.Query.get("text")                  # => {:ok, "Hallo"}
      Rediscl.Query.set_range("buffer", 3, "ab") # => {:ok, "5"}
      Rediscl.Query.get("buffer")                # => {:ok, <<0, 0, 0, "ab">>}
  """
  @spec set_range(key(), integer() | binary(), argument(), options()) :: reply()
  def set_range(key, offset, value, opts \\ []),
    do: query(Api.set_range(key, offset, value, opts), opts)

  @doc """
  Sets the value and expiration of a key in one `PSETEX` command.

  The expiration must be a positive integer in milliseconds. The command
  replaces both the existing value and its expiration. An invalid expiration
  leaves the previous value unchanged.

  Use `jsonable: true` and `encode_key: true` together to encode a map key.
  Map values need only `jsonable: true`. Binary keys and values are preserved.

  ## Examples

      Rediscl.Query.pset_ex("cache", 1500, "data") # => {:ok, "OK"}
  """
  @spec pset_ex(key(), integer() | binary(), argument(), options()) :: reply()
  def pset_ex(key, milisecond, value, opts \\ []),
    do: query(Api.pset_ex(key, milisecond, value, opts), opts)

  @doc """
  Sets multiple keys with one `MSET` command on a standalone server.
  Rediscl does not route the command across a cluster.

  Pass a flat list of alternating keys and values: `[key1, value1, key2, value2]`.
  The command overwrites existing values and creates missing keys. The default
  reply is `{:ok, "OK"}`.

  With `jsonable: true`, map keys and values are JSON-encoded without requiring
  `encode_key`. Binary keys and values pass through unchanged.

  ## Examples

  Assuming `"color"` contains `"red"` and `"fruit"` does not exist:

      Rediscl.Query.mset(["color", "blue", "fruit", "apple"]) # => {:ok, "OK"}
      Rediscl.Query.get("color") # => {:ok, "blue"}
      Rediscl.Query.get("fruit") # => {:ok, "apple"}
  """
  @spec mset([argument()], options()) :: reply()
  def mset(keys_and_values, opts \\ []) when is_list(keys_and_values),
    do: query(Api.mset(keys_and_values, opts), opts)

  @doc """
  Sets multiple keys with one `MSETNX` command on a standalone server.
  Rediscl does not route the command across a cluster.

  Pass a flat list of alternating keys and values: `[key1, value1, key2, value2]`.
  If all keys are missing, the command sets every key and returns `{:ok, "1"}`
  by default. If any key exists, it writes nothing and returns `{:ok, "0"}`.

  With `jsonable: true`, map keys and values are JSON-encoded without requiring
  `encode_key`. Binary keys and values pass through unchanged.

  ## Examples

  Assuming all three keys are initially missing:

      Rediscl.Query.mset_nx(["city", "Paris", "country", "France"]) # => {:ok, "1"}
      Rediscl.Query.get("city")    # => {:ok, "Paris"}
      Rediscl.Query.get("country") # => {:ok, "France"}

  Since `"city"` now exists, the next call neither changes it nor creates `"currency"`:

      Rediscl.Query.mset_nx(["city", "Rome", "currency", "EUR"]) # => {:ok, "0"}
      Rediscl.Query.get("city")     # => {:ok, "Paris"}
      Rediscl.Query.get("currency") # => {:error, :undefined}
  """
  @spec mset_nx([argument()], options()) :: reply()
  def mset_nx(keys_and_values, opts \\ []) when is_list(keys_and_values),
    do: query(Api.mset_nx(keys_and_values, opts), opts)

  @doc """
  Deletes a single key or, on a standalone server, a nonempty list of keys
  with one `DEL` command.

  By default, the reply contains the number of distinct keys deleted as a
  binary. Missing keys and duplicate entries do not increase the count.

  With `jsonable: true`, map keys are JSON-encoded. Binary keys pass through
  unchanged.

  ## Examples

      Rediscl.Query.set("demo:a", "red") # => {:ok, "OK"}
      Rediscl.Query.del("demo:a")        # => {:ok, "1"}

      Rediscl.Query.mset(["demo:b", "blue", "demo:c", "green"]) # => {:ok, "OK"}
      Rediscl.Query.del(["demo:a", "demo:b", "demo:b", "demo:c"]) # => {:ok, "2"}
  """
  @spec del(key() | [key()], options()) :: reply()
  def del(keys, opts \\ []), do: query(Api.del(keys, opts), opts)

  @doc """
  Returns the list length as a binary by default, or `{:ok, "0"}` for a
  missing key. These list commands preserve binary keys. Map keys require
  `jsonable: true` and `encode_key: true`; use the same `:json_opts` used to
  store the key.

  ## Examples

  Given a missing list:

      Rediscl.Query.llen("sample:list")
      # => {:ok, "0"}
  """
  @spec llen(key(), options()) :: reply()
  def llen(key, opts \\ []), do: query(Api.llen(key, opts), opts)

  @doc """
  Returns the member at a zero-based index. Negative indexes count from the
  tail. A missing key or out-of-range index returns `{:error, :undefined}`.

  ## Examples

  Given a list containing `["a", "b", "c"]`:

      Rediscl.Query.lindex("sample:list", -1)
      # => {:ok, "c"}
  """
  @spec lindex(key(), integer(), options()) :: reply()
  def lindex(key, index, opts \\ []), do: query(Api.lindex(key, index, opts), opts)

  @doc """
  Removes and returns the first member as a binary by default. With a count,
  returns up to that many members in a list, head first, even for a count of
  one. A missing key returns `{:error, :undefined}`. Pass `nil` for no count
  with options.

  ## Examples

  Given a list containing `["a", "b", "c"]`:

      Rediscl.Query.lpop("sample:list", 2)
      # => {:ok, ["a", "b"]}
  """
  @spec lpop(key(), non_neg_integer() | nil, options()) :: reply()
  def lpop(key, count \\ nil, opts \\ []),
    do: query(Api.lpop(key, count, opts), opts)

  @doc """
  Removes and returns the last member as a binary by default. With a count,
  returns up to that many members in a list, tail first, even for a count of
  one. A missing key returns `{:error, :undefined}`. Pass `nil` for no count
  with options.

  ## Examples

  Given a list containing `["a", "b", "c"]`:

      Rediscl.Query.rpop("sample:list", 2)
      # => {:ok, ["c", "b"]}
  """
  @spec rpop(key(), non_neg_integer() | nil, options()) :: reply()
  def rpop(key, count \\ nil, opts \\ []),
    do: query(Api.rpop(key, count, opts), opts)

  @doc """
  Keeps the inclusive range from `start` to `stop`. Negative indexes count
  from the tail. An empty range removes the key. A missing key also returns
  `{:ok, "OK"}`.

  ## Examples

  To keep all but the last member:

      Rediscl.Query.ltrim("sample:list", 0, -2)
      # => {:ok, "OK"}
  """
  @spec ltrim(key(), integer(), integer(), options()) :: reply()
  def ltrim(key, start, stop, opts \\ []),
    do: query(Api.ltrim(key, start, stop, opts), opts)

  @doc """
  Inserts before or after the first matching pivot. Returns the new length as
  a binary by default, `{:ok, "0"}` for a missing key or `{:ok, "-1"}` if the
  pivot is absent. Map pivots and values require `jsonable: true` and use
  `:json_opts`.

  ## Examples

  Given a list containing `["a", "c"]`:

      Rediscl.Query.linsert("sample:list", :after, "a", "b")
      # => {:ok, "3"}
  """
  @spec linsert(key(), :before | :after, argument(), argument(), options()) :: reply()
  def linsert(key, position, pivot, value, opts \\ []),
    do: query(Api.linsert(key, position, pivot, value, opts), opts)

  @doc """
  Returns the first zero-based matching index as a binary by default, or
  `{:error, :undefined}` if the key or member is missing. Map members require
  `jsonable: true` and use `:json_opts`.

  ## Examples

  Given a list containing `["a", "b", "b"]`:

      Rediscl.Query.lpos("sample:list", "b")
      # => {:ok, "1"}
  """
  @spec lpos(key(), argument(), options()) :: reply()
  def lpos(key, value, opts \\ []), do: query(Api.lpos(key, value, opts), opts)

  @doc """
  Prepends values one at a time, so they appear in reverse order. LPUSH
  keeps duplicates and returns the new total length.

  A map key requires both `jsonable: true` and `encode_key: true`. For map
  elements, `jsonable: true` alone enables JSON encoding. Binary keys and
  elements pass through unchanged.

  ## Examples

  Starting with a missing key, the last value pushed becomes the first item:

      key = %{"list" => 1}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.lpush(key, "blue", opts)          # => {:ok, "1"}
      Rediscl.Query.lpush(key, ["blue", "red"], opts) # => {:ok, "3"}
      Rediscl.Query.lrange(key, 0, -1, opts)
      # => {:ok, ["red", "blue", "blue"]}
  """
  @spec lpush(key(), argument() | [argument()], options()) :: reply()
  def lpush(key, value, opts \\ []),
    do: query(Api.lpush(key, List.flatten([value]), opts), opts)

  @doc """
  Appends values in the order given. RPUSH keeps duplicates and returns
  the new total length.

  A map key requires both `jsonable: true` and `encode_key: true`. For map
  elements, `jsonable: true` alone enables JSON encoding. Binary keys and
  elements pass through unchanged.

  ## Examples

  Starting with a missing key, the last value pushed becomes the last item:

      key = %{"list" => 2}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.rpush(key, "blue", opts)          # => {:ok, "1"}
      Rediscl.Query.rpush(key, ["blue", "red"], opts) # => {:ok, "3"}
      Rediscl.Query.lrange(key, 0, -1, opts)
      # => {:ok, ["blue", "blue", "red"]}
  """
  @spec rpush(key(), argument() | [argument()], options()) :: reply()
  def rpush(key, value, opts \\ []),
    do: query(Api.rpush(key, List.flatten([value]), opts), opts)

  @doc """
  Returns list elements from `start` through `stop`, inclusive. Indexes
  start at zero, and `-1` refers to the last element.

  A map key requires both `jsonable: true` and `encode_key: true`. Binary
  keys pass through unchanged. LRANGE returns raw binaries by default.
  `json_response: true` decodes each element as JSON, so every element in
  the range must be valid JSON.

  ## Examples

  Starting with a missing key, read the same range before and after enabling
  reply decoding:

      key = %{"list" => 3}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.rpush(key, [%{"id" => 1}, "2"], opts) # => {:ok, "2"}
      Rediscl.Query.lrange(key, 0, -1, opts)
      # => {:ok, [~s({"id":1}), "2"]}

      decoded_opts = Keyword.put(opts, :json_response, true)
      Rediscl.Query.lrange(key, 0, -1, decoded_opts)
      # => {:ok, [%{"id" => 1}, 2]}
  """
  @spec lrange(key(), integer() | binary(), integer() | binary(), options()) :: reply()
  def lrange(key, start, stop, opts \\ []),
    do: query(Api.lrange(key, start, stop, opts), opts)

  @doc """
  Replaces the element at `index`. Indexes start at zero, and `-1` selects
  the last element. An out-of-range index returns an error.

  A map key requires both `jsonable: true` and `encode_key: true`. For a map
  element, `jsonable: true` alone enables JSON encoding. Binary keys and
  elements pass through unchanged.

  ## Examples

  Starting with a missing key, replace the last element:

      key = %{"list" => 4}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.rpush(key, ["blue", "red"], opts) # => {:ok, "2"}
      Rediscl.Query.lset(key, -1, %{"id" => 1}, opts) # => {:ok, "OK"}
      Rediscl.Query.lrange(key, 0, -1, opts)
      # => {:ok, ["blue", ~s({"id":1})]}
      Rediscl.Query.lset(key, 2, "green", opts)
      # => {:error, "index out of range"}
  """
  @spec lset(key(), integer() | binary(), argument(), options()) :: reply()
  def lset(key, index, value, opts \\ []),
    do: query(Api.lset(key, index, value, opts), opts)

  @doc """
  Removes elements that match `value` byte for byte. A positive `count`
  removes up to `count` matches from the head, a negative one removes up to
  `abs(count)` from the tail, and zero removes all matches. By default, the
  reply contains the number removed as a binary.

  A map key requires both `jsonable: true` and `encode_key: true`. For a map
  element, `jsonable: true` alone enables JSON encoding. Binary keys and
  elements pass through unchanged.

  ## Examples

  Starting with a missing key, remove only the last matching element:

      key = %{"list" => 5}
      opts = [jsonable: true, encode_key: true]
      item = %{"id" => 2}
      Rediscl.Query.rpush(key, [item, "blue", item, "red"], opts) # => {:ok, "4"}
      Rediscl.Query.lrem(key, -1, item, opts) # => {:ok, "1"}
      Rediscl.Query.lrange(key, 0, -1, opts)
      # => {:ok, [~s({"id":2}), "blue", "red"]}
  """
  @spec lrem(key(), integer() | binary(), argument(), options()) :: reply()
  def lrem(key, count, value, opts \\ []),
    do: query(Api.lrem(key, count, value, opts), opts)

  @doc """
  Sets one field. Returns `{:ok, "1"}` for a new field or `{:ok, "0"}` when
  replacing a value by default. Hash commands preserve binary inputs. Map
  fields and values require `jsonable: true`; map keys also require
  `encode_key: true`. Use consistent `:json_opts` for encoded keys and fields.

  ## Examples

  Given an absent field:

      Rediscl.Query.hset("sample:hash", "color", "blue")
      # => {:ok, "1"}
  """
  @spec hset(key(), argument(), argument(), options()) :: reply()
  def hset(key, field, value, opts \\ []),
    do: query(Api.hset(key, field, value, opts), opts)

  @doc """
  Returns the field value as a binary by default, or `{:error, :undefined}` if
  the key or field is missing.

  ## Examples

  Given a hash with only `color` set to `blue`:

      Rediscl.Query.hget("sample:hash", "color")
      # => {:ok, "blue"}
  """
  @spec hget(key(), argument(), options()) :: reply()
  def hget(key, field, opts \\ []), do: query(Api.hget(key, field, opts), opts)

  @doc """
  Reads a nonempty list of fields in request order, including duplicates.
  Values are binaries by default. Missing fields retain their `:undefined`
  slots, even when the entire key is missing.

  ## Examples

  Given a hash with only `color` set to `blue`:

      Rediscl.Query.hmget("sample:hash", ["color", "size", "color"])
      # => {:ok, ["blue", :undefined, "blue"]}
  """
  @spec hmget(key(), nonempty_list(argument()), options()) :: reply()
  def hmget(key, fields, opts \\ []), do: query(Api.hmget(key, fields, opts), opts)

  @doc """
  Returns a flat list of alternating fields and values, not a map. Pair order
  is unspecified. A missing key returns `{:ok, []}`.

  ## Examples

  Given a hash with only `color` set to `blue`:

      Rediscl.Query.hgetall("sample:hash")
      # => {:ok, ["color", "blue"]}
  """
  @spec hgetall(key(), options()) :: reply()
  def hgetall(key, opts \\ []), do: query(Api.hgetall(key, opts), opts)

  @doc """
  Deletes a field or a nonempty list of fields. Returns the number removed as
  a binary by default. Missing fields do not count.

  ## Examples

  Given a hash with only `color` set to `blue`:

      Rediscl.Query.hdel("sample:hash", ["color", "size"])
      # => {:ok, "1"}
  """
  @spec hdel(key(), argument() | nonempty_list(argument()), options()) :: reply()
  def hdel(key, field_or_fields, opts \\ []),
    do: query(Api.hdel(key, field_or_fields, opts), opts)

  @doc """
  Returns `{:ok, "1"}` if the field exists or `{:ok, "0"}` if the key or field
  is missing by default.

  ## Examples

  Given a hash with only `color` set to `blue`:

      Rediscl.Query.hexists("sample:hash", "size")
      # => {:ok, "0"}
  """
  @spec hexists(key(), argument(), options()) :: reply()
  def hexists(key, field, opts \\ []),
    do: query(Api.hexists(key, field, opts), opts)

  @doc """
  Returns the field count as a binary by default, or `{:ok, "0"}` for a
  missing key.

  ## Examples

  Given a hash with only `color` set to `blue`:

      Rediscl.Query.hlen("sample:hash")
      # => {:ok, "1"}
  """
  @spec hlen(key(), options()) :: reply()
  def hlen(key, opts \\ []), do: query(Api.hlen(key, opts), opts)

  @doc """
  Returns field names in unspecified order. A missing key returns `{:ok, []}`.

  ## Examples

  Given a hash with only `color` set to `blue`:

      Rediscl.Query.hkeys("sample:hash")
      # => {:ok, ["color"]}
  """
  @spec hkeys(key(), options()) :: reply()
  def hkeys(key, opts \\ []), do: query(Api.hkeys(key, opts), opts)

  @doc """
  Returns values in unspecified order, retaining duplicates. A missing key
  returns `{:ok, []}`.

  ## Examples

  Given a hash with only `color` set to `blue`:

      Rediscl.Query.hvals("sample:hash")
      # => {:ok, ["blue"]}
  """
  @spec hvals(key(), options()) :: reply()
  def hvals(key, opts \\ []), do: query(Api.hvals(key, opts), opts)

  @doc """
  Adds an integer to a field and returns the new value as a binary by default.
  A missing field starts at zero.

  ## Examples

  Given a score of 5:

      Rediscl.Query.hincrby("sample:hash", "score", -2)
      # => {:ok, "3"}
  """
  @spec hincrby(key(), argument(), integer(), options()) :: reply()
  def hincrby(key, field, increment, opts \\ []),
    do: query(Api.hincrby(key, field, increment, opts), opts)

  @doc """
  Adds a decimal supplied as a binary to a field and returns the new value as
  a binary by default. A missing field starts at zero.

  ## Examples

  Given a score of 5:

      Rediscl.Query.hincrbyfloat("sample:hash", "score", "0.25")
      # => {:ok, "5.25"}
  """
  @spec hincrbyfloat(key(), argument(), binary(), options()) :: reply()
  def hincrbyfloat(key, field, increment, opts \\ []),
    do: query(Api.hincrbyfloat(key, field, increment, opts), opts)

  @doc """
  Sets a field only if absent. By default, returns `{:ok, "1"}` if created or
  `{:ok, "0"}` if the existing value was left unchanged.

  ## Examples

  Given a hash with only `color` set to `blue`:

      Rediscl.Query.hsetnx("sample:hash", "color", "green")
      # => {:ok, "0"}
  """
  @spec hsetnx(key(), argument(), argument(), options()) :: reply()
  def hsetnx(key, field, value, opts \\ []),
    do: query(Api.hsetnx(key, field, value, opts), opts)

  @doc """
  Fetches one page as a binary cursor and a flat list of alternating fields
  and values by default. Start with `"0"` and reuse the returned cursor until
  it is `"0"`, even if an intermediate page is empty. `COUNT` is a hint, not a
  page size.

  ## Examples

  Given only `color` set to `blue` and a scan that finishes in one page:

      Rediscl.Query.hscan("sample:hash", ["0", "COUNT", 10])
      # => {:ok, ["0", ["color", "blue"]]}
  """
  @spec hscan(key(), nonempty_list(binary() | integer()), options()) :: reply()
  def hscan(key, cursor_and_args, opts \\ []),
    do: query(Api.hscan(key, cursor_and_args, opts), opts)

  @doc """
  Adds members to a set and returns the number of newly added members.

  SADD requires both `jsonable: true` and `encode_key: true` to encode a map
  key as JSON. Binary keys and members pass through unchanged.

  ## Examples

  Starting with a missing key, adding the same members twice gives:

      key = %{"palette" => 1}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.sadd(key, ["blue", "red"], opts) # => {:ok, "2"}
      Rediscl.Query.sadd(key, ["blue", "red"], opts) # => {:ok, "0"}
  """
  @spec sadd(key(), argument() | [argument()], options()) :: reply()
  def sadd(key, values, opts \\ []),
    do: query(Api.sadd(key, List.flatten([values]), opts), opts)

  @doc """
  Returns the total number of members in a set.

  With `jsonable: true`, SCARD encodes a map key as JSON even when
  `encode_key: false`. Binary keys pass through unchanged.

  ## Examples

  Starting with a missing key, adding an existing member leaves the total unchanged:

      key = %{"palette" => 2}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.sadd(key, ["blue", "red"], opts) # => {:ok, "2"}
      Rediscl.Query.sadd(key, "blue", opts)          # => {:ok, "0"}
      Rediscl.Query.scard(key, opts)                 # => {:ok, "2"}
  """
  @spec scard(key(), options()) :: reply()
  def scard(key, opts \\ []), do: query(Api.scard(key, opts), opts)

  @doc """
  Returns members of the first set that appear in none of the other sets.

  A missing first key gives an empty result. Missing later keys remove nothing.
  The server may return members in any order.

  Sends one `SDIFF` command directly to a standalone server without Cluster routing.

  ## Examples

  Suppose `A` contains `"a"` and `"shared"`, and `B` contains `"b"` and
  `"shared"`. With the default raw values, reversing the keys changes the result:

      Rediscl.Query.sdiff(["A", "B"])     # => {:ok, ["a"]}
      Rediscl.Query.sdiff(["B", "A"], []) # => {:ok, ["b"]}
  """
  @spec sdiff([key()], options()) :: reply()
  def sdiff(keys, opts \\ []), do: query(Api.sdiff(keys, opts), opts)

  @doc """
  Stores the members of the first source set that appear in no other source set.

  The first argument is the destination key. The result replaces its contents.
  An empty result removes the key. Set members have no fixed order.

  Sends one `SDIFFSTORE` command directly to a standalone server without Cluster routing.

  ## Examples

  Suppose `A` contains `"a"` and `"shared"`, and `B` contains `"b"` and
  `"shared"`. The call returns the raw member count and leaves `C` with
  only `"a"`. Reversing the sources would store only `"b"`.

      Rediscl.Query.sdiffstore("C", ["A", "B"]) # => {:ok, "1"}
  """
  @spec sdiffstore(key(), [key()], options()) :: reply()
  def sdiffstore(key, keys, opts \\ []),
    do: query(Api.sdiffstore(key, keys, opts), opts)

  @doc """
  Returns members common to all the sets, in no particular order.

  A missing key counts as an empty set, so the intersection is empty.
  Sends one `SINTER` command directly to a standalone server without Cluster routing.

  ## Examples

  Suppose `A` contains `"a"` and `"shared"`, and `B` contains `"b"` and
  `"shared"`. With the default raw values:

      Rediscl.Query.sinter(["A", "B"]) # => {:ok, ["shared"]}
  """
  @spec sinter([key()], options()) :: reply()
  def sinter(keys, opts \\ []), do: query(Api.sinter(keys, opts), opts)

  @doc """
  Stores the members common to all source sets.

  The first argument is the destination key. The result replaces its contents.
  An empty result removes the key. Set members have no fixed order.

  Sends one `SINTERSTORE` command directly to a standalone server without Cluster routing.

  ## Examples

  Suppose `A` contains `"a"` and `"shared"`, and `B` contains `"b"` and
  `"shared"`. The call returns the raw member count and leaves `C` with
  only `"shared"`.

      Rediscl.Query.sinterstore("C", ["A", "B"]) # => {:ok, "1"}
  """
  @spec sinterstore(key(), [key()], options()) :: reply()
  def sinterstore(key, keys, opts \\ []),
    do: query(Api.sinterstore(key, keys, opts), opts)

  @doc """
  Checks whether a set contains a member.

  By default, returns `{:ok, "1"}` if the member is present and `{:ok, "0"}`
  if the member or the key is missing.

  ## Examples

  Suppose `"colors"` contains only `"blue"` and `"missing"` does not exist:

      Rediscl.Query.sismember("colors", "blue")  # => {:ok, "1"}
      Rediscl.Query.sismember("colors", "red")   # => {:ok, "0"}
      Rediscl.Query.sismember("missing", "blue") # => {:ok, "0"}

  Use `jsonable: true` to encode a map member as JSON. A map key also
  requires `encode_key: true`. Binary keys and members pass through unchanged.
  Starting with a new key:

      key = %{"palette" => 4}
      member = %{"color" => "red"}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.sadd(key, [member, "blue"], opts) # => {:ok, "2"}
      Rediscl.Query.sismember(key, member, opts)      # => {:ok, "1"}
      Rediscl.Query.sismember(key, "blue", opts)      # => {:ok, "1"}
  """
  @spec sismember(key(), argument(), options()) :: reply()
  def sismember(key, value, opts \\ []),
    do: query(Api.sismember(key, value, opts), opts)

  @doc """
  Returns all members of a set in no particular order.

  With `jsonable: true`, SMEMBERS encodes a map key as JSON even when
  `encode_key: false`. Binary keys pass through unchanged.
  `:json_response` controls reply decoding, not key encoding.

  ## Examples

  Starting with a missing key, either member may appear first:

      key = %{"palette" => 3}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.sadd(key, ["blue", "red"], opts) # => {:ok, "2"}
      Rediscl.Query.smembers(key, opts)              # => {:ok, ["blue", "red"]}
  """
  @spec smembers(key(), options()) :: reply()
  def smembers(key, opts \\ []), do: query(Api.smembers(key, opts), opts)

  @doc """
  Moves a member from one set to another.

  Pass the source key first, then the destination key and the member.
  If the destination already contains the member, the move still returns
  `{:ok, "1"}` and removes the member from the source without adding a duplicate.
  Moving the last member removes the source key.

  Sends one `SMOVE` command directly to a standalone server without Cluster routing.

  ## Examples

  Suppose `A` contains `"a"` and `"x"`, and `B` contains only `"b"`.
  Moving `"x"` leaves `A` with only `"a"` and `B` with `"b"` and `"x"`.
  With the default raw values:

      Rediscl.Query.smove("A", "B", "x") # => {:ok, "1"}

  If the source key or member is missing, neither set changes. Repeating
  the call returns `{:ok, "0"}` because `"x"` is no longer in `A`:

      Rediscl.Query.smove("A", "B", "x", []) # => {:ok, "0"}
  """
  @spec smove(key(), key(), argument(), options()) :: reply()
  def smove(key_one, key_two, value, opts \\ []),
    do: query(Api.smove(key_one, key_two, value, opts), opts)

  @doc """
  Removes and returns random members of a set.

  Omit `count` or pass `nil` for one member as a binary, or
  `{:error, :undefined}` if the key is missing. A positive count returns a
  list of up to that many distinct members in no particular order. A count
  of zero removes nothing. Zero and a missing key with a count both return
  `{:ok, []}`. The server rejects negative counts.

  With `jsonable: true`, SPOP encodes a map key without `encode_key: true`.
  Binary keys pass through unchanged. Replies are raw by default.

  ## Examples

  Starting with a missing key, use one member so the choice is predictable:

      key = %{"palette" => 5}
      opts = [jsonable: true]
      Rediscl.Query.sadd(key, "blue", encode_key: true, jsonable: true) # => {:ok, "1"}
      Rediscl.Query.spop(key, 0, opts)   # => {:ok, []}
      Rediscl.Query.spop(key, 2, opts)   # => {:ok, ["blue"]}
      Rediscl.Query.spop(key, 1, opts)   # => {:ok, []}
      Rediscl.Query.spop(key, nil, opts) # => {:error, :undefined}
  """
  @spec spop(key(), integer() | binary() | nil, options()) :: reply()
  def spop(key, count \\ nil, opts \\ []),
    do: query(Api.spop(key, count, opts), opts)

  # @doc ""
  # def spop(key, opts \\ []), do: query(Api.spop(key, opts), opts)

  @doc """
  Samples random members without removing them.

  Omit `count` or pass `nil` for one member as a binary. A positive count
  returns a list of up to that many distinct members. A negative count draws
  `abs(count)` times with replacement from a nonempty set. Zero returns
  `{:ok, []}`. A missing key returns `{:error, :undefined}` without a count
  and `{:ok, []}` with any integer count.

  With `jsonable: true`, SRANDMEMBER encodes a map key without requiring
  `encode_key: true`. Binary keys pass through unchanged. Members are raw
  binaries by default, even when stored as JSON.

  ## Examples

  Suppose `"colors"` contains only `"blue"`:

      Rediscl.Query.srandmember("colors")     # => {:ok, "blue"}
      Rediscl.Query.srandmember("colors", 2)  # => {:ok, ["blue"]}
      Rediscl.Query.srandmember("colors", 0)  # => {:ok, []}
      Rediscl.Query.srandmember("colors", -2) # => {:ok, ["blue", "blue"]}
      Rediscl.Query.smembers("colors")        # => {:ok, ["blue"]}
  """
  @spec srandmember(key(), integer() | binary() | nil, options()) :: reply()
  def srandmember(key, count \\ nil, opts \\ []),
    do: query(Api.srandmember(key, count, opts), opts)

  # @doc ""
  # def srandmember(key, opts \\ []), do: query(Api.srandmember(key, opts), opts)

  @doc """
  Removes one member or a list of members from a set. The default reply
  contains the number actually removed as a binary. Missing members and
  repeated arguments do not increase the count. Removing the last member
  removes the key. A missing key returns `{:ok, "0"}`.

  Matching is byte for byte. Use `jsonable: true` to encode map members.
  A map key also requires `encode_key: true`. Binary keys and members pass
  through unchanged.

  ## Examples

  Starting with a missing key:

      key = %{"palette" => 6}
      member = %{"color" => "red"}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.sadd(key, [member, "blue"], opts)       # => {:ok, "2"}
      Rediscl.Query.srem(key, [member, member, "tan"], opts) # => {:ok, "1"}
      Rediscl.Query.smembers(key, opts)                      # => {:ok, ["blue"]}
      Rediscl.Query.srem(key, "blue", opts)                  # => {:ok, "1"}
      Rediscl.Query.srem(key, "blue", opts)                  # => {:ok, "0"}
  """
  @spec srem(key(), argument() | [argument()], options()) :: reply()
  def srem(key, value_or_values, opts \\ []),
    do: query(Api.srem(key, List.flatten([value_or_values]), opts), opts)

  @doc """
  Returns one page of set members as `{:ok, [next_cursor, members]}`.
  Start with `[0]` and pass the returned binary cursor as the first element
  of the next call's list. Stop only at `"0"`, even if a page is empty.
  Members have no fixed order and may repeat across pages. A missing key
  returns `{:ok, ["0", []]}`.

  After the cursor, `"MATCH"` filters stored member bytes by glob pattern.
  `"COUNT"` takes a positive integer and hints at how much work to do, not
  how many matches to return. A map key requires both `jsonable: true` and
  `encode_key: true`. Binary keys and patterns pass through unchanged.
  Members are raw binaries by default.

  ## Examples

  Suppose `"colors"` contains only `"blue"` and fits in one page:

      Rediscl.Query.sscan("colors", [0, "MATCH", "bl*", "COUNT", 10])
      # => {:ok, ["0", ["blue"]]}
  """
  @spec sscan(key(), nonempty_list(argument()), options()) :: reply()
  def sscan(key, values, opts \\ []),
    do: query(Api.sscan(key, values, opts), opts)

  @doc """
  Returns each distinct member of any of the sets, in no particular order.

  Missing keys contribute no members. If all keys are missing, the union is empty.
  Sends one `SUNION` command directly to a standalone server without Cluster routing.

  ## Examples

  Suppose `A` contains `"a"` and `"shared"`, and `B` contains `"b"` and
  `"shared"`. Sort the default raw values here only to show a consistent result:

      {:ok, members} = Rediscl.Query.sunion(["A", "B"])
      Enum.sort(members) # => ["a", "b", "shared"]
  """
  @spec sunion([key()], options()) :: reply()
  def sunion(keys, opts \\ []), do: query(Api.sunion(keys, opts), opts)

  @doc """
  Stores each distinct member found in any source set.

  The first argument is the destination key. The result replaces its contents.
  An empty result removes the key. Set members have no fixed order.

  Sends one `SUNIONSTORE` command directly to a standalone server without Cluster routing.

  ## Examples

  Suppose `A` contains `"a"` and `"shared"`, and `B` contains `"b"` and
  `"shared"`. The call returns the raw member count and leaves `C` with
  `"a"`, `"b"` and `"shared"`.

      Rediscl.Query.sunionstore("C", ["A", "B"]) # => {:ok, "3"}
  """
  @spec sunionstore(key(), [key()], options()) :: reply()
  def sunionstore(key, keys, opts \\ []),
    do: query(Api.sunionstore(key, keys, opts), opts)

  @doc """
  Adds a member to a sorted set or updates its score. The default reply
  counts only new members, not score updates.

  ZADD requires both `jsonable: true` and `encode_key: true` to encode a map
  key as JSON. For a map member, `jsonable: true` alone controls encoding.
  Binary keys and members pass through unchanged.

  ## Examples

  Starting with a missing key, the second call changes the score to 20:

      key = %{"board" => 1}
      member = %{"player" => 7}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.zadd(key, 10, member, opts) # => {:ok, "1"}
      Rediscl.Query.zadd(key, 20, member, opts) # => {:ok, "0"}
  """
  @spec zadd(key(), score(), argument(), options()) :: reply()
  def zadd(key, score, value, opts \\ []),
    do: query(Api.zadd(key, score, value, opts), opts)

  @doc """
  Returns the total number of members in a sorted set.

  ZCARD requires both `jsonable: true` and `encode_key: true` to encode a map
  key as JSON. Binary keys pass through unchanged.

  ## Examples

  Starting with a missing key, two distinct members give a raw count of `"2"`:

      key = %{"board" => 2}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.zadd(key, 20, "blue", opts) # => {:ok, "1"}
      Rediscl.Query.zadd(key, 10, "red", opts)  # => {:ok, "1"}
      Rediscl.Query.zcard(key, opts)            # => {:ok, "2"}
  """
  @spec zcard(key(), options()) :: reply()
  def zcard(key, opts \\ []),
    do: query(Api.zcard(key, opts), opts)

  @doc """
  Counts the members of a sorted set whose scores are between `min` and `max`.
  A missing key returns `{:ok, "0"}`.

  Bounds are inclusive. `"(1"` excludes the score 1, and `"-inf"` and `"+inf"`
  mean no limit.

  A map key needs both `jsonable: true` and `encode_key: true`.

  ## Examples

  Suppose `"scores"` contains `"amy"` (1), `"bob"` (2) and `"cem"` (3):

      Rediscl.Query.zcount("scores", 1, 2)         # => {:ok, "2"}
      Rediscl.Query.zcount("scores", "(1", "+inf") # => {:ok, "2"}
  """
  @spec zcount(key(), score(), score(), options()) :: reply()
  def zcount(key, min, max, opts \\ []),
    do: query(Api.zcount(key, min, max, opts), opts)

  @doc """
  Adds `increment` to the score of a member and returns the new score as a
  binary. A missing key or member starts at zero. A negative increment lowers
  the score.

  A map member needs `jsonable: true`, and a map key also needs `encode_key: true`.

  ## Examples

  Suppose `"scores"` contains `"amy"` with score 1:

      Rediscl.Query.zincrby("scores", 5, "amy")  # => {:ok, "6"}
      Rediscl.Query.zincrby("scores", -2, "amy") # => {:ok, "4"}
  """
  @spec zincrby(key(), score(), argument(), options()) :: reply()
  def zincrby(key, increment, value, opts \\ []),
    do: query(Api.zincrby(key, increment, value, opts), opts)

  @doc """
  Returns the members common to all the sorted sets.

  By default, scores are added for each member. The list contains only
  members, not scores, in order of increasing total score. Ties are broken
  by comparing member bytes in lexicographic order.

  A missing key counts as an empty set, so the result is `{:ok, []}`.
  Sends one `ZINTER` command directly to a standalone server without Cluster routing.

  ## Examples

  Suppose the two sorted sets have these scores:

    * `A`: `"a"` (1), `"c"` (2), `"b"` (3), `"x"` (4)
    * `B`: `"b"` (2), `"c"` (3), `"y"` (6), `"a"` (7)

  `"a"` comes first in `A` but last by total score (1 + 7 = 8).
  `"b"` and `"c"` both total 5, so `"b"` comes first in byte order.
  Neither `"x"` nor `"y"` appears in both sets.

      Rediscl.Query.zinter(["A", "B"]) # => {:ok, ["b", "c", "a"]}
  """
  @spec zinter([key()], options()) :: reply()
  def zinter(keys, opts \\ []),
    do: query(Api.zinter(keys, opts), opts)

  @doc """
  Stores only members common to all source sorted sets.
  The first argument is the destination key. The command overwrites it or
  removes it if the result is empty. The reply is the raw member count as
  a string, not the stored members.

  Sends one `ZINTERSTORE` command directly to a standalone server
  without Cluster routing.

  ## Examples

  Given these source scores:

    * `A`: `"a"` (1), `"c"` (2), `"b"` (3), `"x"` (4)
    * `B`: `"b"` (2), `"c"` (3), `"y"` (6), `"a"` (7)

  Store the result in a separate key:

      Rediscl.Query.zinterstore("common", ["A", "B"]) # => {:ok, "3"}

  Scores are summed by default. In ascending score order, the
  destination `"common"` contains exactly:
  `"b"` (5), `"c"` (5), `"a"` (8).
  `"b"` precedes `"c"` because ties are broken by member byte order.
  """
  @spec zinterstore(key(), [key()], options()) :: reply()
  def zinterstore(key, keys, opts \\ []),
    do: query(Api.zinterstore(key, keys, opts), opts)

  @doc """
  Counts the members of a sorted set between two values in byte order.
  A missing key returns `{:ok, "0"}`.

  Bounds are binaries: `"[b"` includes `"b"`, `"(b"` excludes it, and `"-"` and
  `"+"` mean no limit. All members must have the same score.

  A map key needs both `jsonable: true` and `encode_key: true`.

  ## Examples

  Suppose `"names"` contains `"a"`, `"b"` and `"c"`, all with score 0:

      Rediscl.Query.zlexcount("names", "[b", "[c") # => {:ok, "2"}
      Rediscl.Query.zlexcount("names", "-", "+")   # => {:ok, "3"}
  """
  @spec zlexcount(key(), binary(), binary(), options()) :: reply()
  def zlexcount(key, min, max, opts \\ []),
    do: query(Api.zlexcount(key, min, max, opts), opts)

  @doc """
  Returns members of a sorted set by index, in ascending score order.
  Indexes start at zero and include both endpoints. `-1` means the last member.
  Members with equal scores are ordered by their bytes.

  ZRANGE requires both `jsonable: true` and `encode_key: true` to encode a map
  key as JSON. Binary keys pass through unchanged. By default, members are
  returned as raw binaries. `:json_response` controls reply decoding, not key
  encoding.

  ## Examples

  Starting with a missing key, `"red"` comes first because its score is lower:

      key = %{"board" => 3}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.zadd(key, 20, "blue", opts) # => {:ok, "1"}
      Rediscl.Query.zadd(key, 10, "red", opts)  # => {:ok, "1"}
      Rediscl.Query.zrange(key, 0, -1, opts)    # => {:ok, ["red", "blue"]}
  """
  @spec zrange(key(), integer() | binary(), integer() | binary(), options()) :: reply()
  def zrange(key, min, max, opts \\ []),
    do: query(Api.zrange(key, min, max, opts), opts)

  @doc """
  Returns the members of a sorted set between two values, in byte order.
  A missing key returns `{:ok, []}`.

  Bounds are binaries: `"[b"` includes `"b"`, `"(b"` excludes it, and `"-"` and
  `"+"` mean no limit. All members must have the same score.

  A map key needs both `jsonable: true` and `encode_key: true`.

  ## Examples

  Suppose `"names"` contains `"a"`, `"b"` and `"c"`, all with score 0:

      Rediscl.Query.zrangebylex("names", "[a", "(c") # => {:ok, ["a", "b"]}
  """
  @spec zrangebylex(key(), binary(), binary(), options()) :: reply()
  def zrangebylex(key, min, max, opts \\ []),
    do: query(Api.zrangebylex(key, min, max, opts), opts)

  @doc """
  Returns the members whose scores are between `min` and `max`, lowest score
  first. A missing key returns `{:ok, []}`.

  Bounds are inclusive. `"(1"` excludes the score 1, and `"-inf"` and `"+inf"`
  mean no limit.

  A map key needs both `jsonable: true` and `encode_key: true`.

  ## Examples

  Suppose `"scores"` contains `"amy"` (1), `"bob"` (2) and `"cem"` (3):

      Rediscl.Query.zrangebyscore("scores", 1, 2)      # => {:ok, ["amy", "bob"]}
      Rediscl.Query.zrangebyscore("scores", "(1", 3)   # => {:ok, ["bob", "cem"]}
  """
  @spec zrangebyscore(key(), score(), score(), options()) :: reply()
  def zrangebyscore(key, min, max, opts \\ []),
    do: query(Api.zrangebyscore(key, min, max, opts), opts)

  @doc """
  Returns the zero-based position of a member, counted from the lowest score,
  as a binary. A missing key or member returns `{:error, :undefined}`.

  A map member needs `jsonable: true`, and a map key also needs `encode_key: true`.

  ## Examples

  Suppose `"scores"` contains `"amy"` (1), `"bob"` (2) and `"cem"` (3):

      Rediscl.Query.zrank("scores", "amy") # => {:ok, "0"}
      Rediscl.Query.zrank("scores", "eve") # => {:error, :undefined}
  """
  @spec zrank(key(), argument(), options()) :: reply()
  def zrank(key, value, opts \\ []),
    do: query(Api.zrank(key, value, opts), opts)

  @doc """
  Removes one member from a sorted set. Returns `{:ok, "1"}` if it was removed
  or `{:ok, "0"}` if the key or member is missing.

  A map member needs `jsonable: true`, and a map key also needs `encode_key: true`.

  ## Examples

  Suppose `"scores"` contains `"amy"`:

      Rediscl.Query.zrem("scores", "amy") # => {:ok, "1"}
      Rediscl.Query.zrem("scores", "amy") # => {:ok, "0"}
  """
  @spec zrem(key(), argument(), options()) :: reply()
  def zrem(key, value, opts \\ []),
    do: query(Api.zrem(key, value, opts), opts)

  @doc """
  Removes the members between two values in byte order and returns the number
  removed as a binary.

  Bounds are binaries: `"[b"` includes `"b"`, `"(b"` excludes it, and `"-"` and
  `"+"` mean no limit. All members must have the same score.

  A map key needs both `jsonable: true` and `encode_key: true`.

  ## Examples

  Suppose `"names"` contains `"a"`, `"b"` and `"c"`, all with score 0:

      Rediscl.Query.zremrangebylex("names", "[a", "(c") # => {:ok, "2"}
  """
  @spec zremrangebylex(key(), binary(), binary(), options()) :: reply()
  def zremrangebylex(key, min, max, opts \\ []),
    do: query(Api.zremrangebylex(key, min, max, opts), opts)

  @doc """
  Removes the members between two positions, counted from the lowest score, and
  returns the number removed as a binary. Positions start at zero and include
  both ends. `-1` means the last member.

  A map key needs both `jsonable: true` and `encode_key: true`.

  ## Examples

  Suppose `"scores"` contains `"amy"` (1), `"bob"` (2) and `"cem"` (3):

      Rediscl.Query.zremrangebyrank("scores", 0, 1) # => {:ok, "2"}
  """
  @spec zremrangebyrank(key(), integer() | binary(), integer() | binary(), options()) :: reply()
  def zremrangebyrank(key, min, max, opts \\ []),
    do: query(Api.zremrangebyrank(key, min, max, opts), opts)

  @doc """
  Removes the members whose scores are between `min` and `max` and returns the
  number removed as a binary.

  Bounds are inclusive. `"(1"` excludes the score 1, and `"-inf"` and `"+inf"`
  mean no limit.

  A map key needs both `jsonable: true` and `encode_key: true`.

  ## Examples

  Suppose `"scores"` contains `"amy"` (1), `"bob"` (2) and `"cem"` (3):

      Rediscl.Query.zremrangebyscore("scores", "-inf", "(3") # => {:ok, "2"}
  """
  @spec zremrangebyscore(key(), score(), score(), options()) :: reply()
  def zremrangebyscore(key, min, max, opts \\ []),
    do: query(Api.zremrangebyscore(key, min, max, opts), opts)

  @doc """
  Returns members by position, highest score first. Positions start at zero and
  include both ends. `-1` means the last member, here the lowest score.
  A missing key returns `{:ok, []}`.

  A map key needs both `jsonable: true` and `encode_key: true`.

  ## Examples

  Suppose `"scores"` contains `"amy"` (1), `"bob"` (2) and `"cem"` (3):

      Rediscl.Query.zrevrange("scores", 0, 1) # => {:ok, ["cem", "bob"]}
  """
  @spec zrevrange(key(), integer() | binary(), integer() | binary(), options()) :: reply()
  def zrevrange(key, min, max, opts \\ []),
    do: query(Api.zrevrange(key, min, max, opts), opts)

  @doc """
  Returns the members of a sorted set between two values, in reverse byte order.
  The upper bound `max` comes first. A missing key returns `{:ok, []}`.

  Bounds are binaries: `"[b"` includes `"b"`, `"(b"` excludes it, and `"-"` and
  `"+"` mean no limit. All members must have the same score.

  A map key needs both `jsonable: true` and `encode_key: true`.

  ## Examples

  Suppose `"names"` contains `"a"`, `"b"` and `"c"`, all with score 0:

      Rediscl.Query.zrevrangebylex("names", "[c", "(a") # => {:ok, ["c", "b"]}
  """
  @spec zrevrangebylex(key(), binary(), binary(), options()) :: reply()
  def zrevrangebylex(key, max, min, opts \\ []),
    do: query(Api.zrevrangebylex(key, max, min, opts), opts)

  @doc """
  Returns the members whose scores are between `max` and `min`, highest score
  first. The upper bound `max` comes first. A missing key returns `{:ok, []}`.

  Bounds are inclusive. `"(1"` excludes the score 1, and `"-inf"` and `"+inf"`
  mean no limit.

  A map key needs both `jsonable: true` and `encode_key: true`.

  ## Examples

  Suppose `"scores"` contains `"amy"` (1), `"bob"` (2) and `"cem"` (3):

      Rediscl.Query.zrevrangebyscore("scores", 3, 2) # => {:ok, ["cem", "bob"]}
  """
  @spec zrevrangebyscore(key(), score(), score(), options()) :: reply()
  def zrevrangebyscore(key, max, min, opts \\ []),
    do: query(Api.zrevrangebyscore(key, max, min, opts), opts)

  @doc """
  Returns the zero-based position of a member, counted from the highest score,
  as a binary. A missing key or member returns `{:error, :undefined}`.

  A map member needs `jsonable: true`, and a map key also needs `encode_key: true`.

  ## Examples

  Suppose `"scores"` contains `"amy"` (1), `"bob"` (2) and `"cem"` (3):

      Rediscl.Query.zrevrank("scores", "amy") # => {:ok, "2"}
  """
  @spec zrevrank(key(), argument(), options()) :: reply()
  def zrevrank(key, value, opts \\ []),
    do: query(Api.zrevrank(key, value, opts), opts)

  @doc """
  Returns the score of a member in a sorted set.

  ZSCORE requires both `jsonable: true` and `encode_key: true` to encode a map
  key as JSON. For a map member, `jsonable: true` alone controls encoding.
  Binary keys and members pass through unchanged.

  ## Examples

  Starting with a missing key, use the same options for ZADD and ZSCORE.
  The default reply gives the score as a binary:

      key = %{"board" => 4}
      member = %{"player" => 7}
      opts = [jsonable: true, encode_key: true]
      Rediscl.Query.zadd(key, 20, member, opts) # => {:ok, "1"}
      Rediscl.Query.zscore(key, member, opts)   # => {:ok, "20"}
  """
  @spec zscore(key(), argument(), options()) :: reply()
  def zscore(key, value, opts \\ []),
    do: query(Api.zscore(key, value, opts), opts)

  @doc """
  Returns each distinct member found in any of the sorted sets.

  By default, scores are added for each member. The list contains only
  members, not scores, in order of increasing total score. Ties are broken
  by comparing member bytes in lexicographic order.

  Missing keys contribute no members. If all keys are missing, the result
  is `{:ok, []}`.
  Sends one `ZUNION` command directly to a standalone server without Cluster routing.

  ## Examples

  Suppose the two sorted sets have these scores:

    * `A`: `"a"` (1), `"c"` (2), `"b"` (3), `"x"` (4)
    * `B`: `"b"` (2), `"c"` (3), `"y"` (6), `"a"` (7)

  `"a"` comes first in `A` but last by total score (1 + 7 = 8).
  `"b"` and `"c"` both total 5, so `"b"` comes first in byte order.
  `"x"` and `"y"` each occur in only one set and keep their scores of 4 and 6.

      Rediscl.Query.zunion(["A", "B"]) # => {:ok, ["x", "b", "c", "y", "a"]}
  """
  @spec zunion([key()], options()) :: reply()
  def zunion(keys, opts \\ []),
    do: query(Api.zunion(keys, opts), opts)

  @doc """
  Stores all distinct members from the source sorted sets.
  The first argument is the destination key. The command overwrites it or
  removes it if the result is empty. The reply is the raw member count as
  a string, not the stored members.

  Sends one `ZUNIONSTORE` command directly to a standalone server
  without Cluster routing.

  ## Examples

  Given these source scores:

    * `A`: `"a"` (1), `"c"` (2), `"b"` (3), `"x"` (4)
    * `B`: `"b"` (2), `"c"` (3), `"y"` (6), `"a"` (7)

  Store the result in a separate key:

      Rediscl.Query.zunionstore("all", ["A", "B"]) # => {:ok, "5"}

  Scores are summed by default. In ascending score order, the
  destination `"all"` contains exactly:
  `"x"` (4), `"b"` (5), `"c"` (5), `"y"` (6), `"a"` (8).
  `"b"` precedes `"c"` because ties are broken by member byte order.
  """
  @spec zunionstore(key(), [key()], options()) :: reply()
  def zunionstore(key, keys, opts \\ []),
    do: query(Api.zunionstore(key, keys, opts), opts)

  @doc """
  Returns one page of a sorted set. The reply contains a binary cursor
  and a flat list of alternating members and scores. Start at `0` and pass
  the returned cursor to the next call until it is `"0"`.

  ## Examples

  Suppose `"scores"` contains only `"alice"` with score 1 and fits in one page:

      Rediscl.Query.zscan("scores", [0, "MATCH", "a*"])
      # => {:ok, ["0", ["alice", "1"]]}
  """
  @spec zscan(key(), nonempty_list(argument()), options()) :: reply()
  def zscan(key, values, opts \\ []),
    do: query(Api.zscan(key, values, opts), opts)

  @doc """
  Runs a list of prebuilt commands and returns `{:ok, values}` in command
  order. This legacy interface drops each reply's `:ok` or `:error` tag.
  An error message looks like a successful value, and a missing GET appears
  as `:undefined`. A connection error raises, because there is no reply list.
  Use `pipe_results/1` or `pipe_results/2` to keep the tags and handle a
  connection error separately.

  ## Examples

  With `"message"` missing, compare the same read-only commands:

      commands = [["GET", "message"], ["EXISTS", "message"]]
      Rediscl.Query.pipe(commands)         # => {:ok, [:undefined, "0"]}
      Rediscl.Query.pipe_results(commands) # => {:ok, [{:ok, :undefined}, {:ok, "0"}]}
  """
  @spec pipe([list()]) :: {:ok, [term()]}
  def pipe(queries) when is_list(queries),
    do: parse_response(Work.query_pipe(queries), :pipe)

  @doc """
  Runs a pipeline and preserves the status of each reply in command order.

  The outer `{:ok, replies}` means the server returned a reply for each
  command, not that every command succeeded. A missing key is returned as
  `{:ok, :undefined}` and server errors retain their original message.

  A connection error returned by the driver is passed through as
  `{:error, reason}`. It does not establish whether writes took effect.
  This function does not retry commands or intercept process exits.
  """
  @spec pipe_results([list()]) :: {:ok, [Result.reply()]} | {:error, term()}
  def pipe_results([]), do: {:ok, []}

  def pipe_results(queries) when is_list(queries),
    do: Result.from_driver(Work.query_pipe(queries))

  @doc """
  Runs a tagged pipeline with a shared dispatch deadline, not one per command.
  See the module documentation for `:deadline`. An empty pipeline does no work.
  """
  @spec pipe_results([list()], keyword()) :: {:ok, [Result.reply()]} | {:error, term()}
  def pipe_results([], _opts), do: {:ok, []}

  def pipe_results(queries, opts) when is_list(queries) do
    Result.from_driver(Work.query_pipe(queries, Keyword.get(opts, :deadline)))
  end

  # @doc false
  # defp query(method, key, values) when is_list(values),
  #   do: Work.query([method, key] ++ values) |> parse_response

  # @doc false
  # defp query(method, key, value),
  #   do: Work.query([method, key, value]) |> parse_response

  # @doc false
  # defp query(method, key, index, value),
  #   do: Work.query([method, key, index, value]) |> parse_response

  # @doc false
  # defp query(method, key) when is_list(key),
  #   do: Work.query([method] ++ key) |> parse_response

  # @doc false
  # defp query(method, key),
  #   do: Work.query([method, key]) |> parse_response

  @doc false
  @spec query(list(), keyword()) :: {:ok, any}
  defp query(command, opts \\ []) when is_list(command),
    do: parse_response(Work.query(command, Keyword.get(opts, :deadline)), opts)

  @doc false
  @spec query!(list(), keyword()) :: any()
  defp query!(command, opts) when is_list(command) do
    case query(command, opts) do
      {:ok, response} ->
        response

      {:error, error} ->
        raise Rediscl.Error.InvalidResponseError, %{status: :error, message: error}
    end
  end

  @doc false
  defp parse_response(response, :pipe) do
    {:ok, Enum.map(response, &elem(&1, 1))}
  end

  @doc false
  defp parse_response(response, opts) do
    case response do
      {:error, "ERR " <> error} ->
        {:error, error}

      {:error, "NOAUTH Authentication required."} ->
        {:error, :authentication_error}
        # {:error, error} ->
        {:error, :no_authentication_password}

      {:error, error} ->
        {:error, error}

      {:ok, :undefined} ->
        {:error, :undefined}

      {:ok, response} ->
        if Keyword.get(opts, :json_response, false) do
          {:ok, to_any(response, Keyword.get(opts, :json_response_opts, []))}
        else
          {:ok, response}
        end
    end
  end

  @doc """
  Runs a pipeline like `pipe/1`. Pass a list of command vectors, not a keyword list.
  The result is `{:ok, values}`, not a struct. Per-command status tags are
  lost. Use `pipe_results/1` to keep them.

  ## Examples

  Suppose `"message"` contains `"blue"`:

      commands = Rediscl.Query.Pipe.build_ordered(get: "message", get: "message")
      Rediscl.Query.run_pipe(commands) # => {:ok, ["blue", "blue"]}
  """
  @spec run_pipe([list()]) :: {:ok, [term()]}
  def run_pipe(pipes) do
    __MODULE__.pipe(pipes)
  end
end
