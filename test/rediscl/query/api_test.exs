defmodule Rediscl.Query.ApiTest do
  use ExUnit.Case, [async: true]
  doctest Rediscl

  alias Rediscl.Query.Api

  test "builds expiration vectors with raw and JSON keys" do
    raw = <<"expiration", 0, 255>>
    map = %{"id" => "expiration"}
    compact = Jason.encode!(map)
    pretty = Jason.encode!(map, pretty: true)

    for {name, command, args} <- [
          {:ttl, "TTL", []},
          {:pttl, "PTTL", []},
          {:persist, "PERSIST", []},
          {:expire, "EXPIRE", [300]},
          {:pexpire, "PEXPIRE", [180_123]},
          {:expire_at, "EXPIREAT", [1_900_000_000]},
          {:pexpire_at, "PEXPIREAT", [1_900_000_000_321]}
        ] do
      assert apply(Api, name, [raw | args]) == [command, raw | args]
      assert apply(Api, name, [raw | args] ++ [[jsonable: true]]) == [command, raw | args]

      assert apply(Api, name, [map | args]) == [command, map | args]
      assert apply(Api, name, [map | args] ++ [[encode_key: true]]) == [command, map | args]

      assert apply(Api, name, [map | args] ++ [[jsonable: true]]) ==
               [command, compact | args]

      assert apply(Api, name, [map | args] ++ [[jsonable: true, json_opts: [pretty: true]]]) ==
               [command, pretty | args]
    end
  end

  test "rejects non-integer expiration arguments" do
    for name <- [:expire, :pexpire, :expire_at, :pexpire_at],
        duration <- [1.5, "1", nil] do
      assert_raise FunctionClauseError, fn ->
        apply(Api, name, ["expiration", duration])
      end
    end
  end

  test "command/2 keys is list" do
    assert ["EXPIRE", "key:1", 16_000] == Api.command("EXPIRE", ["key:1", 16_000])
  end

  test "command/2 keys is list with jsonable" do
    assert [
             "EXPIRE",
             Jason.encode!(%{
               key: 1
             }),
             16_000
           ] == Api.command("EXPIRE", [%{key: 1}, 16_000], [{:jsonable, true}])
  end

  test "builds SETEX, PSETEX, and SETNX command vectors" do
    assert Api.set_ex("key", 60, "value", []) == ["SETEX", "key", 60, "value"]
    assert Api.pset_ex("key", 120_000, "value", []) == ["PSETEX", "key", 120_000, "value"]
    assert Api.set_nx("key", "value", []) == ["SETNX", "key", "value"]
  end

  test "encodes map values with jsonable and map keys only when both options are enabled" do
    key = %{"id" => "synthetic"}
    value = %{"payload" => "value"}
    json_key = Jason.encode!(key)
    json_value = Jason.encode!(value)

    for {opts, expected_key, expected_value} <- [
          {[], key, value},
          {[encode_key: true], key, value},
          {[jsonable: true], key, json_value},
          {[jsonable: true, encode_key: true], json_key, json_value}
        ] do
      assert Api.set_ex(key, 60, value, opts) == ["SETEX", expected_key, 60, expected_value]

      assert Api.pset_ex(key, 120_000, value, opts) ==
               ["PSETEX", expected_key, 120_000, expected_value]

      assert Api.set_nx(key, value, opts) == ["SETNX", expected_key, expected_value]
    end
  end

  test "set/2" do
    assert ["SET", "key:1", "1"] == Api.set("key:1", "1")
  end

  test "set/2 with jsonable" do
    assert [
             "SET",
             Jason.encode!(%{
               key: 1
             }),
             "1"
           ] == Api.set(%{key: 1}, "1", [{:jsonable, true}, {:encode_key, true}])
  end

  test "get/2" do
    assert ["GET", "key:1"] == Api.get("key:1")
  end

  test "get/2 with jsonable" do
    assert [
             "GET",
             Jason.encode!(%{
               key: 1
             })
           ] == Api.get(%{key: 1}, [{:jsonable, true}])
  end

  test "JSON key options leave map arguments raw without jsonable" do
    key = %{"id" => 1}
    value = %{"count" => 2}

    for opts <- [[], [encode_key: true]] do
      assert Api.set(key, value, opts) == ["SET", key, value]
      assert Api.get(key, opts) == ["GET", key]
      assert Api.exists(key, opts) == ["EXISTS", key]
    end
  end

  test "jsonable alone encodes map keys for GET and EXISTS, but not for SET" do
    key = %{"id" => 1}
    opts = [jsonable: true]

    assert Api.set(key, %{"count" => 2}, opts) == ["SET", key, ~s({"count":2})]
    assert Api.get(key, opts) == ["GET", ~s({"id":1})]
    assert Api.exists(key, opts) == ["EXISTS", ~s({"id":1})]
  end

  test "encode_key controls SET but not GET or EXISTS with jsonable" do
    key = %{"id" => 1}
    json_key = ~s({"id":1})
    value = %{"count" => 2}
    json_value = ~s({"count":2})

    for {encode_key, set_key} <- [{false, key}, {true, json_key}] do
      opts = [jsonable: true, encode_key: encode_key]

      assert Api.set(key, value, opts) == ["SET", set_key, json_value]
      assert Api.get(key, opts) == ["GET", json_key]
      assert Api.exists(key, opts) == ["EXISTS", json_key]
    end
  end

  test "JSON key options preserve raw binary bytes" do
    key = <<255, 0, 128>>
    opts = [jsonable: true, encode_key: true]

    assert Api.set(key, "value", opts) == ["SET", key, "value"]
    assert Api.get(key, opts) == ["GET", key]
    assert Api.exists(key, opts) == ["EXISTS", key]
  end

  test "INCR and DECR encode map keys with jsonable alone" do
    key = %{"counter" => "api-unit-step"}
    encoded = Jason.encode!(key)

    assert Api.incr(key, jsonable: true) == ["INCR", encoded]
    assert Api.decr(key, jsonable: true) == ["DECR", encoded]

    for opts <- [[], [encode_key: true]] do
      assert Api.incr(key, opts) == ["INCR", key]
      assert Api.decr(key, opts) == ["DECR", key]
    end
  end

  test "INCRBY and DECRBY require both options to encode map keys" do
    key = %{"counter" => "api-signed-step"}
    encoded = Jason.encode!(key)
    opts = [jsonable: true, encode_key: true]

    assert Api.incr_by(key, -3, opts) == ["INCRBY", encoded, -3]
    assert Api.decr_by(key, -3, opts) == ["DECRBY", encoded, -3]

    for opts <- [[], [jsonable: true], [encode_key: true]] do
      assert Api.incr_by(key, -3, opts) == ["INCRBY", key, -3]
      assert Api.decr_by(key, -3, opts) == ["DECRBY", key, -3]
    end
  end

  test "incr_by_float preserves the binary key and decimal step" do
    owned = "incr-by-float:raw-key"
    step = "1.500"

    assert Api.incr_by_float(owned, step, []) == ["INCRBYFLOAT", owned, step]

    assert Api.incr_by_float(owned, step, jsonable: true, encode_key: true) ==
             ["INCRBYFLOAT", owned, step]
  end

  test "incr_by_float encodes a map key only when both options are enabled" do
    owned = %{"kind" => "incr-by-float"}
    raw = ["INCRBYFLOAT", owned, "-0.250"]

    assert Api.incr_by_float(owned, "-0.250", []) == raw
    assert Api.incr_by_float(owned, "-0.250", jsonable: true) == raw
    assert Api.incr_by_float(owned, "-0.250", encode_key: true) == raw

    assert Api.incr_by_float(owned, "-0.250", jsonable: true, encode_key: true) ==
             ["INCRBYFLOAT", Jason.encode!(owned), "-0.250"]
  end

  test "mset/1" do
    assert ["MSET", "key:1", "value1", "key:2", "value2"] ==
             Api.mset(["key:1", "value1", "key:2", "value2"])
  end

  test "mset/1 with jsonable" do
    assert [
             "MSET",
             Jason.encode!(%{key: 1}),
             "value1",
             Jason.encode!(%{key: 2}),
             Jason.encode!(%{value: 2})
           ] ==
             Api.mset([%{key: 1}, "value1", %{key: 2}, %{value: 2}], [{:jsonable, true}])
  end

  test "MSETNX with jsonable encodes maps and preserves binary bytes" do
    map_key = %{"key" => "json"}
    map_value = %{"value" => "encoded"}
    binary_key = <<0, 255, 13, 10>>
    binary_value = <<255, 0, 10, 13>>

    assert Api.mset_nx([map_key, map_value, binary_key, binary_value], jsonable: true) ==
             ["MSETNX", Jason.encode!(map_key), Jason.encode!(map_value), binary_key, binary_value]
  end

  test "MSET leaves maps unchanged with encode_key alone" do
    pairs = [%{"key" => "raw"}, %{"value" => "unchanged"}]

    assert Api.mset(pairs, encode_key: true) == ["MSET" | pairs]
  end

  test "mget/1" do
    assert ["MGET", "key:1", "key:2"] == Api.mget(["key:1", "key:2"])
  end

  test "mget/1 with jsonable" do
    assert ["MGET", Jason.encode!(%{key: 1}), "key:2"] ==
             Api.mget([%{key: 1}, "key:2"], [{:jsonable, true}])
  end

  test "del/1" do
    assert ["DEL", "key:1", "key:2"] == Api.del(["key:1", "key:2"])
  end

  test "del/1 with jsonable" do
    assert ["DEL", "key:1", Jason.encode!(%{key: 2})] ==
             Api.del(["key:1", %{key: 2}], [{:jsonable, true}])
  end

  test "builds list command vectors in Redis argument order" do
    key = "list"
    assert Api.llen(key) == ["LLEN", key]
    assert Api.lindex(key, -2) == ["LINDEX", key, -2]
    assert Api.lpop(key) == ["LPOP", key]
    assert Api.rpop(key) == ["RPOP", key]
    assert Api.lpop(key, 2) == ["LPOP", key, 2]
    assert Api.rpop(key, 0) == ["RPOP", key, 0]
    assert Api.ltrim(key, 1, -2) == ["LTRIM", key, 1, -2]
    assert Api.linsert(key, :before, "p", "v") == ["LINSERT", key, "BEFORE", "p", "v"]
    assert Api.linsert(key, :after, "p", "v") == ["LINSERT", key, "AFTER", "p", "v"]
    assert Api.lpos(key, "v") == ["LPOS", key, "v"]
  end

  test "encodes list maps without changing binary arguments" do
    key = %{"id" => "list"}
    pivot = %{"pivot" => 1}
    member = %{"member" => 2}
    raw = <<"raw", 0, 255>>
    opts = [jsonable: true, encode_key: true]
    encoded_key = Jason.encode!(key)

    assert Api.lpop(key, nil, opts) == ["LPOP", encoded_key]
    assert Api.rpop(key, 2, opts) == ["RPOP", encoded_key, 2]

    assert Api.linsert(key, :after, pivot, member, opts) ==
             ["LINSERT", encoded_key, "AFTER", Jason.encode!(pivot), Jason.encode!(member)]

    assert Api.lpos(raw, member, jsonable: true) == ["LPOS", raw, Jason.encode!(member)]
    assert Api.linsert(raw, :before, raw, raw, opts) == ["LINSERT", raw, "BEFORE", raw, raw]
  end

  test "requires both JSON flags for map list keys" do
    for opts <- [[], [jsonable: true], [encode_key: true]] do
      assert_raise ArgumentError, "map list keys require jsonable: true and encode_key: true", fn ->
        Api.llen(%{"id" => "list"}, opts)
      end
    end
  end

  test "requires jsonable for map list members" do
    for opts <- [[], [encode_key: true]] do
      assert_raise ArgumentError, "map list members require jsonable: true", fn ->
        Api.lpos("list", %{"member" => 1}, opts)
      end
    end
  end

  test "lpush/2" do
    assert ["LPUSH", "key:1", "1", "2", "3"] ==
             Api.lpush("key:1", ["1", "2", "3"])
  end

  test "lpush/2 with jsonable" do
    assert ["LPUSH", Jason.encode!(%{key: 1}), "1", "2", "3"] ==
             Api.lpush(%{key: 1}, ["1", "2", "3"], [{:jsonable, true}, {:encode_key, true}])
  end

  test "rpush/2" do
    assert ["RPUSH", "key:1", "1", "2", "3"] ==
             Api.rpush("key:1", ["1", "2", "3"])
  end

  test "rpush/2 with jsonable" do
    assert ["RPUSH", Jason.encode!(%{key: 1}), "1", "2", "3"] ==
             Api.rpush(%{key: 1}, ["1", "2", "3"], [{:jsonable, true}, {:encode_key, true}])
  end

  test "lset/3" do
    assert ["LSET", "key:1", 0, "1"] == Api.lset("key:1", 0, "1")
  end

  test "lset/3 with jsonable" do
    assert ["LSET", Jason.encode!(%{key: 1}), 0, Jason.encode!(%{value: 1})] ==
             Api.lset(%{key: 1}, 0, %{value: 1}, [{:jsonable, true}, {:encode_key, true}])
  end

  test "lrange/3" do
    assert ["LRANGE", "key:1", 0, "-1"] == Api.lrange("key:1", 0, "-1")
  end

  test "lrange/3 with jsonable" do
    assert ["LRANGE", Jason.encode!(%{key: 1}), 0, "-1"] ==
             Api.lrange(%{key: 1}, 0, "-1", [{:jsonable, true}, {:encode_key, true}])
  end

  test "list command vectors encode map keys only with both JSON options" do
    key = %{"id" => 1}
    json_key = ~s({"id":1})

    for {opts, expected_key} <- [
          {[], key},
          {[encode_key: true], key},
          {[jsonable: true], key},
          {[jsonable: true, encode_key: false], key},
          {[jsonable: true, encode_key: true], json_key}
        ] do
      assert Api.lpush(key, ["value"], opts) == ["LPUSH", expected_key, "value"]
      assert Api.rpush(key, ["value"], opts) == ["RPUSH", expected_key, "value"]
      assert Api.lrange(key, 1, -2, opts) == ["LRANGE", expected_key, 1, -2]
    end
  end

  test "list push vectors encode map elements independently of encode_key" do
    key = "list:elements"
    item = %{"item" => "alpha"}
    json_item = ~s({"item":"alpha"})
    raw_item = <<128, 0, 254>>

    for {opts, expected_item} <- [
          {[], item},
          {[encode_key: true], item},
          {[jsonable: true], json_item},
          {[jsonable: true, encode_key: false], json_item},
          {[jsonable: true, encode_key: true], json_item}
        ] do
      items = [item, raw_item, item]
      assert Api.lpush(key, items, opts) == ["LPUSH", key, expected_item, raw_item, expected_item]
      assert Api.rpush(key, items, opts) == ["RPUSH", key, expected_item, raw_item, expected_item]
    end
  end

  test "list command vectors preserve raw binary key and element bytes with both JSON options" do
    key = <<255, 0, 128>>
    item = <<128, 0, 254>>
    opts = [jsonable: true, encode_key: true]

    assert Api.lpush(key, [item], opts) == ["LPUSH", key, item]
    assert Api.rpush(key, [item], opts) == ["RPUSH", key, item]
    assert Api.lrange(key, 0, -1, opts) == ["LRANGE", key, 0, -1]
  end

  test "lrem/3" do
    assert ["LREM", "key:1", 1, "1"] == Api.lrem("key:1", 1, "1")
  end

  test "lset and lrem encode map keys only with both JSON options" do
    key = %{"id" => 1}
    json_key = ~s({"id":1})

    for {opts, expected_key} <- [
          {[], key},
          {[encode_key: true], key},
          {[jsonable: true], key},
          {[jsonable: true, encode_key: false], key},
          {[jsonable: true, encode_key: true], json_key}
        ] do
      assert Api.lset(key, -2, "value", opts) == ["LSET", expected_key, -2, "value"]
      assert Api.lrem(key, 2, "value", opts) == ["LREM", expected_key, 2, "value"]
    end
  end

  test "lset and lrem encode map elements independently of encode_key" do
    key = "list:elements"
    item = %{"item" => "alpha"}
    json_item = ~s({"item":"alpha"})

    for {opts, expected_item} <- [
          {[], item},
          {[encode_key: true], item},
          {[jsonable: true], json_item},
          {[jsonable: true, encode_key: false], json_item},
          {[jsonable: true, encode_key: true], json_item}
        ] do
      assert Api.lset(key, 2, item, opts) == ["LSET", key, 2, expected_item]
      assert Api.lrem(key, -2, item, opts) == ["LREM", key, -2, expected_item]
    end
  end

  test "lset and lrem preserve raw binary keys and elements" do
    key = <<255, 0, 128>>
    item = <<128, 0, 254>>

    for opts <- [[], [jsonable: true, encode_key: true]] do
      assert Api.lset(key, -1, item, opts) == ["LSET", key, -1, item]
      assert Api.lrem(key, 0, item, opts) == ["LREM", key, 0, item]
    end
  end

  test "builds hash command vectors in Redis argument order" do
    key = "hash"
    assert Api.hset(key, "a", "v") == ["HSET", key, "a", "v"]
    assert Api.hget(key, "a") == ["HGET", key, "a"]
    assert Api.hmget(key, ["b", "a", "b"]) == ["HMGET", key, "b", "a", "b"]
    assert Api.hgetall(key) == ["HGETALL", key]
    assert Api.hdel(key, "a") == ["HDEL", key, "a"]
    assert Api.hdel(key, ["b", "a"]) == ["HDEL", key, "b", "a"]
    assert Api.hexists(key, "a") == ["HEXISTS", key, "a"]
    assert Api.hlen(key) == ["HLEN", key]
    assert Api.hkeys(key) == ["HKEYS", key]
    assert Api.hvals(key) == ["HVALS", key]
    assert Api.hincrby(key, "a", -3) == ["HINCRBY", key, "a", -3]
    assert Api.hincrbyfloat(key, "a", "-0.25") == ["HINCRBYFLOAT", key, "a", "-0.25"]
    assert Api.hsetnx(key, "a", "v") == ["HSETNX", key, "a", "v"]
    assert Api.hscan(key, ["0"]) == ["HSCAN", key, "0"]

    assert Api.hscan(key, ["17", "MATCH", "a:*", "COUNT", "16"]) ==
             ["HSCAN", key, "17", "MATCH", "a:*", "COUNT", "16"]
  end

  test "encodes hash maps without changing binary arguments" do
    key = %{"id" => "hash"}
    field = %{"field" => 1}
    value = %{"value" => 2}
    raw = <<"raw", 0, 255>>
    opts = [jsonable: true, encode_key: true]
    encoded_key = Jason.encode!(key)
    encoded_field = Jason.encode!(field)

    assert Api.hset(key, field, value, opts) ==
             ["HSET", encoded_key, encoded_field, Jason.encode!(value)]

    assert Api.hmget(key, [field, raw, field], opts) ==
             ["HMGET", encoded_key, encoded_field, raw, encoded_field]

    assert Api.hdel(key, [raw, field], opts) == ["HDEL", encoded_key, raw, encoded_field]
    assert Api.hsetnx(raw, field, raw, jsonable: true) == ["HSETNX", raw, encoded_field, raw]
    assert Api.hset(raw, raw, raw, opts) == ["HSET", raw, raw, raw]
  end

  test "requires both JSON flags for map hash keys" do
    for opts <- [[], [jsonable: true], [encode_key: true]] do
      assert_raise ArgumentError, "map hash keys require jsonable: true and encode_key: true", fn ->
        Api.hlen(%{"id" => "hash"}, opts)
      end
    end
  end

  test "requires jsonable for map hash fields and values" do
    message = "map hash fields and values require jsonable: true"

    for opts <- [[], [encode_key: true]] do
      assert_raise ArgumentError, message, fn ->
        Api.hget("hash", %{"field" => 1}, opts)
      end

      assert_raise ArgumentError, message, fn ->
        Api.hset("hash", "field", %{"value" => 1}, opts)
      end
    end
  end

  test "rejects non-binary and non-integer arguments after the HSCAN cursor" do
    for invalid <- [:invalid, 1.5, %{}] do
      assert_raise ArgumentError, "HSCAN arguments must be binaries or integers", fn ->
        Api.hscan("hash", ["0", "MATCH", "*", "COUNT", invalid])
      end
    end
  end

  test "rejects empty field lists for HMGET and HDEL" do
    # A dynamic call keeps the compiler from checking the invalid argument.
    for command <- [:hmget, :hdel] do
      assert_raise FunctionClauseError, fn -> apply(Api, command, ["hash", []]) end
    end
  end

  test "sadd/2" do
    assert ["SADD", "key:1", "1", "2"] == Api.sadd("key:1", ["1", "2"])
  end

  test "scard/1" do
    assert ["SCARD", "key:1"] == Api.scard("key:1")
  end

  test "set command vectors leave map keys raw without jsonable" do
    key = %{"id" => 1}
    members = ["alpha", "beta"]

    for opts <- [[], [encode_key: true]] do
      assert Api.sadd(key, members, opts) == ["SADD", key, "alpha", "beta"]
      assert Api.smembers(key, opts) == ["SMEMBERS", key]
      assert Api.scard(key, opts) == ["SCARD", key]
    end
  end

  test "jsonable encodes map keys for SMEMBERS and SCARD without encode_key" do
    key = %{"id" => 1}
    json_key = ~s({"id":1})
    members = ["alpha", "beta"]

    for opts <- [[jsonable: true], [jsonable: true, encode_key: false]] do
      assert Api.sadd(key, members, opts) == ["SADD", key, "alpha", "beta"]
      assert Api.smembers(key, opts) == ["SMEMBERS", json_key]
      assert Api.scard(key, opts) == ["SCARD", json_key]
    end
  end

  test "both JSON key options encode map keys for SADD, SMEMBERS and SCARD" do
    key = %{"id" => 1}
    json_key = ~s({"id":1})
    opts = [jsonable: true, encode_key: true]

    assert Api.sadd(key, ["alpha", "beta"], opts) == ["SADD", json_key, "alpha", "beta"]
    assert Api.smembers(key, opts) == ["SMEMBERS", json_key]
    assert Api.scard(key, opts) == ["SCARD", json_key]
  end

  test "set command vectors preserve raw binary key bytes with both JSON key options" do
    key = <<255, 0, 128>>
    opts = [jsonable: true, encode_key: true]

    assert Api.sadd(key, ["alpha", "beta"], opts) == ["SADD", key, "alpha", "beta"]
    assert Api.smembers(key, opts) == ["SMEMBERS", key]
    assert Api.scard(key, opts) == ["SCARD", key]
  end

  test "sdiff/1" do
    assert ["SDIFF", "key:1", "key:2"] == Api.sdiff(["key:1", "key:2"])
  end

  test "sdiffstore/2" do
    assert ["SDIFFSTORE", "key:3", "key:1", "key:2"] ==
             Api.sdiffstore("key:3", ["key:1", "key:2"])
  end

  test "sinter/1" do
    assert ["SINTER", "key:1", "key:2"] == Api.sinter(["key:1", "key:2"])
  end

  test "sinterstore/2" do
    assert ["SINTERSTORE", "key:3", "key:1", "key:2"] ==
             Api.sinterstore("key:3", ["key:1", "key:2"])
  end

  test "sismember/2" do
    assert ["SISMEMBER", "key:1", "value"] == Api.sismember("key:1", "value")
  end

  test "smembers/1" do
    assert ["SMEMBERS", "key:1"] == Api.smembers("key:1")
  end

  test "smove/3" do
    assert ["SMOVE", "key:1", "key:2", "value"] ==
             Api.smove("key:1", "key:2", "value")
  end

  test "spop/2" do
    assert ["SPOP", "key:1", -5] == Api.spop("key:1", -5)
  end

  test "spop/1" do
    assert ["SPOP", "key:1"] == Api.spop("key:1")
  end

  test "srandmember/2" do
    assert ["SRANDMEMBER", "key:1", 3] == Api.srandmember("key:1", 3)
  end

  test "srandmember/1" do
    assert ["SRANDMEMBER", "key:1"] == Api.srandmember("key:1")
  end

  test "srem/2" do
    assert ["SREM", "key:1", "value"] == Api.srem("key:1", ["value"])
  end

  test "srem/2 with key and values" do
    assert ["SREM", "key:1", "value", "value2"] ==
             Api.srem("key:1", ["value", "value2"])
  end

  test "sscan/2" do
    assert ["SSCAN", "key:1", 0, "match", "a*"] ==
             Api.sscan("key:1", [0, "match", "a*"])
  end

  test "sunion/1" do
    assert ["SUNION", "key:1", "key:3"] ==
             Api.sunion(["key:1", "key:3"])
  end

  test "sunionstore/2" do
    assert ["SUNIONSTORE", "key:4", "key:1", "key:3"] ==
             Api.sunionstore("key:4", ["key:1", "key:3"])
  end

  test "zadd/3" do
    assert ["ZADD", "key:1", 1, "value1"] ==
             Api.zadd("key:1", 1, "value1")
  end

  test "zcard/1" do
    assert ["ZCARD", "key:1"] ==
             Api.zcard("key:1")
  end

  test "sorted set vectors keep map keys and members raw without jsonable" do
    key = %{"id" => 1}
    member = %{"member" => "alpha"}

    for opts <- [[], [encode_key: true]] do
      assert Api.zadd(key, 4, member, opts) == ["ZADD", key, 4, member]
      assert Api.zrange(key, 0, -1, opts) == ["ZRANGE", key, 0, -1]
      assert Api.zscore(key, member, opts) == ["ZSCORE", key, member]
      assert Api.zcard(key, opts) == ["ZCARD", key]
    end
  end

  test "jsonable alone encodes sorted set map members but not map keys" do
    key = %{"id" => 1}
    member = %{"member" => "alpha"}
    json_member = ~s({"member":"alpha"})

    for opts <- [[jsonable: true], [jsonable: true, encode_key: false]] do
      assert Api.zadd(key, 4, member, opts) == ["ZADD", key, 4, json_member]
      assert Api.zrange(key, 0, -1, opts) == ["ZRANGE", key, 0, -1]
      assert Api.zscore(key, member, opts) == ["ZSCORE", key, json_member]
      assert Api.zcard(key, opts) == ["ZCARD", key]
    end
  end

  test "both JSON key options encode sorted set map keys and members" do
    key = %{"id" => 1}
    member = %{"member" => "alpha"}
    json_key = ~s({"id":1})
    json_member = ~s({"member":"alpha"})
    opts = [jsonable: true, encode_key: true]

    assert Api.zadd(key, 4, member, opts) == ["ZADD", json_key, 4, json_member]
    assert Api.zrange(key, 0, -1, opts) == ["ZRANGE", json_key, 0, -1]
    assert Api.zscore(key, member, opts) == ["ZSCORE", json_key, json_member]
    assert Api.zcard(key, opts) == ["ZCARD", json_key]
  end

  test "sorted set vectors preserve raw binary key and member bytes with both JSON options" do
    key = <<255, 0, 128>>
    member = <<128, 0, 254>>
    opts = [jsonable: true, encode_key: true]

    assert Api.zadd(key, 4, member, opts) == ["ZADD", key, 4, member]
    assert Api.zrange(key, 0, -1, opts) == ["ZRANGE", key, 0, -1]
    assert Api.zscore(key, member, opts) == ["ZSCORE", key, member]
    assert Api.zcard(key, opts) == ["ZCARD", key]
  end

  test "zcount/3" do
    assert ["ZCOUNT", "key:1", 1, 2] ==
             Api.zcount("key:1", 1, 2)
  end

  test "zincrby/3" do
    assert ["ZINCRBY", "key:1", 5, "value1"] ==
             Api.zincrby("key:1", 5, "value1")
  end

  test "zinter/1" do
    assert ["ZINTER", 2, "key:1", "key:2"] == Api.zinter(["key:1", "key:2"])
  end

  test "zinterstore/2" do
    assert ["ZINTERSTORE", "key:3", 2, "key:1", "key:2"] ==
             Api.zinterstore("key:3", ["key:1", "key:2"])
  end

  test "zlexcount/3" do
    assert ["ZLEXCOUNT", "key:1", "-", "+"] ==
             Api.zlexcount("key:1", "-", "+")
  end

  test "zrange/3" do
    assert ["ZRANGE", "key:1", 0, -1] ==
             Api.zrange("key:1", 0, -1)
  end

  test "zrangebylex/3" do
    assert ["ZRANGEBYLEX", "key:1", "-", "+"] ==
             Api.zrangebylex("key:1", "-", "+")
  end

  test "zrangebyscore/3" do
    assert ["ZRANGEBYSCORE", "key:1", 0, 1] ==
             Api.zrangebyscore("key:1", 0, 1)
  end

  test "zrank/3" do
    assert ["ZRANK", "key:1", "value"] ==
             Api.zrank("key:1", "value")
  end

  test "zrem/3" do
    assert ["ZREM", "key:1", "value"] ==
             Api.zrem("key:1", "value")
  end

  test "zremrangebylex/3" do
    assert ["ZREMRANGEBYLEX", "key:1", "-", "+"] ==
             Api.zremrangebylex("key:1", "-", "+")
  end

  test "zremrangebyrank/3" do
    assert ["ZREMRANGEBYRANK", "key:1", 0, 1] ==
             Api.zremrangebyrank("key:1", 0, 1)
  end

  test "zremrangebyscore/3" do
    assert ["ZREMRANGEBYSCORE", "key:1", 0, 1] ==
             Api.zremrangebyscore("key:1", 0, 1)
  end

  test "zrevrange/3" do
    assert ["ZREVRANGE", "key:1", 0, -1] ==
             Api.zrevrange("key:1", 0, -1)
  end

  test "zrevrangebylex/3" do
    assert ["ZREVRANGEBYLEX", "key:1", "-", "+"] ==
             Api.zrevrangebylex("key:1", "-", "+")
  end

  test "zrevrangebyscore/3" do
    assert ["ZREVRANGEBYSCORE", "key:1", 0, 1] ==
             Api.zrevrangebyscore("key:1", 0, 1)
  end

  test "zrevrank/3" do
    assert ["ZREVRANK", "key:1", "value"] ==
             Api.zrevrank("key:1", "value")
  end

  test "zscore/3" do
    assert ["ZSCORE", "key:1", "value"] ==
             Api.zscore("key:1", "value")
  end

  test "zunion/1" do
    assert ["ZUNION", 2, "key:1", "key:2"] == Api.zunion(["key:1", "key:2"])
  end

  test "zunionstore/2" do
    assert ["ZUNIONSTORE", "key:3", 2, "key:1", "key:2"] ==
             Api.zunionstore("key:3", ["key:1", "key:2"])
  end

  test "zscan/2" do
    assert ["ZSCAN", "key:1", 0, "match", "a*"] ==
             Api.zscan("key:1", [0, "match", "a*"])
  end
end
