defmodule RedisclTest do
  use ExUnit.Case
  doctest Rediscl

  test "start tests" do
    assert :ok
  end

  if System.get_env("REDISCL_CI_DISPOSABLE") == "1" and
       System.get_env("REDISCL_TEST_BACKEND") in ["valkey", "redis"] do
    alias Rediscl.Query

    # Mix rejects an empty --only selection. Also reject a selected but skipped test.
    ExUnit.after_suite(fn %{total: total, failures: failures, excluded: excluded, skipped: skipped} ->
      if failures == 0 and (skipped > 0 or total == excluded) do
        raise "backend contract did not run"
      end
    end)

    @tag backend_contract: true, timeout: 20_000
    test "the expected standalone backend honors Rediscl string and expiry contracts" do
      require_loopback_test_target!()

      case Application.ensure_all_started(:rediscl) do
        {:ok, _started} -> :ok
        {:error, _reason} -> flunk("Rediscl could not start in the CI test environment")
      end

      expected = System.fetch_env!("REDISCL_TEST_BACKEND")
      deadline = System.monotonic_time(:millisecond) + 10_000

      info =
        case wait_for_server(deadline) do
          {:ok, info} when is_binary(info) -> info
          _ -> flunk("backend did not return server information")
        end

      fields = String.split(info, ~r/\r?\n/)
      valkey_marker? = Enum.any?(fields, &String.starts_with?(&1, "valkey_version:"))

      {engine, version} =
        if valkey_marker? do
          {"valkey", server_version(fields, "valkey_version")}
        else
          {"redis", server_version(fields, "redis_version")}
        end

      expected_major = System.fetch_env!("REDISCL_TEST_BACKEND_MAJOR")
      matching_engine? = engine == expected
      matching_major? = is_binary(version) and String.starts_with?(version, expected_major <> ".")

      unless matching_engine? and matching_major? do
        flunk("server did not report the requested backend and major version")
      end

      key = "rediscl:ci:contract:" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      value = "rediscl-contract-value"
      ttl_seconds = 60

      assert {:error, :undefined} = Query.get(key)
      assert {:ok, "OK"} = Query.set_ex(key, ttl_seconds, value)
      assert {:ok, ^value} = Query.get(key)
      assert {:ok, ttl} = Query.command("TTL", key)
      assert {remaining, ""} = Integer.parse(ttl)
      assert remaining in 1..ttl_seconds
    end

    defp require_loopback_test_target! do
      loopback_hosts = ["127.0.0.1", String.to_charlist("127.0.0.1")]

      with {:ok, host} <-
             Application.fetch_env(:rediscl, :host),
           true <- host in loopback_hosts,
           {:ok, 6379} <- Application.fetch_env(:rediscl, :port),
           {:ok, database} when is_integer(database) and database > 0 <-
             Application.fetch_env(:rediscl, :database) do
        :ok
      else
        _ -> flunk("test config must explicitly select the loopback service and a non-default DB")
      end
    end

    defp wait_for_server(deadline) do
      case Query.command("INFO", "server") do
        {:error, :no_connection} = error ->
          if System.monotonic_time(:millisecond) < deadline do
            Process.sleep(250)
            wait_for_server(deadline)
          else
            error
          end

        response ->
          response
      end
    end

    defp server_version(fields, name) do
      Enum.find_value(fields, fn field ->
        case String.split(field, ":", parts: 2) do
          [^name, version] ->
            if Regex.match?(~r/\A\d+\.\d+\.\d+[\w.+-]*\z/, version), do: version

          _ ->
            nil
        end
      end)
    end
  end
end
