defmodule Rediscl.Error.InvalidResponseError do
  @moduledoc """
  Describes an invalid response with a `:status` and a `:message`.
  """

  defexception [:status, :message]

  @doc """
  Builds the exception from a map containing both `:status` and `:message`.
  """
  @impl true
  def exception(%{status: status, message: message}) do
    %Rediscl.Error.InvalidResponseError{status: status, message: message}
  end
end
