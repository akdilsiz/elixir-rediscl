defmodule Rediscl.Query.Pipe do
  @moduledoc """
  Builds command vectors without sending them to the server.

  Use `build_ordered/1` or `build_ordered/2` to keep command order and
  repetitions. The legacy `begin/1` and `build/1` convert keyword lists to
  maps first. To build ordered score and lexicographic ranges, pass
  `sorted_set_by_score_lex: true` to `build_ordered/2`.
  """
  defstruct [
    :set,
    :get,
    :mset,
    :mget,
    :del,
    :lpush,
    :rpush,
    :lrange,
    :lrem,
    :lset,
    :append,
    :exists,
    :setex,
    :setnx,
    :setrange,
    :psetex,
    :getrange,
    :getset,
    :strlen,
    :incr,
    :incrby,
    :incrbyfloat,
    :msetnx,
    :decr,
    :decrby,
    :sadd,
    :scard,
    :sdiff,
    :sdiffstore,
    :sinter,
    :sinterstore,
    :sismember,
    :smembers,
    :smove,
    :spop,
    :srandmember,
    :srem,
    :sscan,
    :sunion,
    :sunionstore,
    :zadd,
    :zcard,
    :zcount,
    :zincrby,
    :zinter,
    :zinterstore,
    :zlexcount,
    :zrange,
    :zrangebylex,
    :zrangebyscore,
    :zrank,
    :zrem,
    :zremrangebylex,
    :zremrangebyrank,
    :zremrangebyscore,
    :zrevrange,
    :zrevrangebylex,
    :zrevrangebyscore,
    :zrevrank,
    :zscore,
    :zunion,
    :zunionstore,
    :zscan
  ]

  @pipes [
    :set,
    :get,
    :mset,
    :mget,
    :del,
    :lpush,
    :rpush,
    :lrange,
    :lrem,
    :lset,
    :append,
    :exists,
    :setex,
    :setnx,
    :setrange,
    :psetex,
    :getrange,
    :getset,
    :strlen,
    :incr,
    :incrby,
    :incrbyfloat,
    :msetnx,
    :decr,
    :decrby,
    :sadd,
    :scard,
    :sdiff,
    :sdiffstore,
    :sinter,
    :sinterstore,
    :sismember,
    :smembers,
    :smove,
    :spop,
    :srandmember,
    :srem,
    :sscan,
    :sunion,
    :sunionstore,
    :zadd,
    :zcard,
    :zcount,
    :zincrby,
    :zinter,
    :zinterstore,
    :zlexcount,
    :zrange,
    :zrangebylex,
    :zrangebyscore,
    :zrank,
    :zrem,
    :zremrangebylex,
    :zremrangebyrank,
    :zremrangebyscore,
    :zrevrange,
    :zrevrangebylex,
    :zrevrangebyscore,
    :zrevrank,
    :zscore,
    :zunion,
    :zunionstore,
    :zscan
  ]

  import Rediscl.Query.Api

  @doc """
  Expands a literal keyword list at compile time using `build/1`. With no
  arguments it expands to `[]`. Repeated command names collapse to the last
  entry, and input order is not guaranteed. Use `build_ordered/1` for an
  ordered list or to append the supplied value instead of the key.

  ## Examples

      require Rediscl.Query.Pipe
      Rediscl.Query.Pipe.begin(get: "message") # => [["GET", "message"]]
  """
  defmacro begin(pipes \\ []) when is_list(pipes) do
    build(pipes)
  end

  @doc """
  Builds a list of commands in the order given, keeping repeated commands.

  Unlike `build/1`, this function uses the supplied value for `:append`.
  Pass `[key, value]` with a binary key and a binary or integer value.
  Other commands use the same builders as `build/1`.

  The returned list can be passed to `Rediscl.Query.pipe/1`. Building the
  list does not send any commands or change how replies are handled.
  """
  @spec build_ordered(keyword()) :: [list()]
  def build_ordered(pipes) when is_list(pipes) do
    Enum.map(pipes, &build_ordered_command/1)
  end

  @expiration_commands [:ttl, :pttl, :persist, :expire, :pexpire, :expireat, :pexpireat]
  @list_commands [:llen, :lindex, :lpop, :rpop, :ltrim, :linsert, :lpos]
  @hash_commands [
    :hset,
    :hget,
    :hmget,
    :hgetall,
    :hdel,
    :hexists,
    :hlen,
    :hkeys,
    :hvals,
    :hincrby,
    :hincrbyfloat,
    :hsetnx,
    :hscan
  ]

  @doc """
  Builds commands in order, preserving duplicates.

  Each option is an independent boolean, defaults to `false` and may appear
  only once. Invalid options or malformed arguments for an enabled command
  raise `ArgumentError`. The expiration, list and hash commands below take
  one binary key per command. Fields, list elements and stored values are
  raw binaries. Maps are not accepted and no JSON encoding is performed.

  Set `expiration: true` for `ttl: key`, `pttl: key` and `persist: key`, or
  pass `[key, integer]` to `:expire`, `:pexpire`, `:expireat` and `:pexpireat`.
  EXPIRE and PEXPIRE use relative durations; EXPIREAT and PEXPIREAT use
  Unix timestamps. The `p` variants use milliseconds instead of seconds.
  Non-positive durations and past timestamps can delete the key.

      Rediscl.Query.Pipe.build_ordered(
        [pttl: "draft", pexpire: ["draft", 1500], pttl: "draft"],
        expiration: true
      )
      # => [["PTTL", "draft"], ["PEXPIRE", "draft", 1500], ["PTTL", "draft"]]

  Set `list_commands: true` for `llen: key`, `lindex: [key, index]`,
  `ltrim: [key, start, stop]` and `lpos: [key, value]`. Indexes are integers
  and may be negative. LINSERT takes `[key, position, pivot, value]` with
  `:before` or `:after`. LPOP and RPOP take `key` or `[key, count]` with a
  non-negative integer count. Omitting the count builds the single-item form.

      Rediscl.Query.Pipe.build_ordered(
        [linsert: ["queue", :after, "a", "b"], lpop: "queue", rpop: ["queue", 2]],
        list_commands: true
      )

  Set `hash_commands: true` for HGETALL, HLEN, HKEYS and HVALS with `key`,
  HGET and HEXISTS with `[key, field]`, and HSET and HSETNX with
  `[key, field, value]`. HMGET takes `[key, fields]` with a non-empty list
  of binary fields, preserving order and duplicates. HDEL also accepts a
  single field instead of the list. HINCRBY and HINCRBYFLOAT take
  `[key, field, increment]` with an integer and a binary, respectively.
  HSCAN builds one page with `[key, [cursor | options]]` and the same cursor,
  MATCH and COUNT rules as SSCAN below. No set option is needed.

      Rediscl.Query.Pipe.build_ordered(
        [
          hset: ["item", "color", "green"],
          hmget: ["item", ["color", "size", "color"]],
          hscan: ["item", ["0", "MATCH", "c*", "COUNT", 10]],
          expire: ["item", 60]
        ],
        hash_commands: true,
        expiration: true
      )

  Set `cardinality: true` to enable SCARD and ZCARD with binary keys.
  Set `set_reads: true` for `smembers: key` and `sismember: [key, member]`.
  Set `sorted_set_reads: true` for ZRANK, ZREVRANK and ZSCORE. Each takes
  `[key, member]`, for example `zrank: ["scores", "alice"]`.
  Set `sorted_set_ranges: true` for ZRANGE, ZREVRANGE, ZCOUNT and ZLEXCOUNT.
  Each takes `[key, first, last]`. Rank indexes are integers, score bounds
  are integers or binaries, and lexicographic bounds are binaries. The server
  validates boundary syntax. Use equal scores for lexicographic ranges.
  Set `sorted_set_by_score_lex: true` for ZRANGEBYSCORE and ZRANGEBYLEX
  with `[key, min, max]`, or ZREVRANGEBYSCORE and ZREVRANGEBYLEX with
  `[key, max, min]`. Bounds are passed unchanged.
  Set `set_sampling_and_scans: true` for `srandmember: key` or
  `srandmember: [key, count]` with any integer count, and for one page of
  SSCAN or ZSCAN with `[key, [cursor | options]]`. Use a non-negative integer
  or a binary of ASCII digits for the cursor. Optional MATCH (binary pattern)
  and COUNT (positive integer) may each appear once, in either order.
  Keys and members must be binaries. All options are off by default.

  Set `set_writes: true` for SADD, SREM and SPOP. SADD and SREM take
  `[key, member]` or `[key, members]` with a non-empty, flat list of binaries.
  SPOP takes `key` or `[key, count]` with a non-negative integer count.

      Rediscl.Query.Pipe.build_ordered(
        [sadd: ["queue", ["a", "b", "c"]], srem: ["queue", "b"], spop: ["queue", 1]],
        set_writes: true
      )

  Set `sorted_set_writes: true` for ZADD, ZINCRBY and ZREM. Each takes one
  binary key and one binary member. The score and increment must be integers.

      Rediscl.Query.Pipe.build_ordered(
        [
          zadd: ["scores", 10, "alice"],
          zincrby: ["scores", -2, "alice"],
          zrem: ["scores", "alice"]
        ],
        sorted_set_writes: true
      )

  Set `sorted_set_range_removals: true` to remove members by range. Neither
  `sorted_set_writes` nor `sorted_set_ranges` enables these commands.
  ZREMRANGEBYRANK takes `[key, start, stop]` with integer indexes, including
  negative ones. ZREMRANGEBYSCORE takes `[key, min, max]` with integer or
  binary bounds (including exclusive and infinite bounds). ZREMRANGEBYLEX
  takes binary bounds and assumes equal scores. The server checks the syntax.

      Rediscl.Query.Pipe.build_ordered(
        [
          zremrangebyrank: ["scores", -1, -1],
          zremrangebyscore: ["scores", "(10", 11],
          zremrangebylex: ["scores", "[alice", "[alice"]
        ],
        sorted_set_range_removals: true
      )

  This only builds commands; it does not send them. When executed, SPOP
  removes and returns random members. If a write reply is lost, do not
  retry automatically: the server may already have applied the write.
  In particular, retrying ZINCRBY can apply the increment twice.
  Range removals delete matching members when executed. Retrying
  ZREMRANGEBYRANK can delete different members because ranks shift.
  """
  @spec build_ordered(keyword(), keyword()) :: [list()]
  def build_ordered(pipes, opts) when is_list(pipes) do
    flags = ordered_flags!(opts)
    expiration = Map.get(flags, :expiration, false)
    list_commands = Map.get(flags, :list_commands, false)
    hash_commands = Map.get(flags, :hash_commands, false)
    cardinality = Map.get(flags, :cardinality, false)
    set_reads = Map.get(flags, :set_reads, false)
    set_writes = Map.get(flags, :set_writes, false)
    sorted_set_reads = Map.get(flags, :sorted_set_reads, false)
    sorted_set_writes = Map.get(flags, :sorted_set_writes, false)
    sorted_set_range_removals = Map.get(flags, :sorted_set_range_removals, false)
    sorted_set_ranges = Map.get(flags, :sorted_set_ranges, false)
    sorted_set_by_score_lex = Map.get(flags, :sorted_set_by_score_lex, false)
    set_sampling_and_scans = Map.get(flags, :set_sampling_and_scans, false)

    if true in Map.values(flags) do
      Enum.map(pipes, fn
        {:scard, key} when cardinality and is_binary(key) ->
          scard(key)

        {:zcard, key} when cardinality and is_binary(key) ->
          zcard(key)

        {cmd, _} when cardinality and cmd in [:scard, :zcard] ->
          raise ArgumentError, "scard and zcard require a binary key"

        {:smembers, key} when set_reads and is_binary(key) ->
          smembers(key)

        {:smembers, _} when set_reads ->
          raise ArgumentError, "smembers requires a binary key"

        {:sismember, [key, member]} when set_reads and is_binary(key) and is_binary(member) ->
          sismember(key, member)

        {:sismember, _} when set_reads ->
          raise ArgumentError, "sismember requires [binary_key, binary_member]"

        {name, [key, values]} when set_writes and name in [:sadd, :srem] and is_binary(key) ->
          members = if is_binary(values), do: [values], else: values

          unless nonempty_binary_list?(members) do
            raise ArgumentError, "sadd and srem require a binary or a non-empty list of binaries"
          end

          case name do
            :sadd -> sadd(key, members)
            :srem -> srem(key, members)
          end

        {name, _} when set_writes and name in [:sadd, :srem] ->
          raise ArgumentError, "sadd and srem require [binary_key, member_or_members]"

        {:spop, key} when set_writes and is_binary(key) ->
          spop(key)

        {:spop, [key, count]}
        when set_writes and is_binary(key) and is_integer(count) and count >= 0 ->
          spop(key, count)

        {:spop, _} when set_writes ->
          raise ArgumentError, "spop requires a binary key or [binary_key, non_negative_integer]"

        {:zrank, [key, member]}
        when sorted_set_reads and is_binary(key) and is_binary(member) ->
          zrank(key, member)

        {:zrevrank, [key, member]}
        when sorted_set_reads and is_binary(key) and is_binary(member) ->
          zrevrank(key, member)

        {:zscore, [key, member]}
        when sorted_set_reads and is_binary(key) and is_binary(member) ->
          zscore(key, member)

        {name, _args} when sorted_set_reads and name in [:zrank, :zrevrank, :zscore] ->
          raise ArgumentError, "sorted set reads require [binary_key, binary_member]"

        {:zadd, [key, score, member]}
        when sorted_set_writes and is_binary(key) and is_integer(score) and is_binary(member) ->
          zadd(key, score, member)

        {:zincrby, [key, increment, member]}
        when sorted_set_writes and is_binary(key) and is_integer(increment) and is_binary(member) ->
          zincrby(key, increment, member)

        {name, _} when sorted_set_writes and name in [:zadd, :zincrby] ->
          raise ArgumentError, "zadd and zincrby require [binary_key, integer, binary_member]"

        {:zrem, [key, member]} when sorted_set_writes and is_binary(key) and is_binary(member) ->
          zrem(key, member)

        {:zrem, _} when sorted_set_writes ->
          raise ArgumentError, "zrem requires [binary_key, binary_member]"

        {name, args}
        when sorted_set_range_removals and
               name in [:zremrangebyrank, :zremrangebyscore, :zremrangebylex] ->
          build_sorted_set_range_removal(name, args)

        {name, args}
        when sorted_set_ranges and name in [:zrange, :zrevrange, :zcount, :zlexcount] ->
          build_sorted_set_range(name, args)

        {name, args}
        when sorted_set_by_score_lex and
               name in [:zrangebyscore, :zrevrangebyscore, :zrangebylex, :zrevrangebylex] ->
          build_sorted_set_by_score_lex(name, args)

        {:srandmember, key} when set_sampling_and_scans and is_binary(key) ->
          srandmember(key)

        {:srandmember, [key, count]}
        when set_sampling_and_scans and is_binary(key) and is_integer(count) ->
          srandmember(key, count)

        {:srandmember, _} when set_sampling_and_scans ->
          raise ArgumentError, "srandmember requires a binary key or [binary_key, integer_count]"

        {name, args} when set_sampling_and_scans and name in [:sscan, :zscan] ->
          build_scan(name, args)

        {name, args} when expiration and name in @expiration_commands ->
          build_expiration(name, args)

        {name, args} when list_commands and name in @list_commands ->
          build_list_command(name, args)

        {name, args} when hash_commands and name in @hash_commands ->
          build_hash_command(name, args)

        command ->
          build_ordered_command(command)
      end)
    else
      build_ordered(pipes)
    end
  end

  # Keep signed durations and timestamps intact: the server decides when a key expires.
  defp build_expiration(:ttl, key) when is_binary(key), do: ttl(key)
  defp build_expiration(:pttl, key) when is_binary(key), do: pttl(key)
  defp build_expiration(:persist, key) when is_binary(key), do: persist(key)

  defp build_expiration(:expire, [key, seconds]) when is_binary(key) and is_integer(seconds),
    do: expire(key, seconds)

  defp build_expiration(:pexpire, [key, milliseconds])
       when is_binary(key) and is_integer(milliseconds),
       do: pexpire(key, milliseconds)

  defp build_expiration(:expireat, [key, seconds]) when is_binary(key) and is_integer(seconds),
    do: expire_at(key, seconds)

  defp build_expiration(:pexpireat, [key, milliseconds])
       when is_binary(key) and is_integer(milliseconds),
       do: pexpire_at(key, milliseconds)

  defp build_expiration(name, _),
    do: raise(ArgumentError, "invalid ordered expiration command: #{name}")

  # A pop without a count has a different reply shape from a pop with count 1.
  defp build_list_command(:llen, key) when is_binary(key), do: llen(key)
  defp build_list_command(:lpop, key) when is_binary(key), do: lpop(key)
  defp build_list_command(:rpop, key) when is_binary(key), do: rpop(key)

  defp build_list_command(:lpop, [key, count])
       when is_binary(key) and is_integer(count) and count >= 0,
       do: lpop(key, count)

  defp build_list_command(:rpop, [key, count])
       when is_binary(key) and is_integer(count) and count >= 0,
       do: rpop(key, count)

  defp build_list_command(:lindex, [key, index]) when is_binary(key) and is_integer(index),
    do: lindex(key, index)

  defp build_list_command(:ltrim, [key, start, stop])
       when is_binary(key) and is_integer(start) and is_integer(stop),
       do: ltrim(key, start, stop)

  defp build_list_command(:linsert, [key, position, pivot, value])
       when is_binary(key) and position in [:before, :after] and
              is_binary(pivot) and is_binary(value),
       do: linsert(key, position, pivot, value)

  defp build_list_command(:lpos, [key, value]) when is_binary(key) and is_binary(value),
    do: lpos(key, value)

  defp build_list_command(name, _),
    do: raise(ArgumentError, "invalid ordered list command: #{name}")

  # Validate raw fields and values here: the direct API accepts more types than this DSL.
  defp build_hash_command(:hgetall, key) when is_binary(key), do: hgetall(key)
  defp build_hash_command(:hlen, key) when is_binary(key), do: hlen(key)
  defp build_hash_command(:hkeys, key) when is_binary(key), do: hkeys(key)
  defp build_hash_command(:hvals, key) when is_binary(key), do: hvals(key)

  defp build_hash_command(:hget, [key, field]) when is_binary(key) and is_binary(field),
    do: hget(key, field)

  defp build_hash_command(:hexists, [key, field]) when is_binary(key) and is_binary(field),
    do: hexists(key, field)

  defp build_hash_command(:hset, [key, field, value])
       when is_binary(key) and is_binary(field) and is_binary(value),
       do: hset(key, field, value)

  defp build_hash_command(:hsetnx, [key, field, value])
       when is_binary(key) and is_binary(field) and is_binary(value),
       do: hsetnx(key, field, value)

  defp build_hash_command(:hdel, [key, field]) when is_binary(key) and is_binary(field),
    do: hdel(key, field)

  defp build_hash_command(name, [key, fields]) when name in [:hmget, :hdel] and is_binary(key) do
    unless nonempty_binary_list?(fields) do
      raise ArgumentError, "#{name} requires a non-empty list of binary fields"
    end

    case name do
      :hmget -> hmget(key, fields)
      :hdel -> hdel(key, fields)
    end
  end

  defp build_hash_command(:hincrby, [key, field, increment])
       when is_binary(key) and is_binary(field) and is_integer(increment),
       do: hincrby(key, field, increment)

  defp build_hash_command(:hincrbyfloat, [key, field, increment])
       when is_binary(key) and is_binary(field) and is_binary(increment),
       do: hincrbyfloat(key, field, increment)

  defp build_hash_command(:hscan, args), do: build_scan(:hscan, args)

  defp build_hash_command(name, _),
    do: raise(ArgumentError, "invalid ordered hash command: #{name}")

  # Reject improper tails before passing fields or members to the API's Enum functions.
  defp nonempty_binary_list?([member]) when is_binary(member), do: true

  defp nonempty_binary_list?([member | rest]) when is_binary(member),
    do: nonempty_binary_list?(rest)

  defp nonempty_binary_list?(_), do: false

  defp build_sorted_set_range_removal(:zremrangebyrank, [key, start, stop])
       when is_binary(key) and is_integer(start) and is_integer(stop),
       do: zremrangebyrank(key, start, stop)

  defp build_sorted_set_range_removal(:zremrangebyscore, [key, min, max])
       when is_binary(key) and (is_integer(min) or is_binary(min)) and
              (is_integer(max) or is_binary(max)),
       do: zremrangebyscore(key, min, max)

  defp build_sorted_set_range_removal(:zremrangebylex, [key, min, max])
       when is_binary(key) and is_binary(min) and is_binary(max),
       do: zremrangebylex(key, min, max)

  defp build_sorted_set_range_removal(_, _),
    do: raise(ArgumentError, "invalid ordered sorted set range removal command")

  defp build_sorted_set_range(:zrange, [key, first, last])
       when is_binary(key) and is_integer(first) and is_integer(last),
       do: zrange(key, first, last)

  defp build_sorted_set_range(:zrevrange, [key, first, last])
       when is_binary(key) and is_integer(first) and is_integer(last),
       do: zrevrange(key, first, last)

  defp build_sorted_set_range(:zcount, [key, min, max])
       when is_binary(key) and (is_integer(min) or is_binary(min)) and
              (is_integer(max) or is_binary(max)),
       do: zcount(key, min, max)

  defp build_sorted_set_range(:zlexcount, [key, min, max])
       when is_binary(key) and is_binary(min) and is_binary(max),
       do: zlexcount(key, min, max)

  defp build_sorted_set_range(_, _),
    do: raise(ArgumentError, "invalid ordered sorted set range command")

  defp build_sorted_set_by_score_lex(:zrangebyscore, [key, min, max])
       when is_binary(key) and (is_integer(min) or is_binary(min)) and
              (is_integer(max) or is_binary(max)),
       do: zrangebyscore(key, min, max)

  defp build_sorted_set_by_score_lex(:zrevrangebyscore, [key, max, min])
       when is_binary(key) and (is_integer(max) or is_binary(max)) and
              (is_integer(min) or is_binary(min)),
       do: zrevrangebyscore(key, max, min)

  defp build_sorted_set_by_score_lex(:zrangebylex, [key, min, max])
       when is_binary(key) and is_binary(min) and is_binary(max),
       do: zrangebylex(key, min, max)

  defp build_sorted_set_by_score_lex(:zrevrangebylex, [key, max, min])
       when is_binary(key) and is_binary(max) and is_binary(min),
       do: zrevrangebylex(key, max, min)

  defp build_sorted_set_by_score_lex(_, _),
    do: raise(ArgumentError, "invalid ordered sorted set range command")

  # Validate one page without normalizing the caller's cursor or option bytes.
  defp build_scan(name, [key, [cursor | options] = values]) when is_binary(key) do
    unless valid_scan_cursor?(cursor) and valid_scan_options?(options, ["MATCH", "COUNT"]) do
      raise ArgumentError, "invalid scan cursor or options"
    end

    case name do
      :hscan -> hscan(key, values)
      :sscan -> sscan(key, values)
      :zscan -> zscan(key, values)
    end
  end

  defp build_scan(:hscan, _),
    do: raise(ArgumentError, "hscan requires [binary_key, [cursor | options]]")

  defp build_scan(_, _),
    do: raise(ArgumentError, "sscan and zscan require [binary_key, [cursor | options]]")

  defp valid_scan_cursor?(cursor) when is_integer(cursor), do: cursor >= 0
  defp valid_scan_cursor?(cursor) when is_binary(cursor), do: Regex.match?(~r/\A[0-9]+\z/, cursor)
  defp valid_scan_cursor?(_), do: false

  defp valid_scan_options?([], _allowed), do: true

  defp valid_scan_options?([name, value | rest], allowed) when is_binary(name) do
    option = String.upcase(name, :ascii)

    option in allowed and valid_scan_value?(option, value) and
      valid_scan_options?(rest, List.delete(allowed, option))
  end

  defp valid_scan_options?(_, _), do: false

  defp valid_scan_value?("MATCH", pattern), do: is_binary(pattern)
  defp valid_scan_value?("COUNT", count), do: is_integer(count) and count > 0

  @ordered_options [
    :cardinality,
    :set_reads,
    :sorted_set_reads,
    :sorted_set_ranges,
    :sorted_set_by_score_lex,
    :set_sampling_and_scans,
    :set_writes,
    :sorted_set_writes,
    :sorted_set_range_removals,
    :expiration,
    :list_commands,
    :hash_commands
  ]

  defp ordered_flags!(opts) do
    unless Keyword.keyword?(opts), do: invalid_ordered_options!(opts)

    Enum.reduce(opts, %{}, fn
      {key, value}, flags
      when key in @ordered_options and is_boolean(value) and not is_map_key(flags, key) ->
        Map.put(flags, key, value)

      {key, _}, _ when key in [:expiration, :list_commands, :hash_commands] ->
        raise ArgumentError, "expected a unique :#{key} boolean option"

      _, _ ->
        cond do
          Keyword.has_key?(opts, :sorted_set_range_removals) ->
            raise ArgumentError,
                  "expected unique :cardinality, :set_reads, :sorted_set_reads, " <>
                    ":sorted_set_ranges, :sorted_set_by_score_lex, :set_sampling_and_scans, " <>
                    ":set_writes, :sorted_set_writes and :sorted_set_range_removals boolean options"

          Keyword.has_key?(opts, :sorted_set_writes) ->
            raise ArgumentError,
                  "expected unique :cardinality, :set_reads, :sorted_set_reads, " <>
                    ":sorted_set_ranges, :sorted_set_by_score_lex, :set_sampling_and_scans, " <>
                    ":set_writes and :sorted_set_writes boolean options"

          Keyword.has_key?(opts, :set_writes) ->
            raise ArgumentError,
                  "expected unique :cardinality, :set_reads, :sorted_set_reads, " <>
                    ":sorted_set_ranges, :sorted_set_by_score_lex, :set_sampling_and_scans and " <>
                    ":set_writes boolean options"

          Keyword.has_key?(opts, :set_sampling_and_scans) ->
            raise ArgumentError,
                  "expected unique :cardinality, :set_reads, :sorted_set_reads, " <>
                    ":sorted_set_ranges, :sorted_set_by_score_lex and " <>
                    ":set_sampling_and_scans boolean options"

          Keyword.has_key?(opts, :sorted_set_by_score_lex) ->
            raise ArgumentError,
                  "expected unique :cardinality, :set_reads, :sorted_set_reads, " <>
                    ":sorted_set_ranges and :sorted_set_by_score_lex boolean options"

          Keyword.has_key?(opts, :sorted_set_ranges) ->
            raise ArgumentError,
                  "expected unique :cardinality, :set_reads, :sorted_set_reads and " <>
                    ":sorted_set_ranges boolean options"

          Keyword.has_key?(opts, :sorted_set_reads) ->
            raise ArgumentError,
                  "expected unique :cardinality, :set_reads and :sorted_set_reads boolean options"

          true ->
            invalid_ordered_options!(opts)
        end
    end)
  end

  defp invalid_ordered_options!(opts) do
    if Keyword.keyword?(opts) and Keyword.has_key?(opts, :set_reads) do
      raise ArgumentError, "expected unique :cardinality and :set_reads boolean options"
    else
      raise ArgumentError, "expected only the :cardinality boolean option"
    end
  end

  @doc """
  Builds a list of commands from a keyword list, or one command vector from
  a `{name, arguments}` tuple. No commands are sent.

  The list form converts entries to a map. Only the last entry for each
  command name survives, and the original order is not guaranteed. Both
  forms use the legacy `:append` behavior of `build/2`. Use `build_ordered/1`
  to keep every entry in order and append the supplied value.

  ## Examples

      Rediscl.Query.Pipe.build(get: "message", get: "message")
      # => [["GET", "message"]]
      Rediscl.Query.Pipe.build({:get, "message"})
      # => ["GET", "message"]
  """
  def build(pipes) when is_list(pipes) do
    Enum.into(pipes, %{})
    |> Enum.map(&build(&1))
  end

  def build({type, expr}) when type in @pipes do
    build(type, expr)
  end

  @doc """
  Builds one command vector from a command name and its arguments.

  For compatibility, `:append` uses the key as both key and value, ignoring
  the supplied value. Use `build_ordered/1` to append the value instead.
  Neither builder executes the command.

  ## Examples

      Rediscl.Query.Pipe.build(:append, ["message", "!"])
      # => ["APPEND", "message", "message"]
      Rediscl.Query.Pipe.build_ordered(append: ["message", "!"])
      # => [["APPEND", "message", "!"]]
  """
  def build(type, expr) when type == :exists and is_binary(expr) do
    exists(expr)
  end

  def build(type, expr) when type == :append and is_list(expr) do
    unless Enum.count(expr) == 2 and Enum.any?(expr, &typeof!(&1)),
      do: raise(ArgumentError, "append given parameters not valid")

    append(Enum.at(expr, 0), Enum.at(expr, 0))
  end

  def build(type, expr) when type == :set and is_list(expr) do
    unless Enum.count(expr) == 2 and Enum.any?(expr, &typeof!(&1)),
      do: raise(ArgumentError, "set given parameters not valid")

    set(Enum.at(expr, 0), Enum.at(expr, 1))
  end

  def build(type, expr) when type == :setex and is_list(expr) do
    unless Enum.count(expr) == 3 and typeof!(Enum.at(expr, 0)) and
             is_integer(Enum.at(expr, 1)) and
             (typeof!(Enum.at(expr, 2)) or is_integer(Enum.at(expr, 2))),
           do: raise(ArgumentError, "setex given parameters not valid")

    set_ex(Enum.at(expr, 0), Enum.at(expr, 1), Enum.at(expr, 2))
  end

  def build(type, expr) when type == :setnx and is_list(expr) do
    unless Enum.count(expr) == 2 and typeof!(Enum.at(expr, 0)) and
             (is_integer(Enum.at(expr, 1)) or typeof!(Enum.at(expr, 1))),
           do: raise(ArgumentError, "setnx given parameters not valid")

    set_nx(Enum.at(expr, 0), Enum.at(expr, 1))
  end

  def build(type, expr) when type == :setrange and is_list(expr) do
    unless Enum.count(expr) == 3 and typeof!(Enum.at(expr, 0)) and
             is_integer(Enum.at(expr, 1)) and typeof!(Enum.at(expr, 2)),
           do: raise(ArgumentError, "setrange given parameters not valid")

    set_range(Enum.at(expr, 0), Enum.at(expr, 1), Enum.at(expr, 2))
  end

  def build(type, expr) when type == :psetex and is_list(expr) do
    unless Enum.count(expr) == 3 and typeof!(Enum.at(expr, 0)) and
             is_integer(Enum.at(expr, 1)) and
             (typeof!(Enum.at(expr, 2)) or is_integer(Enum.at(expr, 2))),
           do: raise(ArgumentError, "psetex given parameters not valid")

    pset_ex(Enum.at(expr, 0), Enum.at(expr, 1), Enum.at(expr, 2))
  end

  def build(type, expr) when type == :get do
    get(expr)
  end

  def build(type, expr) when type == :getrange and is_list(expr) do
    unless Enum.count(expr) == 3 and typeof!(Enum.at(expr, 0)) and
             Enum.any?(expr, &is_integer/1),
           do: raise(ArgumentError, "getrange given parameters not valid")

    get_range(Enum.at(expr, 0), Enum.at(expr, 1), Enum.at(expr, 2))
  end

  def build(type, expr) when type == :getset and is_list(expr) do
    unless Enum.count(expr) == 2 and Enum.any?(expr, &typeof!/1),
      do: raise(ArgumentError, "getset given parameters not valid")

    get_set(Enum.at(expr, 0), Enum.at(expr, 1))
  end

  def build(type, expr) when type == :strlen and is_binary(expr) do
    strlen(expr)
  end

  def build(type, expr) when type == :incr and is_binary(expr) do
    incr(expr)
  end

  def build(type, expr) when type == :incrby and is_list(expr) do
    unless Enum.count(expr) == 2 and typeof!(Enum.at(expr, 0)) and
             is_integer(Enum.at(expr, 1)),
           do: raise(ArgumentError, "incrby given parameters not valid")

    incr_by(Enum.at(expr, 0), Enum.at(expr, 1))
  end

  def build(type, expr) when type == :incrbyfloat and is_list(expr) do
    unless Enum.count(expr) == 2 and Enum.any?(expr, &typeof!/1),
      do: raise(ArgumentError, "incrbyfloat given parameters not valid")

    incr_by_float(Enum.at(expr, 0), Enum.at(expr, 1))
  end

  def build(type, expr) when type == :decr and is_binary(expr) do
    decr(expr)
  end

  def build(type, expr) when type == :decrby and is_list(expr) do
    unless Enum.count(expr) == 2 and typeof!(Enum.at(expr, 0)) and
             is_integer(Enum.at(expr, 1)),
           do: raise(ArgumentError, "decrby given parameters not valid")

    decr_by(Enum.at(expr, 0), Enum.at(expr, 1))
  end

  def build(type, expr) when type == :mset and is_list(expr) do
    unless Enum.count(expr) >= 2 and Enum.any?(expr, &typeof!(&1)),
      do:
        raise(
          ArgumentError,
          "mset given parameters must be greater than 2 " <>
            "or given parameters not valid"
        )

    mset(expr)
  end

  def build(type, expr) when type == :msetnx and is_list(expr) do
    mset_nx(expr)
  end

  def build(type, expr) when type == :mget do
    unless Enum.count(expr) >= 2 and Enum.any?(expr, &typeof!(&1)),
      do:
        raise(
          ArgumentError,
          "mget given parameters must be greater than or equal to 1" <>
            " or given parameters not valid"
        )

    mget(expr)
  end

  def build(type, expr) when type == :del do
    unless Enum.any?(expr, &typeof!(&1)),
      do: raise(ArgumentError, "del given parameters not valid")

    del(expr)
  end

  def build(type, expr) when type == :lpush and is_list(expr) do
    unless Enum.count(expr) == 2 and typeof!(Enum.at(expr, 0)) and
             is_list(Enum.at(expr, 1)) and
             Enum.any?(Enum.at(expr, 1), &typeof!(&1)),
           do:
             raise(
               ArgumentError,
               "lpush given parameters must be greater than 2 or " <>
                 "values not list or values not valid type"
             )

    lpush(Enum.at(expr, 0), Enum.at(expr, 1))
  end

  def build(type, expr) when type == :rpush and is_list(expr) do
    unless Enum.count(expr) == 2 and typeof!(Enum.at(expr, 0)) and
             is_list(Enum.at(expr, 1)) and
             Enum.any?(Enum.at(expr, 1), &typeof!(&1)),
           do:
             raise(
               ArgumentError,
               "rpush given parameters must be greater than 2 or " <>
                 "values not list or values not valid type"
             )

    rpush(Enum.at(expr, 0), Enum.at(expr, 1))
  end

  def build(type, expr) when type == :lset do
    unless Enum.count(expr) === 3 and typeof!(Enum.at(expr, 0)) and
             is_integer(Enum.at(expr, 1)) and typeof!(Enum.at(expr, 2)),
           do:
             raise(
               ArgumentError,
               "lset given parameters count equal to 3 or " <>
                 "values not valid type"
             )

    lset(Enum.at(expr, 0), Enum.at(expr, 1), Enum.at(expr, 2))
  end

  def build(type, expr) when type == :lrange do
    unless Enum.count(expr) == 3 and typeof!(Enum.at(expr, 0)) and
             is_integer(Enum.at(expr, 1)) and is_integer(String.to_integer(Enum.at(expr, 2))),
           do:
             raise(
               ArgumentError,
               "lrange given parameters count equal to 3 or " <>
                 " values not valid type"
             )

    lrange(Enum.at(expr, 0), Enum.at(expr, 1), Enum.at(expr, 2))
  end

  def build(type, expr) when type == :lrem do
    unless Enum.count(expr) == 3 and typeof!(Enum.at(expr, 0)) and
             is_integer(Enum.at(expr, 1)) and typeof!(Enum.at(expr, 2)),
           do:
             raise(
               ArgumentError,
               "lrem given parameters count equal to or " <>
                 "values not valid type"
             )

    lrem(Enum.at(expr, 0), Enum.at(expr, 1), Enum.at(expr, 2))
  end

  defp build_ordered_command({:append, [key, value]})
       when is_binary(key) and (is_binary(value) or is_integer(value)) do
    append(key, value)
  end

  defp build_ordered_command({:append, _args}) do
    raise ArgumentError, "append given parameters not valid"
  end

  defp build_ordered_command(command), do: build(command)

  @doc false
  defp typeof!(v) do
    Rediscl.Typeable.typeof(v) == "string"
  end
end
