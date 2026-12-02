defmodule Mix.Tasks.Clearrediscldb do
  @moduledoc """
  	Clear keys on tests db
  """
  use Mix.Task

  alias Rediscl

  @shortdoc "Clear keys"

  def run(_) do
    Mix.shell().info("== Started Cleardb")

    Mix.Task.run("app.start")

    # {:ok, pid} = ensure_started(:rediscl, [])

    {:ok, keys} = Rediscl.Query.command("KEYS", "*")

    if !Enum.empty?(keys) do
      {:ok, _keys} = Rediscl.Query.del(keys)
    end

    # pid && Rediscl.Superv.stop(pid)

    Mix.shell().info("== Completed Cleardb")
  end
end
