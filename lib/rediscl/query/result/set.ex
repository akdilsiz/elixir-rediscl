defmodule Rediscl.Query.Pipe.Result.Set do
  @moduledoc """
  Legacy struct whose `:set` field represents the SET status string.
  `Rediscl.Query.set/3` returns `{:ok, "OK"}` on success by default, not
  this struct.
  """
  defstruct [:set]

  @type t :: %__MODULE__{
          set: String.t()
        }
end
