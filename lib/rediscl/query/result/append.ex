defmodule Rediscl.Query.Pipe.Result.Append do
  @moduledoc """
  Legacy struct whose `:append` field represents the new byte length as an
  integer. `Rediscl.Query.append/3` does not return this struct. Its default
  reply contains the length as a binary, for example `{:ok, "5"}`.
  """
  defstruct [:append]

  @type t :: %__MODULE__{
          append: Integer.t()
        }
end
