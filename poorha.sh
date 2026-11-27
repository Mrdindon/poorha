#!/bin/bash
# =============================================================================
#  poorha -- poor man's HA for Proxmox VMs and containers between two
#            non-clustered hosts (no Ceph, no shared storage).
#
#  Every protected guest (VM or LXC container) has a twin on the other host:
#  an exact copy (same MACs) made by vzdump | zstd | ssh | qmrestore. Only one
#  of the two is ACTIVE (running, NICs connected); the other is on STANDBY
#  (NICs link_down=1 except the ones listed in "keep", running or stopped).
#
#  A single file, installed on both hosts:
#    /usr/local/sbin/poorha                 the tool (text interface + CLI)
#    /var/lib/vz/snippets/poorha-guard.sh   the SAME file, used as the
#                                           Proxmox hookscript (guard)
#  Each host has its own /etc/poorha/poorha.conf; poorha mirrors the "vm"
#  lines on the peer itself (vmids swapped).
#
#  Usage: poorha            text interface (TUI)
#         poorha help       command line
#
#  Requirements: bash >= 4.4, ssh, zstd, arping, flock, perl (all on a
#  Proxmox VE host, or installed by "poorha deploy").
# =============================================================================

VERSION=1.0.0

# POORHA_TEST_ROOT: test suite only, an alternate root for every path below.
TR=${POORHA_TEST_ROOT:-}
CONF_DIR=$TR/etc/poorha
CONF=$CONF_DIR/poorha.conf
GUARD_OFF_FLAG=$CONF_DIR/guard.disable
BIN=$TR/usr/local/sbin/poorha
SNIPPET_DIR=$TR/var/lib/vz/snippets
SNIPPET_NAME=poorha-guard.sh
SNIPPET_REF="local:snippets/$SNIPPET_NAME"
LOG_DIR=$TR/var/log/poorha
JOBS_DIR=$LOG_DIR/jobs
RUN_DIR=$TR/run/poorha
PVE_DIR=$TR/etc/pve
ROUTER_NOTE="Move the ONU / fiber to the WAN port of %NODE%."

# The same places as a REMOTE shell must name them: expanded over there, so
# that each node resolves its own root. Quoted, ready to paste in a command.
X='${POORHA_TEST_ROOT:-}'
X_BIN="\"$X/usr/local/sbin/poorha\""
X_CONF="\"$X/etc/poorha/poorha.conf\""
X_CONF_DIR="\"$X/etc/poorha\""
X_GUARD_OFF="\"$X/etc/poorha/guard.disable\""
X_SNIPPET_DIR="\"$X/var/lib/vz/snippets\""
X_SNIPPET="\"$X/var/lib/vz/snippets/$SNIPPET_NAME\""
X_LOG_DIR="\"$X/var/log/poorha\""

# =============================================================================
#  CONFIGURATION MODEL -- shared by the hookscript and the tool.
#
#  The file is READ AS DATA: nothing in it is ever sourced or evaluated, and
#  every value is checked before it is used (it ends up in commands run as
#  root on both hosts).
# =============================================================================
SETTINGS=(NODE_NAME NODE_IP PEER_NAME PEER_IP STORAGE REF_IP GUARD_TRIES HEALTH_PING TMP_DIR)
VM_KEYS=(peer type standby keep guard ref note)
VM_IDS=()            # protected guests, by local vmid
declare -A V=()      # V[<local vmid>.<key>]
CONF_WARN=()         # what load_conf refused
NODE_NAME="" NODE_IP="" PEER_NAME="" PEER_IP="" STORAGE="" REF_IP="" GUARD_TRIES="" HEALTH_PING="" TMP_DIR=""

RE_IP4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
RE_HOST='^[A-Za-z0-9]([A-Za-z0-9._:-]*[A-Za-z0-9])?$'
RE_NAME='^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$'

defaults() {
  [ -n "$NODE_NAME" ] || NODE_NAME=$(hostname -s 2>/dev/null)
  [ -n "$STORAGE" ] || STORAGE=local-lvm
  [ -n "$GUARD_TRIES" ] || GUARD_TRIES=15
  [ -n "$TMP_DIR" ] || TMP_DIR=/var/tmp
}

# vg KEY OPTION -> REPLY (no subshell); vget prints it.
vg()     { REPLY=${V[$1.$2]:-}; [ "$2" = standby ] && REPLY=${REPLY:-cold}; return 0; }
vget()   { vg "$1" "$2"; printf '%s' "$REPLY"; }
has_vm() { [ -n "${V[$1.peer]+x}" ]; }
vtype()  { if [ "${V[$1.type]:-}" = lxc ]; then echo lxc; else echo qemu; fi; }   # qemu | lxc
pcmd()   { if [ "${V[$1.type]:-}" = lxc ]; then echo pct; else echo qm; fi; }    # CLI of the pair
kind()   { if [ "${V[$1.type]:-}" = lxc ]; then echo ct; else echo vm; fi; }     # label prefix

# split_words LINE -> WORDS[]. Shell-like quoting ("..", '..', $'..', \x) is
# understood, a "#" starting a word starts a comment. Nothing is expanded.
split_words() {
  local s=$1 w="" c q="" have=0 i n=${#1} e
  WORDS=()
  for ((i = 0; i < n; i++)); do
    c=${s:i:1}
    case $q in
      "'") if [ "$c" = "'" ]; then q=""; else w+=$c; fi ;;
      '"') if [ "$c" = '"' ]; then q=""
           elif [ "$c" = "\\" ] && [[ ${s:i+1:1} == [\"\\\$\`] ]]; then ((i++)); w+=${s:i:1}
           else w+=$c; fi ;;
      A)   if [ "$c" = "'" ]; then q=""
           elif [ "$c" = "\\" ]; then
             ((i++)); e=${s:i:1}
             case $e in
               n) w+=$'\n' ;; t) w+=$'\t' ;; e|E) w+=$'\e' ;; r) w+=$'\r' ;;
               x) printf -v e '%b' "\\x${s:i+1:2}"; w+=$e; ((i += 2)) ;;
               [0-7]) printf -v e '%b' "\\0${s:i:3}"; w+=$e; ((i += 2)) ;;
               *) w+=$e ;;
             esac
           else w+=$c; fi ;;
      *)   case $c in
             ' '|$'\t') if ((have)); then WORDS+=("$w"); w=""; have=0; fi ;;
             '#')  if ((have)); then w+=$c; else break; fi ;;
             '"')  q='"'; have=1 ;;
             "'")  if ((have)) && [ "${w: -1}" = '$' ]; then w=${w%?}; q=A; else q="'"; fi; have=1 ;;
             "\\") ((i++)); w+=${s:i:1}; have=1 ;;
             *)    w+=$c; have=1 ;;
           esac ;;
    esac
  done
  ((have)) && WORDS+=("$w")
  return 0
}

# setting_check NAME VALUE -> 0, or 1 with the reason in REPLY
setting_check() {
  local v=$2
  REPLY=""
  case $1 in
    NODE_NAME|PEER_NAME) [[ -z $v || $v =~ $RE_NAME ]] || REPLY="a host name is expected (letters, digits, . - _)" ;;
    NODE_IP|PEER_IP|REF_IP|HEALTH_PING)
                         [[ -z $v || $v =~ $RE_HOST ]] || REPLY="an IP address or a host name is expected" ;;
    STORAGE)             [[ $v =~ $RE_NAME ]] || REPLY="a Proxmox storage ID is expected" ;;
    GUARD_TRIES)         [[ $v =~ ^[0-9]{1,3}$ ]] && ((v >= 1)) || REPLY="a number from 1 to 999 is expected" ;;
    TMP_DIR)             [[ $v =~ ^/[A-Za-z0-9._/-]*$ && $v != *..* ]] || REPLY="an absolute path is expected (letters, digits, . _ - /)" ;;
    *)                   REPLY="unknown setting" ;;
  esac
  [ -z "$REPLY" ]
}

# vm_check OPTION VALUE -> 0, or 1 with the reason in REPLY
vm_check() {
  local v=$2
  REPLY=""
  case $1 in
    peer)      [[ $v =~ ^[0-9]{3,9}$ ]]                      || REPLY="peer: a vmid is expected" ;;
    type)      [[ $v =~ ^(qemu|lxc)?$ ]]                     || REPLY="type: qemu or lxc" ;;
    standby)   [[ $v =~ ^(cold|hot)$ ]]                      || REPLY="standby: cold or hot" ;;
    keep)      [[ $v =~ ^(net[0-9]{1,2}(,net[0-9]{1,2})*)?$ ]] || REPLY="keep: netX[,netY...] (or empty)" ;;
    guard|ref) [[ -z $v || $v =~ $RE_IP4 ]]                  || REPLY="$1: an IPv4 address is expected (or empty)" ;;
    note)      [[ ${#v} -le 200 && $v != *[[:cntrl:]]* ]]    || REPLY="note: one line of text, 200 characters at most" ;;
    *)         REPLY="unknown VM option: $1 (${VM_KEYS[*]} profile)" ;;
  esac
  [ -z "$REPLY" ]
}

# conf_vm ID key=value... : a "vm" line of the config. A bad line is refused
# whole (a pair with half its options would be worse than no pair).
conf_vm() {
  local id=$1 kv k; shift
  local -A tmp=()
  [[ $id =~ ^[0-9]{3,9}$ ]] || { CONF_WARN+=("vm $id: not a vmid, line ignored"); return 0; }
  for kv in "$@"; do
    k=${kv%%=*}
    if [[ $kv != *=* ]] || ! vm_check "$k" "${kv#*=}"; then
      CONF_WARN+=("vm $id: \"$kv\" refused${REPLY:+ ($REPLY)}, line ignored"); return 0
    fi
    tmp[$k]=${kv#*=}
  done
  [ -n "${tmp[peer]:-}" ] || { CONF_WARN+=("vm $id: peer= missing, line ignored"); return 0; }
  has_vm "$id" || VM_IDS+=("$id")
  for k in "${VM_KEYS[@]}"; do unset "V[$id.$k]"; done
  for k in "${!tmp[@]}"; do V[$id.$k]=${tmp[$k]}; done
}

load_conf() {
  local line k v
  VM_IDS=(); V=(); CONF_WARN=()
  for k in "${SETTINGS[@]}"; do printf -v "$k" '%s' ""; done
  [ -r "$CONF" ] || { defaults; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    split_words "$line"
    ((${#WORDS[@]})) || continue
    if [ "${WORDS[0]}" = vm ]; then
      conf_vm "${WORDS[@]:1}"
    elif ((${#WORDS[@]} == 1)) && [[ ${WORDS[0]} == [A-Z]*=* ]]; then
      k=${WORDS[0]%%=*}; v=${WORDS[0]#*=}
      if [[ " ${SETTINGS[*]} " != *" $k "* ]]; then CONF_WARN+=("unknown setting $k ignored")
      elif [ -n "$v" ] && ! setting_check "$k" "$v"; then CONF_WARN+=("$k=\"$v\" refused: $REPLY")
      else printf -v "$k" '%s' "$v"; fi
    else
      CONF_WARN+=("line ignored: $line")
    fi
  done <"$CONF"
  defaults
  return 0
}

# ------------------------------------------------------------ NIC helpers ----
declare -A NIC_CFG=()
NICS=() LAN=none BRIDGE1=""

# nic_scan "<guest config>" "<keep>" -> NICS[] NIC_CFG[net] BRIDGE1
#   LAN = up | down | none : state of the NICs that standby cuts (not kept)
nic_scan() {
  local line net cfg watched=0 up=0
  NICS=(); NIC_CFG=(); LAN=none; BRIDGE1=""
  while IFS= read -r line; do
    [[ $line =~ ^(net[0-9]+):\ (.*)$ ]] || continue
    net=${BASH_REMATCH[1]}; cfg=${BASH_REMATCH[2]}
    NICS+=("$net"); NIC_CFG[$net]=$cfg
    [[ ",$2," == *",$net,"* ]] && continue
    watched=1
    [[ $cfg == *link_down=1* ]] || up=1
    if [ -z "$BRIDGE1" ] && [[ $cfg =~ bridge=([^,]+) ]]; then BRIDGE1=${BASH_REMATCH[1]}; fi
  done <<<"$1"
  if ((watched)); then if ((up)); then LAN=up; else LAN=down; fi; fi
  return 0
}

# Reads a guest straight from the files of pmxcfs: "qm" / "pct" take a second
# or more each. Remote-safe: defines pq <vmid> (VM) and pl <vmid> (container),
# which print "@@vm <id>", then "status: ..." and the current config, or
# nothing more when the guest does not exist.
read -r -d '' PROBE_FUNCS <<'EOS'
T=${POORHA_TEST_ROOT:-}
pq() { f=$T/etc/pve/qemu-server/$1.conf; p=$T/var/run/qemu-server/$1.pid; echo "@@vm $1"; [ -e "$f" ] || return 0
  if [ -e "$p" ] && kill -0 "$(cat "$p")" 2>/dev/null; then echo "status: running"; else echo "status: stopped"; fi
  sed '/^\[/,$d' "$f"; }
pl() { f=$T/etc/pve/lxc/$1.conf; echo "@@vm $1"; [ -e "$f" ] || return 0
  if [ "$(lxc-info -n "$1" -sH 2>/dev/null)" = RUNNING ]; then echo "status: running"; else echo "status: stopped"; fi
  sed '/^\[/,$d' "$f"; }
EOS

# =============================================================================
#  HOOKSCRIPT MODE -- Proxmox calls: <script> <vmid> <phase>
#  Must stay self-contained: no prompt, nothing but the functions above.
# =============================================================================
hook_main() {
  local vmid=$1 phase=$2 conf keep peer out rc ip br ref tries i f=pq prun pconf
  [ "$phase" = "pre-start" ] || return 0
  hlog() { echo "poorha-guard[$vmid]: $*"; }

  if ! load_conf; then hlog "no $CONF -- start allowed"; return 0; fi
  if ! has_vm "$vmid"; then hlog "guest not protected by poorha -- start allowed"; return 0; fi
  [ "$(vtype "$vmid")" = lxc ] && f=pl
  if [ -e "$GUARD_OFF_FLAG" ]; then hlog "guard disabled ($GUARD_OFF_FLAG) -- start allowed"; return 0; fi

  keep=${V[$vmid.keep]:-}; peer=${V[$vmid.peer]:-}
  conf=$(bash -c "$PROBE_FUNCS"$'\n'"$f $vmid" 2>/dev/null)
  nic_scan "$conf" "$keep"; br=$BRIDGE1
  case $LAN in
    down) hlog "links down (standby) -- start allowed"; return 0 ;;
    none) hlog "no NIC that standby can cut -- relying on the peer check" ;;
  esac

  # 1. Ask the peer whether the twin is active
  if [ -n "$PEER_IP" ] && [ -n "$peer" ]; then
    out=$(ssh -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=accept-new "root@$PEER_IP" \
          "$PROBE_FUNCS"$'\n'"$f $peer" 2>/dev/null)
    rc=$?
    prun=0; [[ $out == *$'\n'"status: running"* ]] && prun=1
    pconf=${out#*$'\n'}
    nic_scan "$pconf" "$keep"
    if [ "$rc" = 255 ]; then
      hlog "$PEER_NAME unreachable -- peer check skipped"
    elif [ "$rc" != 0 ]; then
      hlog "$PEER_NAME could not be asked (exit $rc) -- peer check skipped"
    elif [ "$prun" = 1 ] && [ "$LAN" != down ]; then
      hlog "twin $peer is ACTIVE on $PEER_NAME -- START BLOCKED"
      return 1
    else
      hlog "twin $peer on $PEER_NAME is not active"
    fi
  fi

  # 2. Is the service IP already answering on the LAN?
  ip=${V[$vmid.guard]:-}
  if [ -z "$ip" ]; then hlog "no guard IP -- start allowed"; return 0; fi
  if [ -z "$br" ]; then hlog "no bridge to probe -- start allowed"; return 0; fi
  if ! command -v arping >/dev/null 2>&1; then hlog "arping missing -- START BLOCKED to be safe"; return 1; fi
  ref=${V[$vmid.ref]:-}; ref=${ref:-$REF_IP}
  tries=$GUARD_TRIES; [ -n "$ref" ] || tries=3

  for ((i = 1; i <= tries; i++)); do
    if arping -q -c 1 -w 1 -I "$br" "$ip"; then
      hlog "$ip already answers on $br -- another copy is active, START BLOCKED"
      return 1
    fi
    if [ -n "$ref" ] && arping -q -c 1 -w 1 -I "$br" "$ref"; then
      hlog "LAN is working ($ref answers), $ip absent -- start allowed"
      return 0
    fi
  done
  hlog "$ip absent after $tries tries -- start allowed"
  return 0
}

if [[ "${1:-}" =~ ^[0-9]+$ && "${2:-}" =~ ^(pre|post)-(start|stop)$ ]]; then
  hook_main "$1" "$2"
  exit $?
fi

# =============================================================================
#  TOOL MODE
# =============================================================================
set -uo pipefail
shopt -s extglob
umask 022      # the commands poorha runs (vzdump of a container, qm, pct) need the usual one.
# What must be root's only is created that way: config 600, log and run directories 700.

SELF=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
TUI=0
YES=0
FORCE=0
PEER_DOWN=0
PEER_VERSION=""
RESERVED=""   # vmids handed out during a batch of additions: "L110 P205 ..."
SSH_BASE=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new)
SSH_OPTS=("${SSH_BASE[@]}" -o ControlMaster=auto -o "ControlPath=$RUN_DIR/%C" -o ControlPersist=60)

# Background jobs started by the interface say what they do in an event file
# (POORHA_EVENTS): the monitor reads it. One line: <epoch> TAB <kind> TAB <text>.
EVENTS=${POORHA_EVENTS:-}
unset POORHA_EVENTS    # ours only: what this job runs (here or on the peer) must not write in it
ev() {
  [ -n "$EVENTS" ] || return 0
  local t=${2%%$'\n'*}
  printf '%(%s)T\t%s\t%s\n' -1 "$1" "$t" >>"$EVENTS" 2>/dev/null
  return 0
}
die()  { echo "ERROR: $*" >&2; ev error "$*"; exit 1; }
info() { echo ">> $*"; ev step "$*"; }
warn() { echo "WARNING: $*" >&2; ev warn "$*"; }

confirm() {   # confirm "message"   (\n allowed) -- command line only
  ((YES)) && return 0
  [ -t 0 ] || die "this needs a confirmation: run it again with -y"
  local r
  printf '%b\n' "$1"
  read -r -p "Continue? [y/N] " r
  [[ "$r" =~ ^[yY]$ ]]
}

qcmd() { printf '%q ' "$@"; }   # quotes a command line for on()

# One operation at a time on a pair (replication, switchover, settings...).
# The lock lives as long as the process; subshells share it.
declare -A LOCKED=()
lock_pair() {
  local k=$1 fd
  [ -z "${LOCKED[$k]:-}" ] || return 0
  command -v flock >/dev/null 2>&1 || return 0
  exec {fd}>"$RUN_DIR/pair-$k.lock" || return 0
  flock -n "$fd" || die "another poorha operation is running on $(kind "$k")$k (see \"poorha jobs\")"
  LOCKED[$k]=1
}

# ------------------------------------------------------------ config edits --
qv() {   # value as written in the config file
  if [[ "$1" =~ ^[A-Za-z0-9._,:/@+%-]*$ ]]; then printf '%s' "$1"; return; fi
  local s=${1//\\/\\\\}; s=${s//\"/\\\"}; s=${s//\$/\\\$}; s=${s//\`/\\\`}
  printf '"%s"' "$s"
}

vm_set() {   # vm_set VMID key=value...   (validated; merges into an existing entry)
  local id=$1 kv k v; shift
  [[ "$id" =~ ^[0-9]{3,9}$ ]] || die "invalid vmid: $id"
  for kv in "$@"; do
    [[ "$kv" == *=* ]] || die "key=value expected: $kv"
    vm_check "${kv%%=*}" "${kv#*=}" || die "$REPLY"
  done
  has_vm "$id" || { VM_IDS+=("$id"); V[$id.peer]=""; }
  for kv in "$@"; do V[$id.${kv%%=*}]=${kv#*=}; done
}

del_vm() {
  local id=$1 i k keep=()
  for i in "${VM_IDS[@]}"; do [ "$i" = "$id" ] || keep+=("$i"); done
  VM_IDS=("${keep[@]}")
  for k in "${VM_KEYS[@]}"; do unset "V[$id.$k]"; done
}

vm_line() {   # "vm 108 peer=208 standby=hot ..." as written in the config
  local id=$1 k v line="vm $1"
  for k in "${VM_KEYS[@]}"; do
    v=${V[$id.$k]:-}; [ -n "$v" ] && line+=" $k=$(qv "$v")"
  done
  echo "$line"
}

mirror_args() {   # the entry as the peer must store it (vmids swapped), one arg per line
  local id=$1 k
  echo "peer=$id"
  for k in "${VM_KEYS[@]}"; do [ "$k" = peer ] || { vg "$id" "$k"; echo "$k=$REPLY"; }; done
}

key_of_peer() {   # key_of_peer PEER_VMID -> local vmid of the pair, or nothing
  local k
  for k in "${VM_IDS[@]}"; do [ "${V[$k.peer]:-}" = "$1" ] && { echo "$k"; return; }; done
}

sorted_ids() {   # -> SORTED[] : the pairs by vmid
  SORTED=()
  ((${#VM_IDS[@]})) || return 0
  mapfile -t SORTED < <(printf '%s\n' "${VM_IDS[@]}" | sort -n)
}

write_conf() {
  local id
  mkdir -p "$CONF_DIR" && chmod 700 "$CONF_DIR"
  sorted_ids
  {
    cat <<EOF
# poorha -- configuration of THIS node. Each node has its own file;
# poorha mirrors the "vm" lines on the peer itself (vmids swapped).
# Read as data, never executed. Generated on $(date '+%F %T') by poorha $VERSION

NODE_NAME=$(qv "$NODE_NAME")          # this host (hostname -s)
NODE_IP=$(qv "$NODE_IP")              # its IP on the MGMT link
PEER_NAME=$(qv "$PEER_NAME")          # the other host
PEER_IP=$(qv "$PEER_IP")
STORAGE=$(qv "$STORAGE")              # where replications received by THIS node land

REF_IP=$(qv "$REF_IP")                # always-on LAN device (switch): proves the LAN works
GUARD_TRIES=$(qv "$GUARD_TRIES")
HEALTH_PING=$(qv "$HEALTH_PING")      # optional: pinged from the source host before a replication
TMP_DIR=$(qv "$TMP_DIR")              # containers: the archive is staged here before "pct restore"

# Protected VMs:
# vm <local vmid> peer=<vmid on the peer> [type=lxc] [standby=cold|hot] [keep=netX,...]
#    [guard=<IP of the service>] [ref=<IP>] [note="text shown after activation, %NODE% = host"]
EOF
    for id in "${SORTED[@]}"; do vm_line "$id"; done
  } >"$CONF.tmp" && chmod 600 "$CONF.tmp" && mv "$CONF.tmp" "$CONF"
}

# ------------------------------------------------------------------ sides ----
#  L = this host, P = the peer.  A pair is designated by its local vmid (KEY).
nname() { if [ "$1" = L ]; then echo "$NODE_NAME"; else echo "$PEER_NAME"; fi; }
other() { if [ "$1" = L ]; then echo P; else echo L; fi; }
svmid() { if [ "$2" = L ]; then echo "$1"; else echo "${V[$1.peer]:-}"; fi; }   # svmid KEY SIDE
label() { echo "$(nname "$2")/$(kind "$1")$(svmid "$1" "$2")"; }

on() {   # on <L|P> "<command>"  -- local: bash -c ; peer: ssh (255 at once if known to be down)
  if [ "$1" = L ]; then bash -c "$2"
  elif ((PEER_DOWN)); then return 255
  else ssh "${SSH_OPTS[@]}" "root@$PEER_IP" "$2"; fi
}

peer_probe() {   # one SSH round trip: is the peer up, which poorha does it run?
  local out
  PEER_DOWN=0; PEER_VERSION=""
  if out=$(ssh "${SSH_OPTS[@]}" "root@$PEER_IP" "$X_BIN version 2>/dev/null; true" 2>/dev/null </dev/null); then
    PEER_VERSION=${out#poorha }
  else
    PEER_DOWN=1
  fi
}

version_mismatch() {   # -> a warning text if the peer runs another version (or none)
  ((PEER_DOWN)) && return 1
  [ "$PEER_VERSION" != "$VERSION" ] || return 1
  echo "$PEER_NAME runs poorha ${PEER_VERSION:-(not installed)}, this host $VERSION -- run \"poorha deploy\""
}

resolve_side() {
  case "$1" in
    L|l|local|"$NODE_NAME") echo L ;;
    P|p|peer|"$PEER_NAME")  echo P ;;
    *) die "unknown node: $1 (expected: $NODE_NAME or $PEER_NAME)" ;;
  esac
}

# "vmid name status qemu|lxc" for every guest of a node, from the files.
read -r -d '' LIST_SCRIPT <<'EOS'
T=${POORHA_TEST_ROOT:-}
for f in "$T"/etc/pve/qemu-server/*.conf "$T"/etc/pve/lxc/*.conf; do
  [ -e "$f" ] || continue
  id=${f##*/}; id=${id%.conf}
  case $f in
    */lxc/*) t=lxc; n=$(sed -n '/^\[/q;s/^hostname: //p' "$f")
             if [ "$(lxc-info -n "$id" -sH 2>/dev/null)" = RUNNING ]; then st=running; else st=stopped; fi ;;
    *)       t=qemu; n=$(sed -n '/^\[/q;s/^name: //p' "$f"); p=$T/var/run/qemu-server/$id.pid
             if [ -e "$p" ] && kill -0 "$(cat "$p")" 2>/dev/null; then st=running; else st=stopped; fi ;;
  esac
  n=$(printf '%s' "$n" | tr -cd 'A-Za-z0-9._-')
  echo "$id ${n:-$id} $st $t"
done | sort -n
EOS
read -r -d '' USED_SCRIPT <<'EOS'
T=${POORHA_TEST_ROOT:-}
ls "$T"/etc/pve/nodes/*/qemu-server/ "$T"/etc/pve/nodes/*/lxc/ "$T"/etc/pve/qemu-server/ "$T"/etc/pve/lxc/ 2>/dev/null \
  | sed -n 's/^\([0-9][0-9]*\)\.conf$/\1/p' | sort -u | tr '\n' ' '
EOS

list_vms() { on "$1" "$LIST_SCRIPT" 2>/dev/null </dev/null; }   # list_vms SIDE

declare -A USED=()   # SIDE -> " 100 101 ... " vmids in use on that node (cache)
load_used() {   # load_used SIDE
  local out
  out=$(on "$1" "$USED_SCRIPT" 2>/dev/null </dev/null) || return 1
  USED[$1]=" $out "
}

guest_type() {   # guest_type SIDE VMID -> qemu | lxc | nothing (no such guest)
  [[ $2 =~ ^[0-9]+$ ]] || return 0
  on "$1" "T=$X; if [ -e \"\$T/etc/pve/lxc/$2.conf\" ]; then echo lxc; elif [ -e \"\$T/etc/pve/qemu-server/$2.conf\" ]; then echo qemu; fi" 2>/dev/null </dev/null
}

resolve_vm() {   # local vmid | peer vmid | guest name -> KEY
  local x=$1 k id name st t
  if [[ "$x" =~ ^[0-9]+$ ]]; then
    has_vm "$x" && { echo "$x"; return; }
    k=$(key_of_peer "$x"); [ -n "$k" ] && { echo "$k"; return; }
  else
    while read -r id name st t; do
      [ "$name" = "$x" ] && has_vm "$id" && { echo "$id"; return; }
    done < <(list_vms L)
    while read -r id name st t; do
      k=$(key_of_peer "$id"); [ "$name" = "$x" ] && [ -n "$k" ] && { echo "$k"; return; }
    done < <(list_vms P)
  fi
  die "no protected guest matches \"$x\""
}

# --------------------------------------------------------------- VM state ----
VM_REACH=0 VM_EXISTS=0 VM_RUN=0 VM_LAN=none VM_CONF="" VM_NAME="" VM_REPL="" VM_HOOK=0 VM_LOCK="" VM_PROT=0
ROLE="" ROLE_TXT="" ACTIVE=0

url_decode() { local s=${1//\\/\\\\}; printf -v REPLY '%b' "${s//%/\\x}"; }

# parse_vm KEY "<status line + config>" -> the VM_* variables, NICS, NIC_CFG
parse_vm() {
  local line first=1
  VM_EXISTS=0 VM_RUN=0 VM_LAN=none VM_CONF="" VM_NAME="" VM_REPL="" VM_HOOK=0 VM_LOCK="" VM_PROT=0
  NICS=(); NIC_CFG=(); BRIDGE1=""
  [ -n "$2" ] || return 0
  VM_EXISTS=1
  while IFS= read -r line; do
    if ((first)); then first=0; [ "$line" = "status: running" ] && VM_RUN=1; continue; fi
    VM_CONF+=$line$'\n'
    case $line in
      'name: '*|'hostname: '*)        [ -n "$VM_NAME" ] || VM_NAME=${line#*: } ;;
      "hookscript: $SNIPPET_REF")     VM_HOOK=1 ;;
      'lock: '*)                      VM_LOCK=${line#lock: } ;;
      'protection: 1')                VM_PROT=1 ;;
      '#poorha%3A replicated from '*) url_decode "${line#\#poorha%3A }"; VM_REPL=$REPLY ;;
    esac
  done <<<"${2%$'\n'}"
  nic_scan "$VM_CONF" "${V[$1.keep]:-}"; VM_LAN=$LAN
}

get_vm() {   # get_vm KEY SIDE -> fresh state of that copy (one round trip)
  local out id f=pq
  id=$(svmid "$1" "$2"); [ "${V[$1.type]:-}" = lxc ] && f=pl
  VM_REACH=0; parse_vm "$1" ""
  out=$(on "$2" "$PROBE_FUNCS"$'\n'"$f $id" 2>/dev/null </dev/null) || return 0
  VM_REACH=1
  if [[ $out == *$'\n'* ]]; then parse_vm "$1" "${out#*$'\n'}"; fi
  return 0
}

# One round trip per node for every pair, both nodes at the same time.
read -r -d '' PROBE_NODE <<'EOS'
echo "@@node"
echo "version=$(sed -n 's/^VERSION=//p' "$T/usr/local/sbin/poorha" 2>/dev/null | head -n1)"
if [ -e "$T/etc/poorha/guard.disable" ]; then echo guard=off; else echo guard=on; fi
if [ -x "$T/usr/local/sbin/poorha" ] && [ -x "$T/var/lib/vz/snippets/poorha-guard.sh" ] && [ -r "$T/etc/poorha/poorha.conf" ]; then echo deployed=1; else echo deployed=0; fi
EOS

declare -A PROBE=() NODE=()   # PROBE[SIDE.KEY] = state text; NODE[SIDE.reach|version|guard|deployed]

probe_script() {   # probe_script SIDE -> REPLY
  local s=$1 k id out=$PROBE_FUNCS$'\n'$PROBE_NODE$'\n'
  for k in "${VM_IDS[@]}"; do
    if [ "$s" = L ]; then id=$k; else id=${V[$k.peer]:-}; fi
    [[ $id =~ ^[0-9]+$ ]] || continue
    if [ "${V[$k.type]:-}" = lxc ]; then out+="pl $id"$'\n'; else out+="pq $id"$'\n'; fi
  done
  REPLY=$out"true"
}

probe_parse() {   # probe_parse SIDE "<output>" <exit code>
  local s=$1 line cur="" k
  for k in "${VM_IDS[@]}"; do PROBE[$s.$k]=""; done
  NODE[$s.reach]=0; NODE[$s.version]=""; NODE[$s.guard]=""; NODE[$s.deployed]=0
  [ "$3" = 0 ] || return 0
  NODE[$s.reach]=1
  while IFS= read -r line; do
    case $line in
      '@@node') cur=node; continue ;;
      '@@vm '*) cur=${line#@@vm }; [ "$s" = L ] || cur=$(key_of_peer "$cur"); continue ;;
    esac
    if [ "$cur" = node ]; then
      [[ $line == *=* ]] && NODE[$s.${line%%=*}]=${line#*=}
    elif [ -n "$cur" ]; then
      PROBE[$s.$cur]+=$line$'\n'
    fi
  done <<<"$2"
  return 0
}

probe_all() {   # both nodes, in parallel
  local f out rc pid
  f=$(mktemp "$RUN_DIR/probe.XXXXXX") || die "cannot write in $RUN_DIR"
  probe_script P
  ( on P "$REPLY" >"$f" 2>/dev/null </dev/null; echo $? >"$f.rc" ) &
  pid=$!
  probe_script L
  out=$(on L "$REPLY" 2>/dev/null </dev/null); rc=$?
  wait "$pid" 2>/dev/null
  probe_parse L "$out" "$rc"
  probe_parse P "$(<"$f")" "$(cat "$f.rc" 2>/dev/null || echo 255)"
  rm -f "$f" "$f.rc"
}

get_vm_cached() {   # get_vm_cached KEY SIDE -- from the last probe
  VM_REACH=${NODE[$2.reach]:-0}
  parse_vm "$1" "${PROBE[$2.$1]:-}"
}

role() {   # after get_vm -> ROLE (11 characters at most), ROLE_TXT, ACTIVE
  ACTIVE=0
  if ((!VM_REACH)); then ROLE=UNREACHABLE; ROLE_TXT=UNREACHABLE
  elif ((!VM_EXISTS)); then ROLE=missing; ROLE_TXT=missing
  else
    case "$VM_LAN-$VM_RUN" in
      up-1)   ROLE=ACTIVE;        ROLE_TXT="ACTIVE"; ACTIVE=1 ;;
      none-1) ROLE=ACTIVE;        ROLE_TXT="ACTIVE (no NIC)"; ACTIVE=1 ;;
      up-0)   ROLE="stopped(up)"; ROLE_TXT="stopped (links up)" ;;
      down-1) ROLE="STANDBY hot"; ROLE_TXT="STANDBY (hot)" ;;
      down-0) ROLE=STANDBY;       ROLE_TXT="STANDBY" ;;
      *)      ROLE=stopped;       ROLE_TXT="stopped (no NIC)" ;;
    esac
  fi
  return 0
}
is_active() { role; ((ACTIVE)); }

nic_lines() {   # after get_vm KEY ...
  local net cfg br st keep=${V[$1.keep]:-}
  for net in "${NICS[@]}"; do
    cfg=${NIC_CFG[$net]}; br=""
    [[ $cfg =~ bridge=([^,]+) ]] && br=${BASH_REMATCH[1]}
    if [[ "$cfg" == *link_down=1* ]]; then st="link down"; else st="link up"; fi
    [[ ",$keep," == *",$net,"* ]] && st+="   (kept up on standby)"
    printf '        %-6s %-10s %s\n' "$net" "$br" "$st"
  done
}

links_set() {   # links_set KEY SIDE standby|up -- a single "qm set" for all NICs
  local k=$1 s=$2 mode=$3 net cfg new br args=() vmid keep
  vmid=$(svmid "$k" "$s"); keep=${V[$k.keep]:-}
  get_vm "$k" "$s"
  ((VM_REACH))  || die "$(nname "$s") is unreachable"
  ((VM_EXISTS)) || die "guest $vmid is missing on $(nname "$s")"
  for net in "${NICS[@]}"; do
    cfg=${NIC_CFG[$net]}; br=""
    [[ $cfg =~ bridge=([^,]+) ]] && br=${BASH_REMATCH[1]}
    new=${cfg//,link_down=[01]/}
    if [ "$mode" = standby ] && [[ ",$keep," != *",$net,"* ]]; then new+=",link_down=1"; fi
    if [ "$new" != "$cfg" ]; then
      args+=("--$net" "$new")
      if [[ "$new" == *link_down=1* ]]; then info "$(label "$k" "$s"): $net ($br) -> link down"
      else info "$(label "$k" "$s"): $net ($br) -> link up"; fi
    fi
  done
  if ((${#args[@]})); then
    on "$s" "$(pcmd "$k") set $vmid $(qcmd "${args[@]}") >/dev/null" </dev/null || die "$(pcmd "$k") set failed on $(nname "$s")"
  fi
}

ip_alive() {   # ip_alive KEY SIDE -- after get_vm KEY (any side): does the guard IP answer, seen from SIDE?
  local ip=${V[$1.guard]:-}
  [ -n "$ip" ] && [ -n "$BRIDGE1" ] || return 1
  on "$2" "arping -q -c 2 -w 3 -I $(qcmd "$BRIDGE1") $ip" >/dev/null 2>&1 </dev/null
}

auto_direction() {   # auto_direction KEY -> "L P" if the local copy is the only active one, "P L" for the reverse
  local a=0 b=0
  get_vm "$1" L; is_active && a=1
  get_vm "$1" P; is_active && b=1
  if ((a && !b)); then echo "L P"; elif ((b && !a)); then echo "P L"; fi
}

mp_warnings() {   # mp_warnings "<container config>" -> what a replication does NOT carry over
  local line mp v
  while IFS= read -r line; do
    [[ $line =~ ^(mp[0-9]+):\ (.*)$ ]] || continue
    mp=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
    if [[ "$v" == /* ]]; then
      echo "$mp: bind mount ${v%%,*} -- not replicated, must exist on the other host"
    elif [[ "$v" != *backup=1* ]]; then
      echo "$mp: volume ${v%%,*} excluded from backups (backup=1 missing) -- its data is NOT replicated"
    fi
  done <<<"$1"
}

activation_note() { local n=${V[$1.note]:-}; echo "${n//%NODE%/$(nname "$2")}"; }

# =============================================================================
#  PROTECTED GUESTS -- add / remove / settings
# =============================================================================
save_vm() {   # writes the local config and mirrors the entry on the peer
  local k=$1 a=()
  write_conf || die "cannot write $CONF"
  mapfile -t a < <(mirror_args "$k")
  on P "$X_BIN _set-vm $(qcmd "${V[$k.peer]}" "${a[@]}")" >/dev/null </dev/null \
    || warn "could not update the config of $PEER_NAME${PEER_VERSION:+ (poorha $PEER_VERSION)} -- run \"poorha deploy\" to resync"
}

hook_attach() {   # hook_attach SIDE VMID qm|pct -- only if the guest exists
  on "$1" "$3 status $2 >/dev/null 2>&1 || exit 0; $3 set $2 --hookscript $SNIPPET_REF >/dev/null" </dev/null \
    || warn "$(nname "$1")/$2: could not attach the hookscript"
}

hook_detach() {   # hook_detach SIDE VMID qm|pct -- only if it is ours
  on "$1" "$3 config $2 2>/dev/null | grep -qx 'hookscript: $SNIPPET_REF' && $3 set $2 --delete hookscript >/dev/null; true" </dev/null
}

vmid_used_conf() {   # vmid_used_conf SIDE VMID -- already part of a pair?
  if [ "$1" = L ]; then has_vm "$2"; else [ -n "$(key_of_peer "$2")" ]; fi
}

pick_free() {   # pick_free SIDE WANTED -> a vmid free on SIDE: WANTED, else the next free one
  local s=$1 id=$2 n
  [ -n "${USED[$s]+x}" ] || load_used "$s" || return 1
  [ "$id" -ge 100 ] 2>/dev/null || id=100
  for ((n = 0; n < 10000; n++, id++)); do
    if ! vmid_used_conf "$s" "$id" && [[ " $RESERVED " != *" $s$id "* && "${USED[$s]}" != *" $id "* ]]; then
      echo "$id"; return 0
    fi
  done
  return 1
}

guest_ip() {   # guest_ip SIDE VMID qemu|lxc -> IPv4 of the first watched NIC
  local s=$1 id=$2 conf mac ip=""
  if [ "$3" = lxc ]; then   # static ip= in the config, else what the running container reports
    conf=$(on "$s" "pct config $id" 2>/dev/null </dev/null)
    nic_scan "$conf" ""
    ((${#NICS[@]})) && [[ ${NIC_CFG[${NICS[0]}]} =~ ip=([0-9.]+) ]] && ip=${BASH_REMATCH[1]}
    [ -n "$ip" ] || ip=$(on "$s" "lxc-info -n $id -iH 2>/dev/null" </dev/null | grep -vE '^127\.|:' | head -n1)
    [[ $ip =~ $RE_IP4 ]] && echo "$ip"
    return 0
  fi
  conf=$(on "$s" "qm config $id" 2>/dev/null </dev/null)
  grep -qE '^agent: (1|enabled=1)' <<<"$conf" || return 0
  nic_scan "$conf" ""
  ((${#NICS[@]})) || return 0
  mac=$(grep -oiE '([0-9a-f]{2}:){5}[0-9a-f]{2}' <<<"${NIC_CFG[${NICS[0]}]}" | head -n1)
  [ -n "$mac" ] || return 0
  ip=$(on "$s" "qm status $id | grep -q running && timeout 10 qm guest cmd $id network-get-interfaces" 2>/dev/null </dev/null \
    | perl -MJSON::PP -e '
        my $mac = lc shift; my $j = eval { decode_json(join "", <STDIN>) } or exit;
        for my $if (@$j) {
          next unless lc($if->{"hardware-address"} // "") eq $mac;
          for my $a (@{ $if->{"ip-addresses"} || [] }) {
            if ($a->{"ip-address-type"} eq "ipv4") { print $a->{"ip-address"}; exit }
          }
        }' "$mac" 2>/dev/null)
  [[ $ip =~ $RE_IP4 ]] && echo "$ip"
  return 0
}

pair_add() {   # pair_add SIDE VMID [OTHER_VMID] [key=value...] -- protects guest VMID existing on SIDE
  local s=$1 id=$2 oid=${3:-} o key pv h ip="" t c conf w
  shift 3 2>/dev/null || shift $#
  o=$(other "$s")
  [[ $id =~ ^[0-9]{3,9}$ ]] || { warn "invalid vmid: $id"; return 1; }
  [[ -z $oid || $oid =~ ^[0-9]{3,9}$ ]] || { warn "invalid twin vmid: $oid"; return 1; }
  if vmid_used_conf "$s" "$id"; then warn "$(nname "$s")/$id is already protected"; return 1; fi
  t=$(guest_type "$s" "$id")
  if [ -z "$t" ]; then warn "guest $id does not exist on $(nname "$s")"; return 1; fi
  if [ "$t" = lxc ]; then c=pct; else c=qm; fi
  conf=$(on "$s" "$c config $id" 2>/dev/null </dev/null)
  h=$(sed -n 's/^hookscript: //p' <<<"$conf")
  if [ -n "$h" ] && [ "$h" != "$SNIPPET_REF" ] && [ "$FORCE" != 1 ]; then
    warn "$(nname "$s")/$id already uses the hookscript $h -- poorha would replace it (-f to accept)"; return 1
  fi
  if [ "$t" = lxc ]; then
    while read -r w; do [ -n "$w" ] && warn "$(nname "$s")/ct$id $w"; done <<<"$(mp_warnings "$conf")"
  fi
  if [ -z "$oid" ]; then
    oid=$(pick_free "$o" "$id") || { warn "no free vmid found on $(nname "$o")"; return 1; }
  elif vmid_used_conf "$o" "$oid"; then
    warn "vmid $oid on $(nname "$o") already belongs to another pair"; return 1
  fi
  RESERVED+=" $o$oid"
  if [ "$s" = L ]; then key=$id; pv=$oid; else key=$oid; pv=$id; fi

  vm_set "$key" "peer=$pv" "$@"
  [ "$t" = lxc ] && vm_set "$key" type=lxc
  if [ -z "${V[$key.guard]:-}" ]; then
    ip=$(guest_ip "$s" "$id" "$t")
    [ -n "$ip" ] && vm_set "$key" "guard=$ip"
  fi
  save_vm "$key"
  hook_attach "$s" "$id" "$c"
  hook_attach "$o" "$oid" "$c"
  info "protected: $(label "$key" L) <-> $(label "$key" P) (copy on $(nname "$s"))${ip:+ -- guard IP $ip}"
}

pair_remove() {   # pair_remove KEY -- the guests themselves are left untouched
  local k=$1 pv c ll lp; pv=${V[$k.peer]:-}; c=$(pcmd "$k")
  ll=$(label "$k" L); lp=$(label "$k" P)
  lock_pair "$k"
  hook_detach L "$k" "$c"
  hook_detach P "$pv" "$c"
  del_vm "$k"
  write_conf || die "cannot write $CONF"
  on P "$X_BIN _del-vm $pv" >/dev/null </dev/null || warn "could not update the config of $PEER_NAME -- run \"poorha deploy\""
  info "no longer protected: $ll <-> $lp (guests left as they are)"
}

expand_profile() {   # expand_profile key=value... -> KV=(...) with "profile=" expanded
  local kv out=() prof=""
  for kv in "$@"; do case "$kv" in profile=*) prof=${kv#*=} ;; *) out+=("$kv") ;; esac; done
  case "$prof" in
    "")       ;;
    standard) out=(standby=cold keep= note= "${out[@]}") ;;
    router)   out=(standby=hot "note=$ROUTER_NOTE" "${out[@]}") ;;
    *)        die "profile: standard or router" ;;
  esac
  KV=("${out[@]}")
}

candidates() {   # "SIDE VMID NAME STATUS TYPE" for every guest of both nodes that is not protected
  local s id name st t
  for s in L P; do
    while read -r id name st t; do
      [ -n "$id" ] || continue
      vmid_used_conf "$s" "$id" && continue
      echo "$s $id $name $st $t"
    done < <(list_vms "$s")
  done
}

cmd_add() {   # cmd_add VMID|all [NODE] [key=value...]
  local what=$1 s="" oid="" c n=0 bad=0 rest=() kv; shift
  if [ $# -gt 0 ] && [[ "$1" != *=* ]]; then s=$(resolve_side "$1") || exit 1; shift; fi
  expand_profile "$@"
  for kv in "${KV[@]}"; do case "$kv" in peer=*) oid=${kv#peer=} ;; *) rest+=("$kv") ;; esac; done

  if [ "$what" = all ]; then
    [ -z "$oid" ] || die "peer= cannot be used with \"all\""
    local list=() msg=""
    mapfile -t list < <(candidates)
    ((${#list[@]})) || { info "every guest is already protected"; return 0; }
    for c in "${list[@]}"; do
      # shellcheck disable=SC2086
      set -- $c; msg+="  $(nname "$1")/$([ "$5" = lxc ] && echo ct || echo vm)$2  $3\n"
    done
    confirm "Protect these guests (the twin is created on the other node by the first replication):\n\n$msg" || die "cancelled"
    for c in "${list[@]}"; do
      # shellcheck disable=SC2086
      set -- $c
      if pair_add "$1" "$2" "" "${rest[@]}"; then n=$((n + 1)); else bad=$((bad + 1)); fi
    done
    info "$n guest(s) added, $bad skipped"
    return 0
  fi

  [[ "$what" =~ ^[0-9]+$ ]] || die "usage: poorha add VMID|all [NODE] [peer=VMID] [key=value...]"
  if [ -z "$s" ]; then
    if [ -n "$(guest_type L "$what")" ]; then s=L
    elif [ -n "$(guest_type P "$what")" ]; then s=P
    else die "guest $what exists on neither node"; fi
  fi
  pair_add "$s" "$what" "$oid" "${rest[@]}" || exit 1
}

cmd_set() {   # cmd_set KEY key=value...
  local k=$1 kv old new o c; shift
  [ $# -gt 0 ] || die "usage: poorha set VM key=value...   (${VM_KEYS[*]} profile=standard|router)"
  expand_profile "$@"
  lock_pair "$k"
  old=${V[$k.peer]:-}
  for kv in "${KV[@]}"; do   # peer=: the twin moves to another vmid on the peer
    [[ "$kv" == peer=* ]] && [ "${kv#peer=}" != "$old" ] || continue
    new=${kv#peer=}
    o=$(key_of_peer "$new")
    [ -z "$o" ] || die "vmid $new on $PEER_NAME already belongs to the pair of $NODE_NAME/$o"
    get_vm "$k" P
    is_active && die "$(label "$k" P) is the ACTIVE copy -- switch to $NODE_NAME first, then change its vmid"
  done
  vm_set "$k" "${KV[@]}"
  new=${V[$k.peer]:-}
  [ "$(vget "$k" standby)" = hot ] && [ -z "${V[$k.keep]:-}" ] \
    && warn "hot standby without keep=: every NIC will be down on standby"
  save_vm "$k"
  if [ "$new" != "$old" ]; then
    c=$(pcmd "$k")
    on P "$X_BIN _del-vm $old" >/dev/null </dev/null || warn "could not remove the old entry from the config of $PEER_NAME"
    hook_detach P "$old" "$c"
    hook_attach P "$new" "$c"
    info "twin moved: $PEER_NAME/$(kind "$k")$old -> $(label "$k" P)"
    echo "   $PEER_NAME/$(kind "$k")$old is no longer protected and is left as it is: delete it if you do not need it."
    if on P "$c status $new >/dev/null 2>&1" </dev/null; then
      echo "   $(label "$k" P) already exists: the next replication toward $PEER_NAME OVERWRITES it."
    else
      echo "   The next replication toward $PEER_NAME creates $(label "$k" P)."
    fi
  fi
  info "$(vm_line "$k")"
  echo "   (link changes apply at the next standby / activation)"
}

cmd_list() {
  local k
  ((${#VM_IDS[@]})) || { echo "No protected guest."; return 0; }
  sorted_ids
  for k in "${SORTED[@]}"; do vm_line "$k"; done
}

# =============================================================================
#  ACTIONS
# =============================================================================
cmd_status() {   # cmd_status [KEY]
  local k s keys=() f d
  probe_all
  echo "poorha $VERSION -- on $NODE_NAME, peer $PEER_NAME ($PEER_IP)"
  for s in L P; do
    if ((${NODE[$s.reach]:-0})); then
      if [ "${NODE[$s.guard]}" = off ]; then d=DISABLED; else d=enabled; fi
      echo "  $(nname "$s"): guard $d, deployed: $( ((${NODE[$s.deployed]:-0})) && echo yes || echo NO), poorha ${NODE[$s.version]:-?}"
    else
      echo "  $(nname "$s"): UNREACHABLE"
    fi
  done
  for d in "${CONF_WARN[@]}"; do echo "  config: $d"; done
  echo
  ((${#VM_IDS[@]})) || { echo "  No protected guest -- \"poorha select\" or \"poorha add\"."; return 0; }
  if [ -n "${1:-}" ]; then keys=("$1"); else sorted_ids; keys=("${SORTED[@]}"); fi

  # The guard IPs are asked all at once: each one takes up to 3 s when silent.
  f=$(mktemp -d "$RUN_DIR/status.XXXXXX") || die "cannot write in $RUN_DIR"
  for k in "${keys[@]}"; do
    [ -n "${V[$k.guard]:-}" ] || continue
    get_vm_cached "$k" L; ((VM_EXISTS)) || get_vm_cached "$k" P
    ( if ip_alive "$k" L; then echo yes; else echo no; fi >"$f/$k" ) &
  done
  wait

  for k in "${keys[@]}"; do
    echo "  * $(vm_line "$k" | cut -d' ' -f2-)"
    for s in L P; do
      get_vm_cached "$k" "$s"; role
      printf '    %-14s %-9s %s%s\n' "$(nname "$s")" "$(kind "$k")$(svmid "$k" "$s")" "$ROLE_TXT" "${VM_NAME:+   ($VM_NAME)}"
      if ((VM_EXISTS)); then
        nic_lines "$k"
        ((VM_HOOK)) || echo "        hookscript NOT attached"
        [ -z "$VM_LOCK" ] || echo "        locked ($VM_LOCK)"
        [ -z "$VM_REPL" ] || echo "        $VM_REPL"
        [ "$(vtype "$k")" = lxc ] && mp_warnings "$VM_CONF" | sed 's/^/        /'
      fi
    done
    if [ -r "$f/$k" ]; then
      if [ "$(<"$f/$k")" = yes ]; then echo "    guard IP ${V[$k.guard]} answers on the LAN"
      else echo "    guard IP ${V[$k.guard]} does NOT answer on the LAN"; fi
    fi
    echo
  done
  rm -rf "$f"
}

# Rewrites the guest notes: drops any previous "poorha: " line, puts the new one first.
# Usage (on the destination host): perl - <vmid> '<note>' <qemu|lxc>
read -r -d '' REMOTE_NOTE <<'EOS'
use strict; use warnings; use JSON::PP;
my ($vmid, $note, $type) = @ARGV;
$type = 'qemu' unless ($type // '') eq 'lxc';
chomp(my $node = `hostname -s`);
my $json = `pvesh get /nodes/$node/$type/$vmid/config --output-format json 2>/dev/null`;
my $cfg = eval { decode_json($json) } or die "cannot read the config of guest $vmid\n";
my $desc = $cfg->{description} // '';
my @keep = grep { !/^\s*poorha: / } split /\n/, $desc;
shift @keep while @keep && $keep[0] =~ /^\s*$/;
my $new = join "\n", $note, (@keep ? ('', @keep) : ());
utf8::encode($new);
exec(($type eq 'lxc' ? 'pct' : 'qm'), 'set', $vmid, '--description', $new);
EOS

# disk_bytes "<guest config>" -> REPLY: what its disks add up to (0 when unknown)
disk_bytes() {
  local line n u total=0
  while IFS= read -r line; do
    [[ $line =~ ^(scsi|virtio|sata|ide|efidisk|tpmstate|rootfs|mp)[0-9]*:\ .*size=([0-9]+)([KMGT]?) ]] || continue
    [[ $line == *media=cdrom* ]] && continue
    n=${BASH_REMATCH[2]}; u=${BASH_REMATCH[3]}
    case $u in K) ((n *= 1024)) ;; M) ((n *= 1024 ** 2)) ;; G) ((n *= 1024 ** 3)) ;; T) ((n *= 1024 ** 4)) ;; esac
    ((total += n))
  done <<<"$1"
  REPLY=$total
}

human() {   # human BYTES -> REPLY
  local n=$1
  if ((n >= 1024 ** 3)); then REPLY="$(( (n * 10 / 1024 ** 3 + 5) / 10 )) GiB"
  elif ((n >= 1024 ** 2)); then REPLY="$((n / 1024 ** 2)) MiB"
  else REPLY="$((n / 1024)) KiB"; fi
}

# conf_core "<config>" -> REPLY: the config without what poorha itself changes
conf_core() {
  local line out=""
  while IFS= read -r line; do
    case $line in protection:*|'#'*|'') continue ;; esac
    out+=$line$'\n'
  done <<<"$1"
  REPLY=$out
}

# A restore that was REFUSED before it wrote anything (wrong option, guest
# locked, identity check...) leaves the old twin as it was: put its
# protection and its run state back instead of leaving it stopped and bare.
# -> 0 when the destination was found untouched and restored.
replicate_recover() {   # replicate_recover KEY DST "<config before>" PROT RUN RESTORE_LOG
  local k=$1 d=$2 before c dv
  c=$(pcmd "$k"); dv=$(svmid "$k" "$d")
  grep -qE "new volume ID|Formatting '|Creating filesystem|extracting archive|Logical volume|successfully (created|imported)" "$6" 2>/dev/null && return 1
  get_vm "$k" "$d"
  ((VM_REACH && VM_EXISTS)) && [ -z "$VM_LOCK" ] || return 1
  conf_core "$3"; before=$REPLY
  conf_core "$VM_CONF"
  [ -n "$before" ] && [ "$before" = "$REPLY" ] || return 1
  if [ "$4" = 1 ]; then
    on "$d" "$c set $dv --protection 1 >/dev/null" </dev/null || warn "could not set the protection of $(label "$k" "$d") again"
  fi
  if [ "$5" = 1 ] && [ "$VM_LAN" = down ]; then
    info "starting $(label "$k" "$d") again (standby, as before)"
    on "$d" "$c start $dv" </dev/null || warn "start refused -- see Tasks on $(nname "$d")"
  fi
  return 0
}

cmd_replicate() {   # cmd_replicate KEY SRC DST [start=1] [switching=0]
  local k=$1 s=$2 d=$3 start=${4:-1} switching=${5:-0} sv dv d_exists d_prot d_run d_conf warns="" msg t0 note dstore mode c t w rlog why need avail
  [ "$s" != "$d" ] || die "source and destination are the same"
  sv=$(svmid "$k" "$s"); dv=$(svmid "$k" "$d"); mode=$(vget "$k" standby); c=$(pcmd "$k"); t=$(vtype "$k")
  [[ $sv =~ ^[0-9]+$ && $dv =~ ^[0-9]+$ ]] || die "invalid vmids for this pair ($sv, $dv)"
  lock_pair "$k"

  # Destination: never a copy in service
  get_vm "$k" "$d"
  ((VM_REACH)) || die "$(nname "$d") is unreachable"
  is_active && die "$(label "$k" "$d") is ACTIVE -- a guest in service is never overwritten. Put it on standby first."
  d_exists=$VM_EXISTS; d_prot=$VM_PROT; d_run=$VM_RUN; d_conf=$VM_CONF
  [ -z "$VM_LOCK" ] || die "$(label "$k" "$d") is locked ($VM_LOCK) -- wait for the task to finish, or \"$c unlock $dv\" on $(nname "$d")"
  on "$d" "test -x $X_BIN && test -r $X_CONF" </dev/null || die "poorha is not deployed on $(nname "$d") -- run \"poorha deploy\" first"
  dstore=$(on "$d" "$X_BIN _get STORAGE" </dev/null)
  [[ $dstore =~ $RE_NAME ]] || die "no usable STORAGE in the config of $(nname "$d")"

  # Source
  get_vm "$k" "$s"
  ((VM_REACH))  || die "$(nname "$s") is unreachable"
  ((VM_EXISTS)) || die "source guest $sv is missing on $(nname "$s")"
  [ -z "$VM_LOCK" ] || die "$(label "$k" "$s") is locked ($VM_LOCK) -- a backup or a migration is running; try again later"
  if ((!switching)); then   # a switchover stops its source on purpose
    ((VM_RUN)) || warns+="  - the source guest is stopped\n"
    [ "$VM_LAN" = down ] && warns+="  - the source is NOT the active copy (links down)\n"
  fi
  if [ -n "$HEALTH_PING" ] && ! on "$s" "ping -c 2 -W 2 $HEALTH_PING >/dev/null 2>&1" </dev/null; then
    warns+="  - $HEALTH_PING does not answer from $(nname "$s")\n"
  fi
  if [ "$t" = lxc ]; then
    while read -r w; do [ -n "$w" ] && warns+="  - $w\n"; done <<<"$(mp_warnings "$VM_CONF")"
  fi
  # A first copy needs room for every disk; an existing twin gives its own back.
  if ((!d_exists)); then
    disk_bytes "$VM_CONF"; need=$REPLY
    avail=$(on "$d" "pvesm status --storage $dstore 2>/dev/null | awk 'NR>1{print \$6}'" </dev/null)
    if [[ $avail =~ ^[0-9]+$ ]] && ((need > 0 && avail * 1024 < need)); then
      human "$need"; w=$REPLY; human $((avail * 1024))
      warns+="  - storage $dstore of $(nname "$d") has $REPLY free, the disks add up to $w\n"
    fi
  fi

  msg="Replication of ${VM_NAME:-guest $sv}:  $(label "$k" "$s")  ->  $(label "$k" "$d")\nTarget storage: $dstore\n\n"
  if ((d_exists)); then msg+="Guest $dv on $(nname "$d") will be OVERWRITTEN."; else msg+="Guest $dv is created on $(nname "$d")."; fi
  ((d_prot)) && msg+="\nIts protection flag is lifted for the restore (the copy then gets the source's setting)."
  [ -n "$warns" ] && msg+="\n\nWARNING:\n$warns"
  confirm "$msg" || die "cancelled"
  if [ -n "$warns" ] && ((YES)); then printf 'WARNING:\n%b' "$warns" >&2; fi

  if ((d_prot)); then
    info "lifting the protection of $(label "$k" "$d")"
    on "$d" "$c set $dv --protection 0 >/dev/null" </dev/null || die "cannot lift the protection of $(label "$k" "$d")"
  fi
  if ((d_exists && d_run)); then
    info "stopping $(label "$k" "$d")"
    on "$d" "$c shutdown $dv --timeout 60 >/dev/null 2>&1 || $c stop $dv --skiplock 1 >/dev/null 2>&1; true" </dev/null
  fi

  rlog=$(mktemp "$RUN_DIR/restore.XXXXXX") || die "cannot write in $RUN_DIR"
  info "transfer: vzdump (snapshot) | zstd | ssh | $([ "$t" = lxc ] && echo "pct restore" || echo qmrestore)"
  t0=$SECONDS
  on "$s" "mkdir -p $X_LOG_DIR; set -o pipefail; vzdump $sv --mode snapshot --compress 0 --stdout 2>\"$X/var/log/poorha/vzdump-$sv.log\" | zstd -T0 -3 -q" </dev/null \
    | on "$d" "$X_BIN _receive $dv $t" 2>&1 | tee "$rlog"
  local rc=("${PIPESTATUS[@]}")
  if [ "${rc[0]}" != 0 ] || [ "${rc[1]}" != 0 ]; then
    why=""
    if [ "${rc[0]}" != 0 ]; then
      # The backup of the source failed: what the restore then says (empty archive) is only a consequence.
      why=$(on "$s" "grep -E '(tar|ERROR): ' \"$X/var/log/poorha/vzdump-$sv.log\" | head -n1 | cut -c1-200" 2>/dev/null </dev/null)
      # (No such line: the source was only cut short by a restore that refused, see below.)
      [ -z "$why" ] || why="the backup of $(label "$k" "$s") failed: ${why#INFO: }"
    fi
    [ -n "$why" ] || why=$(grep -vE '^(progress |CFG:|DEV:|CTIME:|restore vma|map |$)' "$rlog" | tail -n1)
    if ((d_exists)) && replicate_recover "$k" "$d" "$d_conf" "$d_prot" "$d_run" "$rlog"; then
      rm -f "$rlog"
      die "replication refused before anything was written: ${why:-see the log}
       $(label "$k" "$d") was NOT modified and is back as it was (the previous copy is still valid).
       vzdump log: $LOG_DIR/vzdump-$sv.log on $(nname "$s")."
    fi
    rm -f "$rlog"
    die "transfer failed: ${why:-exit codes ${rc[*]}}
       vzdump log: $LOG_DIR/vzdump-$sv.log on $(nname "$s").
       Guest $dv on $(nname "$d") may be missing or incomplete: run the replication again."
  fi
  rm -f "$rlog"
  info "transfer done in $((SECONDS - t0)) s"

  info "post-restore of $(label "$k" "$d")"
  on "$d" "$c set $dv --onboot $([ "$mode" = hot ] && echo 1 || echo 0) --hookscript $SNIPPET_REF >/dev/null" </dev/null \
    || warn "$c set (onboot/hookscript) failed on $(nname "$d")"
  note="poorha: replicated from $(label "$k" "$s") on $(date '+%F %T %Z')"
  on "$d" "perl - $dv $(qcmd "$note") $t >/dev/null" <<<"$REMOTE_NOTE" \
    || warn "could not write the replication note on $(label "$k" "$d")"
  links_set "$k" "$d" standby
  if [ "$mode" = hot ] && [ "$start" = 1 ]; then
    info "starting $(label "$k" "$d") on standby"
    on "$d" "$c start $dv" </dev/null || warn "start refused -- see Tasks on $(nname "$d")"
  fi
  echo
  info "replication OK: $(label "$k" "$d") is a copy of $(label "$k" "$s") as of $(date '+%F %T')"
}

cmd_replicate_all() {   # active -> standby for every pair whose direction is clear
  local start=${1:-1} k dir plan=() msg="" ok=0 failed="" p oy
  sorted_ids
  for k in "${SORTED[@]}"; do
    dir=$(auto_direction "$k")
    if [ -n "$dir" ]; then
      plan+=("$k $dir")
      get_vm "$k" "${dir% *}"
      msg+="  $(label "$k" "${dir% *}")  ->  $(label "$k" "${dir#* }")   ${VM_NAME:-}\n"
    else
      msg+="  $(kind "$k")$k: skipped (no copy active, or both active)\n"
    fi
  done
  ((${#plan[@]})) || die "nothing to replicate: no pair has a single active copy"
  confirm "Replication active -> standby:\n\n${msg}\nEach destination is OVERWRITTEN." || die "cancelled"
  oy=$YES; YES=1
  for p in "${plan[@]}"; do
    # shellcheck disable=SC2086
    set -- $p
    echo; info "=== $(kind "$1")$1 ==="
    if ( cmd_replicate "$1" "$2" "$3" "$start" ); then ok=$((ok + 1)); else failed+=" $(kind "$1")$1"; fi
  done
  YES=$oy
  echo
  [ -z "$failed" ] || die "$ok replication(s) OK -- FAILED:$failed"
  info "$ok replication(s) OK"
}

cmd_standby() {   # cmd_standby KEY SIDE
  local k=$1 s=$2 vid c; vid=$(svmid "$k" "$s"); c=$(pcmd "$k")
  lock_pair "$k"
  get_vm "$k" "$s"
  ((VM_REACH))  || die "$(nname "$s") is unreachable"
  ((VM_EXISTS)) || die "guest $vid is missing on $(nname "$s")"
  if is_active; then
    confirm "$(label "$k" "$s") is the ACTIVE copy.\nPutting it on standby takes it out of service.\n\nContinue?" || die "cancelled"
  fi
  links_set "$k" "$s" standby
  if [ "$(vget "$k" standby)" = hot ] && [ "$VM_LAN" != none ]; then
    on "$s" "$c set $vid --onboot 1 >/dev/null" </dev/null
    info "$(label "$k" "$s") is on standby (hot: running, links down$( [ -n "${V[$k.keep]:-}" ] && echo " except ${V[$k.keep]}"))"
  else
    get_vm "$k" "$s"
    if ((VM_RUN)); then
      info "shutting down $(label "$k" "$s")"
      on "$s" "$c shutdown $vid --timeout 120 >/dev/null 2>&1 || $c stop $vid >/dev/null 2>&1; true" </dev/null
    fi
    on "$s" "$c set $vid --onboot 0 >/dev/null" </dev/null
    info "$(label "$k" "$s") is on standby (stopped, links down)"
  fi
}

cmd_activate() {   # cmd_activate KEY SIDE [force=0]
  local k=$1 s=$2 force=${3:-0} p vid note c
  p=$(other "$s"); vid=$(svmid "$k" "$s"); c=$(pcmd "$k")
  lock_pair "$k"
  get_vm "$k" "$s"
  ((VM_REACH))  || die "$(nname "$s") is unreachable"
  ((VM_EXISTS)) || die "guest $vid is missing on $(nname "$s")"
  [ -z "$VM_LOCK" ] || die "$(label "$k" "$s") is locked ($VM_LOCK) -- its last replication did not finish; replicate again, or \"$c unlock $vid\""
  if is_active; then info "$(label "$k" "$s") is already active"; return 0; fi

  if [ "$force" != 1 ]; then
    if ip_alive "$k" "$s"; then
      die "${V[$k.guard]} still answers on the LAN (seen from $(nname "$s")): a copy seems to be active.
       Activation cancelled -- force (-f) if you are sure it is out of service."
    fi
    get_vm "$k" "$p"
    is_active && die "$(label "$k" "$p") is ACTIVE. Use the planned switchover, or force (-f) if it is out of service."
  fi

  note=$(activation_note "$k" "$s")
  confirm "Activate $(label "$k" "$s")?${note:+\n\nThen: $note}" || die "cancelled"
  links_set "$k" "$s" up
  on "$s" "$c set $vid --onboot 1 >/dev/null" </dev/null
  get_vm "$k" "$s"
  if ((!VM_RUN)); then
    info "starting $(label "$k" "$s")"
    on "$s" "$c start $vid" </dev/null || die "start refused (guard?) -- see Tasks on $(nname "$s")"
  fi
  echo
  info "$(label "$k" "$s") is now active."
  [ -n "$note" ] && { echo "   -> $note"; ev note "$note"; }
  return 0
}

switch_rollback() {   # switch_rollback KEY SIDE -- a switchover failed: SIDE goes back into service
  warn "switchover failed -- putting $(label "$1" "$2") back into service"
  ( cmd_activate "$1" "$2" 1 ) || warn "could not restore $(label "$1" "$2") -- check it by hand"
  die "switchover aborted: $(label "$1" "$2") is back in service"
}

cmd_switch() {   # cmd_switch KEY SIDE [yes|no|ask] -- planned switchover to SIDE
  local k=$1 n=$2 rep=${3:-ask} p oy do_rep=0 mode ln lp
  p=$(other "$n"); mode=$(vget "$k" standby); ln=$(label "$k" "$n"); lp=$(label "$k" "$p")
  lock_pair "$k"
  get_vm "$k" "$n"; ((VM_REACH)) || die "$(nname "$n") is unreachable"
  is_active && { info "$ln is already active"; return 0; }
  get_vm "$k" "$p"
  ((VM_REACH)) || die "$(nname "$p") is unreachable -- use the emergency activation instead"

  if is_active; then
    if [ "$rep" = yes ] || { [ "$rep" = ask ] && confirm "Replicate $lp -> $ln during the switchover?\n\n(recommended: $(nname "$n") takes over with exactly the current state)"; }; then
      do_rep=1
    fi
  fi

  # If the session goes through the guest being switched (a router), it drops
  # in the middle: finish anyway.
  if [ "$do_rep" = 1 ] && [ "$mode" = cold ]; then
    # Stop first, then copy: nothing written by the source is lost.
    confirm "Planned switchover:\n\n  1. $lp -> standby (shut down)\n  2. replication $lp -> $ln\n  3. $ln -> active\n\nThe service is down during the transfer." || die "cancelled"
    trap '' HUP
    oy=$YES; YES=1
    ( cmd_standby "$k" "$p" )          || switch_rollback "$k" "$p"
    ( cmd_replicate "$k" "$p" "$n" 0 1 ) || switch_rollback "$k" "$p"
    ( cmd_activate "$k" "$n" 0 )       || switch_rollback "$k" "$p"
    YES=$oy
  elif [ "$mode" = cold ]; then
    # No copy to make: cut the source, bring up the twin, shut the source down last.
    confirm "Planned switchover:\n\n  1. $lp -> links cut\n  2. $ln -> active (started)\n  3. $lp -> shut down (standby)\n\nThe service is cut while $ln starts." || die "cancelled"
    trap '' HUP
    oy=$YES; YES=1
    ( links_set "$k" "$p" standby ) || switch_rollback "$k" "$p"
    sleep 2   # lets the cut propagate before the activation checks the guard IP
    ( cmd_activate "$k" "$n" 0 )     || switch_rollback "$k" "$p"
    cmd_standby "$k" "$p"
    YES=$oy
  else
    confirm "Planned switchover:\n\n$([ "$do_rep" = 1 ] && echo "  0. replication $lp -> $ln (hot)\n")  1. $lp -> standby (links cut, stays running)\n  2. $ln -> active\n\nThe service is cut for a few seconds." || die "cancelled"
    trap '' HUP
    oy=$YES; YES=1
    if [ "$do_rep" = 1 ]; then ( cmd_replicate "$k" "$p" "$n" 1 ) || die "replication failed -- nothing was switched, $lp is still active"; fi
    ( cmd_standby "$k" "$p" )    || switch_rollback "$k" "$p"
    sleep 2
    ( cmd_activate "$k" "$n" 0 ) || switch_rollback "$k" "$p"
    YES=$oy
  fi
  echo
  info "switchover done: $ln is active, $lp is on standby"
}

cmd_guard() {   # cmd_guard SIDE on|off
  case "$2" in
    on)  on "$1" "rm -f $X_GUARD_OFF" </dev/null && info "guard ENABLED on $(nname "$1")" ;;
    off) on "$1" "mkdir -p $X_CONF_DIR && touch $X_GUARD_OFF" </dev/null \
           && info "guard DISABLED on $(nname "$1") for every guest -- remember to enable it again" ;;
    *)   die "unknown guard action: $2 (on|off|test)" ;;
  esac
}

cmd_guard_test() {   # cmd_guard_test KEY SIDE
  local rc
  info "simulation: \"what would happen if $(label "$1" "$2") were started now?\""
  on "$2" "$X_SNIPPET $(svmid "$1" "$2") pre-start" </dev/null; rc=$?
  if [ "$rc" = 0 ]; then info "result: start ALLOWED"; else info "result: start BLOCKED"; fi
}

# ------------------------------------------------------------- deployment ----
read -r -d '' REMOTE_PKGS <<'EOS'
need=""
for c in arping:iputils-arping zstd:zstd flock:util-linux; do
  command -v "${c%%:*}" >/dev/null 2>&1 || need="$need ${c#*:}"
done
if [ -n "$need" ]; then
  echo "   installing:$need"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q $need >/dev/null || { echo "   apt-get failed"; exit 1; }
else
  echo "   packages OK (arping, zstd, flock)"
fi
EOS

read -r -d '' REMOTE_SNIPPETS <<'EOS'
c=$(awk '/^dir: local$/{f=1;next} f&&/^[a-z]+: /{f=0} f&&$1=="content"{print $2}' "${POORHA_TEST_ROOT:-}/etc/pve/storage.cfg")
case ",$c," in
  *,snippets,*) echo "   local storage: snippets OK" ;;
  *) pvesm set local --content "${c:-images,rootdir},snippets" && echo "   local storage: \"snippets\" content type added" ;;
esac
EOS

pull_entry() {   # pull_entry KEY peer=PV key=value... -- an entry known only by the peer
  local k=$1 kv; shift
  [[ $k =~ ^[0-9]{3,9}$ ]] || return 1
  if has_vm "$k"; then
    [ "peer=${V[$k.peer]:-}" = "${1:-}" ] \
      || warn "vm$k: conflicting pairs (here: peer=${V[$k.peer]:-}, on $PEER_NAME: ${1:-?}) -- this node's entry wins"
    return 1
  fi
  for kv in "$@"; do
    [[ $kv == *=* ]] && vm_check "${kv%%=*}" "${kv#*=}" || { warn "entry of $PEER_NAME refused: vm $k $kv"; return 1; }
  done
  vm_set "$k" "$@"
}

sync_pairs() {   # union of both configs (this node wins on conflict), then mirror everything
  local line k n=0
  while IFS= read -r line; do
    split_words "$line"                       # what the peer says is data, never evaluated
    ((${#WORDS[@]} >= 2)) || continue
    pull_entry "${WORDS[@]}" && n=$((n + 1))
  done < <(on P "$X_BIN _dump-vms" </dev/null)
  [ "$n" = 0 ] || { write_conf; echo "   $n pair(s) imported from $PEER_NAME"; }
  for k in "${VM_IDS[@]}"; do save_vm "$k"; done
  echo "   ${#VM_IDS[@]} pair(s) in sync on both hosts"
}

cmd_deploy() {
  local pk k sts st x i
  [ -n "$PEER_IP" ] && [ -n "$NODE_IP" ] && [ -n "$PEER_NAME" ] || die "NODE_IP / PEER_NAME / PEER_IP missing -- run \"poorha config\""

  confirm "Deployment on $NODE_NAME and $PEER_NAME:\n\n  - root SSH keys both ways (password of $PEER_NAME asked once if needed)\n  - packages: arping, zstd, flock\n  - $BIN and $SNIPPET_DIR/$SNIPPET_NAME\n  - the config of $PEER_NAME (created if missing, identity updated)\n  - \"snippets\" content type on the local storage\n  - protected guests synced between both configs, hookscript attached" || die "cancelled"

  PEER_DOWN=0
  info "1/5 SSH keys"
  [ -f /root/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519
  if ! ssh "${SSH_BASE[@]}" "root@$PEER_IP" true 2>/dev/null </dev/null; then
    [ -t 0 ] || die "no SSH key access to $PEER_NAME yet: run \"poorha deploy\" once from a terminal (it asks for the root password of $PEER_NAME)"
    info "   copying the key of $NODE_NAME to $PEER_NAME -- root password of $PEER_NAME:"
    ssh-copy-id -o StrictHostKeyChecking=accept-new -i /root/.ssh/id_ed25519.pub "root@$PEER_IP" || die "ssh-copy-id failed"
  fi
  on P true </dev/null || die "SSH $NODE_NAME -> $PEER_NAME does not work"
  pk=$(on P "[ -f /root/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519; cat /root/.ssh/id_ed25519.pub" </dev/null)
  [[ $pk == ssh-ed25519\ * && $pk != *$'\n'* ]] || die "cannot read the public key of $PEER_NAME"
  grep -qF "$pk" /root/.ssh/authorized_keys 2>/dev/null || echo "$pk" >>/root/.ssh/authorized_keys
  on P "ssh ${SSH_BASE[*]} root@$NODE_IP true" </dev/null || die "SSH $PEER_NAME -> $NODE_NAME does not work"
  info "   SSH OK both ways"

  info "2/5 packages"
  for k in L P; do echo "   [$(nname "$k")]"; on "$k" "$REMOTE_PKGS" </dev/null || die "packages: failed on $(nname "$k")"; done

  info "3/5 files and storage"
  mkdir -p "$SNIPPET_DIR" "$CONF_DIR" "$LOG_DIR" "${BIN%/*}"
  [ "$SELF" = "$BIN" ] || install -m 755 "$SELF" "$BIN"
  [ "$SELF" = "$SNIPPET_DIR/$SNIPPET_NAME" ] || install -m 755 "$SELF" "$SNIPPET_DIR/$SNIPPET_NAME"
  on P "mkdir -p $X_SNIPPET_DIR $X_CONF_DIR $X_LOG_DIR && chmod 700 $X_CONF_DIR && cat > $X_BIN.tmp && chmod 755 $X_BIN.tmp && mv $X_BIN.tmp $X_BIN && install -m 755 $X_BIN $X_SNIPPET" <"$SELF" \
    || die "copying the script to $PEER_NAME failed"
  [ "$(on P "$X_BIN version" </dev/null)" = "poorha $VERSION" ] || die "$PEER_NAME does not run the copied script (bash >= 4.4 needed)"
  echo "   poorha $VERSION installed on both hosts"
  for k in L P; do echo "   [$(nname "$k")]"; on "$k" "$REMOTE_SNIPPETS" </dev/null || die "storage: failed on $(nname "$k")"; done

  info "4/5 config of $PEER_NAME"
  if on P "test -r $X_CONF" </dev/null; then
    on P "$X_BIN _set-identity $(qcmd "NODE_NAME=$PEER_NAME" "NODE_IP=$PEER_IP" "PEER_NAME=$NODE_NAME" "PEER_IP=$NODE_IP")" </dev/null \
      || die "updating the config of $PEER_NAME failed"
    echo "   existing config kept (identity updated, storage: $(on P "$X_BIN _get STORAGE" </dev/null))"
  else
    sts=$(on P "pvesm status --content images 2>/dev/null | awk 'NR>1{print \$1}'" </dev/null)
    if grep -qx "$STORAGE" <<<"$sts"; then st=$STORAGE; else st=$(head -n1 <<<"$sts"); fi
    if [ -t 0 ] && [ -n "$sts" ] && ! ((YES)); then
      echo "   Storage of $PEER_NAME that will receive the replications:"
      i=0; for x in $sts; do i=$((i + 1)); echo "     $i) $x"; done
      read -r -p "   Choice [$st]: " x
      if [[ $x =~ ^[0-9]+$ ]]; then x=$(sed -n "${x}p" <<<"$sts"); fi
      [ -z "$x" ] || st=$x
    fi
    [[ $st =~ $RE_NAME ]] || die "no storage for guest images found on $PEER_NAME"
    on P "$X_BIN _set-identity $(qcmd "NODE_NAME=$PEER_NAME" "NODE_IP=$PEER_IP" "PEER_NAME=$NODE_NAME" "PEER_IP=$NODE_IP" \
            "STORAGE=$st" "REF_IP=$REF_IP" "GUARD_TRIES=$GUARD_TRIES" "HEALTH_PING=$HEALTH_PING" "TMP_DIR=$TMP_DIR")" </dev/null \
      || die "creating the config of $PEER_NAME failed"
    echo "   config created (storage: $st -- change it there with \"poorha config STORAGE=...\")"
  fi

  info "5/5 protected guests"
  sync_pairs
  for k in "${VM_IDS[@]}"; do hook_attach L "$k" "$(pcmd "$k")"; hook_attach P "${V[$k.peer]}" "$(pcmd "$k")"; done
  ((${#VM_IDS[@]} == 0)) || echo "   hookscript attached to the existing guests"
  echo
  info "deployment done"
}

# ---------------------------------------------------- import from opnha ----
cmd_import_opnha() {
  local f=$TR/etc/opnsense-ha/ha.conf me ot lv pv wan h line k
  local -A O=()
  [ -r "$f" ] || die "$f not found"
  while IFS= read -r line || [ -n "$line" ]; do      # read as data, like our own config
    split_words "$line"
    ((${#WORDS[@]} == 1)) && [[ ${WORDS[0]} == [A-Z]*=* ]] || continue
    O[${WORDS[0]%%=*}]=${WORDS[0]#*=}
  done <"$f"
  h=$(hostname -s)
  if [ "$h" = "${O[NODE_A_NAME]:-}" ]; then me=A; ot=B; elif [ "$h" = "${O[NODE_B_NAME]:-}" ]; then me=B; ot=A
  else die "this host ($h) is neither ${O[NODE_A_NAME]:-?} nor ${O[NODE_B_NAME]:-?} in $f"; fi
  lv=${O[NODE_${me}_VMID]:-}; pv=${O[NODE_${ot}_VMID]:-}

  if ! load_conf; then
    for k in "NODE_NAME=$h" "NODE_IP=${O[NODE_${me}_IP]:-}" "PEER_NAME=${O[NODE_${ot}_NAME]:-}" "PEER_IP=${O[NODE_${ot}_IP]:-}" \
             "STORAGE=${O[NODE_${me}_STORAGE]:-}" "REF_IP=${O[REF_IP]:-}" "HEALTH_PING=${O[HEALTH_PING]:-}"; do
      [ -z "${k#*=}" ] || setting_check "${k%%=*}" "${k#*=}" || die "$f: ${k%%=*}: $REPLY"
      printf -v "${k%%=*}" '%s' "${k#*=}"
    done
    defaults
  fi
  has_vm "$lv" && die "vm$lv is already protected by poorha"
  [[ ${O[WAN_BRIDGE]:-} =~ $RE_NAME ]] || die "WAN_BRIDGE missing in $f"
  wan=$(qm config "$lv" 2>/dev/null | grep -E "^net[0-9]+:.*bridge=${O[WAN_BRIDGE]}(,|$)" | head -n1 | cut -d: -f1)
  [ -n "$wan" ] || die "no NIC of VM $lv on the WAN bridge ${O[WAN_BRIDGE]}"
  vm_set "$lv" "peer=$pv" standby=hot "keep=$wan" "guard=${O[GW_IP]:-}" "ref=${O[REF_IP]:-}" "note=$ROUTER_NOTE"
  write_conf
  info "imported: $(vm_line "$lv")"
  echo "   Next: \"poorha deploy\" (creates the config on $PEER_NAME and replaces the opnha hookscript)."
  echo "   opnha can then be removed from both hosts:"
  echo "     rm -rf /usr/local/sbin/opnha $SNIPPET_DIR/opnha-guard.sh /etc/opnsense-ha"
}

# ------------------------------------------------------------ settings ----
cmd_config_set() {   # cmd_config_set NAME=value... -- settings of THIS node
  local kv
  for kv in "$@"; do
    [[ $kv == [A-Z]*=* ]] || die "NAME=value expected: $kv (${SETTINGS[*]})"
    [ -z "${kv#*=}" ] && [[ ${kv%%=*} != @(STORAGE|GUARD_TRIES|TMP_DIR) ]] || setting_check "${kv%%=*}" "${kv#*=}" || die "${kv%%=*}: $REPLY"
  done
  for kv in "$@"; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
  write_conf || die "cannot write $CONF"
  info "saved to $CONF"
}

cmd_config_show() {
  local k
  for k in "${SETTINGS[@]}"; do printf '%-12s %s\n' "$k" "${!k}"; done
}

# ---------------------------------------------------------------- jobs ----
job_alive() { local p=""; [ -r "$1/pid" ] && p=$(<"$1/pid"); [[ $p =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null; }

declare -A JOB_FINAL=()
job_state() {   # job_state DIR -> REPLY = running | ok | failed | stopped
  local l r=""
  REPLY=${JOB_FINAL[$1]-}
  [ -z "$REPLY" ] || return 0
  if [ -r "$1/events" ]; then
    while IFS=$'\t' read -r _ l r; do [ "$l" = result ] && REPLY=$r; done <"$1/events"
  fi
  if [ -z "$REPLY" ]; then
    if job_alive "$1"; then REPLY=running; return 0; fi
    REPLY=stopped
  fi
  JOB_FINAL[$1]=$REPLY
}

cmd_jobs() {
  local d n=0
  for d in "$JOBS_DIR"/*/; do
    [ -d "$d" ] || continue
    d=${d%/}; job_state "$d"
    printf '%-22s %-8s %s\n' "${d##*/}" "$REPLY" "$(cat "$d/label" 2>/dev/null)"
    n=$((n + 1))
  done
  ((n)) || echo "No job yet (operations started from the interface are listed here)."
}

cmd_log() {   # cmd_log [JOB] -- the log of a job (the last one by default)
  local d=${1:-}
  if [ -z "$d" ]; then for d in "$JOBS_DIR"/*/; do :; done; d=${d%/}; d=${d##*/}; fi
  [[ $d =~ ^[0-9]{8}-[0-9]{6}-[0-9]+$ ]] && [ -r "$JOBS_DIR/$d/log" ] || die "no such job: ${d:-none} (see \"poorha jobs\")"
  cat "$JOBS_DIR/$d/log"
}

# =============================================================================
#  TEXT INTERFACE. Same look as cms-mustgather and proxhawk-tui: dark header
#  bar with an orange logo, framed panels, blue selection, keys in the
#  footer. Pure bash, ASCII only, no dialog/whiptail.
#
#  Whatever changes a guest (replication, switchover, activation...) is
#  started as a background job with its own log under /var/log/poorha/jobs:
#  it survives the interface being closed or the SSH session dropping -- which
#  is what happens when the guest being switched is the router.
# =============================================================================
declare -A C=() G=() PAIR=() E=() GADD=() GSEL=() GINFO=()
ROWS=24 COLS=80 MENU_W=20 RUNNING=1 NEED_DRAW=1 SPIN=0 STATUS_MSG="" STATUS_T=0 STATUS_LVL=info NOW=0
FOCUS=content VIEW=overview MENU_CUR=0 CUR=0 SCROLL=0 BACK_VIEW=overview BACK_CUR=0
MENU_IDS=(overview activity guests guard setup help)
ROW_TEXT=() ROW_SEL=() ROW_ID=() HINTS=() WRAP=() SPINNER=()
PROBE_F="" PROBE_PID=0 PROBE_T=0 PROBE_READY=0
MON_JOB="" MON_WAS="" TUI_ERR="" TTY_SAVE="" KEY="" PAIR_K="" E_DIRTY=0 S_DIRTY=0 GUESTS_LOADED=0
BOX_R=0 BOX_C=0 BOX_W=0 BOX_H=0 DLG_N=0
MOUSE=1 MX=0 MY=0 SHOW_DESC=1
FOOT_SPANS=() MENU_DESC=()
declare -A S_EDIT=()
GUEST_ROWS=()

now() { printf -v NOW '%(%s)T' -1; }

tui_theme() {
  local -A th=(
    [norm]="0" [dim]="38;5;245" [border]="38;5;240" [title]="1" [accent]="1;38;5;208"
    [header]="38;5;252;48;5;236" [header_dim]="38;5;245;48;5;236" [logo]="1;38;5;208;48;5;236"
    [header_err]="1;38;5;203;48;5;236" [header_warn]="38;5;214;48;5;236"
    [sel]="38;5;255;48;5;25" [sel_off]="38;5;255;48;5;239" [btn]="38;5;252;48;5;238"
    [ok]="38;5;71" [warn]="38;5;214" [err]="38;5;203" [info]="38;5;75"
    [footer]="38;5;250;48;5;236" [footer_key]="1;38;5;208;48;5;236"
  )
  # 8-colour terminals (and NO_COLOR): plain ANSI equivalents.
  if [ -n "${NO_COLOR:-}" ] || (( $(tput colors 2>/dev/null || echo 8) < 256 )); then
    th=([norm]="0" [dim]="2" [border]="2" [title]="1" [accent]="1;33" [header]="7" [header_dim]="7"
        [logo]="1;7" [header_err]="1;7" [header_warn]="7" [sel]="1;37;44" [sel_off]="7" [btn]="7"
        [ok]="32" [warn]="33" [err]="31" [info]="36" [footer]="7" [footer_key]="1;7")
  fi
  local k; for k in "${!th[@]}"; do C[$k]=$'\e[0;'"${th[$k]}m"; done
}

tui_glyphs() {
  # ASCII only: renders the same on any terminal, font or locale (noVNC console included).
  G=([h]="-" [v]="|" [tl]="+" [tr]="+" [bl]="+" [br]="+" [logo]="*" [ok]="+" [err]="x" [todo]="o"
     [arrow]=">" [on]="x" [off]=" " [ell]="~")
  SPINNER=('|' '/' '-' "\\")
}

# --- text helpers (results in REPLY, no subshells) --------------------------
strip_ansi() {
  local s=$1 out=""
  while [[ $s == *$'\e['* ]]; do out+=${s%%$'\e['*}; s=${s#*$'\e['}; s=${s#*m}; done
  REPLY=$out$s
}
fit() {   # fit <text> <width>: pad or cut to exactly <width> visible cells
  local s=$1 w=$2 n out="" seg rem
  strip_ansi "$s"; n=${#REPLY}
  if ((n <= w)); then printf -v REPLY '%s%*s' "$s" $((w - n)) ""; return; fi
  rem=$((w - 1))
  while ((rem > 0)) && [[ -n $s ]]; do
    if [[ $s == $'\e['* ]]; then seg=${s%%m*}m
    else seg=${s%%$'\e['*}; ((${#seg} > rem)) && seg=${seg:0:rem}; ((rem -= ${#seg})); fi
    out+=$seg; s=${s:${#seg}}
  done
  REPLY="$out${G[ell]}${C[norm]}"
}
rep() { printf -v REPLY '%*s' "$2" ""; REPLY=${REPLY// /$1}; }
status_msg() { STATUS_LVL=$1 STATUS_MSG=$2; now; STATUS_T=$NOW; NEED_DRAW=1; }

rows_reset() { ROW_TEXT=(); ROW_SEL=(); ROW_ID=(); HINTS=(); }
row()     { ROW_TEXT+=("$1"); if [ -n "${2:-}" ]; then ROW_SEL+=(1); ROW_ID+=("$2"); else ROW_SEL+=(0); ROW_ID+=(""); fi; }
heading() { row " ${C[accent]}$1${C[norm]}"; }
blank()   { row ""; }
notes()   {   # notes <colour> <text>: wrapped to the panel
  local l
  wrap "$2" $((COLS - MENU_W - 6))
  for l in "${WRAP[@]}"; do row "  ${C[$1]}$l${C[norm]}"; done
}

# --- explanations, in plain words ---------------------------------------------
# One place for what every screen is and what every function does: shown at the
# top of the screens, in the menu of actions, on the page of a task and in Help.
view_about() {   # view_about <view> -> REPLY
  case $1 in
    overview) REPLY="Your protected guests and their two copies. ACTIVE: the copy in service. STANDBY: the spare copy, disconnected from the network. LAST COPY: the age of the spare copy. Press Enter on a guest to see what you can do." ;;
    activity) REPLY="The tasks you started here, the newest first. A task runs in the background: it goes on if you close this window or lose the connection. Press Enter on a task to follow it." ;;
    guests)   REPLY="Choose the guests poorha protects. A PROTECTED guest has a spare copy (its twin) on the other host, ready to take over if its host fails. Check a guest to protect it, uncheck it to stop. Nothing is ever deleted here." ;;
    guard)    REPLY="The guard is a safety lock. Before a protected guest starts, it checks that its twin is not already in service on the other host. If it is, the start is refused: two connected copies of the same guest would disturb the network." ;;
    setup)    REPLY="The settings of poorha on this host: the names and addresses of the two hosts, and where the copies are stored. Press Enter on a line to change it, then Save. Deploy installs poorha and these settings on both hosts." ;;
    help)     REPLY="How poorha works, what each screen shows and what each function does." ;;
    pair)     REPLY="The options of one protected guest and its twin. Press Enter on a line to change it. Nothing is applied until you save." ;;
    monitor)  REPLY="One task, step by step, with the end of its log." ;;
    *)        REPLY="" ;;
  esac
}

ACTIONS=(replicate switch activate standby settings guard_test)
action_title() {   # action_title <function> -> REPLY
  case $1 in
    replicate)     REPLY="Replication" ;;
    replicate_all) REPLY="Replication of all pairs" ;;
    switch)        REPLY="Planned switchover" ;;
    activate)      REPLY="Emergency activation" ;;
    standby)       REPLY="Standby" ;;
    settings)      REPLY="Pair settings" ;;
    guard_test)    REPLY="Guard test" ;;
    _apply)        REPLY="Change of the protected guests" ;;
    deploy)        REPLY="Deployment" ;;
    *)             REPLY=$1 ;;
  esac
}
action_help() {   # action_help <function> -> REPLY, empty when unknown
  case $1 in
    replicate)     REPLY="Refreshes the spare copy with the current content of the copy in service. poorha takes a snapshot backup of the copy in service, which keeps running, compresses it, sends it to the other host and restores it there. The old spare copy is erased and replaced. The new one is then put on standby: network links disconnected, stopped (cold) or running (hot). The copy in service is never modified." ;;
    replicate_all) REPLY="Runs a replication for every pair, one after the other, each from its copy in service to its spare copy. A pair with no copy in service, or with two, is skipped. A failure on one pair does not stop the others." ;;
    switch)        REPLY="Moves a guest to the other host while both hosts work, before a maintenance for example. The copy in service is put on standby, then its twin is brought into service. With \"replicate first\" the twin receives the current content before it takes over; a cold guest is shut down before that copy, so nothing is lost. The service is interrupted during the operation. If a step fails, the original copy is put back into service." ;;
    activate)      REPLY="Brings the spare copy into service when the host of the other copy has failed. Its network links are connected and it is started. It holds the content of the last replication: what changed after that is not in it. Refused if the other copy is still in service, or if the guard IP still answers on the network." ;;
    standby)       REPLY="Takes one copy out of service. Its network links are disconnected, except the NICs marked as kept connected. A cold copy is shut down and no longer starts with the host. A hot copy keeps running, cut off from the network. Typical use: a failed host comes back with its old copy, which must not return to service." ;;
    settings)      REPLY="Opens the options of this pair: cold or hot standby, the NICs kept connected on standby, the guard IP, the reference IP, the number of the twin and the note shown after an activation. Nothing changes until you save." ;;
    guard_test)    REPLY="Asks the guard what it would decide if a copy were started right now. Nothing is started and nothing is changed. The answer is \"start ALLOWED\" or \"start BLOCKED\", with the reason." ;;
    _apply)        REPLY="Adds guests to the protection or removes them. An added guest is written in the configuration of both hosts and gets the guard; its twin is created by its first replication. A removed guest leaves the configuration and loses the guard. No guest is deleted or stopped." ;;
    deploy)        REPLY="Installs this version of poorha on both hosts, writes the configuration of the other host, installs the missing tools and attaches the guard to every protected guest. No guest is stopped or started." ;;
    *)             REPLY="" ;;
  esac
}
about() {   # the explanation of the current screen, at its top (i hides / shows it)
  ((SHOW_DESC)) || return 0
  view_about "$VIEW"
  [ -n "$REPLY" ] || return 0
  notes norm "$REPLY"
  blank
}

# --- terminal ----------------------------------------------------------------
term_enter() {
  stty -echo -icanon 2>/dev/null
  # Ctrl-S froze the display, Ctrl-Z and Ctrl-\ left the terminal in raw mode:
  # inside the interface they are ordinary keys, and ignored.
  stty -ixon 2>/dev/null; stty susp undef 2>/dev/null; stty quit undef 2>/dev/null
  printf '\e[?1049h\e[?25l\e[?7l\e[2J'
  ((MOUSE)) && printf '\e[?1000h\e[?1006h'
  return 0
}
term_leave() {
  printf '\e[?1006l\e[?1000l\e[0m\e[?7h\e[?25h\e[?1049l'
  [ -n "$TTY_SAVE" ] && stty "$TTY_SAVE" 2>/dev/null
  return 0
}
term_size() {
  local s; s=$(stty size 2>/dev/null) || s="24 80"
  read -r ROWS COLS <<<"$s"
  [[ $ROWS =~ ^[0-9]+$ ]] || ROWS=24
  [[ $COLS =~ ^[0-9]+$ ]] || COLS=80
  MENU_W=$((COLS < 100 ? 18 : 22))
}
term_run() {   # run a command on the normal screen (pager, deployment)
  term_leave; exec 2>&3
  "$@"; local rc=$?
  exec 2>>"$TUI_ERR"; term_enter; NEED_DRAW=1
  return $rc
}
pause() { local _; read -r -p "Press Enter to return to the interface. " _ </dev/tty; }

# read_key [timeout] -> KEY. Mouse (SGR mode): CLICK with MX / MY, WHEELUP, WHEELDN;
# button releases and moves never reach the caller.
read_key() {
  while :; do
    read_key1 "${1:-1}" || return 1
    [ "$KEY" = MOUSEUP ] || return 0
  done
}
read_key1() {
  local k="" c="" seq="" re='^\[<([0-9]+);([0-9]+);([0-9]+)([Mm])$'
  KEY=""
  IFS= read -rsn1 -t "${1:-1}" k </dev/tty || { [[ -n $k ]] || return 1; }
  if [[ $k == $'\e' ]]; then
    # The WHOLE escape sequence is read, so that no part of an unknown one
    # (Ctrl-arrow, F-keys) is taken for typed text.
    if IFS= read -rsn1 -t 0.05 c </dev/tty; then
      seq=$c
      if [[ $c == '[' ]]; then
        while ((${#seq} < 16)) && IFS= read -rsn1 -t 0.05 c </dev/tty && [[ -n $c ]]; do
          seq+=$c
          [[ $c == [0-9\;:\<=\>?\ ] ]] || break
        done
      elif [[ $c == O ]]; then
        IFS= read -rsn1 -t 0.05 c </dev/tty && seq+=$c
      fi
    fi
    if [[ $seq =~ $re ]]; then
      MX=${BASH_REMATCH[2]} MY=${BASH_REMATCH[3]}
      if [ "${BASH_REMATCH[4]}" = m ]; then KEY=MOUSEUP
      elif ((BASH_REMATCH[1] & 64)); then if ((BASH_REMATCH[1] & 1)); then KEY=WHEELDN; else KEY=WHEELUP; fi
      elif (((BASH_REMATCH[1] & 35) == 0)); then KEY=CLICK
      else KEY=MOUSEUP; fi
      return 0
    fi
    case $seq in
      '[A'|OA) KEY=UP ;; '[B'|OB) KEY=DOWN ;; '[C'|OC) KEY=RIGHT ;; '[D'|OD) KEY=LEFT ;;
      '[5~') KEY=PGUP ;; '[6~') KEY=PGDN ;; '[H'|'[1~'|OH) KEY=HOME ;; '[F'|'[4~'|OF) KEY=END ;;
      '[3~') KEY=DEL ;; '[Z') KEY=BTAB ;; '') KEY=ESC ;; *) KEY=UNKNOWN ;;
    esac
    return 0
  fi
  case $k in
    '') KEY=ENTER ;; $'\t') KEY=TAB ;; ' ') KEY=SPACE ;; $'\x7f'|$'\b') KEY=BS ;; *) KEY=$k ;;
  esac
}

# --- dialogs (centered boxes) ------------------------------------------------
wrap() {   # wrap <text> <width> -> WRAP[]. Colour codes are not counted.
  local w=$2 word line="" n=0 wl
  local -a words=()
  WRAP=()
  ((w < 8)) && w=8
  read -ra words <<<"$1"
  for word in "${words[@]}"; do
    strip_ansi "$word"; wl=${#REPLY}
    if ((wl > w)) && [[ $word != *$'\e'* ]]; then
      [[ -n $line ]] && WRAP+=("$line")
      line="" n=0
      while ((${#word} > w)); do WRAP+=("${word:0:w}"); word=${word:w}; done
      wl=${#word}
    fi
    if ((n == 0)); then line=$word n=$wl
    elif ((n + 1 + wl <= w)); then line+=" $word"; n=$((n + 1 + wl))
    else WRAP+=("$line"); line=$word n=$wl; fi
  done
  [[ -n $line || ${#WRAP[@]} -eq 0 ]] && WRAP+=("$line")
  return 0
}

_box() {   # _box <width> <height> <title> -> BOX_R BOX_C BOX_W, drawn immediately
  local w=$1 h=$2 title=$3 r
  ((NEED_DRAW)) && tui_draw
  ((w > COLS - 4)) && w=$((COLS - 4))
  BOX_R=$(((ROWS - h) / 2)) BOX_C=$(((COLS - w) / 2)) BOX_W=$w BOX_H=$h
  ((BOX_R < 1)) && BOX_R=1
  ((${#title} > w - 6)) && title="${title:0:w-7}${G[ell]}"
  rep "${G[h]}" $((w - 5 - ${#title}))
  printf '\e[%d;%dH%s%s%s %s%s %s%s%s' "$BOX_R" "$BOX_C" "${C[border]}" "${G[tl]}${G[h]}" "${C[accent]}" "$title" "${C[border]}" "$REPLY" "${G[tr]}" "${C[norm]}"
  for ((r = 1; r < h - 1; r++)); do
    printf '\e[%d;%dH%s%s%s%*s%s%s%s' $((BOX_R + r)) "$BOX_C" "${C[border]}" "${G[v]}" "${C[norm]}" $((w - 2)) "" "${C[border]}" "${G[v]}" "${C[norm]}"
  done
  rep "${G[h]}" $((w - 2))
  printf '\e[%d;%dH%s%s%s%s%s' $((BOX_R + h - 1)) "$BOX_C" "${C[border]}" "${G[bl]}" "$REPLY" "${G[br]}" "${C[norm]}"
}
_box_line() { fit "$2" $((BOX_W - 4)); printf '\e[%d;%dH%s' $((BOX_R + $1)) $((BOX_C + 2)) "$REPLY"; }

# _dialog <title> <min width> <line...> -> DLG_N. A box sized to its text:
# every line is wrapped, never cut; an empty argument is an empty line.
_dialog() {
  local title=$1 min=$2 l w max need extra=${DLG_EXTRA:-0}
  local -a body=()
  shift 2
  ((NEED_DRAW)) && tui_draw
  max=$(((COLS - 4 < 80 ? COLS - 4 : 80) - 4))
  need=$((${#title} + 2)); ((need < min)) && need=$min
  for l in "$@"; do
    if [ -z "$l" ]; then body+=(""); continue; fi
    if [[ $l == ' '* ]]; then                      # indented: kept as it is (lists, plans)
      body+=("$l"); strip_ansi "$l"; ((${#REPLY} > need)) && need=${#REPLY}; continue
    fi
    wrap "$l" "$max"; body+=("${WRAP[@]}")
    for w in "${WRAP[@]}"; do strip_ansi "$w"; ((${#REPLY} > need)) && need=${#REPLY}; done
  done
  ((need > max)) && need=$max
  if ((${#body[@]} + 4 + extra > ROWS - 2)); then
    body=("${body[@]:0:ROWS-7-extra}" "${C[dim]}${G[ell]} (more: see the log)${C[norm]}")
  fi
  DLG_N=${#body[@]}
  _box $((need + 4)) $((DLG_N + 4 + extra)) "$title"
  for ((l = 0; l < DLG_N; l++)); do _box_line $((l + 1)) "${body[l]}"; done
}

input_ok() {   # input_ok <class> <key>: may this key be typed in a field of that class?
  local LC_ALL=C
  ((${#2} == 1)) || return 1
  case $1 in
    digits) [[ $2 == [0-9] ]] ;;
    ip)     [[ $2 == [0-9.] ]] ;;
    host)   [[ $2 == [A-Za-z0-9._:-] ]] ;;
    name)   [[ $2 == [A-Za-z0-9._-] ]] ;;
    path)   [[ $2 == [A-Za-z0-9._/-] ]] ;;
    *)      [[ $2 == [[:print:]] ]] ;;
  esac
}

# tui_input <title> <prompt> <initial> [class] -> REPLY; 1 on Esc.
# The line is edited here, key by key, in a field that never leaves the box.
tui_input() {
  local title=$1 prompt=$2 init=$3 class=${4:-text} v pos off=0 fw bad=0 allowed shown row col
  v=$init
  case $class in
    digits) allowed='Digits only.' ;;
    ip)     allowed='An IPv4 address: digits and dots. Empty: none.' ;;
    host)   allowed='An IP address or a host name.' ;;
    name)   allowed='Letters, digits, dot, dash and underscore only.' ;;
    path)   allowed='An absolute path: letters, digits, . _ - /' ;;
    *)      allowed='Plain characters only (no accents).' ;;
  esac
  local -a plines; mapfile -t plines <<<"$prompt"
  DLG_EXTRA=3 _dialog "$title" 50 "${plines[@]}"
  fw=$((BOX_W - 4)); row=$((BOX_R + DLG_N + 2)); col=$((BOX_C + 2))
  _box_line $((DLG_N + 5)) "${C[dim]}Enter: confirm   Esc: cancel${C[norm]}"
  pos=${#v}
  while :; do
    ((pos < off)) && off=$pos
    ((pos > off + fw - 1)) && off=$((pos - fw + 1))
    if ! read -r -t 0 </dev/tty 2>/dev/null; then      # typing ahead or pasting: draw once
      shown=${v:off:fw}
      printf '\e[?25l\e[%d;%dH%s%-*s%s' "$row" "$col" "${C[btn]}" "$fw" "$shown" "${C[norm]}"
      if ((bad)); then _box_line $((DLG_N + 4)) "${C[warn]}$allowed${C[norm]}"
      else _box_line $((DLG_N + 4)) "${C[dim]}$allowed${C[norm]}"; fi
      printf '\e[%d;%dH\e[?25h' "$row" $((col + pos - off))
    fi
    read_key 3600 || continue
    bad=0
    case $KEY in
      ENTER) break ;;
      ESC)   printf '\e[?25l'; NEED_DRAW=1; REPLY=$init; return 1 ;;
      LEFT)  ((pos > 0)) && ((pos--)) ;;
      RIGHT) ((pos < ${#v})) && ((pos++)) ;;
      HOME|$'\x01') pos=0 ;;
      END|$'\x05')  pos=${#v} ;;
      BS)    ((pos > 0)) && { v=${v:0:pos-1}${v:pos}; ((pos--)); } ;;
      DEL|$'\x04')  v=${v:0:pos}${v:pos+1} ;;
      $'\x15') v=${v:pos}; pos=0 ;;
      $'\x0b') v=${v:0:pos} ;;
      UP|DOWN|PGUP|PGDN|TAB|BTAB|UNKNOWN|CLICK|WHEELUP|WHEELDN) ;;
      *)     [[ $KEY == SPACE ]] && KEY=' '
             if ((${#v} < 200)) && input_ok "$class" "$KEY"; then v=${v:0:pos}$KEY${v:pos}; ((pos++))
             else bad=1; fi ;;
    esac
  done
  printf '\e[?25l'; NEED_DRAW=1
  REPLY=$v
}

tui_confirm() {   # tui_confirm <title> <line...> : y (or a click on Yes) confirms, anything else declines
  local title=$1 keys='[ y  Yes ]   [ n  No ]' x; shift
  _dialog "$title" "${#keys}" "$@"
  _box_line $((DLG_N + 2)) "${C[btn]}[ ${C[accent]}y${C[btn]}  Yes ]${C[norm]}   ${C[btn]}[ ${C[accent]}n${C[btn]}  No ]${C[norm]}"
  while :; do
    read_key 3600 || continue
    case $KEY in
      WHEELUP|WHEELDN) continue ;;
      CLICK) x=$((MX - BOX_C - 2))
             ((MY == BOX_R + DLG_N + 2)) || continue          # a click elsewhere decides nothing
             if ((x >= 0 && x <= 9)); then KEY=y; elif ((x >= 13 && x <= 21)); then KEY=n; else continue; fi ;;
    esac
    break
  done
  NEED_DRAW=1
  [[ ${KEY,,} == y ]]
}

tui_message() {
  local title=$1 keys='Press any key, or click'; shift
  _dialog "$title" "${#keys}" "$@"
  _box_line $((DLG_N + 2)) "${C[dim]}$keys${C[norm]}"
  while :; do read_key 3600 || continue; [[ $KEY == WHEEL* ]] || break; done
  NEED_DRAW=1
}

tui_wait() { _dialog "poorha" 30 "$1"; NEED_DRAW=1; }

# tui_menu <title> <item...> -> REPLY = chosen index, 1 on Esc (or a click outside).
# With MENU_DESC=(<one text per item>) set by the caller, the box has a second
# part that explains the item under the cursor.
tui_menu() {
  local title=$1 cur=0 i n item w dh=0 extra=0; shift; n=$#
  local -a items=("$@") desc=("${MENU_DESC[@]}")
  MENU_DESC=()
  w=$((${#title} + 6)); ((w < 44)) && w=44
  for item in "${items[@]}"; do ((${#item} + 5 > w)) && w=$((${#item} + 5)); done
  if ((${#desc[@]})); then
    ((w < 72)) && w=72
    ((w > COLS - 4)) && w=$((COLS - 4))
    for item in "${desc[@]}"; do wrap "$item" $((w - 5)); ((${#WRAP[@]} > dh)) && dh=${#WRAP[@]}; done
    ((n + dh + 5 > ROWS - 2)) && dh=$((ROWS - 7 - n))
    ((dh < 1)) && dh=1
    extra=$((dh + 3))
  fi
  while :; do
    _box "$w" $((n + 2 + extra)) "$title"
    for ((i = 0; i < n; i++)); do
      item=${items[i]}
      if ((i == cur)); then fit " $item" $((BOX_W - 4)); printf '\e[%d;%dH%s%s%s' $((BOX_R + 1 + i)) $((BOX_C + 2)) "${C[sel]}" "$REPLY" "${C[norm]}"
      else _box_line $((1 + i)) " $item"; fi
    done
    if ((extra)); then
      _box_line $((n + 2)) " ${C[accent]}What it does${C[norm]}"
      wrap "${desc[cur]:-}" $((BOX_W - 5))
      for ((i = 0; i < dh && i < ${#WRAP[@]}; i++)); do _box_line $((n + 3 + i)) " ${WRAP[i]}"; done
      _box_line $((n + 3 + dh)) " ${C[dim]}Up/Down: choose   Enter: open   Esc: close${C[norm]}"
    fi
    read_key 3600 || continue
    case $KEY in
      UP|k|WHEELUP)   ((cur > 0)) && ((cur--)) ;;
      DOWN|j|WHEELDN) ((cur < n - 1)) && ((cur++)) ;;
      ENTER)  NEED_DRAW=1; REPLY=$cur; return 0 ;;
      ESC|q|LEFT) NEED_DRAW=1; return 1 ;;
      CLICK)  if ((MX < BOX_C || MX >= BOX_C + BOX_W || MY < BOX_R || MY >= BOX_R + BOX_H)); then NEED_DRAW=1; return 1; fi
              i=$((MY - BOX_R - 1))
              if ((i >= 0 && i < n)); then
                # With explanations: a first click shows the explanation, a second one opens.
                if ((extra && i != cur)); then cur=$i; else NEED_DRAW=1; REPLY=$i; return 0; fi
              fi ;;
    esac
  done
}

# run_show <title> <function> [args]: a short operation done at once; what it
# printed is shown in a box (no bare shell screen).
run_show() {
  local title=$1 out rc=0; shift
  local -a lines=()
  tui_wait "Working..."
  out=$( ( YES=1; "$@" ) 2>&1 </dev/null ) || rc=$?
  [ -n "$out" ] || out="done"
  mapfile -t lines <<<"$out"
  ((rc)) && lines+=("" "${C[err]}(failed)${C[norm]}")
  tui_message "$title" "${lines[@]}"
  return $rc
}

# --- state of both hosts, read in the background ------------------------------
tui_probe_start() {
  local sl sp
  ((PROBE_PID)) && return 0
  rm -f "$PROBE_F".*
  probe_script L; sl=$REPLY
  probe_script P; sp=$REPLY
  (
    trap - EXIT INT WINCH
    ( on L "$sl" >"$PROBE_F.L" 2>/dev/null; echo $? >"$PROBE_F.L.rc" ) &
    if [ -n "$PEER_IP" ]; then on P "$sp" >"$PROBE_F.P" 2>/dev/null; echo $? >"$PROBE_F.P.rc"; else echo 255 >"$PROBE_F.P.rc"; fi
    wait
    : >"$PROBE_F.done"
  ) </dev/null >/dev/null 2>&1 &
  PROBE_PID=$!
}

age_of() {   # age_of "<date>" -> REPLY "3 h ago" (empty when the date cannot be read)
  local t d
  REPLY=""
  t=$(date -d "$1" +%s 2>/dev/null) || return 0
  now; d=$((NOW - t))
  if ((d < 0)); then REPLY=""
  elif ((d < 60)); then REPLY="just now"
  elif ((d < 3600)); then REPLY="$((d / 60)) min ago"
  elif ((d < 172800)); then REPLY="$((d / 3600)) h ago"
  else REPLY="$((d / 86400)) d ago"; fi
}

tui_probe_poll() {   # -> 0 when a fresh state was loaded
  local k a b
  [ -e "$PROBE_F.done" ] || return 1
  probe_parse L "$(cat "$PROBE_F.L" 2>/dev/null)" "$(cat "$PROBE_F.L.rc" 2>/dev/null || echo 1)"
  probe_parse P "$(cat "$PROBE_F.P" 2>/dev/null)" "$(cat "$PROBE_F.P.rc" 2>/dev/null || echo 255)"
  rm -f "$PROBE_F".*
  wait "$PROBE_PID" 2>/dev/null
  PROBE_PID=0; now; PROBE_T=$NOW; PROBE_READY=1; NEED_DRAW=1
  PAIR=()
  for k in "${VM_IDS[@]}"; do
    get_vm_cached "$k" L; role; a=$ACTIVE
    PAIR[$k.name]=$VM_NAME; PAIR[$k.L]=$ROLE; PAIR[$k.Lx]=$VM_EXISTS; PAIR[$k.Lr]=$VM_REACH; PAIR[$k.Lt]=$ROLE_TXT; PAIR[$k.Lrepl]=$VM_REPL
    get_vm_cached "$k" P; role; b=$ACTIVE
    PAIR[$k.name]=${PAIR[$k.name]:-$VM_NAME}; PAIR[$k.P]=$ROLE; PAIR[$k.Px]=$VM_EXISTS; PAIR[$k.Pr]=$VM_REACH; PAIR[$k.Pt]=$ROLE_TXT; PAIR[$k.Prepl]=$VM_REPL
    PAIR[$k.name]=${PAIR[$k.name]:-$(kind "$k")$k}
    PAIR[$k.act]=""
    if ((a && b)); then PAIR[$k.act]=both; elif ((a)); then PAIR[$k.act]=L; elif ((b)); then PAIR[$k.act]=P; fi
    # The note of the copy that is NOT in service tells when it was last refreshed.
    PAIR[$k.repl]=${PAIR[$k.Prepl]}
    [ "${PAIR[$k.act]}" = P ] && PAIR[$k.repl]=${PAIR[$k.Lrepl]}
    PAIR[$k.age]=""
    if [[ ${PAIR[$k.repl]} == *" on "* ]]; then age_of "${PAIR[$k.repl]##* on }"; PAIR[$k.age]=$REPLY; fi
  done
  return 0
}

tui_reload() {   # the config may have been changed by a job (or from the peer)
  load_conf || true
  PROBE_T=0
  tui_probe_start
}

pname() { REPLY=${PAIR[$1.name]:-$(kind "$1")$1}; }

# --- background jobs ----------------------------------------------------------
job_start() {   # job_start <label> <poorha arguments...> -> opens the monitor
  local label=$1 id dir d n=0; shift
  printf -v id '%(%Y%m%d-%H%M%S)T-%s' -1 "$RANDOM"
  dir="$JOBS_DIR/$id"
  mkdir -p "$dir" || { tui_message "poorha" "Cannot write in $JOBS_DIR."; return 1; }
  printf '%s\n' "$label" >"$dir/label"
  # Which function this is, for its explanation on the page of the task.
  if [ "$1" = replicate ] && [ "${2:-}" = all ]; then echo replicate_all >"$dir/kind"; else printf '%s\n' "$1" >"$dir/kind"; fi
  qcmd poorha "$@" >"$dir/cmd"
  local launcher=(nohup); command -v setsid >/dev/null 2>&1 && launcher=(setsid nohup)
  POORHA_EVENTS="$dir/events" "${launcher[@]}" "$SELF" "$@" -y >"$dir/log" 2>&1 </dev/null 3>&- &
  echo $! >"$dir/pid"
  # Keep the last 40 jobs.
  for d in "$JOBS_DIR"/*/; do n=$((n + 1)); done
  for d in "$JOBS_DIR"/*/; do
    ((n > 40)) || break
    d=${d%/}; job_forget "$d"; n=$((n - 1))
  done
  [[ $VIEW == @(monitor|pair) ]] || { BACK_VIEW=$VIEW; BACK_CUR=$CUR; }
  MON_JOB=$dir MON_WAS=running VIEW=monitor FOCUS=content CUR=0 SCROLL=0
  status_msg ok "Started in the background: $label"
}

job_forget() {   # removes a finished job; only below the jobs directory
  local d=$1
  [[ $d == "$JOBS_DIR"/+([0-9])-+([0-9])-+([0-9]) ]] || return 1
  job_alive "$d" && return 1
  rm -rf -- "$d"
  unset "JOB_FINAL[$d]"
}

job_stop() {
  local p; p=$(cat "$1/pid" 2>/dev/null)
  [[ $p =~ ^[0-9]+$ ]] || return 1
  kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null
}

state_badge() {
  case $1 in
    running) REPLY="${C[info]}${SPINNER[SPIN % 4]} running${C[norm]}" ;;
    ok)      REPLY="${C[ok]}${G[ok]} done${C[norm]}" ;;
    failed)  REPLY="${C[err]}${G[err]} FAILED${C[norm]}" ;;
    *)       REPLY="${C[warn]}${G[todo]} interrupted${C[norm]}" ;;
  esac
}

dur() {   # dur SECONDS -> REPLY
  local s=$1
  if ((s >= 3600)); then REPLY="$((s / 3600))h$(((s % 3600) / 60))m"
  elif ((s >= 60)); then REPLY="$((s / 60))m$((s % 60))s"
  else REPLY="${s}s"; fi
}

# --- view: overview --------------------------------------------------------------
role_col() {   # role_col <role> <active?> -> REPLY coloured
  case $1 in
    ACTIVE)            REPLY="${C[ok]}$1${C[norm]}" ;;
    STANDBY*)          REPLY="${C[info]}$1${C[norm]}" ;;
    missing)           REPLY="${C[dim]}$1${C[norm]}" ;;
    *)                 REPLY="${C[warn]}$1${C[norm]}" ;;
  esac
}

view_overview() {
  local k w=$((COLS - MENU_W - 2)) wn wc line a b m lk s
  HINTS=("Enter:Actions" "r:Replicate" "s:Switch" "e:Settings" "A:All")
  about
  if [ -z "$PEER_IP" ]; then
    notes warn "poorha is not configured on this host yet."
    notes norm "Open Setup (Tab, then the Setup menu): fill in the two hosts, save, then deploy."
    return
  fi
  for m in "${CONF_WARN[@]}"; do notes warn "config: $m"; done
  if ((!PROBE_READY)); then row "  ${C[dim]}${SPINNER[SPIN % 4]} Reading the state of $NODE_NAME and $PEER_NAME...${C[norm]}"; return; fi
  ((${NODE[P.reach]:-0})) || notes err "$PEER_NAME is UNREACHABLE ($PEER_IP): only the local copies are known."
  if [[ $VERSION == *-dev && $SELF != "$BIN" ]]; then
    notes dim "Development copy ($SELF). Installed: poorha ${NODE[L.version]:-none} here, ${NODE[P.version]:-none} on $PEER_NAME. Deploying from Setup installs THIS copy on both hosts."
  elif ((${NODE[P.reach]:-0})) && [ "${NODE[P.version]:-}" != "$VERSION" ]; then
    notes warn "$PEER_NAME runs poorha ${NODE[P.version]:-(not installed)}, this host $VERSION: deploy from the Setup menu."
  fi
  for s in L P; do
    [ "${NODE[$s.guard]:-}" = off ] && notes warn "The guard is DISABLED on $(nname "$s"): nothing blocks a double start there."
  done
  if ((${#VM_IDS[@]} == 0)); then
    notes norm "No protected guest yet: choose them in the Guests menu."
    return
  fi
  wn=$((w >= 76 ? 18 : 14)); wc=$((w >= 76 ? 21 : 17))
  printf -v line '  %-*s %-*s %-*s %s' "$wn" "GUEST" "$wc" "$NODE_NAME" "$wc" "$PEER_NAME" "$( ((w >= 70)) && echo "LAST COPY")"
  row "${C[dim]}$line${C[norm]}"
  sorted_ids
  for k in "${SORTED[@]}"; do
    role_col "${PAIR[$k.L]:-?}"; fit "$(kind "$k")$k $REPLY" "$wc"; a=$REPLY
    role_col "${PAIR[$k.P]:-?}"; fit "$(kind "$k")${V[$k.peer]} $REPLY" "$wc"; b=$REPLY
    pname "$k"; fit "$REPLY" "$wn"
    m=""; ((w >= 70)) && m=${PAIR[$k.age]:-${C[warn]}never${C[norm]}}
    case ${PAIR[$k.act]:-} in
      both) m="${C[err]}BOTH$( ((w >= 70)) && echo " ACTIVE")${C[norm]}" ;;
      "")   m="${C[warn]}none$( ((w >= 70)) && echo " active")${C[norm]}" ;;
    esac
    row "  $REPLY $a $b $m" "$k"
  done

  # Details of the pair under the cursor.
  lk=${ROW_ID[CUR]:-}
  [[ $lk =~ ^[0-9]+$ ]] || lk=${SORTED[0]}
  has_vm "$lk" || return 0
  blank
  pname "$lk"
  heading "$REPLY   $NODE_NAME/$(kind "$lk")$lk <-> $PEER_NAME/$(kind "$lk")${V[$lk.peer]}"
  vg "$lk" standby
  row "  standby ${C[title]}$REPLY${C[norm]}   keep ${V[$lk.keep]:--}   guard IP ${V[$lk.guard]:--}   ref ${V[$lk.ref]:-${REF_IP:--}}"
  for s in L P; do
    get_vm_cached "$lk" "$s"; role
    role_col "$ROLE_TXT"
    row "  ${C[title]}$(nname "$s")${C[norm]}  $(kind "$lk")$(svmid "$lk" "$s")  $REPLY"
    ((VM_EXISTS)) || continue
    for m in "${NICS[@]}"; do
      a=""; [[ ${NIC_CFG[$m]} =~ bridge=([^,]+) ]] && a=${BASH_REMATCH[1]}
      if [[ ${NIC_CFG[$m]} == *link_down=1* ]]; then b="${C[dim]}link down${C[norm]}"; else b="link up"; fi
      [[ ",${V[$lk.keep]:-}," == *",$m,"* ]] && b+="  ${C[dim]}(kept up on standby)${C[norm]}"
      printf -v line '      %-6s %-10s %s' "$m" "$a" "$b"; row "$line"
    done
    ((VM_HOOK)) || row "      ${C[warn]}hookscript NOT attached: the guard does not protect this copy (deploy)${C[norm]}"
    [ -z "$VM_LOCK" ] || row "      ${C[warn]}locked ($VM_LOCK)${C[norm]}"
    if [ "$(vtype "$lk")" = lxc ]; then
      while IFS= read -r m; do [ -n "$m" ] && notes warn "$m"; done <<<"$(mp_warnings "$VM_CONF")"
    fi
  done
  if [ -n "${PAIR[$lk.repl]:-}" ]; then
    row "  ${C[dim]}${PAIR[$lk.repl]}${PAIR[$lk.age]:+  (${PAIR[$lk.age]})}${C[norm]}"
  else
    row "  ${C[warn]}never replicated: the twin does not hold a copy yet${C[norm]}"
  fi
}

view_overview_key() {
  local k=$2
  case $1 in
    A) act_replicate_all; return 0 ;;
  esac
  [[ $k =~ ^[0-9]+$ ]] || return 1
  case $1 in
    ENTER) local a titles=()
           for a in "${ACTIONS[@]}"; do action_title "$a"; titles+=("$REPLY"); action_help "$a"; MENU_DESC+=("$REPLY"); done
           pname "$k"
           tui_menu "$REPLY" "${titles[@]}" || return 0
           case ${ACTIONS[REPLY]} in replicate) act_replicate "$k" ;; switch) act_switch "$k" ;; activate) act_activate "$k" ;;
             standby) act_standby "$k" ;; settings) pair_open "$k" ;; guard_test) act_guard_test "$k" ;; esac ;;
    r) act_replicate "$k" ;;
    s) act_switch "$k" ;;
    a) act_activate "$k" ;;
    b) act_standby "$k" ;;
    e) pair_open "$k" ;;
    t) act_guard_test "$k" ;;
    *) return 1 ;;
  esac
  return 0
}

need_state() {   # actions decide from the last state read: wait for the first one
  ((PROBE_READY)) && return 0
  tui_message "poorha" "The state of the hosts is still being read. Try again in a moment."
  return 1
}

pick_side() {   # pick_side KEY <title> [preferred side] -> REPLY = L|P, 1 on Esc
  local k=$1 first=${3:-L} second
  second=$(other "$first")
  tui_menu "$2" "$(label "$k" "$first")   [${PAIR[$k.${first}t]:-?}]" "$(label "$k" "$second")   [${PAIR[$k.${second}t]:-?}]" || return 1
  if [ "$REPLY" = 0 ]; then REPLY=$first; else REPLY=$second; fi
}

act_replicate() {
  local k=$1 s d name lines=()
  need_state || return 0
  pname "$k"; name=$REPLY
  case ${PAIR[$k.act]:-} in
    both) tui_message "Replication" "Both copies of $name are ACTIVE: fix that first (put one on standby)." "A copy in service is never overwritten."; return 0 ;;
    L) s=L ;; P) s=P ;;
    *) tui_menu "Replicate $name: which copy is the SOURCE?" "$(label "$k" L)   [${PAIR[$k.Lt]:-?}]" "$(label "$k" P)   [${PAIR[$k.Pt]:-?}]" || return 0
       if [ "$REPLY" = 0 ]; then s=L; else s=P; fi ;;
  esac
  d=$(other "$s")
  if ((!${PAIR[$k.${s}x]:-0})); then tui_message "Replication" "$(label "$k" "$s") does not exist: nothing to copy."; return 0; fi
  if ((!${PAIR[$k.${d}r]:-0})); then tui_message "Replication" "$(nname "$d") is unreachable."; return 0; fi
  lines=("$(label "$k" "$s")  ->  $(label "$k" "$d")" "")
  if ((${PAIR[$k.${d}x]:-0})); then lines+=("${C[warn]}$(label "$k" "$d") will be OVERWRITTEN.${C[norm]}")
  else lines+=("$(label "$k" "$d") does not exist yet: it is created."); fi
  [ "${PAIR[$k.act]:-}" = "$s" ] || lines+=("${C[warn]}The source is not an active copy.${C[norm]}")
  lines+=("" "The source keeps running during the copy (snapshot).")
  tui_confirm "Replicate $name" "${lines[@]}" || return 0
  job_start "Replicate $name: $(nname "$s") -> $(nname "$d")" replicate "$k" --to "$(nname "$d")"
}

act_replicate_all() {
  local k lines=() n=0
  need_state || return 0
  sorted_ids
  for k in "${SORTED[@]}"; do
    pname "$k"
    case ${PAIR[$k.act]:-} in
      L) lines+=("  $REPLY: $(label "$k" L) -> $(label "$k" P)"); n=$((n + 1)) ;;
      P) lines+=("  $REPLY: $(label "$k" P) -> $(label "$k" L)"); n=$((n + 1)) ;;
      *) lines+=("  ${C[dim]}$REPLY: skipped (no copy active, or both)${C[norm]}") ;;
    esac
  done
  ((n)) || { tui_message "Replicate all" "No pair has a single active copy: nothing to replicate."; return 0; }
  tui_confirm "Replicate all: active -> standby" "${lines[@]}" "" "${C[warn]}Each destination is OVERWRITTEN.${C[norm]}" || return 0
  job_start "Replicate all (active -> standby)" replicate all
}

act_switch() {
  local k=$1 p n name rep mode lines=()
  need_state || return 0
  pname "$k"; name=$REPLY
  case ${PAIR[$k.act]:-} in
    L) p=L ;; P) p=P ;;
    both) tui_message "Planned switchover" "Both copies of $name are ACTIVE: put one on standby first."; return 0 ;;
    *) tui_message "Planned switchover" "No copy of $name is active: there is nothing to switch." "Use \"Emergency activation\" to bring a copy into service."; return 0 ;;
  esac
  n=$(other "$p")
  if ((!${PAIR[$k.${n}r]:-0})); then tui_message "Planned switchover" "$(nname "$n") is unreachable."; return 0; fi
  tui_menu "Switch $name to $(nname "$n")" "Replicate first (recommended: takes over with the current state)" "Switch without replicating" || return 0
  rep=$REPLY
  if ((rep == 1 && !${PAIR[$k.${n}x]:-0})); then tui_message "Planned switchover" "$(label "$k" "$n") does not exist yet: it needs a replication."; return 0; fi
  vg "$k" standby; mode=$REPLY
  if ((rep == 0)) && [ "$mode" = cold ]; then
    lines=("  1. $(label "$k" "$p") -> standby (shut down)" "  2. replication $(nname "$p") -> $(nname "$n")" "  3. $(label "$k" "$n") -> active" "" "The service is DOWN during the transfer; nothing written is lost.")
  elif [ "$mode" = cold ]; then
    lines=("  1. $(label "$k" "$p") -> links cut" "  2. $(label "$k" "$n") -> active (started)" "  3. $(label "$k" "$p") -> shut down" "" "The service is cut while the twin starts.")
  else
    ((rep == 0)) && lines=("  0. replication $(nname "$p") -> $(nname "$n") (hot)")
    lines+=("  1. $(label "$k" "$p") -> standby (links cut, stays running)" "  2. $(label "$k" "$n") -> active" "" "The service is cut for a few seconds.")
  fi
  lines+=("If a step fails, $(label "$k" "$p") is put back into service." "The switchover continues even if this session drops.")
  tui_confirm "Switch $name to $(nname "$n")" "${lines[@]}" || return 0
  job_start "Switch $name: $(nname "$p") -> $(nname "$n")" switch "$k" "$(nname "$n")" "$( ((rep == 0)) && echo --replicate || echo --no-replicate)"
}

act_activate() {
  local k=$1 s o name note pref=L
  need_state || return 0
  pname "$k"; name=$REPLY
  [ "${PAIR[$k.act]:-}" = L ] && pref=P
  pick_side "$k" "Emergency activation of $name: which copy?" "$pref" || return 0
  s=$REPLY; o=$(other "$s")
  if [[ ${PAIR[$k.act]:-} == @($s|both) ]]; then tui_message "Emergency activation" "$(label "$k" "$s") is already active."; return 0; fi
  if ((!${PAIR[$k.${s}x]:-0})); then tui_message "Emergency activation" "$(label "$k" "$s") does not exist: replicate first."; return 0; fi
  if [ "${PAIR[$k.act]:-}" = "$o" ]; then
    tui_message "Emergency activation" "$(label "$k" "$o") is ACTIVE: both copies would be in service." \
      "Use the planned switchover instead." "" "If that copy is really out of service: poorha activate $k $(nname "$s") -f"
    return 0
  fi
  note=$(activation_note "$k" "$s")
  tui_confirm "Activate $(label "$k" "$s")" "Its NICs are connected and it is started." \
    "Refused if the guard IP ${V[$k.guard]:-} still answers on the LAN." ${note:+"" "Then: $note"} || return 0
  job_start "Activate $name on $(nname "$s")" activate "$k" "$(nname "$s")"
}

act_standby() {
  local k=$1 s name pref=P
  need_state || return 0
  pname "$k"; name=$REPLY
  [ "${PAIR[$k.act]:-}" = L ] && pref=L
  pick_side "$k" "Put which copy of $name on standby?" "$pref" || return 0
  s=$REPLY
  if ((!${PAIR[$k.${s}x]:-0})); then tui_message "Standby" "$(label "$k" "$s") does not exist."; return 0; fi
  if [[ ${PAIR[$k.act]:-} == @($s|both) ]]; then
    tui_confirm "Standby" "${C[warn]}$(label "$k" "$s") is the ACTIVE copy.${C[norm]}" "Putting it on standby takes $name OUT OF SERVICE." "" "Continue?" || return 0
  else
    tui_confirm "Standby" "Put $(label "$k" "$s") on standby (links down$([ "$(vget "$k" standby)" = cold ] && echo ", shut down"))?" || return 0
  fi
  job_start "Standby $name on $(nname "$s")" standby "$k" "$(nname "$s")"
}

act_guard_test() {
  local k=$1 s
  pick_side "$k" "Guard test: simulate the start of which copy?" L || return 0
  s=$REPLY
  run_show "Guard test" cmd_guard_test "$k" "$s"
  return 0
}

# --- view: settings of a pair ------------------------------------------------------
pair_open() {
  local k=$1 o
  PAIR_K=$k; E=(); E_DIRTY=0
  for o in "${VM_KEYS[@]}"; do E[$o]=${V[$k.$o]:-}; done
  E[standby]=${E[standby]:-cold}
  # NICs of whichever copy exists
  get_vm_cached "$k" L; ((VM_EXISTS)) || get_vm_cached "$k" P
  E[nics]="${NICS[*]}"
  for o in "${NICS[@]}"; do E[br.$o]=""; [[ ${NIC_CFG[$o]} =~ bridge=([^,]+) ]] && E[br.$o]=${BASH_REMATCH[1]}; done
  VIEW=pair FOCUS=content CUR=0 SCROLL=0
}

view_pair() {
  local k=$PAIR_K n line
  HINTS=("Enter:Change" "S:Save" "Esc:Back")
  about
  pname "$k"
  heading "$REPLY   $NODE_NAME/$(kind "$k")$k <-> $PEER_NAME/$(kind "$k")${E[peer]}$( ((E_DIRTY)) && echo "   ${C[warn]}(not saved)")"
  printf -v line '  %-24s %s' "Standby mode" "${E[standby]}  $([ "${E[standby]}" = hot ] && echo "(twin running, links down)" || echo "(twin stopped)")"; row "$line" standby
  row "  ${C[dim]}NICs that stay connected on standby${C[norm]}"
  if [ -z "${E[nics]}" ]; then row "      ${C[dim]}(no copy found to list the NICs)${C[norm]}"; fi
  for n in ${E[nics]}; do
    printf -v line '    [%s] %-6s %s' "$([[ ",${E[keep]}," == *",$n,"* ]] && echo x || echo ' ')" "$n" "${E[br.$n]}"; row "$line" "nic.$n"
  done
  printf -v line '  %-24s %s' "Guard IP" "${E[guard]:-(none: no LAN check)}"; row "$line" guard
  printf -v line '  %-24s %s' "Reference IP" "${E[ref]:-(default: ${REF_IP:-none})}"; row "$line" ref
  printf -v line '  %-24s %s' "Twin vmid on $PEER_NAME" "${E[peer]}"; row "$line" peer
  printf -v line '  %-24s %s' "Note after activation" "${E[note]:-(none)}"; row "$line" note
  blank
  row "  Apply the router profile (hot standby, WAN NIC kept up)" router
  row "  Apply the standard profile (cold standby, nothing kept up)" standard
  blank
  row "  ${C[title]}Save on both hosts${C[norm]}" save
  row "  Stop protecting this pair (the guests are left as they are)" remove
  blank
  notes dim "Guard IP: the address of the service, probed on the LAN before a copy starts. Link changes apply at the next standby or activation."
}

pair_save() {
  local k=$PAIR_K args=()
  args=("standby=${E[standby]}" "keep=${E[keep]}" "guard=${E[guard]}" "ref=${E[ref]}" "note=${E[note]}")
  [ "${E[peer]}" = "${V[$k.peer]:-}" ] || args+=("peer=${E[peer]}")
  if run_show "Settings" cmd_set "$k" "${args[@]}"; then E_DIRTY=0; VIEW=overview; CUR=0; fi
  tui_reload
}

view_pair_key() {
  local k=$PAIR_K id=$2 n v keep=() items=()
  case $1 in
    S) pair_save; return 0 ;;
    ESC|LEFT) VIEW=overview; CUR=0; ((E_DIRTY)) && status_msg info "Changes discarded"; return 0 ;;
    ENTER|SPACE) ;;
    *) return 1 ;;
  esac
  case $id in
    standby) if [ "${E[standby]}" = hot ]; then E[standby]=cold; else E[standby]=hot; fi; E_DIRTY=1 ;;
    nic.*)   n=${id#nic.}
             for v in ${E[nics]}; do
               if [ "$v" = "$n" ]; then [[ ",${E[keep]}," == *",$v,"* ]] || keep+=("$v")
               else [[ ",${E[keep]}," == *",$v,"* ]] && keep+=("$v"); fi
             done
             v="${keep[*]}"; E[keep]=${v// /,}; E_DIRTY=1 ;;
    guard|ref)
             tui_input "$([ "$id" = guard ] && echo "Guard IP" || echo "Reference IP")" \
               "$([ "$id" = guard ] && echo "IPv4 address of the service this guest provides (probed on the LAN before a start)." || echo "Always-on device on the same LAN: proves the LAN works, so the guard decides fast.")" "${E[$id]}" ip || return 0
             if vm_check "$id" "$REPLY"; then E[$id]=$REPLY; E_DIRTY=1; else tui_message "Invalid value" "$REPLY"; fi ;;
    peer)    tui_input "Twin vmid" "vmid of the twin on $PEER_NAME."$'\n'"The old twin is left untouched (no longer protected)." "${E[peer]}" digits || return 0
             if vm_check peer "$REPLY"; then E[peer]=$REPLY; E_DIRTY=1; else tui_message "Invalid value" "A vmid is a number of 3 digits or more."; fi ;;
    note)    tui_input "Note after activation" "Shown once a copy is activated; %NODE% is replaced by the host name." "${E[note]}" text || return 0
             v=$REPLY
             if vm_check note "$v"; then E[note]=$v; E_DIRTY=1; else tui_message "Invalid value" "$REPLY"; fi ;;
    router)  [ -n "${E[nics]}" ] || { tui_message "Router profile" "No NIC found."; return 0; }
             for n in ${E[nics]}; do items+=("$n   ${E[br.$n]}"); done
             tui_menu "Which NIC is the WAN (kept up on standby)?" "${items[@]}" || return 0
             read -ra keep <<<"${E[nics]}"
             E[standby]=hot; E[keep]=${keep[REPLY]}; E[note]=${E[note]:-$ROUTER_NOTE}; E_DIRTY=1 ;;
    standard) E[standby]=cold; E[keep]=""; E[note]=""; E_DIRTY=1 ;;
    save)    pair_save ;;
    remove)  pname "$k"
             tui_confirm "Stop protecting $REPLY" "$(label "$k" L) <-> $(label "$k" P)" "" "The pair leaves the configuration of both hosts and the guard hookscript is detached." "Neither guest is deleted or stopped." || return 0
             run_show "Protected guests" pair_remove "$k"; VIEW=overview; CUR=0; GUESTS_LOADED=0; tui_reload ;;
    *) return 1 ;;
  esac
  return 0
}

# --- view: activity (jobs) ---------------------------------------------------------
view_activity() {
  local d n=0 id line dirs=() i
  HINTS=("Enter:Follow" "l:Log" "x:Forget")
  about
  for d in "$JOBS_DIR"/*/; do [ -d "$d" ] && dirs+=("${d%/}"); done
  if ((${#dirs[@]} == 0)); then
    notes dim "No task yet."
    return
  fi
  row "  ${C[dim]}STATE         STARTED      TASK${C[norm]}"
  for ((i = ${#dirs[@]} - 1; i >= 0; i--)); do
    d=${dirs[i]}; id=${d##*/}
    job_state "$d"; state_badge "$REPLY"; fit "$REPLY" 13
    printf -v line '  %s %s-%s %s:%s  %s' "$REPLY" "${id:4:2}" "${id:6:2}" "${id:9:2}" "${id:11:2}" "$(cat "$d/label" 2>/dev/null)"
    row "$line" "$d"
  done
}

view_activity_key() {
  local d=$2
  [ -d "$d" ] || return 1
  case $1 in
    ENTER|RIGHT) BACK_VIEW=activity; BACK_CUR=$CUR; MON_JOB=$d; job_state "$d"; MON_WAS=$REPLY; VIEW=monitor; CUR=0; SCROLL=0 ;;
    l) show_log "$d" ;;
    x) if job_alive "$d"; then tui_message "Activity" "This job is still running: stop it first (Enter, then c)."
       else job_forget "$d"; status_msg info "Forgotten"; fi ;;
    *) return 1 ;;
  esac
  return 0
}

show_log() {
  if command -v less >/dev/null 2>&1; then term_run less -R +G "$1/log"
  else term_run bash -c 'cat "$1"; echo; read -r -p "Press Enter to return to the interface. " _ </dev/tty' _ "$1/log"; fi
}

# --- view: monitor of a job --------------------------------------------------------
view_monitor() {
  local d=$MON_JOB state t0="" t1="" t kind text steps=() warns=() errs=() note="" i n pct="" bar line w=$((COLS - MENU_W - 6)) tailn
  local -a logl=() shown=()
  HINTS=("l:Full log" "c:Stop" "Esc:Back")
  [ -d "$d" ] || { notes dim "This job is no longer kept."; return; }
  job_state "$d"; state=$REPLY
  if [ -r "$d/events" ]; then
    while IFS=$'\t' read -r t kind text; do
      [ -n "$t0" ] || t0=$t
      t1=$t
      case $kind in step) steps+=("$text") ;; warn) warns+=("$text") ;; error) errs+=("$text") ;; note) note=$text ;; esac
    done <"$d/events"
  fi
  state_badge "$state"
  row "  ${C[title]}$(cat "$d/label" 2>/dev/null)${C[norm]}   $REPLY"
  now; [ "$state" = running ] && t1=$NOW
  if [ -n "$t0" ]; then dur $((t1 - t0)); row "  ${C[dim]}Elapsed: $REPLY${C[norm]}"; else row ""; fi
  if ((SHOW_DESC)); then
    action_help "$(cat "$d/kind" 2>/dev/null)"
    [ -z "$REPLY" ] || { blank; row "  ${C[accent]}What this task does${C[norm]}"; notes norm "$REPLY"; }
  fi
  blank
  ((${#steps[@]})) && row "  ${C[accent]}Steps${C[norm]}"
  mapfile -t logl < <(tail -n 60 "$d/log" 2>/dev/null)
  for line in "${logl[@]}"; do
    if [[ $line =~ ^progress\ ([0-9]+)% ]]; then pct=${BASH_REMATCH[1]}
    elif [[ $line != '>> '* && -n $line ]]; then shown+=("$line"); fi
  done
  n=${#steps[@]}
  i=0; ((n > 9)) && { i=$((n - 9)); row "    ${C[dim]}${G[ell]} $i earlier step(s)${C[norm]}"; }
  for (( ; i < n; i++)); do
    if ((i == n - 1)) && [ "$state" = running ]; then
      row "    ${C[info]}${SPINNER[SPIN % 4]}${C[norm]} ${steps[i]}"
      if [[ ${steps[i]} == transfer:* && -n $pct ]]; then
        t=$((w - 14)); ((t > 50)) && t=50
        rep "#" $((pct * t / 100)); bar=$REPLY; rep "." $((t - pct * t / 100))
        row "      [${C[info]}$bar${C[dim]}$REPLY${C[norm]}] $pct%"
      fi
    elif ((i == n - 1)) && [ "$state" = failed ]; then row "    ${C[err]}${G[err]}${C[norm]} ${steps[i]}"
    else row "    ${C[ok]}${G[ok]}${C[norm]} ${steps[i]}"; fi
  done
  for text in "${warns[@]}"; do notes warn "! $text"; done
  for text in "${errs[@]}"; do notes err "$text"; done
  [ -z "$note" ] || { blank; notes accent "Now: $note"; }
  case $state in
    ok)      blank; row "  ${C[ok]}Finished.${C[norm]}" ;;
    stopped) blank; notes warn "Interrupted before the end: check the state of the pair in Overview." ;;
    failed)  ((${#errs[@]})) || { blank; notes err "Failed: see the log (l)."; } ;;
  esac
  # What is left of the panel shows the end of the log.
  tailn=$((ROWS - 6 - ${#ROW_TEXT[@]}))
  if ((tailn >= 2 && ${#shown[@]})); then
    blank; row "  ${C[dim]}Log${C[norm]}"
    i=$((${#shown[@]} - tailn + 2)); ((i < 0)) && i=0
    for (( ; i < ${#shown[@]}; i++)); do row "    ${C[dim]}${shown[i]}${C[norm]}"; done
  fi
}

view_monitor_key() {
  local d=$MON_JOB
  case $1 in
    l) [ -r "$d/log" ] && show_log "$d" ;;
    c) if job_alive "$d"; then
         tui_confirm "Stop this job" "$(cat "$d/label" 2>/dev/null)" "" "${C[warn]}A replication stopped half-way leaves the twin missing or incomplete; a switchover stopped half-way can leave no copy in service.${C[norm]}" "" "Stop it?" || return 0
         job_stop "$d"; status_msg info "Stop requested"
       fi ;;
    ESC|LEFT|TAB|BTAB) VIEW=$BACK_VIEW; CUR=$BACK_CUR; SCROLL=0; PROBE_T=0 ;;
    UP|DOWN|PGUP|PGDN|k|j|ENTER) ;;
    *) return 1 ;;
  esac
  return 0
}

# --- view: guests (which ones are protected) ------------------------------------------
guests_load() {
  local s id name st t
  GUESTS_LOADED=1
  GUEST_ROWS=(); GSEL=(); GADD=(); GINFO=(); RESERVED=""; USED=()
  load_used L; load_used P
  for s in L P; do
    while read -r id name st t; do
      [[ $id =~ ^[0-9]+$ ]] || continue
      vmid_used_conf "$s" "$id" && continue
      GUEST_ROWS+=("$s$id"); GINFO[$s$id]="$name $st $t"
      # First time: everything is proposed.
      if ((${#VM_IDS[@]} == 0)); then guest_toggle "$s$id"; fi
    done < <(list_vms "$s")
  done
  NEED_DRAW=1
}

guest_toggle() {   # a guest that is not protected: mark / unmark it for protection
  local c=$1 s=${1:0:1} id=${1:1} o v
  if [ -n "${GADD[$c]:-}" ]; then
    RESERVED=${RESERVED// $(other "$s")${GADD[$c]}/}; unset "GADD[$c]"; return 0
  fi
  o=$(other "$s")
  v=$(pick_free "$o" "$id") || { status_msg err "No free vmid on $(nname "$o")"; return 1; }
  GADD[$c]=$v; RESERVED+=" $o$v"
}

view_guests() {
  local k c s id name st t line n=0 o
  HINTS=("Space:Check" "v:Twin vmid" "a:Apply")
  if [ -z "$PEER_IP" ]; then about; notes warn "Configure the two hosts first (Setup menu)."; return; fi
  about
  if ((!GUESTS_LOADED)); then row "  ${C[dim]}${SPINNER[SPIN % 4]} Listing the guests of both hosts...${C[norm]}"; return; fi
  sorted_ids
  if ((${#SORTED[@]})); then heading "Protected  ${C[dim]}(has a twin on the other host)"; fi
  for k in "${SORTED[@]}"; do
    pname "$k"
    printf -v line '  [%s] %-18.18s %s <-> %s' "$([ -n "${GSEL[K$k]:-}" ] && echo ' ' || echo x)" "$REPLY" "$(label "$k" L)" "$(label "$k" P)"
    [ -z "${GSEL[K$k]:-}" ] || { line+="   ${C[warn]}will no longer be protected${C[norm]}"; n=$((n + 1)); }
    row "$line" "K$k"
  done
  if ((${#GUEST_ROWS[@]})); then blank; heading "Not protected  ${C[dim]}(on one host only; check to give it a twin)"; fi
  for c in "${GUEST_ROWS[@]}"; do
    s=${c:0:1}; id=${c:1}; read -r name st t <<<"${GINFO[$c]}"; o=$(other "$s")
    printf -v line '  [%s] %-18.18s %s/%s%s  %s' "$([ -n "${GADD[$c]:-}" ] && echo x || echo ' ')" "$name" "$(nname "$s")" "$([ "$t" = lxc ] && echo ct || echo vm)" "$id" "$st"
    if [ -n "${GADD[$c]:-}" ]; then
      line+="   ${C[ok]}twin: $(nname "$o")/$([ "$t" = lxc ] && echo ct || echo vm)${GADD[$c]}${C[norm]}"
      [[ ${USED[$o]:-} == *" ${GADD[$c]} "* ]] && line+=" ${C[warn]}EXISTS: overwritten${C[norm]}"
      n=$((n + 1))
    fi
    row "$line" "$c"
  done
  ((${#SORTED[@]} + ${#GUEST_ROWS[@]})) || notes norm "No VM or container found on either host."
  if ((n)); then blank; row "  ${C[title]}Apply $n change(s)${C[norm]}" apply; fi
}

guests_apply() {
  local c k o args=() lines=()
  for k in "${VM_IDS[@]}"; do
    [ -n "${GSEL[K$k]:-}" ] || continue
    args+=("rm:$k"); lines+=("  - $(label "$k" L) <-> $(label "$k" P): no longer protected")
  done
  for c in "${GUEST_ROWS[@]}"; do
    [ -n "${GADD[$c]:-}" ] || continue
    o=$(other "${c:0:1}")
    args+=("add:${c:0:1}:${c:1}:${GADD[$c]}")
    lines+=("  + ${GINFO[$c]%% *}: $(nname "${c:0:1}")/${c:1} -> twin $(nname "$o")/${GADD[$c]}$([[ ${USED[$o]:-} == *" ${GADD[$c]} "* ]] && echo "   (EXISTS: overwritten at the first replication)")")
  done
  ((${#args[@]})) || { status_msg info "Nothing to apply"; return 0; }
  tui_confirm "Protected guests" "${lines[@]}" "" "New twins are created by their first replication." || return 0
  GUESTS_LOADED=0
  job_start "Protected guests: ${#args[@]} change(s)" _apply "${args[@]}"
}

view_guests_key() {
  local id=$2 o v c
  case $1 in
    a) guests_apply; return 0 ;;
    r) GUESTS_LOADED=0; return 0 ;;
  esac
  case $1 in
    SPACE|ENTER)
      case $id in
        apply) guests_apply ;;
        K*)    if [ -n "${GSEL[$id]:-}" ]; then unset "GSEL[$id]"; else GSEL[$id]=1; fi ;;
        [LP]*) guest_toggle "$id" ;;
        *)     return 1 ;;
      esac ;;
    v) [[ $id == [LP]* ]] && [ -n "${GADD[$id]:-}" ] || { status_msg info "Check a guest first: v changes the vmid of its future twin"; return 0; }
       o=$(other "${id:0:1}")
       tui_input "Twin vmid" "vmid on $(nname "$o") of the twin of $(nname "${id:0:1}")/${id:1}:" "${GADD[$id]}" digits || return 0
       v=$REPLY
       if ! [[ $v =~ ^[0-9]{3,9}$ ]]; then tui_message "Twin vmid" "A vmid is a number of 3 digits or more."; return 0; fi
       for c in "${!GADD[@]}"; do
         [ "$c" != "$id" ] && [ "$(other "${c:0:1}")" = "$o" ] && [ "${GADD[$c]}" = "$v" ] && { tui_message "Twin vmid" "vmid $v is already given to another new twin."; return 0; }
       done
       if vmid_used_conf "$o" "$v"; then tui_message "Twin vmid" "vmid $v on $(nname "$o") already belongs to another pair."; return 0; fi
       RESERVED=${RESERVED// $o${GADD[$id]}/}; GADD[$id]=$v; RESERVED+=" $o$v" ;;
    *) return 1 ;;
  esac
  return 0
}

# --- view: guard ----------------------------------------------------------------------
view_guard() {
  local s k line
  HINTS=("Enter:Toggle / test")
  about
  heading "State"
  for s in L P; do
    if ((!${NODE[$s.reach]:-0})); then printf -v line '  %-14s %s' "$(nname "$s")" "${C[err]}UNREACHABLE${C[norm]}"; row "$line"
    elif [ "${NODE[$s.guard]:-}" = off ]; then printf -v line '  %-14s %s' "$(nname "$s")" "${C[warn]}DISABLED${C[norm]}   (Enter: enable again)"; row "$line" "g$s"
    else printf -v line '  %-14s %s' "$(nname "$s")" "${C[ok]}enabled${C[norm]}    (Enter: disable for a maintenance)"; row "$line" "g$s"; fi
  done
  ((${#VM_IDS[@]})) || return 0
  blank
  heading "Guard test: what if this copy were started now? (nothing is started)"
  sorted_ids
  for k in "${SORTED[@]}"; do
    pname "$k"
    for s in L P; do
      ((${PAIR[$k.${s}x]:-0})) || continue
      printf -v line '  %-18.18s %-18s %s' "$REPLY" "$(label "$k" "$s")" "${PAIR[$k.${s}t]:-}"; row "$line" "t$s$k"
    done
  done
}

view_guard_key() {
  local id=$2 s
  [[ $1 == @(ENTER|SPACE) ]] || return 1
  case $id in
    g[LP]) s=${id:1}
           if [ "${NODE[$s.guard]:-}" = off ]; then run_show "Guard" cmd_guard "$s" on
           else
             tui_confirm "Disable the guard on $(nname "$s")" "Nothing will block the start of a copy on $(nname "$s") while its twin is active: two guests with the same MAC and IP on the LAN." "" "Only for a maintenance. Disable it?" || return 0
             run_show "Guard" cmd_guard "$s" off
           fi
           tui_reload ;;
    t[LP]*) run_show "Guard test" cmd_guard_test "${id:2}" "${id:1:1}" ;;
    *) return 1 ;;
  esac
  return 0
}

# --- view: setup ----------------------------------------------------------------------
setting_help() {
  case $1 in
    NODE_NAME)   REPLY="this host (hostname -s)" ;;
    NODE_IP)     REPLY="its IP on the link between the hosts" ;;
    PEER_NAME)   REPLY="the other host" ;;
    PEER_IP)     REPLY="its IP on the link between the hosts" ;;
    STORAGE)     REPLY="where THIS host stores the copies it receives" ;;
    REF_IP)      REPLY="always-on LAN device: lets the guard decide fast" ;;
    GUARD_TRIES) REPLY="seconds the guard listens for the guard IP" ;;
    HEALTH_PING) REPLY="optional: pinged from the source before a copy" ;;
    TMP_DIR)     REPLY="containers: where a received archive is staged" ;;
  esac
}

view_setup() {
  local k v line s
  HINTS=("Enter:Change" "S:Save" "D:Deploy")
  about
  heading "This host   ${C[dim]}$CONF$( ((S_DIRTY)) && echo "   ${C[warn]}(not saved)")"
  for k in "${SETTINGS[@]}"; do
    v=${S_EDIT[$k]-${!k}}
    setting_help "$k"
    printf -v line '  %-12s %-18s %s' "$k" "${v:--}" "${C[dim]}$REPLY${C[norm]}"; row "$line" "s.$k"
  done
  row "  ${C[title]}Save${C[norm]}" save
  blank
  heading "Both hosts"
  for s in L P; do
    if [ "$s" = P ] && [ -z "$PEER_IP" ]; then row "  ${C[dim]}(peer not configured)${C[norm]}"; continue; fi
    if ((!PROBE_READY)); then row "  $(nname "$s")  ${C[dim]}reading...${C[norm]}"
    elif ((!${NODE[$s.reach]:-0})); then row "  $(nname "$s")  ${C[err]}UNREACHABLE${C[norm]}"
    else
      printf -v line '  %-14s poorha %-12s %s' "$(nname "$s")" "${NODE[$s.version]:-not installed}" \
        "$( ((${NODE[$s.deployed]:-0})) && echo "${C[ok]}deployed${C[norm]}" || echo "${C[warn]}NOT deployed${C[norm]}")"
      row "$line"
    fi
  done
  row "  ${C[title]}Deploy / update poorha on both hosts${C[norm]}" deploy
  blank
  notes dim "Deploy copies this version to both hosts, creates the config of the peer, installs what is missing (arping, zstd) and attaches the guard to the protected guests. It runs on the normal screen: the root password of the peer is asked the first time."
}

setup_save() {
  local k args=()
  for k in "${!S_EDIT[@]}"; do args+=("$k=${S_EDIT[$k]}"); done
  ((${#args[@]})) || { status_msg info "Nothing to save"; return 0; }
  if run_show "Configuration" cmd_config_set "${args[@]}"; then S_EDIT=(); S_DIRTY=0; fi
  tui_reload
}

setup_deploy() {
  ((S_DIRTY)) && { tui_message "Deploy" "Save the configuration first (S)."; return 0; }
  [ -n "$PEER_IP" ] && [ -n "$NODE_IP" ] && [ -n "$PEER_NAME" ] || { tui_message "Deploy" "NODE_IP, PEER_NAME and PEER_IP are needed first."; return 0; }
  term_run bash -c '"$1" deploy; echo; read -r -p "Press Enter to return to the interface. " _ </dev/tty' _ "$SELF"
  tui_reload
}

view_setup_key() {
  local id=$2 k v class sts=() i
  case $1 in
    S) setup_save; return 0 ;;
    D) setup_deploy; return 0 ;;
    ENTER|SPACE) ;;
    *) return 1 ;;
  esac
  case $id in
    save)   setup_save ;;
    deploy) setup_deploy ;;
    s.*)    k=${id#s.}; v=${S_EDIT[$k]-${!k}}
            case $k in
              NODE_NAME|PEER_NAME) class=name ;; GUARD_TRIES) class=digits ;; TMP_DIR) class=path ;;
              STORAGE) class=name
                       tui_wait "Listing the storages..."
                       mapfile -t sts < <(pvesm status --content images 2>/dev/null | awk 'NR>1{print $1}')
                       if ((${#sts[@]})); then
                         tui_menu "Storage of $NODE_NAME that receives the copies" "${sts[@]}" || return 0
                         S_EDIT[$k]=${sts[REPLY]}; S_DIRTY=1; return 0
                       fi ;;
              *) class=host ;;
            esac
            setting_help "$k"
            tui_input "$k" "$REPLY" "$v" "$class" || return 0
            v=$REPLY
            if [ -z "$v" ] && [[ $k != @(STORAGE|GUARD_TRIES|TMP_DIR) ]] || setting_check "$k" "$v"; then S_EDIT[$k]=$v; S_DIRTY=1
            else tui_message "Invalid value" "$k: $REPLY"; fi ;;
    *) return 1 ;;
  esac
  return 0
}

# --- view: help -------------------------------------------------------------------------
help_line() {   # a line of the help text, wrapped to the panel with its indentation kept
  local l=$1 ind w
  ind=${l%%[! ]*}
  wrap "${l#"$ind"}" $((COLS - MENU_W - 6 - ${#ind}))
  for w in "${WRAP[@]}"; do row "  $ind$w" "-"; done
}

view_help() {
  local l a v
  HINTS=("Up/Dn:Scroll")
  about
  heading "poorha $VERSION"
  while IFS= read -r l; do help_line "$l"; done <<'EOF'
PRINCIPLE
  Each protected VM or container has a twin on the other host: an exact
  copy (same MACs). The ACTIVE copy runs with its NICs connected; the
  other is on STANDBY: NICs link_down=1 (except "keep"), stopped (cold)
  or running (hot). No conflict as long as only one is connected.
EOF
  blank
  row "  SCREENS" "-"
  for v in overview activity guests guard setup; do
    menu_label "$v"; row "  ${C[title]}$REPLY${C[norm]}" "-"
    view_about "$v"; wrap "$REPLY" $((COLS - MENU_W - 8))
    for l in "${WRAP[@]}"; do row "    $l" "-"; done
  done
  blank
  row "  FUNCTIONS" "-"
  for a in "${ACTIONS[@]}" replicate_all _apply deploy; do
    action_title "$a"; row "  ${C[title]}$REPLY${C[norm]}" "-"
    action_help "$a"; wrap "$REPLY" $((COLS - MENU_W - 8))
    for l in "${WRAP[@]}"; do row "    $l" "-"; done
  done
  blank
  while IFS= read -r l; do help_line "$l"; done <<'EOF'
SHORTCUTS IN OVERVIEW (on the chosen guest)
    Enter  the menu of functions    r  replication
    s  planned switchover           a  emergency activation
    b  standby                      e  pair settings
    t  guard test                   A  replication of all pairs

MORE ABOUT THE PLANNED SWITCHOVER
  cold + replication: active shut down, copied, twin started. Nothing
        written is lost; the service is down during the copy.
  cold, no replication: active cut, twin started, old one shut down.
  hot:  [replication,] active to standby (keeps running), twin active.

MORE ABOUT THE EMERGENCY ACTIVATION
  To force it when you are sure the other copy is out of service:
  poorha activate VM NODE -f

ROUTER (OPNsense...)
  Pair settings, router profile: hot standby, WAN NIC kept up so that
  PPPoE comes up as soon as the fiber is plugged in.

CONTAINERS
  Same as VMs. Bind mounts and mount points without backup=1 are NOT
  replicated: poorha warns about them.

KEYS
  Up/Down move   Enter select   Tab or Left/Right change panel
  r refresh      Esc back       q quit        (j / k also move)
  i  hide or show the explanation at the top of the screens

MOUSE
  Click a menu entry, a line, a button or a key shown in the bottom
  bar; the wheel moves the cursor. To select text with the mouse, hold
  Shift (Option in the macOS Terminal), or press m to switch the mouse
  off in poorha.

COMMAND LINE
  poorha help
EOF
}

# --- drawing ----------------------------------------------------------------------------
menu_label() {
  case $1 in
    overview) REPLY="Overview" ;; activity) REPLY="Activity" ;; guests) REPLY="Guests" ;;
    guard) REPLY="Guard" ;; setup) REPLY="Setup" ;; help) REPLY="Help" ;;
    pair) REPLY="Settings of a pair" ;; monitor) REPLY="Task" ;;
  esac
}

count_running() {
  local d; RUNNING_JOBS=0
  for d in "$JOBS_DIR"/*/; do
    [ -d "$d" ] || continue
    job_state "${d%/}"; [ "$REPLY" = running ] && RUNNING_JOBS=$((RUNNING_JOBS + 1))
  done
  return 0
}
RUNNING_JOBS=0

tui_build() {
  rows_reset
  "view_$VIEW"
  local n=${#ROW_TEXT[@]} i
  ((CUR >= n)) && CUR=$((n - 1))
  ((CUR < 0)) && CUR=0
  if ((n)) && [[ ${ROW_SEL[CUR]} != 1 ]]; then
    for ((i = CUR; i < n; i++)); do [[ ${ROW_SEL[i]} == 1 ]] && { CUR=$i; return 0; }; done
    for ((i = 0; i < n; i++)); do [[ ${ROW_SEL[i]} == 1 ]] && { CUR=$i; break; }; done
  fi
  return 0
}

tui_draw() {
  term_size
  local F=$'\e[0m' r i x w h line left right rw mt ct title ch n foot hk k any=0 before
  x=$((MENU_W + 1)); w=$((COLS - MENU_W)); h=$((ROWS - 2))
  if ((COLS < 80 || ROWS < 20)); then
    printf '\e[2J\e[1;1H%s' "Terminal too small (${COLS}x${ROWS}): 80x20 minimum."; NEED_DRAW=0; return
  fi
  before=$CUR
  tui_build
  # The overview shows the details of the pair under the cursor: if building
  # moved the cursor, build once more so that both agree.
  [ "$VIEW" = overview ] && ((before != CUR)) && tui_build
  count_running
  # Header bar
  left=" ${C[logo]}${G[logo]} POORHA${C[header]}  poor man's HA for Proxmox  ${C[header_dim]}$VERSION"
  if [ -z "$PEER_IP" ]; then right="${C[header_warn]}not configured "
  elif ((PROBE_READY)) && ((!${NODE[P.reach]:-0})); then right="${C[header]}@ $NODE_NAME <> ${C[header_err]}$PEER_NAME UNREACHABLE "
  else right="${C[header]}@ $NODE_NAME <> $PEER_NAME "; fi
  strip_ansi "$right"; rw=${#REPLY}
  fit "$left" $((COLS - rw)); F+=$'\e[1;1H'"${C[header]}$REPLY$right"
  # Menu box
  [[ $FOCUS == menu ]] && mt=${C[accent]} || mt=${C[title]}
  rep "${G[h]}" $((MENU_W - 9)); F+=$'\e[2;1H'"${C[border]}${G[tl]}${G[h]}$mt Menu ${C[border]}$REPLY${G[tr]}"
  for ((r = 0; r < h - 2; r++)); do
    if ((r < ${#MENU_IDS[@]})); then
      menu_label "${MENU_IDS[r]}"; line=" $REPLY"
      [[ ${MENU_IDS[r]} == activity ]] && ((RUNNING_JOBS)) && line+=" ${SPINNER[SPIN % 4]} $RUNNING_JOBS"
      fit "$line" $((MENU_W - 2)); line=$REPLY
      if ((r == MENU_CUR)); then
        [[ $FOCUS == menu ]] && line="${C[sel]}$line" || line="${C[sel_off]}$line"
      fi
    else
      printf -v line '%*s' $((MENU_W - 2)) ""
    fi
    F+=$'\e['"$((r + 3));1H${C[border]}${G[v]}${C[norm]}$line${C[norm]}${C[border]}${G[v]}"
  done
  rep "${G[h]}" $((MENU_W - 2)); F+=$'\e['"$((h + 1));1H${C[border]}${G[bl]}$REPLY${G[br]}"
  # Content box
  [[ $FOCUS == content ]] && ct=${C[accent]} || ct=${C[title]}
  menu_label "$VIEW"; title=$REPLY
  rep "${G[h]}" $((w - ${#title} - 5)); F+=$'\e['"2;${x}H${C[border]}${G[tl]}${G[h]}$ct $title ${C[border]}$REPLY${G[tr]}"
  ch=$((h - 2)); n=${#ROW_TEXT[@]}
  for ((i = 0; i < n; i++)); do [[ ${ROW_SEL[i]} == 1 ]] && { any=1; break; }; done
  if ((any)); then
    ((CUR < SCROLL)) && SCROLL=$CUR
    ((CUR >= SCROLL + ch)) && SCROLL=$((CUR - ch + 1))
    # Show the heading above the first selectable rows rather than cutting it.
    ((CUR - SCROLL < 3 && SCROLL > 0 && CUR < ch)) && SCROLL=0
  else
    ((SCROLL > n - ch)) && SCROLL=$((n - ch))
    ((SCROLL < 0)) && SCROLL=0
  fi
  for ((r = 0; r < ch; r++)); do
    i=$((SCROLL + r)); line=""
    if ((i < n)); then
      if ((any && i == CUR)) && [[ ${ROW_SEL[i]} == 1 ]]; then
        strip_ansi "${ROW_TEXT[i]}"; fit "$REPLY" $((w - 2))
        [[ $FOCUS == content ]] && line="${C[sel]}$REPLY" || line="${C[sel_off]}$REPLY"
      else fit "${ROW_TEXT[i]}" $((w - 2)); line=$REPLY; fi
    else printf -v line '%*s' $((w - 2)) ""; fi
    F+=$'\e['"$((r + 3));${x}H${C[border]}${G[v]}${C[norm]}$line${C[norm]}${C[border]}${G[v]}"
  done
  rep "${G[h]}" $((w - 2)); F+=$'\e['"$((h + 1));${x}H${C[border]}${G[bl]}$REPLY${G[br]}"
  # Footer: status message for 8 s, key hints otherwise
  now; foot=""
  if [[ -n $STATUS_MSG ]] && ((NOW - STATUS_T < 8)); then
    FOOT_SPANS=()
    k=${G[arrow]}; [[ $STATUS_LVL == err ]] && k=${G[err]}; [[ $STATUS_LVL == ok ]] && k=${G[ok]}
    foot="${C[footer_key]} $k ${C[footer]}$STATUS_MSG"
  else
    if [[ $FOCUS == menu ]]; then HINTS=("Up/Dn:Move" "Enter:Open" "r:Refresh" "q:Quit")
    else HINTS+=("Tab:Menu" "q:Quit"); fi
    FOOT_SPANS=(); r=1
    for hk in "${HINTS[@]}"; do
      foot+="${C[footer_key]} ${hk%%:*} ${C[footer]}${hk#*:} "
      FOOT_SPANS+=("$r $((r + ${#hk} + 2)) ${hk%%:*}"); r=$((r + ${#hk} + 3))
    done
  fi
  fit "$foot" "$COLS"; F+=$'\e['"$ROWS;1H${C[footer]}$REPLY${C[norm]}"
  printf '%s' "$F"
  NEED_DRAW=0
}

# --- input dispatch ---------------------------------------------------------------------
move_cur() {
  local n=${#ROW_TEXT[@]} i=$CUR step=$1 left=${2:-1} last=$CUR
  while :; do
    ((i += step > 0 ? 1 : -1))
    ((i < 0 || i >= n)) && break
    [[ ${ROW_SEL[i]} == 1 ]] && { last=$i; ((--left <= 0)) && break; }
  done
  CUR=$last
}

leave_view() {   # -> 1 when the user keeps editing
  if { [ "$VIEW" = pair ] && ((E_DIRTY)); } || { [ "$VIEW" = setup ] && ((S_DIRTY)); }; then
    tui_confirm "Unsaved changes" "Leave without saving?" || return 1
    E_DIRTY=0; S_DIRTY=0; S_EDIT=()
  fi
  return 0
}

tui_click() {   # a click at MX, MY of the main screen
  local i sp a b key
  if ((MY == ROWS)); then                      # a key shown in the bottom bar
    for sp in "${FOOT_SPANS[@]}"; do
      read -r a b key <<<"$sp"
      ((MX >= a && MX <= b)) || continue
      case $key in Enter) key=ENTER ;; Tab) key=TAB ;; Esc) key=ESC ;; Space) key=SPACE ;; ?) ;; *) return 0 ;; esac
      tui_key "$key"; return 0
    done
    return 0
  fi
  ((MY >= 3 && MY <= ROWS - 2)) || return 0
  if ((MX <= MENU_W)); then                    # the menu on the left
    i=$((MY - 3))
    ((i < ${#MENU_IDS[@]})) || { FOCUS=menu; return 0; }
    leave_view || return 0
    MENU_CUR=$i VIEW=${MENU_IDS[i]} CUR=0 SCROLL=0 FOCUS=content
    return 0
  fi
  FOCUS=content                                # a line of the panel: chosen, then opened like Enter
  i=$((SCROLL + MY - 3))
  ((i < ${#ROW_TEXT[@]})) && [[ ${ROW_SEL[i]} == 1 ]] || return 0
  CUR=$i
  [ "$VIEW" = overview ] && tui_build          # the details below follow the chosen pair
  tui_key ENTER
}

tui_wheel() {   # tui_wheel -1|1
  local i
  [[ $FOCUS == content ]] || return 0
  for ((i = 0; i < ${#ROW_SEL[@]}; i++)); do [[ ${ROW_SEL[i]} == 1 ]] && { move_cur "$1" 3; return 0; }; done
  SCROLL=$((SCROLL + $1 * 3))
}

tui_key() {
  local k=$1
  NEED_DRAW=1
  case $k in
    CLICK)   tui_click; return ;;
    WHEELUP) tui_wheel -1; return ;;
    WHEELDN) tui_wheel 1; return ;;
    i)       SHOW_DESC=$((1 - SHOW_DESC)); SCROLL=0
             if ((SHOW_DESC)); then rm -f "$CONF_DIR/tui-no-explanations" 2>/dev/null; status_msg info "Explanations shown"
             else : 2>/dev/null >"$CONF_DIR/tui-no-explanations"; status_msg info "Explanations hidden (i shows them again; they stay in Help)"; fi
             return ;;
    m)       MOUSE=$((1 - MOUSE))
             if ((MOUSE)); then printf '\e[?1000h\e[?1006h'; status_msg info "Mouse on"
             else printf '\e[?1006l\e[?1000l'; status_msg info "Mouse off: the mouse selects text again (m: on)"; fi
             return ;;
  esac
  if [[ $FOCUS == menu ]]; then
    case $k in
      UP|k)   ((MENU_CUR > 0)) && ((MENU_CUR--)); VIEW=${MENU_IDS[MENU_CUR]} CUR=0 SCROLL=0 ;;
      DOWN|j) ((MENU_CUR < ${#MENU_IDS[@]} - 1)) && ((MENU_CUR++)); VIEW=${MENU_IDS[MENU_CUR]} CUR=0 SCROLL=0 ;;
      ENTER|RIGHT|TAB|l) FOCUS=content ;;
      q) tui_quit ;;
      r) GUESTS_LOADED=0; tui_reload; status_msg info "Refreshing" ;;
    esac
    NEED_DRAW=1; return
  fi
  NEED_DRAW=1
  if declare -F "view_${VIEW}_key" >/dev/null && "view_${VIEW}_key" "$k" "${ROW_ID[CUR]-}"; then return; fi
  case $k in
    UP|k)   move_cur -1 ;;
    DOWN|j) move_cur 1 ;;
    PGUP)   move_cur -1 10 ;;
    PGDN)   move_cur 1 10 ;;
    HOME)   CUR=0 ;;
    END)    CUR=$((${#ROW_TEXT[@]} - 1)); [[ ${ROW_SEL[CUR]:-0} == 1 ]] || move_cur -1 ;;
    TAB|BTAB|LEFT|ESC)
            leave_view || return
            [[ $VIEW == @(pair|monitor) ]] && VIEW=${MENU_IDS[MENU_CUR]} CUR=0 SCROLL=0
            FOCUS=menu ;;
    q)      leave_view && tui_quit ;;
    r)      GUESTS_LOADED=0; tui_reload; status_msg info "Refreshing" ;;
  esac
}

tui_quit() {
  count_running
  if ((RUNNING_JOBS)); then
    tui_confirm "Quit" "$RUNNING_JOBS operation(s) still in progress. They continue in the background;" \
      "open poorha again to follow them (Activity), or: poorha jobs" "" "Quit?" || return
  fi
  RUNNING=0
}

tui_exit() {
  ((PROBE_PID)) && kill "$PROBE_PID" 2>/dev/null
  [ -n "$PROBE_F" ] && rm -f "$PROBE_F" "$PROBE_F".*
  term_leave; exec 2>&3 3>&-
}

cmd_tui() {   # cmd_tui [view]
  local tmo was
  [ -t 0 ] && [ -t 1 ] || die "the interface needs a terminal; see: poorha help"
  TUI=1
  mkdir -p "$JOBS_DIR" || die "cannot write in $LOG_DIR"
  TUI_ERR="$RUN_DIR/tui.err"; : >"$TUI_ERR"
  PROBE_F=$(mktemp "$RUN_DIR/tui-probe.XXXXXX") || die "cannot write in $RUN_DIR"
  tui_theme; tui_glyphs
  VIEW=${1:-overview}
  [ -e "$CONF_DIR/tui-no-explanations" ] && SHOW_DESC=0
  for tmo in "${!MENU_IDS[@]}"; do [ "${MENU_IDS[tmo]}" = "$VIEW" ] && MENU_CUR=$tmo; done
  TTY_SAVE=$(stty -g 2>/dev/null)
  exec 3>&2 2>>"$TUI_ERR"
  trap tui_exit EXIT
  trap 'NEED_DRAW=1' WINCH
  trap 'RUNNING=0' INT
  term_enter
  tui_probe_start
  # Something already running: show it.
  count_running
  ((RUNNING_JOBS)) && [ "$VIEW" = overview ] && { VIEW=activity; MENU_CUR=1; }
  while ((RUNNING)); do
    tui_probe_poll
    # A job that just ended changed something: read the config and the state again.
    if [ "$VIEW" = monitor ] && [ "$MON_WAS" = running ]; then
      job_state "$MON_JOB"
      if [ "$REPLY" != running ]; then
        MON_WAS=$REPLY; NEED_DRAW=1; tui_reload
        if [ "$MON_WAS" = ok ]; then status_msg ok "Finished"; else status_msg err "Did not finish: see the log (l)"; fi
      fi
    fi
    now
    if ((!PROBE_PID)) && [[ $VIEW == @(overview|guard|setup|activity) ]] && ((NOW - PROBE_T >= 10)); then
      [[ $VIEW == setup ]] && ((S_DIRTY)) || { load_conf || true; }
      tui_probe_start
    fi
    ((NEED_DRAW)) && tui_draw
    # Listing every guest takes a round trip per host: after the screen is shown, not while building it.
    if [ "$VIEW" = guests ] && ((!GUESTS_LOADED)) && [ -n "$PEER_IP" ]; then guests_load; continue; fi
    tmo=1
    { ((RUNNING_JOBS)) || ((PROBE_PID)) || [ "$VIEW" = monitor ]; } && tmo=0.3
    if read_key "$tmo"; then tui_key "$KEY"
    else
      SPIN=$((SPIN + 1))
      { ((RUNNING_JOBS)) || ((!PROBE_READY)) || [ "$VIEW" = monitor ]; } && NEED_DRAW=1
      if [[ -n $STATUS_MSG ]]; then now; ((NOW - STATUS_T >= 8)) && { STATUS_MSG=""; NEED_DRAW=1; }; fi
    fi
  done
}

# =============================================================================
#  ENTRY POINT
# =============================================================================
usage() {
  cat <<EOF
poorha $VERSION -- poor man's HA for Proxmox VMs and containers, two hosts

  poorha                                   text interface (TUI)
  poorha status [VM]                       state of both copies of every pair
  poorha list                              protected guests and their options
  poorha select                            interface, on the choice of the protected guests
  poorha add VMID|all [NODE] [peer=VMID] [key=value...] [-f]
  poorha remove VM [-y]
  poorha set VM key=value...               standby=cold|hot keep=netX,... guard=IP ref=IP
                                           note=TEXT peer=VMID profile=standard|router
  poorha replicate [VM|all] [--to NODE] [--no-start] [-y]
                                           (no --to: active -> standby)
  poorha activate VM NODE [-f] [-y]        emergency activation
  poorha standby  VM NODE [-y]
  poorha switch   VM NODE [--replicate|--no-replicate] [-y]
  poorha guard    on|off NODE   |   poorha guard test VM NODE
  poorha deploy   [-y]                     installs everything on both hosts
  poorha config   [show | NAME=value...]   settings of this host (no argument: interface)
  poorha jobs   |   poorha log [JOB]       operations started from the interface
  poorha import-opnha                      takes over an opnha setup
  poorha version

  VM = local vmid, peer vmid or name (VMs and containers alike)
  NODE = this host or the peer (name)
  -y: no confirmation     -f: force
  Settings: ${SETTINGS[*]}
EOF
}

internal() {   # commands run by poorha itself on a node, about that node's own config
  local cmd=$1 kv k a s id oid; shift
  case "$cmd" in
    _get)      load_conf >/dev/null 2>&1
               [[ " ${SETTINGS[*]} " == *" ${1:-} "* ]] || die "unknown setting: ${1:-}"
               printf '%s\n' "${!1:-}" ;;
    _set-vm)   load_conf || die "no config on $(hostname -s) -- run \"poorha deploy\""
               vm_set "$@"; write_conf ;;
    _del-vm)   load_conf || exit 0
               [[ ${1:-} =~ ^[0-9]+$ ]] || die "invalid vmid: ${1:-}"
               del_vm "$1"; write_conf ;;
    _dump-vms) load_conf || exit 0
               for k in "${VM_IDS[@]}"; do
                 # the entry seen from the other side: "<its key> peer=<our key> ..."
                 qcmd "${V[$k.peer]}" "peer=$k" "type=${V[$k.type]:-}" "standby=$(vget "$k" standby)" "keep=${V[$k.keep]:-}" \
                      "guard=${V[$k.guard]:-}" "ref=${V[$k.ref]:-}" "note=${V[$k.note]:-}"; echo
               done ;;
    _set-identity)
               load_conf || true
               for kv in "$@"; do
                 k=${kv%%=*}
                 [[ $kv == *=* && " ${SETTINGS[*]} " == *" $k "* ]] || die "unknown setting: $k"
                 [ -z "${kv#*=}" ] || setting_check "$k" "${kv#*=}" || die "$k: $REPLY"
                 printf -v "$k" '%s' "${kv#*=}"
               done
               defaults
               write_conf ;;
    _receive)  # stdin: the zstd stream of a vzdump archive
               load_conf || die "no config on $(hostname -s)"
               [[ ${1:-} =~ ^[0-9]{3,9}$ ]] || die "_receive: invalid vmid"
               [[ ${2:-qemu} =~ ^(qemu|lxc)$ ]] || die "_receive: invalid guest type"
               [[ $STORAGE =~ $RE_NAME ]] || die "no usable STORAGE in $CONF"
               # PVE >= 9.3 gives every guest its own uid and refuses a restore over a guest whose uid
               # differs -- always the case for twins that existed before the upgrade. The twin is the
               # same guest for poorha: allow it, where the option exists (unknown to older PVE).
               # (no "... | grep -q": under pipefail the early exit of grep fails the pipeline; and
               #  stdin is the archive stream, which the probe must not touch)
               IDM=()
               IDM_HELP=$( { qmrestore help --verbose 1; pct help restore --verbose 1; grep -hs allow-identity-mismatch \
                      /usr/share/perl5/PVE/CLI/qmrestore.pm /usr/share/perl5/PVE/API2/LXC.pm; } </dev/null 2>&1 || true)
               [[ "$IDM_HELP" == *allow-identity-mismatch* ]] && IDM=(--allow-identity-mismatch 1)
               if [ "${2:-qemu}" = lxc ]; then
                 # pct cannot restore from stdin without being told the volumes: stage the archive
                 mkdir -p "$TMP_DIR"
                 RECV_TMP=$(mktemp -p "$TMP_DIR" --suffix=.tar.zst poorha-XXXXXX) || die "mktemp failed in $TMP_DIR"
                 trap 'rm -f "$RECV_TMP"' EXIT
                 cat >"$RECV_TMP" || die "receiving the archive failed (space in $TMP_DIR?)"
                 zstd -t -q "$RECV_TMP" 2>/dev/null || die "the archive arrived incomplete: nothing was restored"
                 pct restore "$1" "$RECV_TMP" --force 1 --storage "$STORAGE" "${IDM[@]}"
               else
                 zstd -d -q | qmrestore - "$1" --force 1 --unique 0 --storage "$STORAGE" "${IDM[@]}"
               fi ;;
    _apply)    # _apply rm:KEY... add:SIDE:VMID:TWIN...  -- the changes of the Guests screen, as one job
               load_conf || die "no configuration"
               YES=1; RESERVED=""; peer_probe
               for a in "$@"; do
                 case $a in
                   -y) ;;
                   rm:*)  k=${a#rm:}; has_vm "$k" || { warn "no such pair: $k"; continue; }
                          ( pair_remove "$k" ) && { load_conf || true; } ;;
                   add:*) IFS=: read -r _ s id oid <<<"$a"
                          [[ $s == [LP] ]] || die "_apply: invalid entry $a"
                          pair_add "$s" "$id" "$oid" || warn "not added: $(nname "$s")/$id" ;;
                   *)     die "_apply: invalid entry $a" ;;
                 esac
               done
               echo
               info "done -- use the settings of a pair for a router (hot standby, WAN kept up) or to set a guard IP" ;;
    *)         die "unknown internal command: $cmd" ;;
  esac
}

MAIN_PID=$BASHPID
job_end() {
  [ "$BASHPID" = "$MAIN_PID" ] || return 0
  if [ "$1" = 0 ]; then ev result ok; else ev result failed; fi
}

main() {
  local cmd=${1:-menu} args=() kvs=() start=1 rep=ask to="" k s dir m
  shift || true

  case "$cmd" in
    help|-h|--help) usage; exit 0 ;;
    version|-v|--version) echo "poorha $VERSION"; exit 0 ;;
  esac
  [ "$(id -u)" = 0 ] || [ -n "$TR" ] || die "must be run as root"
  command -v qm >/dev/null 2>&1 || die "qm not found -- this script runs on a Proxmox host"
  ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4))) || die "bash >= 4.4 is needed"
  mkdir -p "$RUN_DIR" "$LOG_DIR" && chmod 700 "$RUN_DIR" "$LOG_DIR" || die "cannot create $RUN_DIR / $LOG_DIR"
  if [ -n "$EVENTS" ]; then
    trap 'job_end $?' EXIT
    trap 'ev result stopped; trap - EXIT; exit 143' TERM INT
  fi
  if [[ "$cmd" == _* ]]; then internal "$cmd" "$@"; exit $?; fi


  while [ $# -gt 0 ]; do
    case "$1" in
      -y|--yes)        YES=1 ;;
      -f|--force)      FORCE=1 ;;
      --no-start)      start=0 ;;
      --replicate)     rep=yes ;;
      --no-replicate)  rep=no ;;
      --to)            to=${2:-}; shift ;;
      -*)              die "unknown option: $1 (see: poorha help)" ;;
      *=*)             kvs+=("$1") ;;
      *)               args+=("$1") ;;
    esac
    shift
  done
  PEER_DOWN=0

  if [ "$cmd" = import-opnha ]; then cmd_import_opnha; exit $?; fi
  if ! load_conf; then
    case "$cmd" in
      menu|select) [ -t 0 ] && [ -t 1 ] || die "no configuration: run \"poorha\" on a terminal, or \"poorha config NAME=value...\""
                   cmd_tui setup; exit 0 ;;
      config)      ;;
      jobs|log)    ;;
      *)           die "no configuration: run \"poorha\" (Setup), or \"poorha import-opnha\"" ;;
    esac
  fi
  for m in "${CONF_WARN[@]}"; do warn "$CONF: $m"; done
  [ "$(hostname -s)" = "$NODE_NAME" ] || [ -z "$NODE_NAME" ] || warn "this host is $(hostname -s) but $CONF describes $NODE_NAME"

  case "$cmd" in
    menu|select|config|list|jobs|log|deploy) ;;
    *) [ -n "$PEER_IP" ] || die "PEER_IP missing in $CONF -- run \"poorha config\""
       peer_probe
       m=$(version_mismatch) && warn "$m" ;;
  esac

  case "$cmd" in
    menu)      [ -t 0 ] && [ -t 1 ] || { usage; exit 0; }
               cmd_tui overview ;;
    select)    cmd_tui guests ;;
    status)    if ((${#args[@]})); then k=$(resolve_vm "${args[0]}") || exit 1; fi
               cmd_status "${k:-}" ;;
    list)      cmd_list ;;
    add)       ((${#args[@]} >= 1)) || die "usage: poorha add VMID|all [NODE] [key=value...]"
               cmd_add "${args[@]}" "${kvs[@]}" ;;
    remove)    ((${#args[@]} >= 1)) || die "usage: poorha remove VM"
               k=$(resolve_vm "${args[0]}") || exit 1
               confirm "Stop protecting $(label "$k" L) <-> $(label "$k" P)?\n(the guests themselves are left untouched)" || die "cancelled"
               pair_remove "$k" ;;
    set)       ((${#args[@]} >= 1)) || die "usage: poorha set VM key=value..."
               k=$(resolve_vm "${args[0]}") || exit 1
               cmd_set "$k" "${kvs[@]}" ;;
    replicate)
      if ((${#args[@]} == 0)) || [ "${args[0]}" = all ]; then
        [ -z "$to" ] || die "--to needs a VM"
        cmd_replicate_all "$start"
      else
        k=$(resolve_vm "${args[0]}") || exit 1
        if [ -n "$to" ]; then
          s=$(resolve_side "$to") || exit 1
          cmd_replicate "$k" "$(other "$s")" "$s" "$start"
        else
          dir=$(auto_direction "$k")
          [ -n "$dir" ] || die "ambiguous direction (no copy or both copies active) -- specify: --to NODE"
          # shellcheck disable=SC2086
          cmd_replicate "$k" $dir "$start"
        fi
      fi ;;
    activate|standby|switch)
      ((${#args[@]} >= 2)) || die "usage: poorha $cmd VM NODE"
      k=$(resolve_vm "${args[0]}") || exit 1
      s=$(resolve_side "${args[1]}") || exit 1
      case "$cmd" in
        activate) cmd_activate "$k" "$s" "$FORCE" ;;
        standby)  cmd_standby "$k" "$s" ;;
        switch)   cmd_switch "$k" "$s" "$rep" ;;
      esac ;;
    guard)
      case "${args[0]:-}" in
        on|off) ((${#args[@]} >= 2)) || die "usage: poorha guard on|off NODE"
                s=$(resolve_side "${args[1]}") || exit 1; cmd_guard "$s" "${args[0]}" ;;
        test)   ((${#args[@]} >= 3)) || die "usage: poorha guard test VM NODE"
                k=$(resolve_vm "${args[1]}") || exit 1
                s=$(resolve_side "${args[2]}") || exit 1; cmd_guard_test "$k" "$s" ;;
        *)      die "usage: poorha guard on|off NODE | poorha guard test VM NODE" ;;
      esac ;;
    deploy)    cmd_deploy ;;
    config)    if ((${#kvs[@]})); then cmd_config_set "${kvs[@]}"
               elif [ "${args[0]:-}" = show ]; then cmd_config_show
               elif [ -t 0 ] && [ -t 1 ]; then cmd_tui setup
               else cmd_config_show; fi ;;
    jobs)      cmd_jobs ;;
    log)       cmd_log "${args[0]:-}" ;;
    *)         usage; exit 2 ;;
  esac
}

main "$@"
