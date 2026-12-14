defmodule Rediscl.QueryTestStruct do
  @moduledoc """
  A query test struct whose `Jason.Encoder` includes only `:key` and `:value`.
  """
  @derive {Jason.Encoder, only: [:key, :value]}
  defstruct [
    :key,
    :value
  ]
end
