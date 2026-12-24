defmodule Rediscl do
  @moduledoc false
  use Application
  alias Rediscl.Superv

  # Poolboy closes a returned connection while overflow is in use and no caller
  # waits, so 15+2 reconnects constantly under 16 or 17 callers. Use 17 fixed
  # workers by default. If only one value is set, the other keeps its old default.
  size = Application.compile_env(:rediscl, :pool)
  max_overflow = Application.compile_env(:rediscl, :pool_max_overflow)

  {size, max_overflow} =
    case {size, max_overflow} do
      {nil, nil} -> {17, 0}
      _ -> {size || 15, max_overflow || 2}
    end

  @pool_size size
  @pool_max_overflow max_overflow

  @impl true
  def start(_type, _args) do
    Superv.start_link(
      name: {:local, Rediscl},
      worker_module: __MODULE__.Work,
      size: @pool_size,
      max_overflow: @pool_max_overflow
    )
  end
end
