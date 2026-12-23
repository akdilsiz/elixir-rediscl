#!/usr/bin/env bash
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)
: "${BENCH_ARCHIVES:?Set BENCH_ARCHIVES to the directory of locked Hex tarballs}"
: "${BENCH_OUTPUT:?Set BENCH_OUTPUT to an external output directory}"
limit=${1:-1024}
case $limit in 1024|2048|4096|8192|16384|32768) ;; *) echo 'Invalid worker ceiling' >&2; exit 2;; esac
[[ $# -le 1 ]]
for tool in bwrap flock timeout ss valkey-server valkey-cli; do command -v "$tool" >/dev/null; done
elixir=${BENCH_ELIXIR:-$(dirname "$(dirname "$(readlink -f "$(command -v elixir)")")")}
erlang=${BENCH_ERLANG:-$(dirname "$(dirname "$(readlink -f "$(command -v erlc)")")")}
[[ -x $elixir/bin/elixir && -x $erlang/bin/erlc ]]
mkdir -p "$BENCH_OUTPUT"
output=$(cd "$BENCH_OUTPUT" && pwd -P)
[[ $output != "$root" && $output != "$root/"* ]]
exec 9>"$output/.startup.lock"
flock -n 9 || { echo 'Another benchmark is running'; exit 2; }
out=$(mktemp -d "$output/run.XXXXXX")
printf 'Evidence: %s\n' "$out"
net=$(readlink /proc/self/ns/net); pid=$(readlink /proc/self/ns/pid)
sources=(mix.lock)
for f in resp2/encoder resp2/simple_replies resp2 driver connection/owner work; do
  sources+=("lib/rediscl/$f.ex")
done
(cd "$root"; sha256sum "${sources[@]}") > "$out/inputs.sha256"
(cd "$here"; sha256sum launch.sh run.sh bench.exs startup.exs) > "$out/scripts.sha256"
binds=()
for f in poolboy_continued-1.6.1.tar; do
  [[ -f $BENCH_ARCHIVES/$f && ! -L $BENCH_ARCHIVES/$f ]]
  binds+=(--ro-bind "$BENCH_ARCHIVES/$f" "/harness/$f")
done
for f in run.sh bench.exs startup.exs; do
  [[ -f $here/$f && ! -L $here/$f ]]
  binds+=(--ro-bind "$here/$f" "/harness/$f")
done
for f in "${sources[@]}"; do
  [[ -f $root/$f && ! -L $root/$f ]]
  binds+=(--ro-bind "$root/$f" "/source/$f")
done
rc=0
timeout --kill-after=5s 600s bwrap --unshare-net --unshare-pid --die-with-parent --clearenv \
  --tmpfs / --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib \
  --symlink usr/lib64 /lib64 --dev /dev --proc /proc --tmpfs /tmp --tmpfs /build \
  --ro-bind "$elixir" /opt/elixir --ro-bind "$erlang" /opt/erlang \
  "${binds[@]}" --ro-bind "$out/inputs.sha256" /harness/inputs.sha256 --bind "$out" /out \
  --dir /home/synthetic --setenv HOME /home/synthetic --setenv LANG C.UTF-8 \
  --setenv PATH /opt/elixir/bin:/opt/erlang/bin:/usr/bin:/bin --chdir /source \
  /bin/bash /harness/run.sh "$net" "$pid" "$limit" >"$out/runner.log" 2>&1 || rc=$?
cat "$out/runner.log"
printf 'exit=%s\n' "$rc" > "$out/exit.log"
(cd "$out"; find . -type f ! -name evidence.sha256 -print0 | LC_ALL=C sort -z | xargs -0 sha256sum > evidence.sha256; sha256sum --strict --quiet -c evidence.sha256)
exit "$rc"
