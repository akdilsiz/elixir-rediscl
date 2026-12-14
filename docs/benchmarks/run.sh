#!/bin/bash
set -euo pipefail
umask 077

[[ -z $(ls -A -- "$HOME") && -z $(ls -A /build) ]]
[[ $(readlink /proc/self/ns/net) != "$1" && $(readlink /proc/self/ns/pid) != "$2" ]]
[[ ! -e /source/mix.exs && ! -e /source/config && ! -e /source/.git ]]
printf 'ISOLATION: empty HOME/scratch; separate net/PID namespaces; read-only source and harness allowlist\n'
(cd /source; sha256sum -c /harness/inputs.sha256)
elixir --version
printf 'OTP patch: '; cat /opt/erlang/releases/27/OTP_VERSION
# Only this private shell and its children inherit any soft-limit increase.
ceiling=${3:-1024}
case $ceiling in 1024|2048|4096|8192|16384|32768) ;; *) exit 2;; esac
prepare_stage() {
  local size=$1 need=$(( $1 + 512 ))
  local soft hard
  soft=$(ulimit -Sn); hard=$(ulimit -Hn)
  printf 'STAGE workers=%s soft=%s hard=%s required=%s\n' "$size" "$soft" "$hard" "$need"
  if [[ $soft != unlimited ]] && ((soft < need)); then
    if [[ $hard != unlimited ]] && ((hard < need)); then
      echo "BLOCKED: hard FD limit insufficient at $size"; exit 2
    fi
    ulimit -Sn "$need" || { echo 'STOP: cannot set child soft FD limit'; exit 2; }
  fi
  [[ $(ulimit -Hn) == "$hard" ]]
  printf 'LIMITS: isolated FD soft=%s hard=%s\n' "$(ulimit -Sn)" "$hard"
}
cd /build
mkdir deps
for pkg in eredis-1.7.1 poolboy-1.5.2 jason-1.4.5; do
  name=${pkg%-*}; version=${pkg##*-}; archive=/harness/$pkg.tar
  lock=$(grep "^  \"$name\":" /source/mix.lock)
  readarray -t checks < <(grep -oE '[a-f0-9]{64}' <<<"$lock")
  [[ $lock == *\""$version"\"* && ${#checks[@]} == 2 ]]
  printf '%s  %s\n' "${checks[1]}" "$archive" | sha256sum -c -
  inner=$(tar -xOf "$archive" CHECKSUM | tr 'A-F' 'a-f')
  [[ $inner == "${checks[0]}" ]]
  mkdir "deps/$name"
  tar -xOf "$archive" contents.tar.gz | tar -xz -C "deps/$name"
done
[[ -z $(find deps ! -type d ! -type f -print -quit) && -z $(find deps -iname '*.beam' -print -quit) ]]
mkdir -p deps/{eredis,poolboy,jason}/ebin
{
  erlc -I deps/eredis/include -o deps/eredis/ebin deps/eredis/src/*.erl
  erlc -o deps/poolboy/ebin deps/poolboy/src/*.erl
  cp deps/eredis/src/eredis.app.src deps/eredis/ebin/eredis.app
  cp deps/poolboy/src/poolboy.app.src deps/poolboy/ebin/poolboy.app
  mapfile -t jason < <(find deps/jason/lib -name '*.ex' -type f | LC_ALL=C sort)
  elixirc -o deps/jason/ebin "${jason[@]}"
} > /out/deps-compile.log 2>&1
check_capacity() {
  mawk -v n="$(nproc)" 'NR==1{exit !(n>=4 && $1<=n/2)}' /proc/loadavg
  mawk -v size="$size" '/^MemTotal:/{m=$2} /^MemAvailable:/{a=$2} END{exit !(a>=m/4 + 512*size && a>=4194304)}' /proc/meminfo
  df -Pk /out | mawk 'END{exit !($4>=1048576 && $5+0<95)}'
}
run_arm() (
  set -euo pipefail
  id=$1; size=$2; clients=$((size + 128)); dir=/build/$id; socket=$dir/valkey.sock
  mkdir -m 700 "$dir"
  cli() { valkey-cli --raw -s "$socket" "$@"; }
  stage=launch
  server_pid=''; reader_pid=''
  finish_arm() {
    local status=$?
    trap - EXIT
    set +e
    if [[ -n $server_pid ]]; then
      if [[ -S $socket ]]; then cli SHUTDOWN NOSAVE >/dev/null 2>&1; fi
      kill -TERM "$server_pid" 2>/dev/null || :
      wait "$server_pid" 2>/dev/null || :
    fi
    if [[ -n $reader_pid ]]; then wait "$reader_pid" 2>/dev/null || :; fi
    if ((status != 0)); then printf 'STOP: %s stage=%s exit=%s\n' "$id" "$stage" "$status" >&2; fi
    exit "$status"
  }
  trap finish_arm EXIT
  log="/out/$id-server.log"
  mkfifo -m 600 "$dir/server.pipe"
  valkey-server --port 0 --maxclients "$clients" --unixsocket "$socket" --unixsocketperm 700 \
    --save '' --appendonly no --dir "$dir" --daemonize no --logfile '' \
    --pidfile "$dir/valkey.pid" >"$dir/server.pipe" 2>&1 &
  server_pid=$!
  exec 7<"$dir/server.pipe"
  stage=ready_event
  ready=0
  while IFS= read -r -t 5 line <&7; do
    printf '%s\n' "$line" >>"$log"
    if [[ $line == *'Ready to accept connections unix'* ]]; then ready=1; break; fi
  done
  cat <&7 >>"$log" &
  reader_pid=$!
  exec 7<&-
  [[ $ready == 1 ]]
  stage=socket_mode
  [[ -S $socket && $(stat -c %a "$socket") == 700 ]]
  stage=engine_identity
  info=$(cli INFO server | tr -d '\r')
  [[ $(sed -n 's/^process_id://p' <<<"$info") == "$server_pid" ]]
  [[ $(sed -n 's/^valkey_version://p' <<<"$info") == 8.1.1 && $(cli DBSIZE) == 0 ]]
  stage=server_settings
  [[ $(cli CONFIG GET port) == $'port\n0' && $(cli CONFIG GET maxclients) == $'maxclients\n'"$clients" ]]
  [[ $(cli CONFIG GET save) == save && $(cli CONFIG GET appendonly) == $'appendonly\nno' ]]
  grep -qF 'Running mode=standalone, port=0.' "/out/$id-server.log"
  stage=sentinel
  sentinel="startup:$id:$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  [[ $(cli SET "$sentinel" preserved NX) == OK ]]
  echo "ARM $id paced: Valkey 8.1.1 standalone, TCP off, private UNIX socket, $size workers"
  rc=0
  stage=worker_measurement
  timeout "$((12 + size / 250))s" elixir -pa /build/deps/eredis/ebin -pa /build/deps/poolboy/ebin -pa /build/deps/jason/ebin -r /harness/startup.exs /harness/bench.exs paced "$id" "$socket" "$sentinel" "$size" >"/out/$id.log" 2>&1 || rc=$?
  grep -E '^(READY |SOCKET TRACE:|EREDIS TRACE:)' "/out/$id.log" || true
  stage=post_vm_cleanup
  [[ $(cli INFO clients | tr -d '\r' | sed -n 's/^connected_clients://p') == 1 ]]
  [[ $(cli GET "$sentinel") == preserved && $(cli DBSIZE) == 1 ]]
  [[ $(cli DEL "$sentinel") == 1 && $(cli EXISTS "$sentinel") == 0 && $(cli DBSIZE) == 0 ]]
  stage=shutdown
  cli SHUTDOWN NOSAVE >/dev/null
  server_rc=0
  wait "$server_pid" || server_rc=$?
  server_pid=''
  wait "$reader_pid"
  reader_pid=''
  [[ $server_rc == 0 ]]
  [[ ! -e $socket && ! -e $dir/valkey.pid ]]
  grep -qi 'ready to exit' "/out/$id-server.log"
  stage=trace_check
  echo "CLEANUP $id: sentinel preserved, DB empty, server stopped"
  ((rc == 0)) || { echo "STOP $id: BEAM exit=$rc"; exit "$rc"; }
  grep -qF 'socket_loss=%{}' "/out/$id.log"
  grep -qF 'natural_reconnect=%{}' "/out/$id.log"
  for phase in connect driver; do
    expected=ok
    if [[ $phase == driver ]]; then expected=:ok; fi
    mawk -v rows="$((size + 1))" -v expected="$expected" -F '\t' 'NR>1 && ($1!=1 || $4!=expected){bad=1} END{exit(bad || NR!=rows)}' "/out/$id-$phase.tsv"
  done
  stage=queue_samples
  mawk -v id="$id" '/^LISTENER / {for(i=1;i<=NF;i++) if($i~/^recv_q=/){split($i,b,"="); n++; if(b[2]+0>mx)mx=b[2]+0}} END{printf "QUEUE %s: samples=%d observed_max=%d\n",id,n,mx; exit(n<5)}' "/out/$id.log"
)
for size in 1024 2048 4096 8192 16384 32768; do
  check_capacity
  prepare_stage "$size"
  for repetition in 1 2 3 4; do
    check_capacity
    run_arm "n${size}-r${repetition}" "$size"
  done
  echo "PASS: workers=$size repeats=4 verified_pongs=$((4 * size))"
  if ((size == ceiling)); then break; fi
done
