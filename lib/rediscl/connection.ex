defmodule Rediscl.Connection do
  @moduledoc """
  Provides a caller-bound Valkey or Redis connection outside the shared pool.

  Use it when a connection's own state matters, such as its client name. It is
  off by default. Set the number of scopes that can be open at once:

      config :rediscl, isolated_limit: 2

  Each scope opens a new connection with the pool's host, port, password and
  database, and closes it when the callback ends:

      deadline = System.monotonic_time(:millisecond) + 2_000

      Rediscl.Connection.with_isolated([deadline: deadline], fn conn ->
        {:ok, "OK"} = Rediscl.Connection.set_name(conn, "report-job")
        {:ok, "report-job"} = Rediscl.Connection.get_name(conn)
        :done
      end)
      # => {:ok, :done}

  ## Rules

    * `:deadline` is required. It is an absolute time on this VM's monotonic
      millisecond clock and covers the whole scope.
    * Only the process that opened the scope can use `conn`, and only inside the
      callback.
    * After the first error the connection stays closed, and `with_isolated/2`
      returns that error instead of the callback's value.
  """

  alias Rediscl.Connection.Owner

  @supervisor Rediscl.Connection.Supervisor

  @typedoc "A connection handle that is valid only inside its callback."
  @opaque t :: {__MODULE__, pid(), reference()}

  @typedoc """
  Why a scope or one of its commands failed.

    * `:disabled` - `:isolated_limit` is not a positive integer
    * `:busy` - every scope is already in use
    * `:closed` - the scope has ended or its connection was lost
    * `:not_owner` - another process used `conn`
    * `:deadline_exceeded` - the deadline passed
    * `:connection_failed` - the connection could not be opened or prepared
    * `:outcome_unknown` - the command was sent, but its reply was lost
    * `:close_failed` - the connection did not confirm that it closed
    * `{:redis, message}` - the server returned an error
  """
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

  @doc """
  Opens a connection, runs `callback` with it and closes it.

  The callback runs in the calling process after the server has answered `PING`.
  Returns `{:ok, value}` with the callback's value, or `{:error, reason}`. If the
  callback raises, the connection is closed and the exception continues.

  Raises `ArgumentError` unless `options` contains exactly one integer
  `:deadline`.
  """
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

  @doc "Returns the connection's client name, or `nil` if it is not set."
  @spec get_name(t()) :: result(binary() | nil)
  def get_name(conn), do: command(conn, :get_name)

  @doc """
  Sets the client name on the dedicated connection and returns `{:ok, "OK"}`.
  The server rejects names with spaces, and that error ends the scope.
  """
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
