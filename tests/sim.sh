#!/usr/bin/env bash
# Builds a simulated pair of Proxmox hosts (pve1, pve2) for poorha:
# fake qm / pct / vzdump / qmrestore / ssh / arping (tests/bin), each host
# with its own root. Nothing here touches a real host.
#
#   source tests/sim.sh [script]     -> SIM (the world), POORHA (the tool on pve1), sim_* helpers
#   tests/demo.sh                    -> opens the interface in that world
#
# Needs bash >= 4.4 and python3; GNU coreutils on macOS (MacPorts / Homebrew).
SIM_T=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null && pwd)
SIM_SCRIPT=${1:-$SIM_T/../poorha.sh}

SIM_BASH=""
for b in /opt/local/bin/bash /opt/homebrew/bin/bash /usr/local/bin/bash /bin/bash /usr/bin/bash; do
  [ -x "$b" ] && "$b" -c '((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4)))' 2>/dev/null && { SIM_BASH=$b; break; }
done
[ -n "$SIM_BASH" ] || { echo "bash >= 4.4 not found" >&2; return 1 2>/dev/null || exit 1; }

SIM=$(mktemp -d /tmp/poorha-sim.XXXXXX)
export POORHA_SIM=$SIM

# A bash of the right version first in PATH: the tool, its remote snippets and the mocks all use it.
mkdir -p "$SIM/bin"
printf '#!/bin/sh\nexec %s "$@"\n' "$SIM_BASH" >"$SIM/bin/bash"; chmod +x "$SIM/bin/bash"
SIM_PATH="$SIM/bin:$SIM_T/bin"
for d in /opt/local/libexec/gnubin /opt/homebrew/opt/coreutils/libexec/gnubin /usr/local/opt/coreutils/libexec/gnubin; do
  [ -d "$d" ] && SIM_PATH+=":$d"
done
export PATH="$SIM_PATH:$PATH"

sleep 100000 & SIM_ANCHOR=$!
echo "$SIM_ANCHOR" >"$SIM/anchor.pid"
printf '192.168.1.1 pve1\n192.168.1.2 pve2\n' >"$SIM/hosts"
echo 10.0.0.2 >"$SIM/lan-static"            # the always-on switch (REF_IP)
echo 0 >"$SIM/speed"
: >"$SIM/guest-ips"

sim_node() {   # sim_node NAME
  local r=$SIM/$1
  mkdir -p "$r/etc/pve/qemu-server" "$r/etc/pve/lxc" "$r/var/run/qemu-server" "$r/run/lxc" \
           "$r/usr/local/sbin" "$r/var/lib/vz/snippets" "$r/etc/poorha" "$r/var/log/poorha" "$r/run/poorha"
  echo "$1" >"$r/hostname"
  printf 'dir: local\n\tpath /var/lib/vz\n\tcontent images,rootdir,snippets\n' >"$r/etc/pve/storage.cfg"
  printf 'local dir active 953089308 130960396 782351064 13.74%%\nfast lvmthin active 209715200 104857600 104857600 50.00%%\n' >"$r/storages"
  sed "1s|.*|#!$SIM_BASH|" "$SIM_SCRIPT" >"$r/usr/local/sbin/poorha"; chmod +x "$r/usr/local/sbin/poorha"
  cp "$r/usr/local/sbin/poorha" "$r/var/lib/vz/snippets/poorha-guard.sh"
}

# sim_guest NODE qm|pct ID NAME running|stopped up|down IP [uid]
sim_guest() {
  local r=$SIM/$1 c=$2 id=$3 f ld=""
  [ "$6" = down ] && ld=",link_down=1"
  if [ "$c" = pct ]; then
    f=$r/etc/pve/lxc/$id.conf
    printf 'arch: amd64\ncores: 2\nhostname: %s\nmemory: 512\nnet0: name=eth0,bridge=vmbr0,hwaddr=BC:24:11:00:%02d:01,ip=dhcp%s\nrootfs: local:%s/vm-%s-disk-0.raw,size=8G\n' \
      "$4" "$((id % 100))" "$ld" "$id" "$id" >"$f"
    [ "$5" = running ] && : >"$r/run/lxc/$id"
  else
    f=$r/etc/pve/qemu-server/$id.conf
    printf 'boot: order=scsi0\ncores: 2\nmemory: 2048\nmeta: creation-qemu=10.1.2,ctime=1772444467,uid=%s\nname: %s\nnet0: virtio=BC:24:11:00:%02d:01,bridge=vmbr0%s\nscsi0: local:%s/vm-%s-disk-0.qcow2,size=20G\n' \
      "${8:-uid$1$id}" "$4" "$((id % 100))" "$ld" "$id" "$id" >"$f"
    [ "$5" = running ] && cat "$SIM/anchor.pid" >"$r/var/run/qemu-server/$id.pid"
  fi
  [ -z "${7:-}" ] || echo "$1 $c $id $7" >>"$SIM/guest-ips"
}

sim_conf() {   # the config of both hosts, already deployed
  cat >"$SIM/pve1/etc/poorha/poorha.conf" <<EOF
NODE_NAME=pve1          # this host
NODE_IP=192.168.1.1
PEER_NAME=pve2
PEER_IP=192.168.1.2
STORAGE=local
REF_IP=10.0.0.2
GUARD_TRIES=3
HEALTH_PING=
TMP_DIR=$SIM/pve1/var/tmp
$1
EOF
  sed -e 's/^NODE_NAME=pve1/NODE_NAME=pve2/; s/^PEER_NAME=pve2/PEER_NAME=pve1/; s/^NODE_IP=192.168.1.1/NODE_IP=192.168.1.2/; s/^PEER_IP=192.168.1.2/PEER_IP=192.168.1.1/' \
      -e "s|pve1/var/tmp|pve2/var/tmp|" -e 's/^vm \([0-9]*\) peer=\([0-9]*\)/vm \2 peer=\1/' \
      "$SIM/pve1/etc/poorha/poorha.conf" >"$SIM/pve2/etc/poorha/poorha.conf"
  mkdir -p "$SIM/pve1/var/tmp" "$SIM/pve2/var/tmp"
}

sim_cleanup() { kill "$SIM_ANCHOR" 2>/dev/null; pkill -f "$SIM/" 2>/dev/null; rm -rf "$SIM"; }

sim_node pve1; sim_node pve2
export POORHA_TEST_ROOT=$SIM/pve1
POORHA=$SIM/pve1/usr/local/sbin/poorha
