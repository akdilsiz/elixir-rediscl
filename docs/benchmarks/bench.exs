["paced", id, socket, sentinel, count] = System.argv()
size = String.to_integer(count)
true = size in [1024, 2048, 4096, 8192, 16384, 32768]
true = :erlang.system_info(:port_limit) - :erlang.system_info(:port_count) >= size + 512

true =
  :erlang.system_info(:process_limit) - :erlang.system_info(:process_count) >= 3 * size + 1024

for {key, value} <- [
      host: {:local, to_charlist(socket)},
      port: 0,
      database: 0,
      password: "",
      connect_timeout: 150,
      command_timeout: 1_000
    ] do
  Application.put_env(:rediscl, key, value)
end

# Compile only the pool worker and its driver, with the settings above.
for file <- ~w(resp2/encoder resp2/simple_replies resp2 driver connection/owner work) do
  Code.compile_file("/source/lib/rediscl/#{file}.ex")
end

defmodule PoolStartup do
  alias Rediscl.Driver

  defmodule Worker do
    alias Rediscl.Work

    def start_link([gate, size]) do
      n = :atomics.add_get(gate, 1, 1)
      if n > size, do: raise("unexpected replacement worker")
      # The sole controlled difference is the inter-batch interval.
      if n > 1 and rem(n - 1, 16) == 0, do: Process.sleep(10)
      Work.start_link([])
    end
  end

  def run(size, on_ready) do
    gate = :atomics.new(1, [])
    options = [worker_module: Worker, size: size, max_overflow: 0]
    start = StartupEvidence.stamp()
    {:ok, pool} = :poolboy.start_link(options, [gate, size])

    try do
      opened = StartupEvidence.stamp()
      last_pong = verify_workers!(pool, 1, MapSet.new(), size)
      {:ready, ^size, 0, 0} = :poolboy.status(pool)
      ^size = :atomics.get(gate, 1)

      on_ready.(%{
        pool_ms: StartupEvidence.ms(opened - start),
        ready_ms: StartupEvidence.ms(last_pong - start),
        count: size
      })
    after
      GenServer.stop(pool, :normal, 2_000 + size)
    end
  end

  # Keep all checkouts until each distinct worker has returned one PONG.
  defp verify_workers!(pool, index, seen, size) do
    pid = :poolboy.checkout(pool, false, 1_000)
    true = is_pid(pid)

    try do
      false = MapSet.member?(seen, pid)

      case GenServer.call(pid, %{command: :query, params: ["PING"]}, 1_000) do
        {:ok, "PONG"} -> :ok
        {:error, reason} when is_atom(reason) -> raise "PING #{index} failed: #{reason}"
        _ -> raise "unexpected PING reply at #{index}"
      end

      if index == size do
        StartupEvidence.stamp()
      else
        verify_workers!(pool, index + 1, MapSet.put(seen, pid), size)
      end
    after
      :poolboy.checkin(pool, pid)
    end
  end

  def counter(conn, field) do
    {:ok, text} = query(conn, ["INFO"])
    [_, digits] = Regex.run(~r/^#{field}:([0-9]+)\r?$/m, text)
    String.to_integer(digits)
  end

  def query(conn, command), do: Driver.query(conn, command, deadline(1_000))
  def deadline(ms), do: System.monotonic_time(:millisecond) + ms
end

{:ok, c} = Rediscl.Driver.start_link({:local, socket}, PoolStartup.deadline(150))

try do
  {:ok, "preserved"} = PoolStartup.query(c, ["GET", sentinel])
  1 = PoolStartup.counter(c, "connected_clients")
  base = PoolStartup.counter(c, "total_connections_received")
  rejected = PoolStartup.counter(c, "rejected_connections")
  diag = StartupEvidence.start(socket, size)
  flush = fn -> StartupEvidence.stop(diag, "/out/#{id}-connect.tsv") end

  try do
    PoolStartup.run(size, fn metrics ->
      connected = PoolStartup.counter(c, "connected_clients")
      accepted = PoolStartup.counter(c, "total_connections_received") - base
      denied = PoolStartup.counter(c, "rejected_connections") - rejected

      IO.puts(
        "READY #{id} mode=paced pool_ms=#{metrics.pool_ms} all_pong_ms=#{metrics.ready_ms} distinct=#{metrics.count} connected=#{connected} accepted=#{accepted} rejected=#{denied}"
      )

      Process.put(:trace_flushed, true)
      ^size = flush.()
      true = {connected, accepted, denied} == {size + 1, size, 0}
    end)
  after
    unless Process.get(:trace_flushed), do: flush.()
  end

  {:ok, "preserved"} = PoolStartup.query(c, ["GET", sentinel])
after
  Rediscl.Driver.close(c)
end
