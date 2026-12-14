defmodule Rediscl.Connection do
  @moduledoc """
  Provides a caller-bound Redis connection outside the shared pool.

  Set `:rediscl, :isolated_limit` to a positive integer to enable it.
  The deadline uses the current VM's monotonic millisecond clock.
  """

  alias Rediscl.Connection.Owner

  @supervisor Rediscl.Connection.Supervisor
  @opaque t :: {__MODULE__, pid(), reference()}
  @type reason ::
          :disabled
          | :busy
          | :closed
          | :not_owner
          | :deadline_exceeded
          | :connection_failed
          | :outcome_unknown
          | :close_failed
          | {:redis, binary()}
  @type result(value) :: {:ok, value} | {:error, reason()}

  @doc "Runs the callback in the caller after PONG and closes the connection on exit."
  @spec with_isolated(keyword(), (t() -> value)) :: result(value) when value: term()
  def with_isolated(options, callback) when is_function(callback, 1) do
    deadline = deadline!(options)
    token = make_ref()

    with {:ok, owner} <- start_owner(token, deadline) do
      key = {__MODULE__, token}
      monitor = Process.monitor(owner)
      Process.put(key, {owner, deadline, nil})

      try do
        with :ok <- request(owner, token, :open, deadline),
             :ok <- available(owner, deadline) do
          value = callback.({__MODULE__, self(), token})
          {_, _, failure} = Process.get(key)
          closed = request(owner, token, :close, deadline)

          cond do
            failure != nil -> {:error, failure}
            closed != :ok -> closed
            now() >= deadline -> {:error, :deadline_exceeded}
            true -> {:ok, value}
          end
        end
      after
        Process.delete(key)
        release(owner, monitor, token)
      end
    end
  end

  @doc "Returns the dedicated connection's client ID as a binary."
  @spec client_id(t()) :: result(binary())
  def client_id(conn), do: command(conn, :client_id)

  @doc "Returns the client name or nil if unset."
  @spec get_name(t()) :: result(binary() | nil)
  def get_name(conn), do: command(conn, :get_name)

  @doc "Sets the client name on the dedicated connection."
  @spec set_name(t(), binary()) :: result(binary())
  def set_name(conn, name) when is_binary(name), do: command(conn, {:set_name, name})

  defp deadline!(options) do
    case Keyword.keyword?(options) && Keyword.get_values(options, :deadline) do
      [deadline] when is_integer(deadline) -> deadline
      _ -> raise ArgumentError, "expected one absolute monotonic :deadline in milliseconds"
    end
  end

  defp start_owner(token, deadline) do
    cond do
      now() >= deadline ->
        {:error, :deadline_exceeded}

      is_nil(Process.whereis(@supervisor)) ->
        {:error, :disabled}

      true ->
        case DynamicSupervisor.start_child(@supervisor, {Owner, {self(), token, deadline}}) do
          {:ok, owner} -> {:ok, owner}
          {:error, :max_children} -> {:error, :busy}
          {:error, _} -> {:error, :connection_failed}
        end
    end
  catch
    :exit, _ -> {:error, :disabled}
  end

  defp command({__MODULE__, caller, token}, operation) when is_pid(caller) and is_reference(token) do
    key = {__MODULE__, token}

    case Process.get(key) do
      _ when caller != self() ->
        {:error, :not_owner}

      {owner, deadline, nil} ->
        case request(owner, token, operation, deadline) do
          {:error, reason} = error ->
            Process.put(key, {owner, deadline, reason})
            error

          result ->
            result
        end

      _ ->
        {:error, :closed}
    end
  end

  defp command(_, _), do: {:error, :closed}

  defp available(owner, deadline) do
    cond do
      now() >= deadline -> {:error, :deadline_exceeded}
      not Process.alive?(owner) -> {:error, :closed}
      true -> :ok
    end
  end

  defp request(owner, token, operation, deadline) do
    with :ok <- available(owner, deadline) do
      timeout = min(max(deadline - now(), 0) + 1_000, 4_294_967_295)
      GenServer.call(owner, {token, operation}, timeout)
    end
  catch
    :exit, reason ->
      cond do
        operation == :close -> {:error, :close_failed}
        operation == :open and now() >= deadline -> {:error, :deadline_exceeded}
        operation == :open -> {:error, :connection_failed}
        match?({:noproc, _}, reason) -> {:error, :closed}
        true -> {:error, :outcome_unknown}
      end
  end

  defp release(owner, monitor, token) do
    send(owner, {:cancel, token})

    receive do
      {:DOWN, ^monitor, :process, ^owner, _} -> DynamicSupervisor.terminate_child(@supervisor, owner)
    after
      750 -> Process.demonitor(monitor, [:flush])
    end
  catch
    :exit, _ -> :ok
  end

  defp now, do: System.monotonic_time(:millisecond)
end
