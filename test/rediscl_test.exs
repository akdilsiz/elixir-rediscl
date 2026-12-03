defmodule RedisclTest do
  use ExUnit.Case
  doctest Rediscl

  test "start tests" do
    assert :ok
  end

  if System.get_env("REDISCL_CI_DISPOSABLE") == "1" and
       System.get_env("REDISCL_TEST_BACKEND") in ["valkey", "redis"] do
    alias Rediscl.Query

    # Require all three contracts; a partial selection must not pass.
    ExUnit.after_suite(fn %{total: total, failures: failures, excluded: excluded, skipped: skipped} ->
      if failures == 0 and (skipped > 0 or total - excluded != 3) do
        raise "all three backend contracts must run"
      end
    end)

    @tag backend_contract: true, timeout: 20_000
    test "the expected standalone backend honors Rediscl string and expiry contracts" do
      require_loopback_test_target!()

      case Application.ensure_all_started(:rediscl) do
        {:ok, _started} -> :ok
        {:error, _reason} -> flunk("Rediscl could not start in the CI test environment")
      end

      require_expected_backend!()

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

    @tag backend_contract: true, timeout: 20_000
    test "an omitted database writes only to database 0" do
      run_database_case_in_fresh_vm!("omitted")
    end

    @tag backend_contract: true, timeout: 20_000
    test "an explicit database 15 writes only to database 15" do
      run_database_case_in_fresh_vm!("explicit-15")
    end

    defp run_database_case_in_fresh_vm!(database_case) do
      alias Mix.Project

      require_loopback_test_target!()

      # Only the child configures and recompiles Work; the Mix VM's pool and
      # compile-time settings are never changed.
      ebin_args =
        Project.build_path()
        |> Path.join("lib/*/ebin")
        |> Path.wildcard()
        |> Enum.flat_map(&["-pa", &1])

      child = ~S"""
      ExUnit.start(autorun: false)
      [test_file, database_case] = System.argv()
      Code.require_file(test_file)
      RedisclTest.run_database_contract!(database_case)
      """

      {output, status} =
        System.cmd("elixir", ebin_args ++ ["-e", child, "--", __ENV__.file, database_case],
          stderr_to_stdout: true
        )

      assert status == 0, "isolated database contract failed (#{database_case}, exit #{status})"
      assert output =~ "isolated database contract passed: #{database_case}"
    end

    @doc false
    def run_database_contract!(database_case) do
      host = String.to_charlist("127.0.0.1")
      Application.put_env(:rediscl, :host, host)
      Application.put_env(:rediscl, :port, 6379)

      {target, other} =
        case database_case do
          "omitted" ->
            assert Application.fetch_env(:rediscl, :database) == :error
            {0, 15}

          "explicit-15" ->
            Application.put_env(:rediscl, :database, 15)
            {15, 0}
        end

      require_loopback_test_target!()
      assert :code.is_loaded(Rediscl.Work) == false
      Code.compiler_options(ignore_module_conflict: true)
      Code.compile_file("lib/rediscl/work.ex")
      assert {:ok, _} = Application.ensure_all_started(:eredis)
      assert {:ok, _} = Application.ensure_all_started(:poolboy)
      # Start the real application callback without loading the parent's .app
      # compile-env manifest, which describes the parent's unmodified build.
      assert {:ok, supervisor} = Rediscl.start(:normal, [])

      try do
        require_expected_backend!()

        with_reader(host, target, fn target_reader ->
          with_reader(host, other, fn other_reader ->
            assert_database_isolation!(database_case, target_reader, other_reader)
          end)
        end)
      after
        Supervisor.stop(supervisor)
      end

      IO.puts("isolated database contract passed: #{database_case}")
    end

    defp with_reader(host, database, check) do
      assert {:ok, reader} = :eredis.start_link(host: host, port: 6379, database: database)

      try do
        check.(reader)
      after
        :eredis.stop(reader)
      end
    end

    defp assert_database_isolation!(database_case, target, other) do
      suffix = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      key = "rediscl:ci:database:#{database_case}:#{suffix}"
      value = "rediscl-database-contract:#{database_case}"
      ttl_seconds = 60
      assert {:ok, :undefined} = :eredis.q(target, ["GET", key])
      assert {:ok, :undefined} = :eredis.q(other, ["GET", key])
      assert {:ok, "OK"} = Query.set_ex(key, ttl_seconds, value)

      try do
        assert {:ok, ^value} = :eredis.q(target, ["GET", key])
        assert {:ok, ttl} = :eredis.q(target, ["TTL", key])
        assert {remaining, ""} = Integer.parse(ttl)
        assert remaining in 1..ttl_seconds
        assert {:ok, :undefined} = :eredis.q(other, ["GET", key])
      after
        assert {:ok, "1"} = Query.command("DEL", key)
      end

      assert {:ok, :undefined} = :eredis.q(target, ["GET", key])
    end

    defp require_expected_backend! do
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
    end

    defp require_loopback_test_target! do
      loopback_hosts = ["127.0.0.1", String.to_charlist("127.0.0.1")]

      # Match the defaults in Rediscl.Work when no host or port is configured.
      host = Application.get_env(:rediscl, :host, "127.0.0.1")
      port = Application.get_env(:rediscl, :port, 6379)

      unless host in loopback_hosts and port === 6379 do
        flunk("test config must select the loopback service on port 6379")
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
