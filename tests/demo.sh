#!/usr/bin/env bash
# Opens the poorha interface on a simulated pair of hosts (pve1 <-> pve2).
# Nothing real is touched; the world is deleted when you quit.
#   tests/demo.sh            the interface
#   tests/demo.sh status     any poorha command, e.g. status, replicate 105 -y
T=$(cd "$(dirname "$0")" >/dev/null && pwd)
source "$T/sim.sh" "$T/../poorha.sh" || exit 1
source "$T/world.sh"
echo 0.4 >"$SIM/speed"          # slow enough to watch a replication
trap sim_cleanup EXIT
"$POORHA" "$@"
