#!/usr/bin/env bash
set -euo pipefail

if (( $# < 4 || $# > 5 )) || [[ $1 != valkey && $1 != redis ]]; then
  printf 'Usage: bash .circleci/test-backend.sh valkey|redis server-major elixir-version otp-version [phase]\n' >&2
  exit 2
fi
if [[ ${CIRCLECI:-} != true ]]; then
  printf 'Refusing to run backend tests outside CircleCI.\n' >&2
  exit 2
fi
if [[ ${REDISCL_CI_DISPOSABLE:-} != 1 ]]; then
  printf 'Refusing to use loopback without REDISCL_CI_DISPOSABLE=1.\n' >&2
  exit 2
fi
backend=$1
server_major=$2
elixir_version=$3
otp_version=$4
if [[ ! $server_major =~ ^[1-9][0-9]*$ || ! $elixir_version =~ ^1\.[0-9]+\.[0-9]+$ ||
      ! $otp_version =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
  printf 'Expected a server major and explicit Elixir/OTP versions.\n' >&2
  exit 2
fi
phase=${5-all}
case $phase in
  all|vm-version|hex-install|hex-load|rebar-install|dependencies|backend-contract|full-exunit) ;;
  *)
    printf 'Unknown CI runner phase.\n' >&2
    exit 2
    ;;
esac

# Log the failing phase without exposing the command or its inputs.
stage=checkout-directory
trap 'status=$?; if (( status != 0 )); then printf "CI runner failed: %s (exit %d)\n" "$stage" "$status" >&2; fi' EXIT

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
cd -- "$repo"
export MIX_ENV=test

run_phase() {
  stage=$1
  case $stage in
    vm-version)
      elixir -e '
        [expected_elixir, expected_otp] = System.argv()
        otp_release = System.otp_release()
        otp_path = Path.join([to_string(:code.root_dir()), "releases", otp_release, "OTP_VERSION"])
        otp_version = otp_path |> File.read!() |> String.trim()

        unless System.version() == expected_elixir and otp_version == expected_otp do
          raise "unexpected CI runtime: Elixir #{System.version()}, OTP #{otp_version}"
        end
      ' -- "$elixir_version" "$otp_version"
      ;;
    hex-install)
      case ${otp_version%%.*} in
        22|23)
          # The newer 1.13.0 archives contain BEAM opcodes not supported by OTP 22/23.
          hex_archive=https://builds.hex.pm/installs/1.13.0/hex-2.5.4.ez
          hex_sha512=55ccc28f0e360fc097441a3c069147c81634fd2bea4d1984574c4eb53bc21895e6ce585a87c308e92cbfeb5b09761b63a92f6e41a8109f631658add6719fa4b8
          mix archive.install "$hex_archive" --sha512 "$hex_sha512" --force
          ;;
        *)
          mix local.hex --force
          ;;
      esac
      ;;
    hex-load)
      mix hex.info
      ;;
    rebar-install)
      mix local.rebar --force
      ;;
    dependencies)
      if [[ ${otp_version%%.*} == 22 ]]; then
        stage=dependency-lock
        sha256sum --check --status otp22-mix.lock.sha256
        stage=dependency-checkout
        # Never run deps.get on OTP 22: Hex 2.5.4 requires OTP 23 to unpack.
        HEX_OFFLINE=1 elixir -e '
          Mix.start()
          Mix.Local.append_archives()
          Hex.start()

          Mix.Project.in_project(:rediscl, ".", fn _ ->
            lock = Mix.Dep.Lock.read()
            deps = Mix.Dep.cached()

            unless deps != [] and Enum.all?(deps, fn dep ->
              entry = Map.get(lock, dep.app)
              dep.scm == Hex.SCM and entry != nil and
                Hex.SCM.lock_status(Keyword.put(dep.opts, :lock, entry)) == :ok
            end) do
              raise "Prepared dependencies do not match the locked test graph"
            end
          end)
        '
        return
      fi

      stage=dependency-lock
      lock_before=$(sha256sum mix.lock)
      # Mix 1.13 does not implement --check-locked.
      stage=dependency-fetch
      mix deps.get --only test
      stage=dependency-lock
      lock_after=$(sha256sum mix.lock)
      if [[ $lock_after != "$lock_before" ]]; then
        exit 1
      fi
      ;;
    backend-contract)
      REDISCL_TEST_BACKEND="$backend" REDISCL_TEST_BACKEND_MAJOR="$server_major" \
        mix test --no-start --force --only backend_contract test/rediscl_test.exs
      ;;
    full-exunit)
      mix test --exclude backend_contract
      ;;
  esac
}

if [[ $phase == all ]]; then
  for step in vm-version hex-install hex-load rebar-install dependencies backend-contract full-exunit; do
    run_phase "$step"
  done
else
  run_phase "$phase"
fi
