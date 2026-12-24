# Rediscl — Elixir Client for Valkey and Redis

Rediscl provides connection pooling and pipelining for standalone Valkey and Redis servers.

[![Codacy Badge](https://app.codacy.com/project/badge/Grade/e9745bb88358444c9ffc1d11d0340edf)](https://app.codacy.com/gh/akdilsiz/elixir-rediscl/dashboard?utm_source=gh&utm_medium=referral&utm_content=&utm_campaign=Badge_grade)
[![CircleCI](https://circleci.com/gh/akdilsiz/elixir-rediscl/tree/master.svg?style=svg)](https://circleci.com/gh/akdilsiz/elixir-rediscl/tree/master)
[![Coverage Status](https://coveralls.io/repos/github/akdilsiz/elixir-rediscl/badge.svg)](https://coveralls.io/github/akdilsiz/elixir-rediscl)
[![Hex.pm](https://img.shields.io/hexpm/v/rediscl.svg)](https://hex.pm/packages/rediscl)
[![Hex.pm](https://img.shields.io/hexpm/dt/rediscl.svg)](https://hex.pm/packages/rediscl)

## Features
- Connection pool with fixed and overflow workers
- Functions for strings, lists, hashes, sets, sorted sets and expiration, and
  `command/2` for other commands
- Ordered pipelines with a result for each command
- JSON encoding and decoding
- Deadlines for single calls, and calls that do not wait for a busy pool
- Built-in RESP2 driver without a client dependency

## Direction: Valkey

[Valkey](https://valkey.io) is the primary development target. The package is
still named `rediscl`, and the client connects to one standalone Valkey or Redis
endpoint. It does not route commands across a cluster.

Omit `:database` to use DB 0, or set an integer such as `database: 15` to use a
different logical database. Omitting the option is not the same as passing `nil`
or an empty string.

### Tested standalone versions

| Server | Erlang/OTP majors covered by CI |
| --- | --- |
| Valkey 8.1.6 and Redis 7.4.9 | 22, 23, 24, 25, 26, 27, 28, 29 |
| Valkey 9.0.3 and Redis 8.8.0 | 29 |

The [CircleCI matrix](.circleci/config.yml) uses a pinned Elixir version for each
OTP major and tests each server independently.

## Runtime requirements

The library declares Elixir `~> 1.13` (at least 1.13.0 and below 2.0.0).
The oldest pair exercised by CI is **Elixir 1.13.0 with Erlang/OTP 22.3.4.26**:
dependencies are unpacked on OTP 23, but compilation and tests run on OTP 22.
For other Elixir releases, see the [official Elixir/OTP compatibility table](https://elixir.hexdocs.pm/1.20.5/compatibility-and-deprecations.html#between-elixir-and-erlang-otp).

Building the documentation with this repository's locked dependencies requires
**Elixir 1.15 or later** within the 1.x series. That is a development requirement,
not a higher minimum for applications using the library.

## Roadmap

Checked items are implemented in this repository, not necessarily in the
latest Hex release.

- [x] **Preserve pipeline order.** `Rediscl.Query.Pipe.build_ordered/1` keeps
  repeated commands in order and uses the supplied `APPEND` value. The
  original builder is unchanged.
- [x] **Distinguish command errors from connection failures.**
  `Rediscl.Query.pipe_results/1` keeps each command's status in its reply
  slot. A connection failure can leave a write's outcome unknown. Rediscl
  does not retry it automatically.
- [x] **Count set and sorted set members in ordered pipelines.** Use
  `Rediscl.Query.Pipe.build_ordered([scard: key], cardinality: true)` for a
  set or `zcard: key` for a sorted set. Both accept binary keys.
- [ ] **Expand command coverage and documentation.** Add the remaining
  commands with examples and tests against both Valkey and Redis.
- [x] **Own the Valkey connection layer.** The pool uses a built-in RESP2 driver
  on Erlang/OTP. Rediscl no longer depends on `:eredis`.
- [ ] **Add Valkey Cluster support.** Route single-key commands by hash slot,
  refresh the slot map on `MOVED`, and follow temporary `ASK` redirects
  during resharding.
- [ ] **Evaluate Sentinel failover** separately from Cluster support.

## Installation

Rediscl is [available in Hex](https://hex.pm/packages/rediscl). Add it to your
dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:rediscl, "~> 1.4.1"}
  ]
end
```

### Poolboy dependency

Rediscl uses [`poolboy_continued`](https://hex.pm/packages/poolboy_continued),
which provides the same `:poolboy` application as the original `poolboy`
package. If another dependency requires the original package, Mix reports a
conflict. Choose one package for the whole project in your `mix.exs`:

```elixir
{:poolboy, "~> 1.6 and >= 1.6.1", hex: :poolboy_continued, override: true}
```

Test the other dependency with this version. When a lost worker cannot be
replaced, the pool now stays up and retries instead of stopping. If an overflow
worker cannot start, the caller exits with `worker_start_failed`. Restart the
application to upgrade; hot upgrades are not supported.

## Worker startup benchmarks

On a local Valkey 8.1.1 server, all **32,768 workers** answered `PING` in
four out of four paced startup runs. The last `PONG` arrived after **24.90 s**
on average, including 20.47 s of scheduled pauses and sequential checks.

This was the largest pool tested, not a throughput measurement or a
recommended pool size. The benchmark uses its own pacing harness.
Without pool settings, Rediscl starts 17 fixed workers and no overflow workers.

[Method and results](docs/benchmarks.md) · [Benchmark scripts](docs/benchmarks/)

## Documentation

The full documentation is on [HexDocs](https://hexdocs.pm/rediscl). The
[overview](docs/overview.md) covers settings, errors, timeouts, pipelines and
troubleshooting.

## Optional pool startup pacing

To spread out connection attempts when starting a large pool, configure
Rediscl before the application starts:

```elixir
config :rediscl, pool_startup: [batch_size: 16, interval_ms: 10]
```

This pauses for 10 ms before workers 17, 33 and so on. The default pool of
17 workers therefore gets one 10 ms pause. Overflow and individual
replacements are not paced. Omit the option or use `:disabled` (the default)
to start without pauses. See [startup behavior and limits](docs/benchmarks.md#optional-pacing-in-the-application-pool).

## Configuration

```elixir
config :rediscl,
  host: "127.0.0.1",
  port: 6379,
  password: "<password>",
  database: 0,
  pool: 17,
  pool_max_overflow: 0
```

Omit `:password` if the server does not require one. The
[overview](docs/overview.md#configuration) lists all settings, including
timeouts and UNIX sockets.

These pool values are the defaults when both are omitted. If only one is set,
the other uses its earlier default: `pool: 15` or `pool_max_overflow: 2`.
Overflow workers open a connection on demand, and a returned connection is
closed while overflow is in use and no caller waits. Prefer a larger `pool`
for steady load. Pool settings are read at compile time, so recompile Rediscl
after changing them.

JSON options use `Jason` by default. To use another library with the same
functions, set `:json_library`:

```elixir
config :rediscl, json_library: MyApp.JSON
```

### Choosing a pool size

Each connection serves one call at a time, so `pool` divided by the network
round-trip time is roughly the upper limit for single commands per second.
With `pool_max_overflow: 0`, start with:

| `pool` | Use it for |
|---:|---|
| 17 | A server on the same host, or few concurrent callers |
| 64 | Moderate concurrency over a network |
| 256 | High concurrency over a network |

In a local test with 256 concurrent callers, single `GET` calls per second were:

| `pool` | No added delay | 1 ms simulated round trip |
|---:|---:|---:|
| 17 | 141,985 | 15,967 |
| 64 | 122,236 | 60,498 |
| 256 | 126,304 | 118,103 |

Pools of 1,024 to 8,192 connections were not meaningfully faster. With 17
callers, pool size made no consistent difference. These are medians of six samples from a
development build with Valkey 8.1.6, OTP 27.2.2, eredis 1.7.1 and Poolboy 1.5.2.
Measure with your own workload.

Every application instance opens its whole pool at startup. Keep `pool` times
the number of instances below the server's `maxclients`, with room for other
clients and rolling deployments.

## Examples

Run the snippets in order in an `iex -S mix` session with Rediscl started and
connected to a standalone Valkey or Redis server. The prefix keeps each run's
keys separate.

```elixir
alias Rediscl.Query

prefix = "rediscl:example:" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
```

### Write and read strings

`set_ex/3` sets a value with a TTL in seconds. A missing key returns
`{:error, :undefined}` from `get/1`; `mget/1` keeps it as `:undefined` in the
corresponding position.

```elixir
status_key = prefix <> ":status"
missing_key = prefix <> ":missing"

{:ok, "OK"} = Query.set_ex(status_key, 300, "ready")
{:ok, "ready"} = Query.get(status_key)
{:error, :undefined} = Query.get(missing_key)
{:ok, ["ready", :undefined]} = Query.mget([status_key, missing_key])
```

### Store a map as JSON

This example uses a map as both the key and the value. On write, `jsonable: true`
encodes the value and `encode_key: true` also encodes the key. On read,
`jsonable: true` encodes that same key and `json_response: true` decodes the
stored value. With the default Jason decoder, object keys are strings.

```elixir
profile_key = %{"profile" => prefix}
profile = %{"name" => "Ada", "active" => true}

{:ok, "OK"} = Query.set_ex(profile_key, 300, profile, jsonable: true, encode_key: true)
{:ok, ^profile} = Query.get(profile_key, jsonable: true, json_response: true)
```

### Move a member between sets

Set members have no guaranteed order, so sort the union before comparing it.
Only the two keys created here are removed.

```elixir
inbox = prefix <> ":inbox"
archive = prefix <> ":archive"

try do
  {:ok, "2"} = Query.sadd(inbox, ["draft", "review"])
  {:ok, "1"} = Query.sadd(archive, ["sent"])
  {:ok, "1"} = Query.smove(inbox, archive, "review")
  {:ok, ["draft"]} = Query.smembers(inbox)
  {:ok, members} = Query.sunion([inbox, archive])
  ["draft", "review", "sent"] = Enum.sort(members)
after
  Query.del([inbox, archive])
end
```

### Send commands in order with a pipeline

Pass an explicit list of commands to `Query.pipe/1` when order or repeated
commands matter. The two `GET` replies below show the value before and after
`APPEND`. A pipeline saves round trips; it is not a transaction.

```elixir
key = prefix <> ":pipeline"

commands = [
  ["SETEX", key, "300", "draft"],
  ["GET", key],
  ["APPEND", key, "-ready"],
  ["GET", key]
]

{:ok, ["OK", "draft", "11", "draft-ready"]} = Query.pipe(commands)
```

## Use Rediscl in a Mix task

Start the application first. This also starts the pool:

```elixir
defmodule Mix.Tasks.MyApp.Seed do
  use Mix.Task

  @impl true
  def run(_args) do
    Mix.Task.run("app.start")
    {:ok, "OK"} = Rediscl.Query.set("key:1", "value1")
  end
end
```

## Contribution

Contributions are welcome. Please follow the usual Elixir conventions and add tests
for changed behavior.

## License

MIT