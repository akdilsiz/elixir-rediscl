##
# 	Prepared by github.com/Chatatata.
##
defprotocol Rediscl.Typeable do
  @moduledoc """
  Provides string labels for types with a `Rediscl.Typeable` implementation.
  The `Decimal` implementation is defined only if the module can be loaded.
  """

  @doc """
  Returns the implementation's label for `self`, such as `"integer"` for `7`.
  Labels are literal: functions return `"Function"` and `NaiveDateTime` values
  return `"naivedatime"`.
  """
  def typeof(self)
end
defimpl(Rediscl.Typeable, for: Atom, do: def(typeof(_), do: "atom"))
defimpl(Rediscl.Typeable, for: BitString, do: def(typeof(_), do: "string"))
defimpl(Rediscl.Typeable, for: Float, do: def(typeof(_), do: "float"))
defimpl(Rediscl.Typeable, for: Function, do: def(typeof(_), do: "Function"))
defimpl(Rediscl.Typeable, for: Integer, do: def(typeof(_), do: "integer"))
defimpl(Rediscl.Typeable, for: List, do: def(typeof(_), do: "list"))
defimpl(Rediscl.Typeable, for: Map, do: def(typeof(_), do: "map"))
defimpl(Rediscl.Typeable, for: PID, do: def(typeof(_), do: "pid"))
defimpl(Rediscl.Typeable, for: Port, do: def(typeof(_), do: "port"))
defimpl(Rediscl.Typeable, for: Reference, do: def(typeof(_), do: "reference"))
defimpl(Rediscl.Typeable, for: Tuple, do: def(typeof(_), do: "tuple"))
defimpl(Rediscl.Typeable, for: NaiveDateTime, do: def(typeof(_), do: "naivedatime"))

if Code.ensure_loaded?(Decimal) do
  defimpl(Rediscl.Typeable, for: Decimal, do: def(typeof(_), do: "decimal"))
end
