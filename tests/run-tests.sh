#!/usr/bin/env bash
# shellcheck disable=SC2016  # checks are single-quoted on purpose: eval runs them
# End-to-end tests of poorha.sh on a simulated pair of Proxmox hosts
# (tests/sim.sh, tests/bin). No real host, nothing leaves this machine.
#
#   tests/run-tests.sh [poorha.sh] [test names...]
T=$(cd "$(dirname "$0")" >/dev/null && pwd)
SCRIPT=${1:-$T/../poorha.sh}; [ $# -gt 0 ] && shift
pass=0; fail=0
check() { if eval "$2"; then echo "  ok   $1"; pass=$((pass + 1)); else echo "  FAIL $1"; fail=$((fail + 1)); [ -z "${OUT:-}" ] || sed 's/^/         | /' "$OUT" | tail -n 12; fi; }
world() {   # a fresh world for each test
  [ -z "${SIM:-}" ] || sim_cleanup
  source "$T/sim.sh" "$SCRIPT" || exit 1
  source "$T/world.sh"
  OUT=$SIM/out
}
run() { "$POORHA" "$@" >"$OUT" 2>&1 </dev/null; echo $?; }
c1() { echo "$SIM/pve1/etc/pve/$1"; }
c2() { echo "$SIM/pve2/etc/pve/$1"; }
running() { [ -e "$SIM/$1/var/run/qemu-server/$2.pid" ] || [ -e "$SIM/$1/run/lxc/$2" ]; }

t_basics() {
  echo "[basics]"; world
  check "version" '[ "$("$POORHA" version)" = "poorha 1.0.1" ]'
  check "script is pure ASCII" '! LC_ALL=C grep -q "[^[:print:][:space:]]" "$SCRIPT"'
  check "help" '"$POORHA" help | grep -q "emergency activation"'
  check "unknown option refused" '[ "$(run status --frobnicate)" != 0 ]'
  check "list" '[ "$(run list)" = 0 ] && grep -q "^vm 108 peer=208 standby=hot keep=net0" "$OUT"'
  check "status: roles of both copies" '[ "$(run status)" = 0 ] && grep -q "vm108 *ACTIVE" "$OUT" && grep -q "vm208 *STANDBY (hot)" "$OUT" && grep -q "ct204 *missing" "$OUT"'
  check "status: guard IPs" 'grep -q "guard IP 10.0.0.1 answers" "$OUT"'
  check "status of one pair, by name" '[ "$(run status homeassistant)" = 0 ] && grep -q "vm105" "$OUT" && ! grep -q "vm108" "$OUT"'
  check "status by peer vmid" '[ "$(run status 208)" = 0 ] && grep -q "vm108" "$OUT"'
  touch "$SIM/pve2/down"
  check "peer down: status still answers" '[ "$(run status)" = 0 ] && grep -q "pve2: UNREACHABLE" "$OUT" && grep -q "vm108 *ACTIVE" "$OUT"'
  rm -f "$SIM/pve2/down"
}

t_config() {
  echo "[config is data, never code]"; world
  local f=$SIM/pve1/etc/poorha/poorha.conf
  cat >>"$f" <<EOF
HEALTH_PING=\$(touch $SIM/pwned1)
REF_IP="10.0.0.2; touch $SIM/pwned2"
vm 300 peer=301 note="\`touch $SIM/pwned3\`"
vm 302 peer=303; touch $SIM/pwned4
touch $SIM/pwned5
EVIL=1
EOF
  check "nothing in the config is executed" '[ "$(run list)" = 0 ] && ! ls "$SIM"/pwned* >/dev/null 2>&1'
  check "bad values are refused and reported" 'grep -q "line ignored: HEALTH_PING=" "$OUT" && grep -q "REF_IP=.*refused" "$OUT" && grep -q "unknown setting EVIL" "$OUT"'
  check "a note is kept as text" 'grep -Fq "vm 300 peer=301 note=\"\\\`touch" "$OUT"'
  check "bad vm line ignored whole" '! grep -q "^vm 302" "$OUT"'
  check "hookscript reads the same config safely" '"$SIM/pve1/var/lib/vz/snippets/poorha-guard.sh" 108 pre-start >"$OUT" 2>&1; ! ls "$SIM"/pwned* >/dev/null 2>&1'
  world
  check "config NAME=value" '[ "$(run config GUARD_TRIES=7 HEALTH_PING=1.1.1.1)" = 0 ] && grep -q "^GUARD_TRIES=7\$" "$SIM/pve1/etc/poorha/poorha.conf" && grep -q "^vm 108 peer=208" "$SIM/pve1/etc/poorha/poorha.conf"'
  check "config refuses a dangerous value" '[ "$(run config "PEER_IP=1.2.3.4 -oProxyCommand=x")" != 0 ] && grep -q "^PEER_IP=192.168.1.2" "$SIM/pve1/etc/poorha/poorha.conf"'
  check "config file is private" '[ "$(stat -c %a "$SIM/pve1/etc/poorha/poorha.conf")" = 600 ]'
  check "_get only gives settings" '[ "$(run _get PATH)" != 0 ] && [ "$("$POORHA" _get STORAGE)" = local ]'
  check "set refuses a bad value" '[ "$(run set 105 "guard=1.2.3.4;id")" != 0 ]'
  check "set profile=router" '[ "$(run set 105 profile=router keep=net0)" = 0 ] && grep -q "^vm 105 peer=205 standby=hot keep=net0 guard=10.0.0.45 note=" "$SIM/pve1/etc/poorha/poorha.conf"'
  check "set is mirrored on the peer" 'grep -q "^vm 205 peer=105 standby=hot keep=net0" "$SIM/pve2/etc/poorha/poorha.conf"'
}

t_replicate() {
  echo "[replication]"; world
  check "cold pair: replicate" '[ "$(run replicate 105 -y)" = 0 ] && grep -q "replication OK" "$OUT"'
  check "twin holds the source config, under its own vmid" 'grep -q "^name: homeassistant" "$(c2 qemu-server/205.conf)" && grep -q "vm-205-disk-0" "$(c2 qemu-server/205.conf)"'
  check "twin is on standby: links down, stopped, onboot 0" 'grep -q "^net0: .*link_down=1" "$(c2 qemu-server/205.conf)" && ! running pve2 205 && grep -q "^onboot: 0" "$(c2 qemu-server/205.conf)"'
  check "twin keeps the guard and gets the note" 'grep -q "^hookscript: local:snippets/poorha-guard.sh" "$(c2 qemu-server/205.conf)" && grep -q "^#poorha%3A replicated from pve1/vm105 on " "$(c2 qemu-server/205.conf)"'
  check "identity mismatch (PVE 9.3): the option is passed" 'grep -q "guest identity: kept uid" "$OUT"'
  check "source untouched and still active" 'running pve1 105 && ! grep -q link_down "$(c1 qemu-server/105.conf)"'
  check "hot pair: twin restarted on standby" '[ "$(run replicate 108 -y)" = 0 ] && running pve2 208 && grep -q "^net1: .*link_down=1" "$(c2 qemu-server/208.conf)" && ! grep -q "^net0: .*link_down" "$(c2 qemu-server/208.conf)" && grep -q "^onboot: 1" "$(c2 qemu-server/208.conf)"'
  check "container: replicate (staged archive)" '[ "$(run replicate 103 -y)" = 0 ] && grep -q "^hostname: pihole" "$(c2 lxc/203.conf)" && ! ls "$SIM"/pve2/var/tmp/poorha-* >/dev/null 2>&1'
  check "reverse direction: pve2 -> pve1 creates the missing twin" '[ "$(run replicate 204 -y)" = 0 ] && grep -q "^hostname: unifi" "$(c1 lxc/204.conf)" && ! running pve1 204 && grep -q "link_down=1" "$(c1 lxc/204.conf)"'
  check "never onto an active copy" '[ "$(run replicate 105 --to pve1 -y)" != 0 ] && grep -q "is ACTIVE" "$OUT"'
  check "replicate all" '[ "$(run replicate all -y)" = 0 ] && grep -q "4 replication(s) OK" "$OUT"'
  touch "$SIM/old-pve"
  check "older PVE: no identity option, still works" '[ "$(run replicate 105 -y)" = 0 ]'
  rm -f "$SIM/old-pve"
  check "without -y and without a terminal: refused, nothing done" '[ "$(run replicate 105)" != 0 ] && grep -q "run it again with -y" "$OUT"'
}

t_failures() {
  echo "[failed replications]"; world
  echo "protection: 1" >>"$(c2 qemu-server/208.conf)"
  # The restore is refused before it writes anything (what PVE 9.3 did to poorha 0.3.1).
  touch "$SIM/hide-idm"   # the option exists but poorha does not see it
  check "refused restore: reported as such" '[ "$(run replicate 108 -y)" != 0 ] && grep -q "refused before anything was written" "$OUT" && grep -q "belongs to another guest" "$OUT"'
  rm -f "$SIM/hide-idm"
  check "refused restore: twin NOT modified, protection back" 'grep -q "was NOT modified" "$OUT" && grep -q "^protection: 1" "$(c2 qemu-server/208.conf)" && grep -q "uid=uidbbb208" "$(c2 qemu-server/208.conf)"'
  check "refused restore: hot twin running again, on standby" 'running pve2 208 && grep -q "^net1: .*link_down=1" "$(c2 qemu-server/208.conf)"'
  touch "$SIM/fail-restore"
  check "restore broken half-way: said incomplete" '[ "$(run replicate 105 -y)" != 0 ] && grep -q "may be missing or incomplete" "$OUT" && ! grep -q "NOT modified" "$OUT"'
  rm -f "$SIM/fail-restore"
  check "a locked twin is not activated" 'touch "$SIM/pve1/down.no"; [ "$(run activate 105 pve2 -f -y)" != 0 ] && grep -q "is locked" "$OUT"'
  check "a locked twin is not overwritten blindly" '[ "$(run replicate 105 -y)" != 0 ] && grep -q "is locked (create)" "$OUT"'
  POORHA_TEST_ROOT=$SIM/pve2 qm unlock 205
  check "replicating again repairs it" '[ "$(run replicate 105 -y)" = 0 ] && ! grep -q "^lock:" "$(c2 qemu-server/205.conf)"'
  touch "$SIM/fail-vzdump"
  check "backup failure on the source: twin untouched" '[ "$(run replicate 105 -y)" != 0 ] && grep -q "^name: homeassistant" "$(c2 qemu-server/205.conf)"'
  check "the failure is reported as a backup failure of the source" 'grep -q "the backup of pve1/vm105 failed" "$OUT"'
  rm -f "$SIM/fail-vzdump"
  check "container: replicated even when the caller has a restrictive umask" '( umask 077; "$POORHA" replicate 103 -y >"$OUT" 2>&1 </dev/null ) && grep -q "^#poorha%3A replicated from pve1/ct103" "$(c2 lxc/203.conf)"'
  touch "$SIM/pve2/down"
  check "peer down: replication refused cleanly" '[ "$(run replicate 105 -y)" != 0 ] && grep -q "pve2 is unreachable" "$OUT"'
  rm -f "$SIM/pve2/down"
}

t_switch() {
  echo "[switchover, activation, standby]"; world
  check "cold switch with replication" '[ "$(run switch 105 pve2 --replicate -y)" = 0 ] && grep -q "switchover done" "$OUT"'
  check "  new copy active, old one stopped on standby" 'running pve2 205 && ! grep -q link_down "$(c2 qemu-server/205.conf)" && ! running pve1 105 && grep -q "link_down=1" "$(c1 qemu-server/105.conf)" && grep -q "^onboot: 0" "$(c1 qemu-server/105.conf)"'
  check "cold switch back, without replication" '[ "$(run switch homeassistant pve1 --no-replicate -y)" = 0 ] && running pve1 105 && ! running pve2 205'
  check "hot switch (router)" '[ "$(run switch 108 pve2 --replicate -y)" = 0 ] && running pve2 208 && running pve1 108 && grep -q "^net1: .*link_down=1" "$(c1 qemu-server/108.conf)" && ! grep -q "^net1: .*link_down" "$(c2 qemu-server/208.conf)"'
  check "  the note of the pair is shown" 'grep -q "Move the ONU / fiber to the WAN port of pve2" "$OUT"'
  check "already active: nothing to do" '[ "$(run switch 108 pve2 -y)" = 0 ] && grep -q "already active" "$OUT"'
  check "activation refused while the guard IP answers" '[ "$(run activate 108 pve1 -y)" != 0 ] && grep -q "still answers on the LAN" "$OUT" && grep -q "^net1: .*link_down=1" "$(c1 qemu-server/108.conf)"'
  check "standby of the active copy (cold: shut down)" '[ "$(run standby 105 pve1 -y)" = 0 ] && ! running pve1 105 && grep -q link_down "$(c1 qemu-server/105.conf)"'
  check "emergency activation of the twin" '[ "$(run activate 105 pve2 -y)" = 0 ] && running pve2 205 && ! grep -q link_down "$(c2 qemu-server/205.conf)" && grep -q "^onboot: 1" "$(c2 qemu-server/205.conf)"'
  # A switchover whose last step fails puts the old copy back into service.
  world
  echo "lock: backup" >>"$(c2 qemu-server/205.conf)"
  check "failed switchover: old copy back in service" '[ "$(run switch 105 pve2 --no-replicate -y)" != 0 ] && grep -q "back in service" "$OUT" && running pve1 105 && ! grep -q link_down "$(c1 qemu-server/105.conf)"'
}

t_guard() {
  echo "[guard]"; world
  check "test: standby copy may start" '[ "$(run guard test 108 pve2)" = 0 ] && grep -q "links down (standby)" "$OUT" && grep -q "start ALLOWED" "$OUT"'
  POORHA_TEST_ROOT=$SIM/pve2 qm stop 205; POORHA_TEST_ROOT=$SIM/pve2 qm set 205 --net0 "virtio=BC:24:11:00:05:01,bridge=vmbr0"
  check "test: links up while the twin is active -> blocked" '[ "$(run guard test 105 pve2)" = 0 ] && grep -q "twin 105 is ACTIVE on pve1 -- START BLOCKED" "$OUT" && grep -q "start BLOCKED" "$OUT"'
  check "a real start is blocked by the hookscript" '! POORHA_TEST_ROOT=$SIM/pve2 qm start 205 >"$OUT" 2>&1 && ! running pve2 205'
  touch "$SIM/pve1/down"
  check "peer dead but its IP answers -> blocked by the LAN check" '! POORHA_TEST_ROOT=$SIM/pve2 qm start 205 >"$OUT" 2>&1 && grep -q "10.0.0.45 already answers" "$OUT"'
  POORHA_TEST_ROOT=$SIM/pve1 qm stop 105
  check "peer dead, IP silent, LAN alive -> allowed" 'POORHA_TEST_ROOT=$SIM/pve2 qm start 205 >"$OUT" 2>&1 && grep -q "LAN is working" "$OUT" && running pve2 205'
  rm -f "$SIM/pve1/down"
  check "guard off / on" '[ "$(run guard off pve2)" = 0 ] && [ -e "$SIM/pve2/etc/poorha/guard.disable" ] && [ "$(run status)" = 0 ] && grep -q "pve2: guard DISABLED" "$OUT" && [ "$(run guard on pve2)" = 0 ] && [ ! -e "$SIM/pve2/etc/poorha/guard.disable" ]'
  check "unprotected guest: start allowed" '"$SIM/pve1/var/lib/vz/snippets/poorha-guard.sh" 110 pre-start | grep -q "not protected"'
}

t_pairs() {
  echo "[adding and removing pairs]"; world
  check "add: twin vmid proposed, config mirrored" '[ "$(run add 110)" = 0 ] && grep -q "^vm 110 peer=110" "$SIM/pve1/etc/poorha/poorha.conf" && grep -q "^vm 110 peer=110" "$SIM/pve2/etc/poorha/poorha.conf"'
  check "add: hookscript attached" 'grep -q "^hookscript: local:snippets/poorha-guard.sh" "$(c1 qemu-server/110.conf)"'
  check "add twice refused" '[ "$(run add 110)" != 0 ]'
  check "first replication creates the twin" '[ "$(run replicate 110 --to pve2 -y)" = 0 ] && grep -q "^name: win11-test" "$(c2 qemu-server/110.conf)"'
  check "set peer=: the twin moves" '[ "$(run set 110 peer=310)" = 0 ] && grep -q "^vm 110 peer=310" "$SIM/pve1/etc/poorha/poorha.conf" && grep -q "^vm 310 peer=110" "$SIM/pve2/etc/poorha/poorha.conf" && ! grep -q "^vm 110 " "$SIM/pve2/etc/poorha/poorha.conf" && ! grep -q hookscript "$(c2 qemu-server/110.conf)"'
  check "remove: both configs, hookscript detached, guest kept" '[ "$(run remove 110 -y)" = 0 ] && ! grep -q "^vm 110" "$SIM/pve1/etc/poorha/poorha.conf" && ! grep -q "^vm 310" "$SIM/pve2/etc/poorha/poorha.conf" && ! grep -q hookscript "$(c1 qemu-server/110.conf)" && [ -e "$(c1 qemu-server/110.conf)" ]'
  check "_apply: the batch of the Guests screen" '[ "$(run _apply rm:105 add:L:110:410 -y)" = 0 ] && ! grep -q "^vm 105" "$SIM/pve1/etc/poorha/poorha.conf" && grep -q "^vm 110 peer=410" "$SIM/pve1/etc/poorha/poorha.conf" && grep -q "^vm 410 peer=110" "$SIM/pve2/etc/poorha/poorha.conf"'
  check "peer entries are parsed, not evaluated" 'printf "vm 500 peer=501 note=\"\$(touch %s/pwned)\"\n" "$SIM" >>"$SIM/pve2/etc/poorha/poorha.conf"; POORHA_TEST_ROOT=$SIM/pve2 "$POORHA" _dump-vms >"$OUT" 2>&1; ! [ -e "$SIM/pwned" ]'
}

t_jobs() {
  echo "[background jobs]"; world
  local d=$SIM/pve1/var/log/poorha/jobs/20260101-000000-1; mkdir -p "$d"; echo "test" >"$d/label"
  POORHA_EVENTS=$d/events "$POORHA" replicate 105 -y >"$d/log" 2>&1 </dev/null
  check "a job records its steps and its result" 'grep -q "	step	transfer:" "$d/events" && tail -n1 "$d/events" | grep -q "	result	ok"'
  check "poorha jobs / log" '[ "$(run jobs)" = 0 ] && grep -q "20260101-000000-1 *ok *test" "$OUT" && [ "$(run log)" = 0 ] && grep -q "replication OK" "$OUT"'
  d=$SIM/pve1/var/log/poorha/jobs/20260101-000000-2; mkdir -p "$d"
  POORHA_EVENTS=$d/events "$POORHA" replicate 105 --to pve1 -y >"$d/log" 2>&1 </dev/null
  check "a failed job says why" 'grep -q "	error	.*is ACTIVE" "$d/events" && tail -n1 "$d/events" | grep -q "	result	failed"'
  if command -v flock >/dev/null 2>&1; then
    echo 0.3 >"$SIM/speed"
    "$POORHA" replicate 105 -y >/dev/null 2>&1 </dev/null &
    sleep 0.5
    check "one operation at a time on a pair" '[ "$(run standby 105 pve2 -y)" != 0 ] && grep -q "another poorha operation is running" "$OUT"'
    wait
  else
    echo "  skip one operation at a time on a pair (no flock here)"
  fi
}

t_tui() {
  echo "[interface]"; world
  local py=${PYTHON:-python3}
  "$py" -c "import pyte" 2>/dev/null || { echo "  skip interface (python module pyte missing: pip install pyte, or PYTHON=...)"; return 0; }
  echo 0.3 >"$SIM/speed"
  "$py" "$T/tui_drive.py" -s 24x80 "$POORHA" snap DOWN r snap y wait:6 snap ESC TAB DOWN DOWN ENTER wait:1 snap >"$OUT" 2>&1
  check "overview: one line per pair, on 80x24" 'grep -q "homeassistant  vm105 ACTIVE      vm205 STANDBY" "$OUT" && grep -q "opnsense       vm108 ACTIVE      vm208 STANDBY hot" "$OUT"'
  check "replication asks before overwriting" 'grep -q "pve2/vm205 will be OVERWRITTEN" "$OUT"'
  check "the job runs in the background and is followed" 'grep -q "Replicate homeassistant: pve1 -> pve2   + done" "$OUT" && grep -q "replication OK" "$OUT"'
  check "the replication really happened" 'grep -q "^#poorha%3A replicated from pve1/vm105" "$(c2 qemu-server/205.conf)" && grep -q "	result	ok" "$SIM"/pve1/var/log/poorha/jobs/*/events'
  check "guests screen lists what is not protected" 'grep -q "\[ \] win11-test" "$OUT"'
  check "each screen explains itself" 'grep -q "Your protected guests and their two copies" "$OUT" && grep -q "Choose the guests poorha protects" "$OUT"'
  "$py" "$T/tui_drive.py" -s 24x80 "$POORHA" click:4,6 snap click:4,3 click:30,9 snap DOWN snap ESC i snap >"$OUT" 2>&1
  check "mouse: a click on the menu opens the screen" 'grep -q "The guard is a safety lock" "$OUT"'
  check "mouse: a click on a guest opens its functions, with their explanation" 'grep -q "Planned switchover" "$OUT" && grep -q "What it does" "$OUT" && grep -q "Refreshes the spare copy" "$OUT"'
  check "the explanation follows the function under the cursor" 'grep -q "Moves a guest to the other host" "$OUT"'
  check "i hides the explanations" '[ "$(grep -c "Your protected guests and their two copies" "$OUT")" = 0 ] && grep -q "Explanations hidden" "$OUT"'
  check "nothing leaked on stderr" '[ ! -s "$SIM/pve1/run/poorha/tui.err" ]'
  check "terminal too small is said" '"$py" "$T/tui_drive.py" -s 15x60 "$POORHA" snap 2>&1 | grep -q "Terminal too small"'
}

tests=("$@"); ((${#tests[@]})) || tests=(basics config replicate failures switch guard pairs jobs tui)
for t in "${tests[@]}"; do "t_$t"; done
[ -z "${SIM:-}" ] || sim_cleanup
echo
echo "$pass passed, $fail failed"
((fail == 0))
