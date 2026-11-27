#!/usr/bin/env bash
# The demo world: a router pair (hot standby), a VM, two containers, one unprotected VM.
# source tests/world.sh   (after tests/sim.sh)
sim_guest pve1 qm  108 opnsense      running up   10.0.0.1  uidaaa108
sim_guest pve2 qm  208 opnsense      running down 10.0.0.1  uidbbb208
sed -i.bak 's/^net0: .*/net0: virtio=BC:24:11:00:08:00,bridge=vmbr1\nnet1: virtio=BC:24:11:00:08:01,bridge=vmbr0/' "$SIM/pve1/etc/pve/qemu-server/108.conf"
sed -i.bak 's/^net0: .*/net0: virtio=BC:24:11:00:08:00,bridge=vmbr1\nnet1: virtio=BC:24:11:00:08:01,bridge=vmbr0,link_down=1/' "$SIM/pve2/etc/pve/qemu-server/208.conf"
sim_guest pve1 qm  105 homeassistant running up   10.0.0.45
sim_guest pve2 qm  205 homeassistant stopped down 10.0.0.45
sim_guest pve1 pct 103 pihole        running up   10.0.0.48
sim_guest pve2 pct 203 pihole        stopped down 10.0.0.48
sim_guest pve2 pct 204 unifi         running up   10.0.0.43
sim_guest pve1 qm  110 win11-test    stopped up   ""
rm -f "$SIM"/pve?/etc/pve/*/*.bak
for n in pve1 pve2; do for f in "$SIM/$n"/etc/pve/*/*.conf; do
  case $f in */110.conf) ;; *) echo "hookscript: local:snippets/poorha-guard.sh" >>"$f" ;; esac; done; done
sed -i.bak '1i\
#poorha%3A replicated from pve1/vm105 on '"$(date -d '3 days ago' '+%F %H%%3A%M%%3A%S %Z' 2>/dev/null || date '+%F %H%%3A%M%%3A%S %Z')"'
' "$SIM/pve2/etc/pve/qemu-server/205.conf"; rm -f "$SIM"/pve2/etc/pve/qemu-server/*.bak
sim_conf 'vm 103 peer=203 type=lxc standby=cold guard=10.0.0.48
vm 105 peer=205 standby=cold guard=10.0.0.45
vm 108 peer=208 standby=hot keep=net0 guard=10.0.0.1 ref=10.0.0.2 note="Move the ONU / fiber to the WAN port of %NODE%."
vm 204 peer=204 type=lxc standby=cold guard=10.0.0.43'
