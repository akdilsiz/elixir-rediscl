defmodule Rediscl.Query.Pipe.Result do
  @moduledoc """
  	Result of pipe query
  """
  defstruct [
    :set,
    :get,
    :mset,
    :mget,
    :del,
    :lpush,
    :rpush,
    :lrange,
    :lrem,
    :lset,
    :append,
    :exists,
    :setex,
    :setnx,
    :setrange,
    :psetex,
    :getrange,
    :getset,
    :strlen,
    :incr,
    :incrby,
    :incrbyfloat,
    :msetnx,
    :decr,
    :decrby
  ]

  alias __MODULE__.{Append, Set}

  @type t :: %__MODULE__{
          append: Append.t() | List.t(),
          set: Set.t(),
          setex: String.t(),
          setnx: String.t(),
          setrange: Integer.t(),
          psetex: String.t(),
          get: String.t(),
          getrange: String.t(),
          getset: String.t(),
          strlen: Integer.t(),
          incr: Integer.t(),
          incrby: Integer.t(),
          incrbyfloat: String.t(),
          decr: Integer.t(),
          decrby: Integer.t(),
          mset: String.t(),
          msetnx: Integer.t(),
          mget: List.t(),
          del: String.t(),
          lpush: String.t(),
          rpush: String.t(),
          lrange: String.t(),
          lrem: String.t(),
          lset: String.t()
        }

  @type reply :: {:ok, term()} | {:error, binary()}

  # A command error belongs to its reply slot. A transport error has no reply list.
  @doc false
  @spec from_driver([reply()] | {:error, term()}) :: {:ok, [reply()]} | {:error, term()}
  def from_driver({:error, _reason} = error), do: error
  def from_driver(replies) when is_list(replies), do: {:ok, replies}
end
