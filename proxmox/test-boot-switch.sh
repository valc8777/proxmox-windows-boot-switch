#!/bin/bash
# Tests for boot-to-windows and boot-switch-start with fake VMs and a fake motherboard. Touches nothing real.
#   tools/proxmox/test-boot-switch.sh
# It proves the scripts' logic. It cannot prove that the real motherboard or real guests behave like the fakes.
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
PARTS=6; CHECKS=192          # update CHECKS when adding or removing one, so a lost test is noticed
# Without PART: run all parts side by side, each with its own fakes, and add up the results.
if [ -z "${PART:-}" ]; then
    for n in $(seq 1 $PARTS); do PART=$n bash "${BASH_SOURCE[0]}" > "$WORK/$n.out" 2>&1 & done; wait
    cat "$WORK"/[0-9].out
    awk -v want=$PARTS -v all=$CHECKS '/^passed [0-9]+, failed [0-9]+$/ {p+=$2; f+=$4; n++}
        END {printf "\ntotal: passed %d of %d, failed %d, parts finished %d of %d\n", p, all, f, n, want; exit !(f==0 && n==want && p==all)}' "$WORK"/[0-9].out
    exit
fi
part() { [ "$PART" -eq "$1" ]; }
# Work on a copy: one test stops the script by its path, which must not hit another part.
HERE="$WORK/scripts"; mkdir "$HERE"
cp "$SRC"/gpu-handoff-lib "$SRC"/boot-switch-lib "$SRC"/boot-to "$SRC"/boot-to-windows "$SRC"/boot-switch-start "$SRC"/hardware-check "$HERE/" || exit 1
[ -z "${SCRIPTS:-}" ] || cp "$SCRIPTS"/boot-* "$HERE/" || exit 1        # SCRIPTS=dir: try changed versions instead
PASS=0; FAIL=0
WINGUID=11111111-2222-3333-4444-555555555555
PVEGUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
mkdir -p "$WORK/bin"
fake() { cat > "$WORK/bin/$1"; chmod +x "$WORK/bin/$1"; }

# Guests: $STATE/{qm,pct}/<id>/{status,config}; flags: hang (never stops), noagent, startfail,
# lingers (after the power-button signal its process stays for four more waits, in state "shutdown").
# Like Proxmox, "qm list" says running for any VM whose process exists; only "qm status" says paused or shutdown.
for kind in qm pct; do fake $kind <<EOF
#!/bin/bash
K=$kind; S="\$STATE/$kind"
EOF
cat >> "$WORK/bin/$kind" <<'EOF'
echo "$K $*" >> "$STATE/log"
cmd="$1"; id="${2:-}"
case "$cmd" in
  list) [ ! -f "$STATE/$K-listfail" ] || exit 1
        [ $K = qm ] && echo "VMID NAME STATUS MEM" || echo "VMID Status Lock Name"
        for d in "$S"/*/; do [ -d "$d" ] || continue; i=$(basename "$d"); [ $K = qm ] && echo "$i n$i $(sed 's/^[^s].*/running/;s/^shutdown/running/' "$d/status") 1" || echo "$i $(cat "$d/status") n$i"; done ;;
  status) [ -d "$S/$id" ] || exit 2; echo "status: $(cat "$S/$id/status")" ;;
  config) [ ! -f "$S/$id/noconfig" ] || exit 1; cat "$S/$id/config" ;;
  set) [ ! -f "$S/$id/setfail" ] || exit 1; sed -i.bak "s#^${3#--}: .*#${3#--}: $4#" "$S/$id/config" ;;
  shutdown) [ ! -f "$S/$id/slow" ] || printf '1\n2\n3\n4\n5\n6\n' > "$S/$id/late"
            [ -f "$S/$id/hang" ] || [ -f "$S/$id/slow" ] || echo stopped > "$S/$id/status"
            [ -f "$S/$id/onstop" ] && . "$S/$id/onstop"; true ;;
  monitor) cat > /dev/null
           if [ -f "$S/$id/hang" ]; then :
           elif [ -f "$S/$id/lingers" ]; then echo shutdown > "$S/$id/status"; printf '1\n2\n3\n4\n' > "$S/$id/late"
           else echo stopped > "$S/$id/status"; fi ;;
  stop) echo stopped > "$S/$id/status" ;;
  start) [ -f "$S/$id/startfail" ] && exit 1; [ "$(cat "$S/$id/status")" = stopped ] || exit 255; echo running > "$S/$id/status" ;;
  agent) [ ! -f "$S/$id/noagent" ] ;;
  guest) [ ! -f "$S/206/noanswer" ] || { echo "guest agent command failed"; exit 1; }
         [ -f "$S/206/rental" ] && echo '{"exitcode":0}' || echo '{"exitcode":1}' ;;
  exec) shift 2; shift
        case "$*" in
          *"task list"*) [ -f "$STATE/pbs-tasks" ] && cat "$STATE/pbs-tasks" || echo '[]' ;;
          *"is-active"*) [ -f "$S/$id/gamerunning" ] ;;
          *"stop pz.service"*) rm -f "$S/$id/gamerunning" ;;
        esac ;;
esac
EOF
done
fake vzdump <<'EOF'
#!/bin/bash
echo "vzdump $*" >> "$STATE/log"; [ -f "$STATE/onbackup" ] && . "$STATE/onbackup"; [ ! -f "$STATE/vzdump-fails" ]
EOF
fake pvesh <<'EOF'
#!/bin/bash
case "$*" in
  */tasks*) [ ! -f "$STATE/tasks-fail" ] || exit 1; [ -f "$STATE/tasks" ] && cat "$STATE/tasks" || echo '[]' ;;
  *content*) age=$(cat "$STATE/backup-age"); now=$(date +%s); id=$(echo "$*" | sed 's/.*--vmid \([0-9]*\).*/\1/'); echo "[{\"vmid\":$id,\"ctime\":$((now-age))}]" ;;
esac
EOF
# The motherboard. $STATE/efi/{entries,order,next,current}; flags: readonly (ignores writes), stuck (cannot clear "next")
fake efibootmgr <<'EOF'
#!/bin/bash
E="$STATE/efi"; echo "efibootmgr $*" >> "$STATE/log"
[ "$1" = -q ] && shift
case "$1" in
  -v) echo "BootCurrent: $(cat "$E/current")"; [ -s "$E/next" ] && echo "BootNext: $(cat "$E/next")"; echo "Timeout: 1 seconds"; echo "BootOrder: $(cat "$E/order")"; cat "$E/entries" ;;
  -n) [ -f "$E/readonly" ] || echo "$2" > "$E/next" ;;
  -N) [ -f "$E/stuck" ] || : > "$E/next" ;;
  -o) [ -f "$E/readonly" ] || echo "$2" > "$E/order" ;;
esac
EOF
fake systemctl <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$STATE/log"
case "$1" in is-system-running) cat "$STATE/system" ;;
  reboot) [ ! -f "$STATE/reboot-fails" ] || exit 1; [ -f "$STATE/reboot-hangs" ] || echo stopping > "$STATE/system" ;; esac
EOF
fake systemd-run <<'EOF'
#!/bin/bash
echo "systemd-run $*" >> "$STATE/log"
while [ "${1#--}" != "$1" ]; do case "$1" in --setenv=*) export "${1#--setenv=}" ;; esac; shift; done
exec "$@"
EOF
fake flock <<'EOF'
#!/usr/bin/env python3
import fcntl, subprocess, sys
a = sys.argv[1:]; conflict = 1
while a and a[0].startswith("--"):
    if a[0] == "--conflict-exit-code": conflict = int(a[1])
    a = a[2:] if a[0] in ("--conflict-exit-code", "--timeout") else a[1:]
fh = open(a[0], "a")
try: fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError: sys.exit(conflict)
sys.exit(subprocess.call(a[1:], close_fds=True))
EOF
fake curl <<'EOF'
#!/bin/bash
# Like the real alert server: only reachable while docker-main runs
grep -q running "$STATE/qm/105/status" || exit 7
if [ -s "$STATE/alert-down" ]; then sed -i.bak 1d "$STATE/alert-down"; exit 7; fi     # still starting: one line per failed try
echo "$*" >> "$STATE/alerts"
EOF
fake logger <<< '#!/bin/bash
echo "$*" >> "$STATE/syslog"'
fake timeout <<< '#!/bin/bash
shift; exec "$@"'
fake sleep <<< '#!/bin/bash
for f in "$STATE"/*/*/late; do [ -s "$f" ] || continue; sed -i.bak 1d "$f"; [ -s "$f" ] || echo stopped > "${f%/late}/status"; done
[ ! -f "$STATE/realsleep" ] || exec /bin/sleep 0.2'
# The Windows drive: $STATE/win-request is the file the Windows script leaves there; without it the drive has no such file.
fake mount <<'EOF'
#!/bin/bash
echo "mount $*" >> "$STATE/log"; [ ! -f "$STATE/mount-fails" ] || exit 32
for d in "$@"; do :; done
case "$*" in */by-partuuid/99999999*) ;; *) [ -f "$STATE/no-start-file" ] || { mkdir -p "$d/EFI/Microsoft/Boot" "$d/EFI/fedora"; echo x > "$d/EFI/Microsoft/Boot/bootmgfw.efi"; echo x > "$d/EFI/fedora/shimx64.efi"; }; exit 0 ;; esac
mkdir -p "$d/Program Files/BootSwitch"; [ ! -f "$STATE/asleep" ] || printf 'HIBR\0\0' > "$d/hiberfil.sys"; [ ! -f "$STATE/win-request" ] || cp "$STATE/win-request" "$d/Program Files/BootSwitch/request.txt"
EOF
fake umount <<< '#!/bin/bash
echo "umount $*" >> "$STATE/log"; rm -rf "${1:?}/Program Files" "$1/EFI" "$1/hiberfil.sys"'
# The hardware. $STATE/card: where the card is (empty = gone); $STATE/disks: what lsblk prints as JSON
fake lspci <<'EOF'
#!/bin/bash
case "$1 $2" in
  "-Dn -d") while read -r a; do [ -z "$a" ] || printf '%s.0 0300: 10de:2c02 (rev a1)\n' "$a"; done < "$STATE/card" ;;
  "-Dn -s") case "$3" in 0c:00.0|0000:0c:00.0) echo "0000:0c:00.0 0280: 17cb:1107 (rev 01)" ;; *) echo "0000:${3#0000:} 0c03: 1022:15b6" ;; esac ;;
  "-s "*) echo "${2#0000:} USB controller: something else" ;;
esac
EOF
fake lsblk <<'EOF'
#!/bin/bash
case "$1" in -J) cat "$STATE/disks" ;; *) grep -o '"partuuid": *"[^"]*"' "$STATE/disks" | cut -d'"' -f4 ;; esac
EOF
fake findmnt <<< '#!/bin/bash
exit 1'
fake vgs <<< '#!/bin/bash
cat "$STATE/vgs"'
mkdir "$WORK/sbin"; for p in gpu-to-atlas gpu-to-salad gpu-to-pz boot-to; do     # the handoff takes the same lock
    printf '#!/bin/bash\nflock --nonblock --conflict-exit-code 99 "$GPU_LOCK_FILE" true || { echo "locked %s" >> "$STATE/log"; exit 3; }\necho "ran %s $*, running then: $(grep -l running "$STATE"/qm/*/status | tr "\\n" " ")" >> "$STATE/log"\n' $p $p > "$WORK/sbin/$p"
    chmod +x "$WORK/sbin/$p"; done
fake pgrep <<< '#!/bin/bash
[ -f "$STATE/apt" ]'
echo 'GPU_ALERT_URL=http://alert.test/x' > "$WORK/alert.env"

guest() { # qm|pct id status mem [flag...]
    local d="$STATE/$1/$2" f; mkdir -p "$d"; echo "$3" > "$d/status"; printf 'memory: %s\nagent: 1\n' "$4" > "$d/config"
    shift 4; for f in "$@"; do : > "$d/$f"; done
}
disks() { # serial:partuuid[:fstype] ...
    local d out="" f; for d in "$@"; do f=$(echo "$d::ntfs" | cut -d: -f3); out="$out,{\"name\":\"n\",\"type\":\"disk\",\"tran\":\"nvme\",\"model\":\"Model ${d%%:*}\",\"serial\":\"${d%%:*}\",\"size\":\"1T\",\"children\":[{\"partuuid\": \"$(echo "$d" | cut -d: -f2)\",\"fstype\":\"${f:-ntfs}\"}]}"; done
    echo "{\"blockdevices\":[${out#,}]}" > "$STATE/disks"
}
setup() { # ATLAS mode: 201, 105, 205 and the backup server run; Zomboid and Windows VM are off
    STATE=$(mktemp -d "$WORK/state.XXXXXX"); export STATE; : > "$STATE/log"; : > "$STATE/alerts"
    mkdir -p "$STATE/efi" "$STATE/proc" "$STATE/bs"
    guest qm 105 running 6144; guest qm 201 running 12288; guest qm 202 stopped 16384; guest qm 205 running 4096
    guest qm 206 stopped 16384; guest qm 207 stopped 18432; guest pct 102 running 512; guest pct 200 stopped 3072
    printf 'Boot0001* proxmox\tHD(2,GPT,%s,0x800,0x200000)/File(\\EFI\\proxmox\\shimx64.efi)\nBoot0004* Windows Boot Manager\tHD(1,GPT,%s,0x800,0x32000)/File(\\EFI\\Microsoft\\Boot\\bootmgfw.efi)\nBoot0007* UEFI: USB\tPciRoot(0x0)\n' \
        "$PVEGUID" "$WINGUID" > "$STATE/efi/entries"
    echo 0001 > "$STATE/efi/current"; echo 0001,0004,0007 > "$STATE/efi/order"; : > "$STATE/efi/next"
    echo 0000:78:00 > "$STATE/card"; echo "  pve" > "$STATE/vgs"; mkdir -p "$STATE/parts" "$STATE/esp/EFI/proxmox"
    echo x > "$STATE/esp/EFI/proxmox/grubx64.efi"; : > "$STATE/parts/$WINGUID"; disks "D1:$PVEGUID" "D2:$WINGUID"
    echo running > "$STATE/system"; echo 3600 > "$STATE/backup-age"; echo "0.0 0.0" > "$STATE/proc/uptime"
    echo "WINDOWS_ESP_GUID=$(echo "$WINGUID" | tr 'a-f' 'A-F')" > "$STATE/conf"; echo "WINDOWS_DATA_GUID=99999999-8888-7777-6666-555555555555" >> "$STATE/conf"
}
ENVS() { env PATH="$WORK/bin:$PATH" GPU_HANDOFF_LIB="$HERE/gpu-handoff-lib" BOOT_SWITCH_LIB="$HERE/boot-switch-lib" \
    GPU_LOCK_FILE="$WORK/lock" GPU_ALERT_ENV="$WORK/alert.env" BS_DIR="$STATE/bs" BS_CONF="$STATE/conf" \
    PROC_DIR="$STATE/proc" BS_PARTS="$STATE/parts" BS_ESP="$STATE/esp" BS_ESP_COPIES="$STATE/copies" BS_VM_CONFIGS="$STATE/confs" BS_SBIN="$WORK/sbin" PZ_MEMTOTAL_MB="${MEMTOTAL:-31572}" "$@"; }
run() { local s="$1"; shift; OUT=$(ENVS "$HERE/$s" "$@" 2>&1); RC=$?; }
up() { grep -q running "$STATE"/*/"$1"/status; }
running() { for f in "$STATE"/qm/*/status "$STATE"/pct/*/status; do grep -q running "$f" && basename "$(dirname "$f")"; done | sort | tr '\n' ' '; }
phase() { cut -d' ' -f1 "$STATE/bs/state"; }
logged() { grep -qE -- "$1" "$STATE/log"; }
next() { cat "$STATE/efi/next"; }
SAME="102 105 201 205 "
t() { echo; echo "$1"; }
b() { echo "- $1"; setup; }
ok() { # ok "description" command...
    local d="$1"; shift
    if "$@"; then PASS=$((PASS+1)); echo "  ok   $d"; else FAIL=$((FAIL+1)); echo "  FAIL $d"; echo "$OUT" | sed 's/^/       | /'; fi
}
no() { ! "$@"; }
# The PC restarts. obeys: starts "next" and deletes it. ignores: keeps it and starts the default. drops: deletes it, starts the default.
power_cycle() {
    local n; n=$(next)
    case "$1" in
      obeys) [ -n "$n" ] || n=$(cut -d, -f1 "$STATE/efi/order"); : > "$STATE/efi/next" ;;
      drops) n=$(cut -d, -f1 "$STATE/efi/order"); : > "$STATE/efi/next" ;;
      ignores) n=$(cut -d, -f1 "$STATE/efi/order") ;;
    esac
    echo "$n" > "$STATE/efi/current"; echo running > "$STATE/system"
    for f in "$STATE"/qm/*/status "$STATE"/pct/*/status; do echo stopped > "$f"; done
    [ "$n" = 0004 ] || { echo running > "$STATE/qm/105/status"; echo running > "$STATE/pct/102/status"; }   # onboot guests
}
refused() { # nothing touched at all
    local want="${1:-$SAME}"
    ok "refused (exit 3)" [ "$RC" -eq 3 ]
    ok "nothing stopped, no restart, nothing set" eval '[ "$(running)" = "$want" ] && [ -z "$(next)" ] && ! logged "shutdown|systemctl reboot"'
}
cancelled() { # put back
    ok "cancelled (exit 3), alert sent" eval '[ "$RC" -eq 3 ] && grep -q cancelled "$STATE/alerts"'
    ok "no restart, no Windows next, nothing left to restore" eval '[ -z "$(next)" ] && [ ! -f "$STATE/bs/restore" ]'
    ok "every guest runs again" [ "$(running)" = "${1:-$SAME}" ]
}

if part 1; then
t "Switch works"
setup; run boot-to-windows
ok "exit 0" [ "$RC" -eq 0 ]
ok "everything stopped" [ -z "$(running)" ]
ok "Windows next, Proxmox still default" eval '[ "$(next)" = 0004 ] && [ "$(cat "$STATE/efi/order")" = 0001,0004,0007 ]'
ok "restart asked once" [ "$(grep -c 'systemctl reboot' "$STATE/log")" -eq 1 ]
ok "docker-main and then the backup server stop last" eval '[ "$(grep -E "(qm|pct) shutdown" "$STATE/log" | tail -2 | cut -d" " -f3 | tr "\n" " ")" = "105 102 " ]'
ok "never forced" no logged '^(qm|pct) stop|forceStop'
ok "runs in its own unit, so the page's 30-minute limit cannot cut it off" logged 'systemd-run .*--wait'
ok "no backup needed (fresh)" no logged vzdump
ok "no alert" [ ! -s "$STATE/alerts" ]
ok "journal is valid JSON" eval 'python3 -c "import json,sys;[json.loads(l) for l in open(sys.argv[1])]" "$STATE/bs/journal.jsonl"'

t "... and the whole round trip"
power_cycle obeys; ok "Windows started" [ "$(cat "$STATE/efi/current")" = 0004 ]
echo 0004,0001,0007 > "$STATE/efi/order"                               # a Windows update takes the first place
echo 0001 > "$STATE/efi/next"; power_cycle obeys                       # the helper sends it back
sed -i.bak "s/ [0-9]* / $(( $(date +%s) - 9000 )) /" "$STATE/bs/state"  # after a long game
run boot-switch-start
ok "same guests as before" [ "$(running)" = "$SAME" ]
ok "Proxmox is the default again" [ "$(cat "$STATE/efi/order")" = 0001,0004,0007 ]
ok "quiet, and done" eval '[ ! -s "$STATE/alerts" ] && [ "$(phase)" = proxmox ] && [ ! -f "$STATE/bs/restore" ]'
qm_before=$(grep -c " start " "$STATE/log"); run boot-switch-start
ok "running it again changes nothing" [ "$(grep -c " start " "$STATE/log")" -eq "$qm_before" ]

for how in ignores drops; do t "Motherboard $how the one-time entry"
setup; run boot-to-windows; power_cycle $how; run boot-switch-start
ok "guests back, leftover cleared" eval '[ "$(running)" = "$SAME" ] && [ -z "$(next)" ]'
ok "it says so, and does not try again" eval 'grep -q ignored "$STATE/alerts" && [ "$(grep -c "systemctl reboot" "$STATE/log")" -eq 1 ]'
done

fi; if part 2; then
t "A VM hangs while stopping"
setup; : > "$STATE/qm/201/hang"; run boot-to-windows; cancelled; ok "never forced" no logged '^(qm|pct) stop|forceStop'
ok "docker-main and the backup server were left alone" no logged 'shutdown (105|102)'
for g in 201 105; do t "$g stops only after the switch was cancelled"
setup; : > "$STATE/qm/$g/slow"; run boot-to-windows
[ ! -s "$STATE/qm/$g/late" ] || echo stopped > "$STATE/qm/$g/status"     # time goes on after the script has ended
cancelled; done
t "docker-main hangs"; setup; : > "$STATE/qm/105/hang"; run boot-to-windows; cancelled
t "The backup server hangs"; setup; : > "$STATE/pct/102/hang"; run boot-to-windows; cancelled
t "A VM without a working agent gets the power-button signal"
setup; : > "$STATE/qm/205/noagent"; run boot-to-windows; ok "stopped and restarted" eval '[ "$RC" -eq 0 ] && logged "qm monitor 205"'
t "... and its process takes a moment to go away"
setup; : > "$STATE/qm/205/noagent"; : > "$STATE/qm/205/lingers"; run boot-to-windows; ok "waits for it, and switches" [ "$RC" -eq 0 ]
t "... also when the switch is cancelled in that moment"
setup; : > "$STATE/qm/205/noagent"; : > "$STATE/qm/205/lingers"; : > "$STATE/qm/201/hang"; BS_STOP_TIMEOUT=10 run boot-to-windows; cancelled
t "A guest starts while the others stop"
setup; guest qm 208 stopped 2048; echo 'echo running > "$STATE/qm/208/status"' > "$STATE/qm/105/onstop"; run boot-to-windows; cancelled "102 105 201 205 208 "
t "The alert server is still starting when the switch is cancelled"
setup; : > "$STATE/qm/105/hang"; printf '1\n2\n3\n' > "$STATE/alert-down"; run boot-to-windows; ok "the alert still arrives" grep -q cancelled "$STATE/alerts"
t "A guest does not come back after cancelling"
setup; : > "$STATE/qm/201/hang"; : > "$STATE/qm/205/startfail"; run boot-to-windows
ok "the alert names it" grep -q "Not running again: 205" "$STATE/alerts"

t "docker-main does not come back, so the alert cannot be sent"
setup; : > "$STATE/qm/201/hang"; echo ': > "$STATE/qm/105/startfail"' > "$STATE/qm/105/onstop"; : > "$STATE/pct/102/hang"; rm "$STATE/qm/201/hang"; run boot-to-windows
ok "cancelled, nothing sent" eval '[ "$RC" -eq 3 ] && [ ! -s "$STATE/alerts" ]'
ok "it is in the system log" grep -q "Not running again: 105" "$STATE/syslog"
rm "$STATE/qm/105/startfail"; power_cycle obeys; run boot-switch-start
ok "sent at the next start, once" eval 'grep -q "Not running again: 105" "$STATE/alerts" && [ ! -f "$STATE/bs/unsent-alert" ]'

t "Zomboid is running"
setup; guest pct 200 running 3072 gamerunning; run boot-to-windows
ok "the game is saved and stopped before its container" eval '[ "$(grep -nE "stop pz.service|pct shutdown 200" "$STATE/log" | cut -d: -f2 | cut -c1-8 | tr "\n" " ")" = "pct exec pct shut " ]'

fi; if part 3; then
t "Refusals"
b "backup running";      echo '[{"type":"vzdump"}]' > "$STATE/tasks"; run boot-to-windows; refused
b "job list unreadable"; : > "$STATE/tasks-fail"; run boot-to-windows; refused
b "job list garbled";    echo 'oops' > "$STATE/tasks"; run boot-to-windows; refused
b "backup server verifying"; echo '[{"worker_type":"verificationjob"}]' > "$STATE/pbs-tasks"; run boot-to-windows; refused
b "system update";       : > "$STATE/apt"; run boot-to-windows; refused
b "paid rental";         echo stopped > "$STATE/qm/201/status"; guest qm 206 running 16384 rental; run boot-to-windows; refused "102 105 205 206 "
b "rental check gets no answer"; echo stopped > "$STATE/qm/201/status"; guest qm 206 running 16384 noanswer; run boot-to-windows; refused "102 105 205 206 "
b "a paused VM";         guest qm 208 paused 2048; run boot-to-windows; refused
b "VM list unreadable";  : > "$STATE/qm-listfail"; run boot-to-windows; refused
b "no config";           rm "$STATE/conf"; run boot-to-windows; refused; ok "shows the entries to choose from" grep -q "$WINGUID" <<< "$OUT"
b "Windows entry gone";  sed -i.bak /Windows/d "$STATE/efi/entries"; run boot-to-windows; refused
b "Windows entry on another drive"; sed -i.bak "s/$WINGUID/99999999-2222-3333-4444-555555555555/" "$STATE/efi/entries"; run boot-to-windows; refused
b "Windows entry switched off"; sed -i.bak 's/0004\*/0004 /' "$STATE/efi/entries"; run boot-to-windows; refused
b "Proxmox cannot be made default"; echo 0004,0001 > "$STATE/efi/order"; : > "$STATE/efi/readonly"; run boot-to-windows; refused
b "last switch unfinished"; echo "qm 201" > "$STATE/bs/restore"; run boot-to-windows; refused; ok "old list kept" grep -q 201 "$STATE/bs/restore"
b "pressed again before the start-up check ran"; echo "qm 201" > "$STATE/bs/restore"; echo "restarting 5 r" > "$STATE/bs/state"; run boot-to-windows; ok "the state it needs is kept" [ "$(phase)" = restarting ]
b "another switch holds the lock"
python3 -c 'import fcntl,sys,time; f=open(sys.argv[1],"a"); fcntl.flock(f,fcntl.LOCK_EX); print(1,flush=True); time.sleep(60)' "$WORK/lock" > "$STATE/held" & HOLD=$!
until [ -s "$STATE/held" ]; do /bin/sleep 0.05; done; run boot-to-windows; refused; kill $HOLD; wait $HOLD 2>/dev/null

fi; if part 4; then
t "Small things that must not block it"
b "open console and a finished job"; printf '[{"type":"vncproxy"},{"type":"vzdump","endtime":5},{"type":"qmshutdown","pid":77,"pstart":5}]' > "$STATE/tasks"; run boot-to-windows; ok "switches" [ "$RC" -eq 0 ]
b "a job whose process is alive"; mkdir "$STATE/proc/77"; echo "77 (task UPID) S $(seq 1 18 | tr '\n' ' ')555 0" > "$STATE/proc/77/stat"
printf '[{"type":"vzdump","pid":77,"pstart":555}]' > "$STATE/tasks"; run boot-to-windows; refused
b "Windows renumbered, and listed twice"; sed -i.bak 's/Boot0004/Boot000a/' "$STATE/efi/entries"; sed -n 2p "$STATE/efi/entries" | sed 's/000a/000B/' >> "$STATE/efi/entries"
run boot-to-windows; ok "uses the new number" [ "$(next)" = 000A ]
b "Windows was default"; echo 0004,0001,0007 > "$STATE/efi/order"; run boot-to-windows; ok "repaired before leaving" [ "$(cat "$STATE/efi/order")" = 0001,0004,0007 ]

t "Backups"
b "old backup"; echo 90000 > "$STATE/backup-age"; run boot-to-windows
ok "docker-main, Home Assistant and ATLAS backed up before anything stops" eval '[ "$(grep -nE "vzdump|shutdown" "$STATE/log" | head -3 | grep -c vzdump)" -eq 3 ] && [ "$RC" -eq 0 ]'
b "backup fails"; echo 90000 > "$STATE/backup-age"; : > "$STATE/vzdump-fails"; run boot-to-windows; cancelled; ok "nothing was stopped" no logged shutdown
b "--skip-backup"; echo 90000 > "$STATE/backup-age"; run boot-to-windows --skip-backup; ok "no backup, switches" eval '[ "$RC" -eq 0 ] && ! logged vzdump'
b "a job starts during the backup"; echo 90000 > "$STATE/backup-age"; echo 'echo "[{\"type\":\"qmrestore\"}]" > "$STATE/tasks"' > "$STATE/onbackup"; run boot-to-windows; cancelled; ok "nothing was stopped" no logged shutdown
b "a job starts while guests stop"; echo 'echo "[{\"type\":\"vzdump\"}]" > "$STATE/tasks"' > "$STATE/pct/102/onstop"; run boot-to-windows; cancelled

fi; if part 5; then
b "a verify starts on the backup server while guests stop"; echo 'echo "[{\"worker_type\":\"verificationjob\"}]" > "$STATE/pbs-tasks"' > "$STATE/qm/105/onstop"; run boot-to-windows; cancelled; ok "the backup server was left alone" no logged "shutdown 102"

t "The last step fails"
b "motherboard refuses the entry"; : > "$STATE/efi/readonly"; run boot-to-windows; cancelled
b "restart command fails"; : > "$STATE/reboot-fails"; run boot-to-windows; cancelled
b "restart never happens"; : > "$STATE/reboot-hangs"; run boot-to-windows; cancelled
b "entry cannot be cleared"; : > "$STATE/reboot-fails"; : > "$STATE/efi/stuck"; run boot-to-windows
ok "warns that the next restart may go to Windows" grep -q "WARNING" "$STATE/alerts"

t "Interrupted"
b "the script is told to stop half way"; : > "$STATE/realsleep"; : > "$STATE/qm/201/noagent"; : > "$STATE/qm/201/hang"
ENVS BS_STOP_TIMEOUT=40 "$HERE/boot-to-windows" > "$STATE/out" 2>&1 & until grep -q "monitor 201" "$STATE/log"; do /bin/sleep 0.05; done; /bin/sleep 0.3
pkill -TERM -f "$HERE/boot-to WIN"; wait $!; for _ in $(seq 1 100); do [ "$(phase)" = cancelled ] && [ -s "$STATE/alerts" ] && break; /bin/sleep 0.1; done; RC=3; OUT=$(cat "$STATE/out")
rm "$STATE/realsleep"; cancelled; ok "it was really stopped half way" grep -q "stopped from outside" "$STATE/alerts"
b "power cut half way through stopping"; printf 'pct 102\nqm 105\nqm 201\nqm 205\n' > "$STATE/bs/restore"; echo "stopping $(date +%s) r" > "$STATE/bs/state"
power_cycle obeys; run boot-switch-start; ok "guests come back, no false alarm" eval '[ "$(running)" = "$SAME" ] && [ ! -s "$STATE/alerts" ]'
b "the page that started it goes away"; echo 90000 > "$STATE/backup-age"; { ENVS "$HERE/boot-to-windows"; } 2>&1 | true; OUT=$(cat "$STATE/bs/journal.jsonl"); ok "still finishes" [ "$(phase)" = restarting ]

fi; if part 6; then
t "Start-up check"
b "ordinary restart"; for g in 201 205; do echo stopped > "$STATE/qm/$g/status"; done; run boot-switch-start; ok "starts nothing extra, no alert, no write to the motherboard" eval '[ "$(running)" = "102 105 " ] && [ ! -s "$STATE/alerts" ] && ! logged "efibootmgr -q"'
b "a guest will not start"; echo stopped > "$STATE/qm/201/status"; : > "$STATE/qm/201/startfail"; echo "qm 201" > "$STATE/bs/restore"; run boot-switch-start; ok "alert names it" grep -q "Not running again: 201" "$STATE/alerts"
b "no room beside a guest that started by itself"; echo stopped > "$STATE/qm/201/status"; guest qm 208 running 2048; echo "qm 201" > "$STATE/bs/restore"; MEMTOTAL=26000 run boot-switch-start; ok "not started, alert" eval '! up 201 && grep -q 201 "$STATE/alerts"'
b "clock hours off after Windows"; echo "restarting $(( $(date +%s) + 28800 )) r" > "$STATE/bs/state"; run boot-switch-start; ok "no false alarm" [ ! -s "$STATE/alerts" ]

t "Picked on the pad in Windows"
pick() { # age name : ATLAS had the card before the switch, only the guests that start by themselves are up
    setup; printf '%s %s\r\n' "$(( $(date +%s) - $1 ))" "$2" > "$STATE/win-request"
    for g in 201 205; do echo stopped > "$STATE/qm/$g/status"; done; echo 'hostpci0: 0000:78:00,pcie=1' >> "$STATE/qm/201/config"
    printf 'pct 102\nqm 105\nqm 201\nqm 205\n' > "$STATE/bs/restore"; echo "restarting $(( $(date +%s) - 9000 )) r" > "$STATE/bs/state"
}
echo "- Salad, after ATLAS had the card"; pick 60 SALAD; run boot-switch-start
ok "Salad's command ran once, after the lock was free" eval '[ "$(grep -c "^ran gpu-to-salad" "$STATE/log")" -eq 1 ] && ! logged "^locked"'
ok "ATLAS was not started first, Home Assistant was" eval '! logged "qm start 201" && up 205'
ok "in its own unit, no alert, drive opened read-only and closed" eval 'logged "systemd-run .*boot-switch-choice" && [ ! -s "$STATE/alerts" ] && logged "^mount .*-o ro" && logged "^umount"'
echo stopped > "$STATE/qm/205/status"; run boot-switch-start
ok "the next start does not run it again" [ "$(grep -c "^ran " "$STATE/log")" -eq 1 ]
for c in ATLAS:atlas PZ:pz; do echo "- ${c%:*}"; pick 60 "${c%:*}"; run boot-switch-start; ok "gpu-to-${c#*:} ran" logged "^ran gpu-to-${c#*:}"; done
none() { ok "$1" eval '! logged "^ran " && [ "$(running)" = "$SAME" ]'; }
echo "- picked long ago"; pick 7200 SALAD; run boot-switch-start; none "ignored, guests come back as before"; ok "says so once" eval 'grep -q "SALAD.*too long ago" "$STATE/alerts" && : > "$STATE/alerts" && run boot-switch-start && [ ! -s "$STATE/alerts" ]'
echo "- clock far ahead"; pick -7200 SALAD; run boot-switch-start; none "ignored, guests come back as before"
echo "- only back to Proxmox"; pick 60 X; rm "$STATE/win-request"; run boot-switch-start; none "guests come back as before"
echo "- Windows drive cannot be opened"; pick 60 SALAD; : > "$STATE/mount-fails"; run boot-switch-start; none "guests come back as before"; ok "says so" grep -q "could not be read" "$STATE/alerts"
echo "- the same at an ordinary restart"; pick 60 SALAD; : > "$STATE/mount-fails"; rm "$STATE/bs/restore"; echo "proxmox 1 r" > "$STATE/bs/state"; run boot-switch-start; ok "quiet" [ ! -s "$STATE/alerts" ]
echo "- the command is missing"; pick 60 PZ; mv "$WORK/sbin/gpu-to-pz" "$WORK/away"; run boot-switch-start; mv "$WORK/away" "$WORK/sbin/gpu-to-pz"; ok "says so" grep -q "gpu-to-pz could not be started" "$STATE/alerts"
echo "- the setting is missing"; pick 60 SALAD; sed -i.bak /DATA/d "$STATE/conf"; run boot-switch-start; none "guests come back as before"; ok "says so" grep -q "WINDOWS_DATA_GUID" "$STATE/alerts"
echo "- a choice left by a start that was cut off"; pick 60 X; rm "$STATE/win-request"; echo gpu-to-salad > "$STATE/bs/choice"; run boot-switch-start; none "not started later"
echo "- nonsense in the file"; pick 60 SALAD; echo '1234567890 $(reboot)' > "$STATE/win-request"; run boot-switch-start; none "ignored"
echo "- unknown name"; pick 60 DOOM; run boot-switch-start; none "nothing extra ran"; ok "alert says so" grep -q DOOM "$STATE/alerts"
echo "- dry run"; pick 60 SALAD; run boot-switch-start --dry-run; ok "says it, runs and writes nothing" eval 'grep -q "would run gpu-to-salad" <<< "$OUT" && ! logged "^ran | start " && [ "$(ls "$STATE/bs" | tr "\n" " ")" = "restore state " ]'

t "Another system"
LINGUID=22222222-3333-4444-5555-666666666666
linux() { setup; echo "SYSTEM_LINUX=$LINGUID \\EFI\\fedora\\shimx64.efi" >> "$STATE/conf"; : > "$STATE/parts/$LINGUID"; disks "D1:$PVEGUID" "D2:$WINGUID" "D3:$LINGUID"
    printf 'Boot0009* Fedora\tHD(1,GPT,%s,0x800,0x32000)/File(\\EFI\\fedora\\shimx64.efi)\n' "$LINGUID" >> "$STATE/efi/entries"; }
echo "- from the pad"; linux; run boot-to LINUX; ok "restarts into it, once, everything stopped cleanly" eval '[ "$RC" -eq 0 ] && [ "$(next)" = 0009 ] && [ -z "$(running)" ] && grep -q "Restarting into LINUX" <<< "$OUT"'
echo "- Windows still goes to Windows"; linux; run boot-to-windows; ok "Boot0004" [ "$(next)" = 0004 ]
echo "- not in the settings"; setup; run boot-to LINUX; refused
echo "- nonsense in the settings"; setup; echo 'SYSTEM_LINUX=$(reboot) x' >> "$STATE/conf"; run boot-to LINUX; refused
echo "- no name, a strange name, two names"; setup; run boot-to; a=$RC; run boot-to '../x'; c=$RC; run boot-to WIN LINUX; ok "usage, nothing touched" eval '[ "$a$c$RC" = 222 ] && [ "$(running)" = "$SAME" ]'
echo "- its drive was taken out"; setup; rm "$STATE/parts/$WINGUID"; run boot-to-windows; refused; ok "says so" grep -q "drive removed" "$STATE/alerts"
echo "- its start file is gone"; setup; : > "$STATE/no-start-file"; run boot-to-windows; refused
echo "- a cloned drive"; setup; disks "D1:$PVEGUID" "D2:$WINGUID" "D3:$WINGUID"; run boot-to-windows; refused; ok "says so" grep -q cloned "$STATE/alerts"
echo "- picked in Windows"; pick 60 LINUX; echo "SYSTEM_LINUX=$LINGUID \\EFI\\fedora\\shimx64.efi" >> "$STATE/conf"; run boot-switch-start
ok "Proxmox passes it on, after everything is back" eval 'logged "^ran boot-to LINUX" && [ "$(running)" = "$SAME" ]'
echo "- Fast Startup is on again"; pick 60 SALAD; : > "$STATE/asleep"; run boot-switch-start; ok "says so, still starts the choice" eval 'grep -q "Fast Startup" "$STATE/alerts" && logged "^ran gpu-to-salad"'

t "A drive is added or removed"
hw() { setup; echo "hostpci0: 0000:78:00,pcie=1,x-vga=1" >> "$STATE/qm/202/config"; printf 'hostpci0: 0000:78:00.0,pcie=1\nhostpci1: 0000:78:00.1,pcie=1\n' >> "$STATE/qm/207/config"; run hardware-check --apply; rm -f "$STATE/bs/unsent-alert"; }
unsent() { grep -q "$1" "$STATE/bs/unsent-alert" 2>/dev/null; }
echo "- nothing changed"; hw; run hardware-check --apply; ok "quiet, one copy of the start files" eval '[ "$RC" -eq 0 ] && [ ! -e "$STATE/bs/unsent-alert" ] && [ "$(ls "$STATE/copies" | wc -l)" -eq 1 ]'
echo "- Windows ran in between"; hw; mkdir -p "$STATE/esp/EFI/Microsoft/Boot"; for f in BCD BCD.LOG BOOTSTAT.DAT; do echo 1 > "$STATE/esp/EFI/Microsoft/Boot/$f"; done; echo x > "$STATE/esp/EFI/Microsoft/Boot/bootmgfw.efi"; run hardware-check --apply; n=$(ls "$STATE/copies"; cat "$STATE/bs/hardware.json"); for f in BCD BCD.LOG BOOTSTAT.DAT; do echo 2 > "$STATE/esp/EFI/Microsoft/Boot/$f"; done; run hardware-check --apply; ok "no new copy for its diary files" [ "$n" = "$(ls "$STATE/copies"; cat "$STATE/bs/hardware.json")" ]
echo "- the card moved"; hw; echo 0000:79:00 > "$STATE/card"; run hardware-check; ok "a report changes nothing" eval 'grep -q "needs correcting" <<< "$OUT" && ! logged "qm set" && [ ! -e "$STATE/bs/unsent-alert" ]'
run hardware-check --apply; ok "every line corrected, functions and options kept" eval 'grep -qx "hostpci0: 0000:79:00,pcie=1,x-vga=1" "$STATE/qm/202/config" && grep -qx "hostpci1: 0000:79:00.1,pcie=1" "$STATE/qm/207/config" && [ "$RC" -eq 0 ] && unsent "moved from 78:00 to 79:00"'
run boot-switch-start; ok "the message is sent once the alert server is up" grep -q "moved from 78:00" "$STATE/alerts"
echo "- a rollback brings an old address back"; hw; sed -i.bak 's/78:00/01:00/' "$STATE/qm/202/config" "$STATE/qm/207/config"; run hardware-check --apply; ok "not touched by itself, message has the command" eval 'grep -q "0000:01:00" "$STATE/qm/202/config" && unsent "hardware-check --rollback 202"'
run hardware-check --rollback 202; ok "corrected on request, that VM only" eval '[ "$RC" -eq 0 ] && grep -q "0000:78:00" "$STATE/qm/202/config" && grep -q "0000:01:00" "$STATE/qm/207/config"'
hw; echo "hostpci2: 0000:01:00.3" >> "$STATE/qm/202/config"; run hardware-check --rollback 202; ok "a part the card does not have is left alone" eval '[ "$RC" -eq 1 ] && grep -q "0000:01:00.3" "$STATE/qm/202/config"'
echo "- another device on purpose"; hw; echo "hostpci2: 0000:0c:00.0" >> "$STATE/qm/202/config"; echo 'OTHER_DEVICES="17cb:1107"' >> "$STATE/conf"; run hardware-check --apply; a=$RC; echo "qm 202" > "$STATE/bs/restore"; MEMTOTAL=99999 run boot-switch-start; ok "allowed, and started again after a switch" eval '[ "$a" -eq 0 ] && logged "qm start 202"'
echo "- a VM's settings cannot be read"; hw; : > "$STATE/qm/202/noconfig"; run hardware-check --apply; ok "says so" unsent "settings of VM 202 could not be read"
echo "qm 202" > "$STATE/bs/restore"; MEMTOTAL=99999 run boot-switch-start; ok "and it is not started" eval '! logged "qm start 202"'
echo "- a VM would take the network card"; hw; echo "hostpci2: 0000:12:00.0" >> "$STATE/qm/202/config"; run hardware-check --apply; ok "left alone, and says so" eval 'grep -q "12:00.0" "$STATE/qm/202/config" && [ "$RC" -eq 1 ] && unsent "VM 202 would take"'
echo stopped > "$STATE/qm/202/status"; echo "qm 202" > "$STATE/bs/restore"; run boot-switch-start; ok "and it is not started" eval '! logged "qm start 202" && grep -q "not the graphics card" <<< "$OUT"'
echo "- the VM runs, or cannot be changed"; hw; echo 0000:79:00 > "$STATE/card"; echo running > "$STATE/qm/202/status"; : > "$STATE/qm/207/setfail"; run hardware-check --apply; ok "says so for both" eval 'unsent "VM 202 would take" && unsent "VM 207 still has"'
echo "- the card is gone, or there are two"; hw; : > "$STATE/card"; run hardware-check --apply; ok "no VM changed" eval 'unsent "not found" && ! logged "qm set"'; printf '0000:78:00\n0000:79:00\n' > "$STATE/card"; run hardware-check --apply; ok "no VM changed with two" eval 'unsent "Two graphics cards" && ! logged "qm set"'
echo "- a new drive"; hw; disks "D1:$PVEGUID" "D2:$WINGUID" D3:x:BitLocker; run hardware-check --apply; ok "named, once" eval 'unsent "New drive: Model D3, 1T (a locked" && rm "$STATE/bs/unsent-alert" && run hardware-check --apply && [ ! -e "$STATE/bs/unsent-alert" ]'
echo "- a drive is missing"; hw; disks "D1:$PVEGUID"; run hardware-check --apply; ok "named" unsent "Drive missing: Model D2"
echo "- a clone, and an old Proxmox drive"; hw; disks "D1:$PVEGUID" "D2:$WINGUID" "D3:$WINGUID"; printf '  pve\n  pve\n' > "$STATE/vgs"; run hardware-check --apply; ok "both named " eval 'unsent "cloned drive" && unsent "old Proxmox drive"'
echo "- start files changed, then lost"; hw; for i in 1 2 3 4 5 6 7; do echo $i > "$STATE/esp/EFI/proxmox/grub.cfg"; mv "$STATE/copies"/*"$(ls "$STATE/copies" | tail -1)" "$STATE/copies/start-files-2026010$i-000000.tar.gz"; run hardware-check --apply; done; ok "five copies kept" [ "$(ls "$STATE/copies" | wc -l)" -eq 5 ]
echo "- the clock is years behind"; for i in 1 2 3 4 5; do touch "$STATE/copies/start-files-2099010$i-000000.tar.gz"; done; echo new > "$STATE/esp/EFI/proxmox/grub.cfg"; run hardware-check --apply; ok "the new copy stays" eval 'ls "$STATE/copies" | grep -qv 2099 && [ "$(ls "$STATE/copies" | wc -l)" -eq 5 ]'
rm "$STATE/esp/EFI/proxmox/grubx64.efi"; n=$(ls "$STATE/copies"); run hardware-check --apply; ok "says so, good copies stay" eval 'unsent "start files are missing" && [ "$(ls "$STATE/copies")" = "$n" ]'
echo "- a system that could be added"; linux; sed -i.bak /LINUX/d "$STATE/conf"; run hardware-check; ok "prints the line for the settings" grep -qF "SYSTEM_NAME=$LINGUID \EFI\fedora\shimx64.efi" <<< "$OUT"
echo "- the memory file is damaged"; hw; echo '{' > "$STATE/bs/hardware.json"; run hardware-check --apply; ok "starts over, no false alarm" [ ! -e "$STATE/bs/unsent-alert" ]

t "Dry runs change nothing"
b "boot-to-windows --dry-run"; echo 90000 > "$STATE/backup-age"; echo 0004,0001 > "$STATE/efi/order"; run boot-to-windows --dry-run
ok "exit 0, plan printed" eval '[ "$RC" -eq 0 ] && grep -q "would stop" <<< "$OUT"'
ok "no writes" eval '! logged "shutdown|vzdump|efibootmgr -q|reboot|systemd-run" && [ -z "$(ls "$STATE/bs")" ]'
b "boot-switch-start --dry-run"; echo "qm 207" > "$STATE/bs/restore"; echo 0004 > "$STATE/efi/next"; run boot-switch-start --dry-run
ok "no writes" eval '! logged " start |efibootmgr -q" && [ "$(ls "$STATE/bs")" = restore ]'
fi

echo; echo "passed $PASS, failed $FAIL"; [ "$FAIL" -eq 0 ]
