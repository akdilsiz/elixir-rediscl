defmodule Rediscl.Superv do
  @moduledoc false
  @doc false
  use Supervisor

  alias Rediscl.Work

  def start_link(conf) do
    Supervisor.start_link(__MODULE__, conf, name: __MODULE__)
  end

  @impl true
  def init(conf) do
    children = [pool_child(conf, Keyword.get(conf, :worker_module))]

    children =
      case Application.get_env(:rediscl, :isolated_limit, 0) do
        limit when is_integer(limit) and limit > 0 ->
          children ++
            [
              {DynamicSupervisor,
               name: Rediscl.Connection.Supervisor,
               strategy: :one_for_one,
               max_children: limit}
            ]

        _ ->
          children
      end

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp pool_child(conf, Work) do
    case Application.get_env(:rediscl, :pool_startup, :disabled) do
      :disabled -> :poolboy.child_spec(Rediscl, conf, [])
      options -> paced_child(conf, options)
    end
  end

  defp pool_child(conf, _other), do: :poolboy.child_spec(Rediscl, conf, [])

  defp paced_child(conf, options) do
    with [_, _] <- options,
         [batch_size: batch_size, interval_ms: interval_ms] <- Enum.sort(options),
         true <- is_integer(batch_size) and batch_size > 0,
         true <- is_integer(interval_ms) and interval_ms in 1..4_294_967_295 do
      size = Keyword.fetch!(conf, :size)
      start = {__MODULE__, :start_paced_pool, [conf, size, batch_size, interval_ms]}
      {Rediscl, start, :permanent, 5_000, :worker, [:poolboy]}
    else
      _ ->
        raise ArgumentError,
              ":pool_startup must be :disabled or contain exactly one positive integer " <>
                "batch_size and one interval_ms in 1..4294967295"
    end
  end

  # A restart reuses the child spec, so allocate a fresh counter here, not in init/1.
  @doc false
  def start_paced_pool(conf, size, batch_size, interval_ms) do
    gate = :atomics.new(1, [])
    :poolboy.start_link(conf, [{:pool_startup, gate, size, batch_size, interval_ms}])
  end

  def stop(pid, timeout \\ 5000) do
    Supervisor.stop(pid, :normal, timeout)

    :ok
  end
end
