defmodule Mix.Tasks.Clearrediscldb do
  @moduledoc """
  This task is disabled to prevent bulk deletion.
  Tests must delete only the keys they create.
  """
  use Mix.Task

  @shortdoc "Disabled to prevent bulk deletion. Tests must delete only keys they create."

  @impl true
  def run(_args) do
    Mix.raise(
      "mix clearrediscldb is disabled to prevent bulk deletion. " <>
        "Tests must delete only the keys they create."
    )
  end
end
