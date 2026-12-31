#!/bin/bash
# Tests for gpu-to-atlas and gpu-to-windows against a fake qm. Touches no real VM.
#   tools/proxmox/test-gpu-handoff.sh
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0
FAIL=0

mkdir -p "$WORK/bin"
# The card, found by maker and model; $STATE/card overrides where it is (empty file = gone)
cat > "$WORK/bin/lspci" <<'EOF'
#!/bin/bash
[ "$2" != -s ] || { echo "0000:${3#0000:} 0c03: 1022:15b6"; exit; }
[ -f "$STATE/card" ] && cat "$STATE/card" || echo "0000:78:00.0 0300: 10de:2c02 (rev a1)"
EOF
chmod +x "$WORK/bin/lspci"
cat > "$WORK/bin/qm" <<'EOF'
#!/bin/bash
# Fake Proxmox qm. State lives in $STATE/vm/<id>/{name,status,config,hang,agent,rental}.
S="$STATE/vm"
echo "qm $*" >> "$STATE/log"
cmd="$1"; shift
case "$cmd" in
  list) echo "VMID NAME STATUS"; for d in "$S"/*/; do id=$(basename "$d"); echo "$id $(cat "$d/name") $(cat "$d/status")"; done ;;
  status) [ -d "$S/$1" ] || exit 2; echo "status: $(cat "$S/$1/status")" ;;
  config) cat "$S/$1/config" ;;
  showcmd)
    if [ -f "$S/$1/preflightfail" ]; then
      echo "stat for '/dev/disk/by-id/missing-recovery-disk' failed - No such file or directory" >&2; exit 2
    fi
    echo '/usr/bin/kvm (test command)' ;;
  shutdown) [ -f "$S/$1/hang" ] || echo stopped > "$S/$1/status" ;;
  stop) echo stopped > "$S/$1/status" ;;
  monitor) cat >/dev/null; [ -f "$S/$1/hang" ] || echo stopped > "$S/$1/status" ;;   # system_powerdown over the monitor (no guest agent)
  start)
    id="$1"
    [ -f "$S/$id/startfail" ] && { echo "start failed: test hook" >&2; exit 1; }
    if grep -Eq '^hostpci[0-9]+: *(0000:)?78:00' "$S/$id/config"; then
      for d in "$S"/*/; do o=$(basename "$d"); [ "$o" = "$id" ] && continue
        if [ "$(cat "$d/status")" = running ] && grep -Eq '^hostpci[0-9]+: *(0000:)?78:00' "$d/config"; then
          echo "start failed: device 78:00 in use by VM $o" >&2; exit 1; fi
      done
    fi
    echo running > "$S/$id/status" ;;
  set)
    id="$1"; shift
    [ -f "$S/$id/setfail" ] && { echo "set failed: config lock (test hook)" >&2; exit 1; }
    while [ "$#" -ge 2 ]; do
      case "$1" in
        --memory) sed -i.bak "s/^memory:.*/memory: $2/" "$S/$id/config" ;;
        --balloon) if grep -q '^balloon:' "$S/$id/config"; then sed -i.bak "s/^balloon:.*/balloon: $2/" "$S/$id/config"; else echo "balloon: $2" >> "$S/$id/config"; fi ;;
      esac; shift 2
    done ;;
  agent) [ "$(cat "$S/$1/agent" 2>/dev/null)" = ok ] ;;
  guest) # guest exec ID -- test -f MARKER
    id="$2"; if [ -f "$S/$id/rental" ]; then echo '{"exitcode":0,"exited":1}'; else echo '{"exitcode":1,"exited":1}'; fi ;;
esac
EOF
cat > "$WORK/bin/vzdump" <<'EOF'
#!/bin/bash
echo "vzdump $*" >> "$STATE/log"
[ -f "$STATE/vzdump-fails" ] && exit 1
exit 0
EOF
cat > "$WORK/bin/pct" <<'EOF'
#!/bin/bash
# Fake Proxmox pct. State: $STATE/ct/<id>/{status,config,pz,pzhang,startfail}. pz = active|inactive (the game service).
C="$STATE/ct"
echo "pct $*" >> "$STATE/log"
cmd="$1"; shift
case "$cmd" in
  list) echo "VMID Status Lock Name"; for d in "$C"/*/; do id=$(basename "$d"); echo "$id $(cat "$d/status") - ct$id"; done ;;
  status) [ -d "$C/$1" ] || exit 2; echo "status: $(cat "$C/$1/status")" ;;
  config) [ -d "$C/$1" ] || exit 2; cat "$C/$1/config" ;;
  set) id="$1"; shift; [ "$1" = "--memory" ] && sed -i.bak "s/^memory:.*/memory: $2/" "$C/$id/config" ;;
  shutdown|stop) echo stopped > "$C/$1/status"; echo inactive > "$C/$1/pz" ;;
  start) id="$1"; [ -f "$C/$id/startfail" ] && exit 1; echo running > "$C/$id/status"; echo active > "$C/$id/pz" ;;
  exec) id="$1"; shift; [ "$1" = "--" ] && shift
        case "$*" in
          "systemctl is-active --quiet pz.service") [ "$(cat "$C/$id/pz")" = active ] ;;
          "systemctl stop pz.service") [ -f "$C/$id/pzhang" ] || echo inactive > "$C/$id/pz" ;;
          *) exit 0 ;;
        esac ;;
esac
EOF
cat > "$WORK/bin/pvesh" <<'EOF'
#!/bin/bash
# Fake `pvesh get .../PBS-Vault/content`: behaviour comes from $STATE/pvesh-mode (absent = fails, like no pvesh at all)
echo "pvesh $*" >> "$STATE/log"
mode=$(cat "$STATE/pvesh-mode" 2>/dev/null) || exit 1
now=$(python3 -c 'import time;print(int(time.time()))')
case "$mode" in
    age:*) echo "[{\"vmid\":201,\"ctime\":$((now - ${mode#age:}))},{\"vmid\":201,\"ctime\":$((now - 90000000))}]" ;;
    other-vm:*) echo "[{\"vmid\":105,\"ctime\":$((now - ${mode#other-vm:}))}]" ;;
    future) echo "[{\"vmid\":201,\"ctime\":$((now + 100000))}]" ;;
    empty) echo "[]" ;;
    garbage) echo "not json at all" ;;
    fail) exit 1 ;;
esac
EOF
printf '#!/bin/bash\nshift\nexec "$@"\n' > "$WORK/bin/timeout"   # timeout(1) is not on macOS
printf '#!/bin/bash\nexit 0\n' > "$WORK/bin/sleep"
printf '#!/bin/bash\necho 2026-01-01T00:00:00-08:00\n' > "$WORK/bin/date"   # gpu-salad-schedule logs with GNU date --iso-8601
# flock(1) is not on macOS: a Python stand-in with the same flags the scripts use
# (--close --nonblock --conflict-exit-code N FILE cmd...): lock held by this parent while cmd runs.
cat > "$WORK/bin/flock" <<'EOF'
#!/usr/bin/env python3
import fcntl, subprocess, sys
a = sys.argv[1:]; conflict = 1
while a and a[0].startswith("--"):
    if a[0] == "--conflict-exit-code": conflict = int(a[1]); a = a[2:]
    else: a = a[1:]
fh = open(a[0], "a")
try: fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError: sys.exit(conflict)
sys.exit(subprocess.call(a[1:], close_fds=True))
EOF
# curl stand-in: records alerts instead of sending them
cat > "$WORK/bin/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "$STATE/alerts"
exit 0
EOF
chmod +x "$WORK/bin/"*

echo 'GPU_ALERT_URL=http://alert.test/topic' > "$WORK/alert.env"
alerts() { [ -f "$STATE/alerts" ] && wc -l < "$STATE/alerts" | tr -d ' ' || echo 0; }

mkvm() { # id name status mem hostpci...
    local id="$1" name="$2" status="$3" mem="$4"; shift 4
    mkdir -p "$STATE/vm/$id"
    echo "$name" > "$STATE/vm/$id/name"; echo "$status" > "$STATE/vm/$id/status"
    { echo "name: $name"; echo "memory: $mem"; local i=0; for h in "$@"; do echo "hostpci$i: $h"; i=$((i+1)); done; } > "$STATE/vm/$id/config"
}

# Baseline mirrors the host: 201, 202, 206, 207 map the 5080; 204/205 do not. Salad is running.
setup() {
    STATE=$(mktemp -d "$WORK/state.XXXXXX"); export STATE; : > "$STATE/log"
    export OWNER_FILE="$STATE/previous-owner"
    mkvm 201 Docker-Heavy stopped 12288 "0000:78:00,pcie=1,x-vga=1"
    mkvm 202 Windows stopped 16384 "0000:78:00.0,pcie=1,x-vga=1" "0000:78:00.1,pcie=1"
    mkvm 204 atlas-school-bridge stopped 1536
    mkvm 205 home-assistant running 3072
    mkvm 206 revenue-gpu stopped 16384 "0000:78:00,pcie=1,x-vga=1"
    mkvm 207 salad-gpu running 18432 "0000:78:00.0,pcie=1,x-vga=1" "0000:78:00.1,pcie=1"
    echo 202 > "$OWNER_FILE"
    mkvm 105 docker-main running 5120
    mkdir -p "$STATE/ct/102" "$STATE/ct/200"
    echo running > "$STATE/ct/102/status"; echo "memory: 512" > "$STATE/ct/102/config"
    echo stopped > "$STATE/ct/200/status"; echo "memory: 3072" > "$STATE/ct/200/config"; echo inactive > "$STATE/ct/200/pz"
    export PZ_MEMTOTAL_MB=31572
}

run() { # run <script> [args]  -> sets OUT and RC
    local script="$1"; shift
    OUT=$(PATH="$WORK/bin:$PATH" GPU_HANDOFF_LIB="$HERE/gpu-handoff-lib" GPU_LOCK_FILE="$WORK/handoff.lock" \
        GPU_ALERT_ENV="$WORK/alert.env" GPU_LAST_ERROR_FILE="$WORK/last-error" bash "$HERE/$script" "$@" 2>&1); RC=$?
}
status_of() { cat "$STATE/vm/$1/status"; }
mem_of() { awk '/^memory:/ {print $2}' "$STATE/vm/$1/config"; }
logged() { grep -q "$1" "$STATE/log"; }

check() { # check <description> <condition-exit-code>
    if [ "$2" -eq 0 ]; then PASS=$((PASS+1)); echo "  ok   $1"; else FAIL=$((FAIL+1)); echo "  FAIL $1"; echo "$OUT" | sed 's/^/       | /'; fi
}
t() { echo; echo "$1"; }

t "atlas: Salad running -> Salad stopped cleanly, 201 started, stale restore target removed"
setup; run gpu-to-atlas
check "exit 0" "$RC"
[ "$(status_of 207)" = stopped ]; check "VM 207 stopped" $?
[ "$(status_of 201)" = running ]; check "VM 201 running" $?
[ ! -f "$OWNER_FILE" ]; check "previous-owner file removed" $?
[ "$(mem_of 202)" = 16384 ] && [ "$(mem_of 204)" = 2048 ] && [ "$(mem_of 205)" = 4096 ]; check "normal memory profile applied" $?
! logged "vzdump"; check "no backup of 201 (it is the target)" $?
[ "$(mem_of 201)" = 12288 ]; check "VM 201 memory is 12288" $?

t "atlas: stopped 201 left at the old 2048 MB is raised to 12288 before it starts"
setup; sed -i.bak "s/^memory:.*/memory: 2048/" "$STATE/vm/201/config"; run gpu-to-atlas
check "exit 0" "$RC"
[ "$(mem_of 201)" = 12288 ] && [ "$(status_of 201)" = running ]; check "201 raised to 12288 and running" $?

t "atlas: Salad hangs on shutdown -> refuses, 201 not started"
setup; touch "$STATE/vm/207/hang"; run gpu-to-atlas
[ "$RC" -ne 0 ]; check "non-zero exit" $?
[ "$(status_of 207)" = running ] && [ "$(status_of 201)" = stopped ]; check "207 untouched, 201 not started" $?
! logged "qm stop 207"; check "never force-stopped Salad" $?

t "atlas: active rental on 206 -> refuses before stopping anything"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/206/status"; echo ok > "$STATE/vm/206/agent"; touch "$STATE/vm/206/rental"
run gpu-to-atlas
[ "$RC" -ne 0 ]; check "non-zero exit" $?
[ "$(status_of 206)" = running ] && [ "$(status_of 201)" = stopped ]; check "206 still running, 201 not started" $?

t "atlas: 206 running, agent unreachable -> refuses"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/206/status"
run gpu-to-atlas
[ "$RC" -ne 0 ] && [ "$(status_of 206)" = running ]; check "refused, 206 untouched" $?

t "atlas: 206 running, no rental -> stopped, then 201 starts"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/206/status"; echo ok > "$STATE/vm/206/agent"
run gpu-to-atlas
[ "$RC" -eq 0 ] && [ "$(status_of 206)" = stopped ] && [ "$(status_of 201)" = running ]; check "206 stopped, 201 running" $?

t "atlas: a hung gaming VM (202) is force-stopped like before"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/202/status"; touch "$STATE/vm/202/hang"
run gpu-to-atlas
[ "$RC" -eq 0 ] && logged "qm stop 202" && [ "$(status_of 201)" = running ]; check "force-stopped 202, started 201" $?

t "atlas: unknown future GPU VM (209) is found and stopped"
setup; echo stopped > "$STATE/vm/207/status"; mkvm 209 new-gpu-vm running 4096 "78:00.0,pcie=1"
run gpu-to-atlas
[ "$RC" -eq 0 ] && [ "$(status_of 209)" = stopped ] && [ "$(status_of 201)" = running ]; check "209 discovered, stopped; 201 running" $?

t "a VM that would take other hardware is refused before anything stops"
setup; mkvm 201 Docker-Heavy stopped 12288 "0000:01:00,pcie=1,x-vga=1"; run gpu-to-atlas
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = running ] && ! logged "qm start 201"; check "old card address: refused, Salad keeps running" $?
setup; mkvm 202 Windows stopped 16384 "0000:78:00.0,pcie=1" "0000:12:00.0,pcie=1"; run gpu-to-pz
[ "$RC" -eq 3 ] && ! logged "qm start 202"; check "network card in the list: refused" $?
t "the card moved to 79:00, or is gone"
setup; echo "0000:79:00.0 0300: 10de:2c02 (rev a1)" > "$STATE/card"; run gpu-to-atlas
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = running ]; check "moved, VMs not corrected yet: refused" $?
setup; : > "$STATE/card"; run gpu-to-atlas
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = running ]; check "gone: refused" $?

t "atlas: a hostpci mapping= VM is flagged"
setup; echo stopped > "$STATE/vm/207/status"; mkvm 210 mapped stopped 2048 "mapping=rtx,pcie=1"
run gpu-to-atlas
echo "$OUT" | grep -q "VM 210 uses a hostpci resource mapping"; check "warning printed" $?

t "atlas: already on 201 and nothing else running -> succeeds without restarting"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/201/status"
run gpu-to-atlas
[ "$RC" -eq 0 ] && ! logged "qm start 201"; check "no second start" $?

t "atlas --dry-run: reports the plan, changes nothing"
setup; run gpu-to-atlas --dry-run
[ "$RC" -eq 0 ] && echo "$OUT" | grep -q "would shut down VM 207 cleanly"; check "plan printed" $?
echo "$OUT" | grep -q "no changes made" && ! echo "$OUT" | grep -q "GPU switched"; check "ends with the no-changes line, not a success claim" $?
[ "$(status_of 207)" = running ] && [ "$(status_of 201)" = stopped ] && [ -f "$OWNER_FILE" ]; check "state unchanged (207 running, file kept)" $?
! grep -Eq "qm (shutdown|stop|start|set)|vzdump" "$STATE/log"; check "no mutating command issued" $?

t "windows: 201 running + Salad running -> backup, both stopped, 202 started with gaming memory"
setup; echo running > "$STATE/vm/201/status"; run gpu-to-windows
[ "$RC" -eq 0 ]; check "exit 0" $?
logged "vzdump 201"; check "201 backed up first" $?
[ "$(status_of 201)" = stopped ] && [ "$(status_of 207)" = stopped ] && [ "$(status_of 202)" = running ]; check "201 and 207 stopped, 202 running" $?
[ "$(mem_of 202)" = 16384 ] && [ "$(mem_of 204)" = 1536 ] && [ "$(mem_of 205)" = 3072 ]; check "gaming memory profile applied" $?
[ ! -f "$OWNER_FILE" ]; check "previous-owner file removed (gap fixed)" $?
b=$(grep -n "vzdump 201" "$STATE/log" | head -1 | cut -d: -f1); s=$(grep -n "qm shutdown 201" "$STATE/log" | head -1 | cut -d: -f1)
[ -n "$b" ] && [ -n "$s" ] && [ "$b" -lt "$s" ]; check "backup ran before 201 was shut down" $?

t "windows: backup fails -> 201 is not stopped"
setup; echo running > "$STATE/vm/201/status"; touch "$STATE/vzdump-fails"; run gpu-to-windows
[ "$RC" -ne 0 ] && [ "$(status_of 201)" = running ] && [ "$(status_of 202)" = stopped ]; check "aborted before stopping 201" $?

t "windows: Salad hangs -> refuses"
setup; touch "$STATE/vm/207/hang"; run gpu-to-windows
[ "$RC" -ne 0 ] && [ "$(status_of 202)" = stopped ] && ! logged "qm stop 207"; check "refused, never force-stopped Salad, 202 not started" $?

t "lock: a second handoff while one runs is refused, with one alert, and changes nothing"
setup
python3 "$WORK/bin/flock" --nonblock "$WORK/handoff.lock" sleep 15 & HOLD=$!; sleep 1
run gpu-to-atlas
[ "$RC" -eq 3 ] && echo "$OUT" | grep -q "another GPU handoff is already running"; check "refused with the lock message (exit 3)" $?
[ "$(status_of 207)" = running ] && [ "$(status_of 201)" = stopped ] && ! grep -Eq "qm (shutdown|stop|start|set)|vzdump" "$STATE/log"; check "no VM touched" $?
[ "$(alerts)" = 1 ] && grep -q "refused" "$STATE/alerts"; check "exactly one alert, saying refused" $?
kill $HOLD 2>/dev/null; wait $HOLD 2>/dev/null

t "lock: a dry run takes no lock and sends no alert"
setup
python3 "$WORK/bin/flock" --nonblock "$WORK/handoff.lock" sleep 10 & HOLD=$!; sleep 1
run gpu-to-atlas --dry-run
[ "$RC" -eq 0 ] && echo "$OUT" | grep -q "no changes made"; check "dry run works while another handoff holds the lock" $?
[ "$(alerts)" = 0 ]; check "no alert" $?
kill $HOLD 2>/dev/null; wait $HOLD 2>/dev/null

t "alerts: a handoff that works is silent"
setup; run gpu-to-atlas
[ "$RC" -eq 0 ] && [ "$(alerts)" = 0 ]; check "success, no alert" $?

t "alerts: a refusal sends one alert that says why"
setup; touch "$STATE/vm/207/hang"; run gpu-to-atlas
[ "$RC" -ne 0 ] && [ "$(alerts)" = 1 ] && grep -q "did not stop cleanly" "$STATE/alerts"; check "one alert naming the reason" $?

t "alerts: no alert url configured -> refusal still works, nothing sent"
setup; touch "$STATE/vm/207/hang"; : > "$WORK/alert.env"; run gpu-to-atlas
[ "$RC" -ne 0 ] && [ "$(alerts)" = 0 ]; check "refused quietly" $?
echo 'GPU_ALERT_URL=http://alert.test/topic' > "$WORK/alert.env"

t "lock: a caller that already holds the lock (gpu-salad-schedule) does not deadlock its child"
setup
python3 "$WORK/bin/flock" --nonblock "$WORK/handoff.lock" env GPU_HANDOFF_LOCK_HELD=1 PATH="$WORK/bin:$PATH" GPU_HANDOFF_LIB="$HERE/gpu-handoff-lib" GPU_LOCK_FILE="$WORK/handoff.lock" GPU_ALERT_ENV="$WORK/alert.env" bash "$HERE/gpu-to-atlas" >/dev/null 2>&1; RC=$?; OUT=""
[ "$RC" -eq 0 ] && [ "$(status_of 201)" = running ]; check "child ran under the parent's lock" $?

t "salad schedule: refused while a handoff runs, one alert; a failing run alerts once, with its own reason"
setup
python3 "$WORK/bin/flock" --nonblock "$WORK/handoff.lock" sleep 15 & HOLD=$!; sleep 1
run gpu-salad-schedule start
[ "$RC" -eq 3 ] && echo "$OUT" | grep -q "another GPU handoff is already running"; check "refused with the lock message (exit 3)" $?
[ "$(alerts)" = 1 ] && grep -q "refused" "$STATE/alerts"; check "one refusal alert" $?
kill $HOLD 2>/dev/null; wait $HOLD 2>/dev/null
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/201/status"; echo running > "$STATE/vm/202/status"
run gpu-salad-schedule start
[ "$RC" -ne 0 ] && [ "$(alerts)" = 1 ] && grep -q "multiple shared-GPU VMs" "$STATE/alerts" && ! grep -q "already running" "$STATE/alerts"; check "failure alerts once with its own reason, not a false lock message" $?

t "morning return: Salad running -> Salad stopped, GPU handed to ATLAS (not to the recorded prior owner)"
setup; echo 202 > "$OWNER_FILE"
OUT=$(PATH="$WORK/bin:$PATH" GPU_STATE_DIR="$STATE" GPU_SBIN="$HERE" GPU_HANDOFF_LIB="$HERE/gpu-handoff-lib" GPU_LOCK_FILE="$WORK/handoff.lock" GPU_ALERT_ENV="$WORK/alert.env" GPU_LAST_ERROR_FILE="$WORK/last-error" bash "$HERE/gpu-salad-schedule" morning 2>&1); RC=$?
[ "$RC" -eq 0 ]; check "exit 0" $?
[ "$(status_of 207)" = stopped ] && [ "$(status_of 201)" = running ] && [ "$(status_of 202)" = stopped ]; check "207 stopped, 201 running, 202 not started" $?
[ ! -f "$OWNER_FILE" ]; check "recorded prior owner cleared" $?
[ "$(alerts)" = 0 ]; check "no alert on success" $?

t "morning return: Salad not running (a game is on) -> nothing is touched"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/202/status"
OUT=$(PATH="$WORK/bin:$PATH" GPU_STATE_DIR="$STATE" GPU_SBIN="$HERE" GPU_HANDOFF_LIB="$HERE/gpu-handoff-lib" GPU_LOCK_FILE="$WORK/handoff.lock" GPU_ALERT_ENV="$WORK/alert.env" GPU_LAST_ERROR_FILE="$WORK/last-error" bash "$HERE/gpu-salad-schedule" morning 2>&1); RC=$?
[ "$RC" -eq 0 ] && echo "$OUT" | grep -q "leaving the GPU as it is"; check "says it is leaving the GPU alone" $?
[ "$(status_of 202)" = running ] && [ "$(status_of 201)" = stopped ] && ! grep -Eq "qm (shutdown|stop|start|set)|vzdump" "$STATE/log"; check "Windows still running, no VM command issued" $?

t "morning return: Salad hangs on shutdown -> refuses, ATLAS not started, one alert"
setup; touch "$STATE/vm/207/hang"
OUT=$(PATH="$WORK/bin:$PATH" GPU_STATE_DIR="$STATE" GPU_SBIN="$HERE" GPU_HANDOFF_LIB="$HERE/gpu-handoff-lib" GPU_LOCK_FILE="$WORK/handoff.lock" GPU_ALERT_ENV="$WORK/alert.env" GPU_LAST_ERROR_FILE="$WORK/last-error" bash "$HERE/gpu-salad-schedule" morning 2>&1); RC=$?
[ "$RC" -ne 0 ] && [ "$(status_of 201)" = stopped ] && [ "$(status_of 207)" = running ]; check "refused, Salad left running, ATLAS not started" $?
[ "$(alerts)" = 1 ]; check "one alert" $?

t "pre-switch backup: skipped only when the newest VM 201 backup is provably under 12 h old; any doubt backs up"
fresh_run() { # fresh_run <pvesh-mode> [env...]  (201 running, Salad running -> gpu-to-windows)
    local mode="$1"; shift
    setup; echo running > "$STATE/vm/201/status"; [ -n "$mode" ] && echo "$mode" > "$STATE/pvesh-mode"
    OUT=$(env "$@" PATH="$WORK/bin:$PATH" GPU_HANDOFF_LIB="$HERE/gpu-handoff-lib" GPU_LOCK_FILE="$WORK/handoff.lock" \
        GPU_ALERT_ENV="$WORK/alert.env" GPU_LAST_ERROR_FILE="$WORK/last-error" bash "$HERE/gpu-to-windows" 2>&1); RC=$?
}
salad_start() { # salad_start <pvesh-mode>: VM 201 owns the GPU and is running, Salad is stopped
    setup; echo running > "$STATE/vm/201/status"; echo 201 > "$OWNER_FILE"; echo stopped > "$STATE/vm/207/status"; echo "$1" > "$STATE/pvesh-mode"
    OUT=$(PATH="$WORK/bin:$PATH" GPU_STATE_DIR="$STATE" GPU_SBIN="$HERE" GPU_HANDOFF_LIB="$HERE/gpu-handoff-lib" GPU_LOCK_FILE="$WORK/handoff.lock" GPU_ALERT_ENV="$WORK/alert.env" GPU_LAST_ERROR_FILE="$WORK/last-error" bash "$HERE/gpu-salad-schedule" start 2>&1); RC=$?
}
fresh_run age:7200 X=1
[ "$RC" -eq 0 ] && ! logged "vzdump" && [ "$(status_of 201)" = stopped ] && [ "$(status_of 202)" = running ]; check "2 h old backup: no vzdump, handoff still completes" $?
echo "$OUT" | grep -q "Skipping the backup of Docker-Heavy 201"; check "says it skipped, and why" $?
fresh_run age:43000 X=1
[ "$RC" -eq 0 ] && ! logged "vzdump"; check "11 h 56 min old backup: still skipped" $?
fresh_run age:44000 X=1
[ "$RC" -eq 0 ] && logged "vzdump 201"; check "12 h 13 min old backup: backs up" $?
fresh_run age:7200 GPU_BACKUP_MAX_AGE_HOURS=0
logged "vzdump 201"; check "limit set to 0 turns the skip off: backs up" $?
fresh_run age:7200 GPU_BACKUP_MAX_AGE_HOURS=1
logged "vzdump 201"; check "limit 1 h with a 2 h old backup: backs up" $?
fresh_run empty X=1
logged "vzdump 201"; check "no backups listed: backs up" $?
fresh_run garbage X=1
logged "vzdump 201"; check "unreadable listing: backs up" $?
fresh_run fail X=1
logged "vzdump 201"; check "listing command fails: backs up" $?
fresh_run "" X=1
logged "vzdump 201"; check "no listing available at all: backs up" $?
fresh_run future X=1
logged "vzdump 201"; check "backup dated in the future (clock skew): backs up" $?
fresh_run other-vm:60 X=1
logged "vzdump 201"; check "a fresh backup of a different VM does not count: backs up" $?
setup; echo running > "$STATE/vm/201/status"; echo age:7200 > "$STATE/pvesh-mode"; run gpu-to-windows --dry-run
echo "$OUT" | grep -q "would skip the backup of VM 201"; check "dry run reports the skip" $?
[ "$(status_of 201)" = running ]; check "dry run starts and stops nothing" $?
salad_start age:7200
[ "$RC" -eq 0 ] && ! logged "vzdump" && [ "$(status_of 207)" = running ] && [ "$(status_of 201)" = stopped ]; check "salad start: fresh backup skipped, Salad still started, 201 stopped" $?
salad_start age:90000
[ "$RC" -eq 0 ] && logged "vzdump 201" && [ "$(status_of 207)" = running ]; check "salad start: 25 h old backup -> backs up first" $?
salad_start fail
[ "$RC" -eq 0 ] && logged "vzdump 201"; check "salad start: listing fails -> backs up" $?

salad() { # salad <action>: gpu-salad-schedule against the repo copies of the gpu-to-* scripts
    OUT=$(PATH="$WORK/bin:$PATH" GPU_STATE_DIR="$STATE" GPU_SBIN="$HERE" GPU_HANDOFF_LIB="$HERE/gpu-handoff-lib" GPU_LOCK_FILE="$WORK/handoff.lock" GPU_ALERT_ENV="$WORK/alert.env" GPU_LAST_ERROR_FILE="$WORK/last-error" bash "$HERE/gpu-salad-schedule" "$@" 2>&1); RC=$?
}

t "exit codes: refusals exit 3, so gpu-web can tell them from failures"
setup; touch "$STATE/vm/207/hang"; run gpu-to-atlas
[ "$RC" -eq 3 ]; check "Salad will not stop -> exit 3" $?
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/206/status"; echo ok > "$STATE/vm/206/agent"; touch "$STATE/vm/206/rental"; run gpu-to-windows
[ "$RC" -eq 3 ]; check "active rental -> exit 3" $?
setup; echo running > "$STATE/vm/201/status"; touch "$STATE/vzdump-fails"; run gpu-to-windows
[ "$RC" -ne 0 ] && [ "$RC" -ne 3 ]; check "a failed backup is a failure, not a refusal" $?

t "memory: a non-target VM whose memory cannot be set no longer strands the GPU"
setup; touch "$STATE/vm/204/setfail"; sed -i.bak "s/^memory:.*/memory: 1024/" "$STATE/vm/204/config"; run gpu-to-atlas
[ "$RC" -eq 0 ] && [ "$(status_of 201)" = running ] && [ "$(status_of 207)" = stopped ]; check "201 still started" $?
echo "$OUT" | grep -q "could not set VM 204 memory"; check "warning names the VM" $?

t "memory: the target's memory failing refuses before anything is stopped"
setup; sed -i.bak "s/^memory:.*/memory: 2048/" "$STATE/vm/201/config"; touch "$STATE/vm/201/setfail"; run gpu-to-atlas
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = running ] && [ "$(status_of 201)" = stopped ]; check "refused, Salad still running" $?
! grep -Eq "qm (shutdown|stop|start)|vzdump" "$STATE/log"; check "no VM stopped or started" $?
[ "$(alerts)" = 1 ] && grep -q "nothing was stopped" "$STATE/alerts"; check "one alert with the reason" $?

t "memory: a running non-target VM that hangs is left alone, never force-stopped"
setup; echo running > "$STATE/vm/204/status"; sed -i.bak "s/^memory:.*/memory: 2048/" "$STATE/vm/204/config"; touch "$STATE/vm/204/hang"; run gpu-to-windows
[ "$RC" -eq 0 ] && [ "$(status_of 202)" = running ]; check "202 started anyway" $?
! logged "qm stop 204" && [ "$(status_of 204)" = running ] && [ "$(mem_of 204)" = 2048 ]; check "204 not force-stopped, memory unchanged" $?

t "memory: a running non-target VM that will not start again does not stop the handoff"
setup; echo running > "$STATE/vm/204/status"; sed -i.bak "s/^memory:.*/memory: 2048/" "$STATE/vm/204/config"; touch "$STATE/vm/204/startfail"; run gpu-to-windows
[ "$RC" -eq 0 ] && [ "$(status_of 202)" = running ] && [ "$(mem_of 204)" = 1536 ]; check "202 running, 204 changed" $?
echo "$OUT" | grep -q "VM 204 did not start again"; check "warning says to start it by hand" $?

t "memory: the target is sized before release (order in the log)"
setup; sed -i.bak "s/^memory:.*/memory: 18432/" "$STATE/vm/202/config"; run gpu-to-windows
a=$(grep -n "qm set 202" "$STATE/log" | head -1 | cut -d: -f1); b=$(grep -n "qm shutdown 207" "$STATE/log" | head -1 | cut -d: -f1)
[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] && [ "$(mem_of 202)" = 16384 ]; check "202 set to 16384 before Salad was stopped" $?

t "salad start fails: the owner it stopped gets the GPU back"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/201/status"; rm -f "$OWNER_FILE"; touch "$STATE/vm/207/startfail"; echo age:60 > "$STATE/pvesh-mode"
salad start
[ "$RC" -ne 0 ] && [ "$(status_of 201)" = running ] && [ "$(status_of 207)" = stopped ]; check "201 running again" $?
[ "$(status_of 205)" = running ]; check "Home Assistant back too (gpu-to-atlas starts it)" $?
[ ! -f "$OWNER_FILE" ]; check "restore target cleared" $?
[ "$(alerts)" = 1 ] && grep -q "went back to VM 201" "$STATE/alerts"; check "one alert saying it went back" $?

t "salad start fails with no GPU VM running: nothing is started except Home Assistant"
setup; echo stopped > "$STATE/vm/207/status"; touch "$STATE/vm/207/startfail"
salad start
[ "$RC" -ne 0 ] && [ "$(status_of 201)" = stopped ] && [ "$(status_of 202)" = stopped ] && [ "$(status_of 205)" = running ]; check "201/202 left off, 205 restarted" $?
grep -q "no VM had the GPU before" "$STATE/alerts"; check "alert says so" $?

t "salad start: the owner will not shut down -> refusal (exit 3), Salad not started"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/202/status"; touch "$STATE/vm/202/hang"
salad start
[ "$RC" -eq 3 ] && [ "$(status_of 202)" = running ] && [ "$(status_of 207)" = stopped ]; check "refused, game left running" $?

t "salad stop (restore_owner) uses GPU_SBIN and restores the recorded owner"
setup; echo 202 > "$OWNER_FILE"
salad stop
[ "$RC" -eq 0 ] && [ "$(status_of 207)" = stopped ] && [ "$(status_of 202)" = running ] && [ ! -f "$OWNER_FILE" ]; check "Salad stopped, 202 running, file cleared" $?
setup; echo 206 > "$OWNER_FILE"
salad stop
[ "$RC" -eq 0 ] && [ "$(status_of 206)" = running ] && [ "$(status_of 207)" = stopped ]; check "recorded 206 restored through gpu-to-revenue" $?

t "revenue: rebuilt on the lib (lock, stops Salad, backs up 201, leaves 201 memory alone)"
setup; echo running > "$STATE/vm/201/status"; run gpu-to-revenue
[ "$RC" -eq 0 ] && [ "$(status_of 206)" = running ] && [ "$(status_of 207)" = stopped ] && [ "$(status_of 201)" = stopped ]; check "206 running, 207 and 201 stopped" $?
logged "vzdump 201" && [ "$(mem_of 201)" = 12288 ] && [ "$(mem_of 206)" = 16384 ]; check "201 backed up, not shrunk to 2048; 206 at 16384" $?
setup; run gpu-to-revenue --dry-run
[ "$RC" -eq 0 ] && ! grep -Eq "qm (shutdown|stop|start|set)|vzdump" "$STATE/log"; check "dry run changes nothing" $?
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/206/status"; run gpu-to-revenue
[ "$RC" -eq 0 ] && ! logged "qm start"; check "already running -> nothing to do" $?
python3 "$WORK/bin/flock" --nonblock "$WORK/handoff.lock" sleep 10 & HOLD=$!; sleep 1
setup; run gpu-to-revenue
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = running ]; check "takes the shared lock" $?
kill $HOLD 2>/dev/null; wait $HOLD 2>/dev/null

t "missing target disk: refuse before stopping any VM or starting a backup"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/201/status"; touch "$STATE/vm/202/preflightfail"
run gpu-to-windows
[ "$RC" -eq 3 ] && [ "$(status_of 201)" = running ]; check "Windows refuses and ATLAS stays running" $?
! grep -Eq 'qm (shutdown|stop|start)|vzdump' "$STATE/log"; check "no disruptive command ran" $?
echo "$OUT" | grep -q 'missing-recovery-disk'; check "refusal includes the missing disk reason" $?
[ "$(alerts)" = 1 ] && grep -q 'startup preflight' "$STATE/alerts"; check "phone alert includes the reason" $?
setup; touch "$STATE/vm/201/preflightfail"; run gpu-to-atlas
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = running ]; check "ATLAS refuses and Salad stays running" $?
setup; rm -f "$OWNER_FILE"; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/202/status"; touch "$STATE/vm/207/preflightfail"
salad start
[ "$RC" -eq 3 ] && [ "$(status_of 202)" = running ] && [ ! -f "$STATE/previous-owner" ]; check "Salad refuses before saving owner or stopping Windows" $?
setup; echo 202 > "$OWNER_FILE"; touch "$STATE/vm/202/preflightfail"; salad stop
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = running ] && [ -f "$OWNER_FILE" ]; check "manual return refuses without stopping Salad or losing owner" $?
setup; touch "$STATE/vm/201/preflightfail"; salad morning
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = running ]; check "morning return refuses without stopping Salad" $?

t "PZ mode: Salad running -> Windows at 12 GB, CT 200 at 9 GB running, server active"
setup; run gpu-to-pz
[ "$RC" -eq 0 ]; check "exit 0" $?
[ "$(status_of 202)" = running ] && [ "$(mem_of 202)" = 12288 ] && [ "$(status_of 207)" = stopped ]; check "Windows running at 12288, Salad stopped" $?
[ "$(cat "$STATE/ct/200/status")" = running ] && grep -q '^memory: 9216' "$STATE/ct/200/config" && [ "$(cat "$STATE/ct/200/pz")" = active ]; check "CT 200 running at 9216 with the server active" $?
echo "$OUT" | grep -q "PZ budget: .* left"; check "budget line printed" $?

t "PZ mode: docker-main still at 6 GB -> refuse before stopping anything"
setup; sed -i.bak "s/^memory:.*/memory: 6144/" "$STATE/vm/105/config"; run gpu-to-pz
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = running ] && ! grep -Eq 'qm (shutdown|stop|start|set)|pct (set|start|shutdown)' "$STATE/log"; check "refused (3), Salad still running, nothing changed" $?
echo "$OUT" | grep -q "docker-main"; check "reason names docker-main" $?

t "PZ mode: not enough RAM overall -> refuse"
setup; PZ_MEMTOTAL_MB=28000 run gpu-to-pz
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = running ]; check "refused on the budget, nothing stopped" $?

t "PZ mode: dry run changes nothing"
setup; run gpu-to-pz --dry-run
[ "$RC" -eq 0 ] && ! grep -Eq 'qm (shutdown|stop|start|set)|pct (set|start|shutdown)|vzdump' "$STATE/log"; check "dry run issued no mutating command" $?
echo "$OUT" | grep -q "no changes made\|dry run"; check "says it is a dry run" $?

t "PZ mode: Windows already running at 16 GB -> restarted at 12 GB"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/202/status"; run gpu-to-pz
[ "$RC" -eq 0 ] && [ "$(mem_of 202)" = 12288 ] && [ "$(status_of 202)" = running ] && logged "qm shutdown 202"; check "202 restarted at 12288" $?

t "WIN from PZ mode: server stopped and CT shrunk BEFORE Windows is restarted at 16 GB"
setup; run gpu-to-pz; run gpu-to-windows
[ "$RC" -eq 0 ] && [ "$(mem_of 202)" = 16384 ] && [ "$(status_of 202)" = running ]; check "Windows back at 16384 and running" $?
[ "$(cat "$STATE/ct/200/status")" = stopped ] && grep -q '^memory: 3072' "$STATE/ct/200/config"; check "CT 200 stopped and back to 3072" $?
a=$(grep -n "pct exec 200 -- systemctl stop pz.service" "$STATE/log" | tail -1 | cut -d: -f1); b=$(grep -n "qm shutdown 202" "$STATE/log" | tail -1 | cut -d: -f1)
[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; check "server stopped before Windows was shut down" $?

t "WIN with Windows running at some other size: left alone as before"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/202/status"; sed -i.bak "s/^memory:.*/memory: 18432/" "$STATE/vm/202/config"; run gpu-to-windows
[ "$RC" -eq 0 ] && ! logged "qm shutdown 202" && [ "$(mem_of 202)" = 18432 ]; check "not restarted" $?

t "ATLAS from PZ mode: the server is saved and CT 200 shrunk first"
setup; run gpu-to-pz; run gpu-to-atlas
[ "$RC" -eq 0 ] && [ "$(status_of 201)" = running ] && [ "$(status_of 202)" = stopped ]; check "ATLAS running, Windows stopped" $?
[ "$(cat "$STATE/ct/200/status")" = stopped ] && grep -q '^memory: 3072' "$STATE/ct/200/config"; check "CT 200 stopped and at 3072" $?

t "Salad start from PZ mode: PZ mode is turned off before the owner is stopped"
setup; run gpu-to-pz; echo stopped > "$STATE/vm/207/status"; rm -f "$OWNER_FILE"; salad start
[ "$RC" -eq 0 ] && [ "$(status_of 207)" = running ] && [ "$(cat "$STATE/ct/200/status")" = stopped ]; check "Salad running, CT 200 stopped" $?
a=$(grep -n "pct exec 200 -- systemctl stop pz.service" "$STATE/log" | tail -1 | cut -d: -f1); b=$(grep -n "qm monitor 202\|qm shutdown 202" "$STATE/log" | tail -1 | cut -d: -f1)
[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; check "server stopped before Windows" $?

t "server will not stop -> every handoff refuses and shrinks nothing"
setup; run gpu-to-pz; touch "$STATE/ct/200/pzhang"; echo running > "$STATE/vm/202/status"
run gpu-to-atlas
[ "$RC" -eq 3 ] && [ "$(status_of 202)" = running ] && grep -q '^memory: 9216' "$STATE/ct/200/config"; check "ATLAS refuses, Windows and CT 200 untouched" $?
run gpu-to-windows
[ "$RC" -eq 3 ] && grep -q '^memory: 9216' "$STATE/ct/200/config"; check "WIN refuses too" $?

t "PZ mode: the CT will not start -> Windows stays up, exit 1"
setup; touch "$STATE/ct/200/startfail"; run gpu-to-pz
[ "$RC" -eq 1 ] && [ "$(status_of 202)" = running ]; check "exit 1 with Windows running" $?

t "no CT 200 at all: normal handoffs are unaffected"
setup; rm -rf "$STATE/ct/200"; run gpu-to-windows
[ "$RC" -eq 0 ] && [ "$(status_of 202)" = running ]; check "WIN works without CT 200" $?

t "a 3 GB server (normal size) keeps running through WIN"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/ct/200/status"; echo active > "$STATE/ct/200/pz"; run gpu-to-windows
[ "$RC" -eq 0 ] && [ "$(cat "$STATE/ct/200/status")" = running ] && ! logged "pct exec 200 -- systemctl stop"; check "server not stopped, CT not resized" $?

t "PZ pressed twice: second press is a no-op for the server"
setup; run gpu-to-pz; : > "$STATE/log"; run gpu-to-pz
[ "$RC" -eq 0 ] && ! logged "pct exec 200 -- systemctl stop" && ! logged "qm shutdown 202"; check "no server stop, no Windows restart" $?
echo "$OUT" | grep -q "Already in PZ mode"; check "says so" $?

t "PZ mode: Windows restart fails -> CT 200 is NOT grown"
setup; echo stopped > "$STATE/vm/207/status"; echo running > "$STATE/vm/202/status"; touch "$STATE/vm/202/setfail"; run gpu-to-pz
[ "$RC" -eq 1 ] && [ "$(mem_of 202)" = 16384 ] && [ "$(cat "$STATE/ct/200/status")" = stopped ] && grep -q '^memory: 3072' "$STATE/ct/200/config"; check "exit 1, CT 200 still stopped at 3072" $?
echo "$OUT" | grep -q "leaving CT 200 alone"; check "says why" $?

t "WIN refuses on a bad Windows preflight BEFORE touching the Zomboid server"
setup; run gpu-to-pz; echo stopped > "$STATE/vm/202/status"; touch "$STATE/vm/202/preflightfail"; run gpu-to-windows   # Windows crashed while PZ mode was up
[ "$RC" -eq 3 ] && [ "$(cat "$STATE/ct/200/status")" = running ] && grep -q '^memory: 9216' "$STATE/ct/200/config"; check "refused (3), server and CT untouched" $?

t "Salad start: gpu-pz-off missing while CT 200 runs -> refuse"
setup; echo running > "$STATE/ct/200/status"; echo stopped > "$STATE/vm/207/status"; rm -f "$OWNER_FILE"
NOPZ="$WORK/nopz"; rm -rf "$NOPZ"; mkdir -p "$NOPZ"; cp "$HERE"/gpu-* "$NOPZ"/; rm -f "$NOPZ/gpu-pz-off"
OUT=$(PATH="$WORK/bin:$PATH" GPU_STATE_DIR="$STATE" GPU_SBIN="$NOPZ" GPU_HANDOFF_LIB="$HERE/gpu-handoff-lib" GPU_LOCK_FILE="$WORK/handoff.lock" GPU_ALERT_ENV="$WORK/alert.env" GPU_LAST_ERROR_FILE="$WORK/last-error" bash "$HERE/gpu-salad-schedule" start 2>&1); RC=$?
[ "$RC" -eq 3 ] && [ "$(status_of 207)" = stopped ]; check "refused (3), Salad not started" $?

t "CT 200 left at 9216 while stopped (failed run): next handoff shrinks it"
setup; echo stopped > "$STATE/ct/200/status"; sed -i.bak "s/^memory:.*/memory: 9216/" "$STATE/ct/200/config"; run gpu-to-atlas
[ "$RC" -eq 0 ] && grep -q '^memory: 3072' "$STATE/ct/200/config"; check "shrunk to 3072" $?

t "aliases"
echo "$(grep -c 'gpu-to-atlas' "$HERE/gpu-to-docker") gpu-to-docker -> gpu-to-atlas"; grep -q 'exec /usr/local/sbin/gpu-to-atlas' "$HERE/gpu-to-docker"; OUT=""; check "gpu-to-docker execs gpu-to-atlas" $?
grep -q 'exec /usr/local/sbin/gpu-salad-schedule start' "$HERE/gpu-to-salad"; check "gpu-to-salad execs gpu-salad-schedule start" $?

echo; echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
