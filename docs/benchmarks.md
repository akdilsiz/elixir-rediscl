# Worker startup benchmarks

[README](https://github.com/akdilsiz/elixir-rediscl#worker-startup-benchmarks)

How long until every distinct pool worker answers `PING`? These timings
include sequential verification. They are not request p99, throughput or
a recommended pool size. Rediscl defaults to 17 workers without overflow.

## Paced startup: 1,024 to 32,768 workers

On December 14, 2026, all **24 independent runs** passed. Four fresh
pools were tested at each size, each against a new standalone Valkey 8.1.1
server over a private UNIX socket. At the largest stage, the server reported
32,769 simultaneous clients: 32,768 workers and one control connection.
Across all stages, 258,048 worker `PING` checks succeeded. No connection
rejections, socket losses, `:einval` events or reconnects were recorded.

| Workers | Mean pool startup (ms) | Mean time to last PONG (ms) | Last PONG range (ms) |
|---:|---:|---:|---:|
| 1,024 | 901.986 | 963.745 | 948.602–996.315 |
| 2,048 | 1673.421 | 1767.952 | 1722.117–1788.272 |
| 4,096 | 3199.627 | 3352.072 | 3327.921–3385.827 |
| 8,192 | 6249.007 | 6568.251 | 6547.977–6581.718 |
| 16,384 | 12082.400 | 12662.086 | 12599.313–12713.939 |
| 32,768 | 23906.442 | 24901.338 | 24845.692–24971.983 |

Both clocks start when pool startup begins. The first stops when Poolboy
returns. The second includes one sequential `PING` per distinct worker,
with all checkouts held until the last reply. It does not measure concurrent
request throughput. At 32,768 workers, 2,047 scheduled 10 ms pauses account
for 20.47 seconds of planned delay. Do not subtract that budget to estimate
unpaced performance.

The highest sampled UNIX accept queue was 11 at each size. Five samples per
run can miss short spikes. The host had 16 CPUs and about 58.5 GiB of RAM.
The run used 16 BEAM schedulers, Elixir 1.18.2, OTP 27.2.2, Poolboy 1.5.2
and eredis 1.7.1. This was a local startup test, not a capacity limit or a
result for TCP, TLS, Redis or Cluster. Rediscl now uses its own driver and
Poolboy 1.6.1. These figures have not been measured again with them.

## Earlier comparison: unpaced vs. paced

This was a separate experiment. The counts below exclude the 24 runs above.

| Workers | Unpaced (ms) | Paced (ms) | Highest sampled UNIX queue, unpaced / paced |
|---:|---:|---:|---:|
| 128 | 150.925 | 189.812 | 48 / 43 |
| 512 | 192.844 | 558.490 | 355 / 11 |
| 768 | 216.858 | 725.187 | 267 / 0 |
| 1,024 | 272.051 (1/3 passed) | 983.861 (1/1 passed) | 512 / 11 |

Through 768, times are means of two runs per mode. At 1,024 only successful
times are shown. Two unpaced attempts recorded 3 and 267 `:einval` events
and failed with `:no_connection`. Sampled peaks include the failed attempts.
Queue pressure coincided with a loss; it does not establish the cause.
A zero sample is not proof that the queue stayed empty.

## Optional pacing in the application pool

The benchmark uses its own pacing harness. To pace the application pool,
set this option before Rediscl starts:

```elixir
config :rediscl, pool_startup: [batch_size: 16, interval_ms: 10]
```

Omit `:pool_startup` or set it to `:disabled` to keep the original startup
path. The option does not change the pool size or overflow limit. The
17 default workers need two batches of 16, so this example adds one pause
(10 ms). A base pool of 16 or fewer adds no delay.

Startup stays synchronous. A pause occurs before workers 17, 33 and so on,
never after the last worker. A pool of 33 adds two scheduled pauses (20 ms);
32,768 adds 20.47 seconds. Allow for this in startup budgets. Overflow and
individual replacement workers do not pause. Restarting the whole pool
starts a fresh sequence. Pacing does not verify server readiness, retry
commands or guarantee that connections will succeed.

Supply both keys exactly once, in either order. `batch_size` must be a
positive integer and `interval_ms` an integer from 1 to 4,294,967,295.
Unknown keys, duplicate keys and invalid values fail startup before the
first pool connection. The measurements above are not benchmarks of this
application option.

## Run the paced benchmark

Linux, Bash, bubblewrap with PID/network namespaces, `ss`, `flock`, GNU
coreutils, `mawk`, `tar`, Valkey server/CLI 8.1.1, Elixir 1.18.2 and OTP
27.2.2 were used. Provide the offline Hex archive
`poolboy_continued-1.6.1.tar` matching `mix.lock`. From the repository
root, set `BENCH_ARCHIVES` to that directory and `BENCH_OUTPUT` to an
external, private directory. With tool shims, set `BENCH_ELIXIR` and
`BENCH_ERLANG` to the actual installation roots containing `bin/`.

```bash
bash docs/benchmarks/launch.sh 1024
```

The argument is the ceiling. Choose 1024, 2048, 4096, 8192, 16384 or 32768.
Use a dedicated machine. The runner starts at 1,024 and doubles only after
four clean repetitions. Use `32768` to request the full series. The runner
stops at the first failed check or insufficient resource headroom.
Each repetition uses a fresh standalone Valkey with TCP off, a private UNIX
socket, a new BEAM and a Poolboy pool with zero overflow. The harness pauses
10 ms between batches of 16. It checks all workers, one control connection,
initial accepts, rejections, losses, reconnects, a sentinel and shutdown.
Only the private child may raise its soft file descriptor limit, up to the
inherited hard limit. The full series requires at least 33,280 descriptors
per process. No system-wide settings are changed.

Read `runner.log`, `exit.log`, `evidence.sha256` and per-arm traces in the
printed output directory. A stage passes only with four `READY` and cleanup
records and a stage `PASS`. Report the last complete stage, not a maximum.

[Launcher](https://github.com/akdilsiz/elixir-rediscl/blob/master/docs/benchmarks/launch.sh) ·
[Harness](https://github.com/akdilsiz/elixir-rediscl/blob/master/docs/benchmarks/run.sh) ·
[Worker checks](https://github.com/akdilsiz/elixir-rediscl/blob/master/docs/benchmarks/bench.exs) ·
[Tracing](https://github.com/akdilsiz/elixir-rediscl/blob/master/docs/benchmarks/startup.exs)
