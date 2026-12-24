# Overview

Rediscl is an Elixir client for one standalone [Valkey](https://valkey.io) or
Redis server. It keeps a pool of open connections, runs single commands and
pipelines, and can encode and decode JSON. It uses its own RESP2 driver on
Erlang/OTP.

**On this page:** [Installation](#installation) · [First commands](#first-commands) ·
[Configuration](#configuration) · [Results and errors](#results-and-errors) ·
[Timeouts and deadlines](#timeouts-and-deadlines) · [Pipelines](#pipelines) ·
[JSON](#json) · [The pool](#the-pool) · [Isolated connections](#isolated-connections) ·
[Troubleshooting](#troubleshooting) · [Limits](#limits) ·
[Upgrading from 1.4.0](#upgrading-from-1-4-0) ·
[References and credits](#references-and-credits)

## Installation

Add Rediscl to `mix.exs` and run `mix deps.get`:

```elixir
def deps do
  [
    {:rediscl, "~> 1.4.2"}
  ]
end
```

Rediscl needs Elixir 1.13 or later. CI runs on Erlang/OTP 22 to 29 with Valkey
8 and 9 and with Redis 7 and 8.

Rediscl is an OTP application. It starts its own pool, so you do not add
anything to your supervision tree. Without any settings it connects to
`127.0.0.1:6379`, database 0.

## First commands

```elixir
alias Rediscl.Query

Query.set("color", "blue")          # => {:ok, "OK"}
Query.get("color")                  # => {:ok, "blue"}
Query.get("missing")                # => {:error, :undefined}

Query.set_ex("session", 60, "ada")  # => {:ok, "OK"}, expires after 60 seconds
Query.incr("visits")                # => {:ok, "1"}
Query.del(["color", "session"])     # => {:ok, "2"}
```

Numbers in replies are binaries, such as `"1"`. Use `String.to_integer/1` when
you need an integer. Keys and values are sent byte for byte, so any binary is
safe.

`Rediscl.Query` has functions for strings, lists, hashes, sets, sorted sets and
expiration. For a command without its own function, use `command/2`:

```elixir
Query.command("TYPE", "color")               # => {:ok, "string"}
Query.command("GETRANGE", ["color", 0, 1])   # => {:ok, "bl"}
```

Do not use commands that change the state of a connection, such as `SELECT` or
`SUBSCRIBE`. The pool shares its connections between callers.

## Configuration

Put the settings in `config/config.exs`:

```elixir
import Config

config :rediscl,
  host: "valkey.example.com",
  port: 6379,
  database: 0,
  pool: 64,
  pool_max_overflow: 0
```

> #### Most settings are fixed at compile time {: .warning}
>
> All settings except `:pool_startup` and `:isolated_limit` are read when
> Rediscl is compiled. After a change, run `mix deps.compile rediscl --force`.
> A different value in `config/runtime.exs` stops the application from starting.
> A configured `:password` becomes part of the compiled code, so protect your
> build output like the password itself.

### Server

| Setting | Default | Meaning |
| --- | --- | --- |
| `:host` | `"127.0.0.1"` | Where to connect. See the examples below. |
| `:port` | `6379` | TCP port. Not used for a UNIX socket. |
| `:password` | `""` | Sent with `AUTH` on every new connection. An empty value skips it. |
| `:database` | `0` | Integer selected on every new connection. `:undefined` skips it. |

```elixir
host: "valkey.example.com"              # host name
host: "::1"                             # IPv4 or IPv6 address as text
host: {127, 0, 0, 1}                    # address as a tuple
host: {:local, "/run/valkey.sock"}      # UNIX socket
```

A host name is looked up for every new connection. IPv6 addresses are tried
before IPv4 addresses.

### Pool

| Setting | Default | Meaning |
| --- | --- | --- |
| `:pool` | `17` | Workers that stay connected. Each one runs one call at a time. |
| `:pool_max_overflow` | `0` | Extra workers that may open while all others are busy. |
| `:pool_startup` | `:disabled` | Pauses between batches of new workers when the pool starts. |
| `:isolated_limit` | `0` | Number of [isolated connections](#isolated-connections) that can be open at once. |

If you set only one of `:pool` and `:pool_max_overflow`, the other uses its
earlier default: `pool: 15` or `pool_max_overflow: 2`.

### Timeouts

All values are in milliseconds.

| Setting | Default | Limits |
| --- | --- | --- |
| `:checkout_timeout` | value of `:timeout` | Waiting for a free worker |
| `:connect_timeout` | `5_000` | One connection attempt, with name lookup, `AUTH` and `SELECT` |
| `:command_timeout` | `5_000` | One command or one whole pipeline |
| `:timeout` | `15_000` | Older name for `:checkout_timeout` |

### JSON

| Setting | Default | Meaning |
| --- | --- | --- |
| `:json_library` | `Jason` | Module with `encode!/2`, `decode!/2` and `decode/2` |

## Results and errors

A command returns `{:ok, value}` or `{:error, reason}`:

```elixir
case Rediscl.Query.get("color") do
  {:ok, value} -> value
  {:error, :undefined} -> "no color yet"
  {:error, reason} -> raise "GET failed: #{inspect(reason)}"
end
```

| Reason | Meaning | Was the command sent? |
| --- | --- | --- |
| `:undefined` | The server returned no value, for example for a missing key | Yes |
| a binary | The server's error message, without a leading `"ERR "` | Yes |
| `:no_authentication_password` | The server requires a password | Yes |
| `:invalid_command` | An argument cannot be sent, for example a list with a nested atom | No |
| `:no_connection` | No connection could be opened | No |
| `:closed` | The connection was no longer usable | No |
| `:deadline_exceeded` | The `:deadline` passed first | No |
| `:busy` | Every worker is in use. Only from `try_command/2` and `try_pipe_results/2`. | No |
| `:tcp_closed` | The connection was lost before the reply arrived | Possibly |
| `:protocol_error` | The reply was malformed | Yes |

> #### Repeating a write {: .info}
>
> Rediscl never sends a command again by itself. After `:tcp_closed`,
> `:protocol_error` or a timeout, the server may already have applied a write.
> Repeat it only if running it twice is harmless, as with `SET`. Repeating
> `INCR` could count twice.

`get!/2` returns the value directly and raises
`Rediscl.Error.InvalidResponseError` for every error, including a missing key.

## Timeouts and deadlines

If no worker becomes free, or no reply arrives in time, the calling process
exits. Catch the exit if the caller must continue:

```elixir
try do
  Rediscl.Query.get("color")
catch
  :exit, {:timeout, _} -> {:error, :timeout}
end
```

To limit a single call, pass `:deadline`. It is a point in time on this VM's
monotonic clock, not a duration:

```elixir
deadline = System.monotonic_time(:millisecond) + 250
Rediscl.Query.get("color", deadline: deadline)
```

The deadline covers waiting for a worker, connecting and the command itself. If
it passes before the command is sent, you get `{:error, :deadline_exceeded}`. If
it passes later, the caller exits as shown above. Several calls can share one
deadline.

To avoid waiting for a busy pool, use `try_command/2`:

```elixir
Rediscl.Query.try_command(["GET", "color"]) # => {:ok, "blue"} or {:error, :busy}
```

## Pipelines

A pipeline sends several commands in one step and saves network round trips:

```elixir
commands = [
  ["SET", "color", "blue"],
  ["INCR", "color"],
  ["GET", "color"]
]

Rediscl.Query.pipe_results(commands)
# => {:ok, [
#      {:ok, "OK"},
#      {:error, "ERR value is not an integer or out of range"},
#      {:ok, "blue"}
#    ]}
```

One failed command does not stop the others. In a pipeline a missing key is
`{:ok, :undefined}`, and error messages keep their `"ERR "` prefix. A connection
error returns `{:error, reason}` for the whole pipeline.

| Function | Result |
| --- | --- |
| `Rediscl.Query.pipe_results/2` | Each reply with its own `:ok` or `:error`. **Use this one.** |
| `Rediscl.Query.try_pipe_results/2` | The same, but returns `{:error, :busy}` instead of waiting |
| `Rediscl.Query.pipe/1` | Values only. Errors look like values, and a connection error raises. |

`Rediscl.Query.Pipe` can build the list for you:

```elixir
commands = Rediscl.Query.Pipe.build_ordered(set: ["color", "blue"], get: "color")
# => [["SET", "color", "blue"], ["GET", "color"]]
```

Some command groups must be enabled with an option, for example
`build_ordered([ttl: "color"], expiration: true)`. See
`Rediscl.Query.Pipe.build_ordered/2`.

A pipeline is not a transaction: other clients can run commands in between.

## JSON

JSON is off by default. These options turn it on for one call:

| Option | Effect |
| --- | --- |
| `jsonable: true` | Encodes maps before sending. Binaries and integers stay as they are. |
| `encode_key: true` | Also encodes a map used as the key. Some functions need it. |
| `json_response: true` | Decodes the reply |
| `json_opts: [...]` | Options for the encoder |
| `json_response_opts: [...]` | Options for the decoder, for example `[keys: :atoms!]` |

```elixir
profile = %{"name" => "Ada", "active" => true}

Rediscl.Query.set("profile:1", profile, jsonable: true)    # => {:ok, "OK"}
Rediscl.Query.get("profile:1")
# => {:ok, ~s({"active":true,"name":"Ada"})}
Rediscl.Query.get("profile:1", json_response: true)
# => {:ok, %{"active" => true, "name" => "Ada"}}
```

`json_response: true` raises if the reply is not valid JSON. To read several
keys and get a separate result for each, use `mget_json/2`:

```elixir
Rediscl.Query.mget_json(["profile:1", "missing"])
# => {:ok, [{:ok, %{"active" => true, "name" => "Ada"}}, {:error, :undefined}]}
```

## The pool

A call borrows a worker, runs its command and returns the worker. If all workers
are busy, the caller waits up to `:checkout_timeout`.

**Size.** Every worker runs one call at a time, so a longer network round trip
needs more workers for the same load. Start with 17 for a server on the same
host, 64 for moderate load over a network and 256 for high load. Then measure.
The README has [example measurements](https://github.com/akdilsiz/elixir-rediscl#choosing-a-pool-size).

**Server limit.** Every application instance opens its whole pool. Keep `:pool`
times the number of instances below the server's `maxclients`, with room for
other clients and for deployments that overlap.

**Overflow.** Overflow workers connect on demand and may close as soon as they
are returned. For steady load, a larger `:pool` works better.

**Large pools.** To avoid opening all connections at once, add pauses. This
waits 10 ms after every 16 workers:

```elixir
config :rediscl, pool_startup: [batch_size: 16, interval_ms: 10]
```

[Worker startup benchmarks](benchmarks.md) describes the exact behavior.

**Lost connections.** The pool starts even if the server cannot be reached, and
logs a warning. A worker without a connection tries to connect when it gets its
next call. After an outage, the first calls therefore also wait for the
connection.

**Long commands.** A blocking command such as `BLPOP` occupies its worker and is
still limited by `:command_timeout`.

## Isolated connections

`Rediscl.Connection` gives one caller a connection of its own, for example to
set a client name. Enable it first:

```elixir
config :rediscl, isolated_limit: 2
```

```elixir
deadline = System.monotonic_time(:millisecond) + 2_000

Rediscl.Connection.with_isolated([deadline: deadline], fn conn ->
  {:ok, "OK"} = Rediscl.Connection.set_name(conn, "report-job")
  Rediscl.Connection.client_id(conn)
end)
# => {:ok, {:ok, "42"}}
```

The connection closes when the function returns. Only `client_id/1`,
`get_name/1` and `set_name/2` are available on it.

## Troubleshooting

| What you see | What to check |
| --- | --- |
| `{:error, :no_connection}` and `Rediscl could not connect` in the log | Host, port, firewall, password, and whether the server runs |
| `{:error, :no_authentication_password}` | Set `:password` and recompile Rediscl |
| A changed setting has no effect | Run `mix deps.compile rediscl --force` |
| The application stops at startup with a compile-time configuration error | Move the setting from `config/runtime.exs` to `config/config.exs` |
| Calls exit with `:timeout` | Slow commands, a pool that is too small, or a slow network |
| `{:error, "WRONGTYPE ..."}` | The key holds another data type |
| Mix reports a conflict about `poolboy` | [Poolboy dependency](https://github.com/akdilsiz/elixir-rediscl#poolboy-dependency) in the README |

## Limits

- One standalone server. Cluster and Sentinel are not supported.
- No TLS. Use a trusted network or a tunnel, because passwords and data are sent
  unencrypted.
- No publish/subscribe and no server push messages.
- `AUTH` uses a password only, without a user name.

## Upgrading from 1.4.0

Version 1.4.1 replaced `eredis` with the built-in driver. The functions are the
same, but check these points:

- An application that calls `:eredis` directly must add it to its own dependencies.
- A lost connection is opened again by the next call, not in the background.
- An invalid argument returns `{:error, :invalid_command}`, and a malformed reply
  returns `{:error, :protocol_error}`. Both used to crash the calling process.
- A `:database` that is not an integer or `:undefined` fails at compile time.
- Connection warnings now come from Rediscl. Update log filters that match
  messages from `eredis`.

## References and credits

The RESP2 encoder and parser were written from the protocol documents below. The
driver and its later speed work also build on these projects.

### Projects

| Project | What Rediscl took from it |
| --- | --- |
| [eredis 1.7.1](https://github.com/Nordix/eredis/tree/v1.7.1), started at Wooga and maintained by Nordix | Rediscl used it up to 1.4.0. The new driver keeps its conversion of Erlang terms to command arguments and its number replies as text. Reading from the socket in counted batches (`{active, N}`) follows the same approach. It was also the reference for compatibility and speed tests. |
| [Redix 1.10.0](https://github.com/whatyouhide/redix/tree/v1.10.0) by Andrea Leopardi | Its connection, socket and [protocol](https://github.com/whatyouhide/redix/blob/v1.10.0/lib/redix/protocol.ex) modules were studied and compared with the Rediscl driver. The direct match on complete `+OK` replies follows its parser. |
| [Poolboy](https://github.com/devinus/poolboy) by Devin Torres and contributors | Manages the workers. Rediscl uses the maintained package [`poolboy_continued`](https://hex.pm/packages/poolboy_continued). |

Rediscl differs from both clients in one main point: a connection has only one
call in progress. eredis and Redix can have several calls waiting for replies on
the same connection.

### Protocol

- [Valkey serialization protocol](https://valkey.io/topics/protocol/)
- [Redis serialization protocol](https://redis.io/docs/latest/develop/reference/protocol-spec/)
- [Valkey pipelining](https://valkey.io/topics/pipelining/) and
  [client handling](https://valkey.io/topics/clients/)

### Erlang/OTP

- [`gen_tcp`](https://www.erlang.org/doc/apps/kernel/gen_tcp.html) and
  [`inet`](https://www.erlang.org/doc/apps/kernel/inet.html) for socket modes and
  send timeouts
- [`gen_server`](https://www.erlang.org/doc/apps/stdlib/gen_server.html) for calls
  and timeouts
- [Constructing and matching binaries](https://www.erlang.org/doc/system/binaryhandling.html)
  for the parser

## Where to go next

- `Rediscl.Query` - every command, with examples
- `Rediscl.Query.Pipe` - command lists for pipelines
- `Rediscl.Query.Api` - single commands without sending them
- `Rediscl.Connection` - isolated connections
- [Worker startup benchmarks](benchmarks.md)
