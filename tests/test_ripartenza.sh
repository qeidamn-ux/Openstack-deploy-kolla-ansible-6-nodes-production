#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Davide Marino
# SPDX-License-Identifier: GPL-3.0-or-later
## DAVE
# =============================================================================
# tests/test_ripartenza.sh — prove OFFLINE della verifica per ruolo del 07 (check_ruoli)
#   e dell'attesa dei nodi a 6+ nodi. ssh finto: nessun nodo vero.
#   Topologia: profilo 6 + node07 compute SENZA OSD + node08 solo ceph.
#   USO:  bash tests/test_ripartenza.sh
# =============================================================================
set -uo pipefail
PKG="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export TOPOLOGY_CONF="$T/x" IFACES_CONF="$T/x" TOPO_FORCE_SELF="" LAB_MODE=1 TOPO_PROFILO=6
export NODI_AGGIUNTI_CONF="$T/nodi.conf"
printf 'topo_add_node node07 10.0.10.17 compute\ntopo_no_osd node07\ntopo_add_node node08 10.0.10.18 storage\n' > "$NODI_AGGIUNTI_CONF"
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  PASS  $*"; }
ko() { FAIL=$((FAIL+1)); echo "  FAIL  $*"; }

mkdir -p "$T/bin"
# ssh finto: risposte per comando; SCEN sceglie il guasto da simulare
cat > "$T/bin/ssh" <<'SSH'
#!/usr/bin/env bash
cmd="${*: -1}"
case "$cmd" in
  *quorum_status*) echo '{"quorum_names":["node01","node02","node03"]}' ;;
  *"orch host ls"*) python3 -c 'import json; print(json.dumps([{"hostname":"node%02d"%i} for i in range(1,9)]))' ;;
  *"osd tree"*) python3 - <<'PY'
import json, os
nodes=[]; i=0
for h in ["node01","node02","node03","node04","node05","node06","node08"]:
    st = "down" if (os.environ.get("SCEN")=="osd_giu" and h=="node05") else "up"
    nodes.append({"type":"host","name":h,"children":[i]}); nodes.append({"type":"osd","id":i,"status":st}); i+=1
nodes.append({"type":"host","name":"node07","children":[]})
print(json.dumps({"nodes":nodes}))
PY
  ;;
  *"compute service list"*) for i in 4 5 6 7; do [ "${SCEN:-}" = compute_assente ] && [ $i = 7 ] && continue; echo "node0$i up"; done ;;
  *"network agent list"*) for i in 1 2 3 4 5 6 7; do echo "node0$i True"; done ;;
  *"docker ps --format"*) [ "${SCEN:-}" = kolla_su_ceph ] && echo "nova_compute " ;;
  *) : ;;
esac
exit 0
SSH
chmod +x "$T/bin/ssh"
# estrae check_ruoli dal 07 e la esegue con la lib e i helper minimi del 07
run_check() {
  SCEN="${1:-}" PATH="$T/bin:$PATH" bash -c '
    source "$1/lib_topology.sh" >/dev/null
    eval "$(sed -n "/^log_info()/,/^log_fail()/p; /^ssh_dep()/,/^osc()/p; /^check_ruoli() {/,/^}/p" "$1/07_ripartenza_cluster.sh")"
    SSH_OPTS=(); VENV_PATH=/x; FAILS=0; NODI_GIU=(); vivo() { ! _in_array "$1" "${NODI_GIU[@]}"; }
    check_ruoli; echo "FAILS=$FAILS"' _ "$PKG" 2>&1
}
echo "== cluster sano (6 + compute senza OSD + nodo ceph)"
OUT="$(run_check)"
grep -q "FAILS=0" <<<"$OUT" && ok "nessun problema" || { ko "attesi 0 problemi"; echo "$OUT" | sed 's/^/      | /'; }
grep -q "Nova: nova-compute node07 up" <<<"$OUT" && ok "compute aggiunto controllato" || ko "node07 in Nova"
grep -q "node07 OSD" <<<"$OUT" && ko "node07 senza OSD controllato come OSD" || ok "node07: nessun OSD atteso"
grep -q "node08 OSD up 1/1" <<<"$OUT" && ok "nodo ceph: OSD up" || ko "node08 OSD"
grep -q "OVN: agent vivo su node08" <<<"$OUT" && ko "OVN atteso sul nodo ceph" || ok "nodo ceph: niente OVN"
grep -q "node08 (solo ceph): nessun container Kolla" <<<"$OUT" && ok "nodo ceph senza Kolla" || ko "node08 Kolla"
echo "== guasti"
OUT="$(run_check osd_giu)"
grep -q "node05 OSD up 0/1" <<<"$OUT" && grep -q "FAILS=1" <<<"$OUT" && ok "OSD giu su node05: segnalato" || ko "osd giu"
OUT="$(run_check compute_assente)"
grep -q "nessun nova-compute registrato per node07" <<<"$OUT" && ok "compute assente da Nova: segnalato" || ko "compute assente"
OUT="$(run_check kolla_su_ceph)"
grep -q "node08 (solo ceph): container non Ceph presenti: nova_compute" <<<"$OUT" && ok "Kolla sul nodo ceph: segnalato" || ko "kolla su ceph"
echo "== nodi non raggiungibili (wait_nodes, ATTESA_NODI=0)"
run_wait() {
  GIU="$1" PATH="$T/bin:$PATH" bash -c '
    source "$1/lib_topology.sh" >/dev/null
    eval "$(sed -n "/^log_info()/,/^log_fail()/p; /^ssh_node()/p; /^wait_nodes() {/,/^}/p" "$1/07_ripartenza_cluster.sh")"
    ssh_node() { [[ " $GIU " == *" $1 "* ]] && return 255; return 0; }
    SSH_OPTS=(); ATTESA_NODI=0; FAILS=0; NODI_GIU=()
    wait_nodes; echo "FAILS=$FAILS GIU=${NODI_GIU[*]}"' _ "$PKG" 2>&1
}
OUT="$(run_wait "10.0.10.17 10.0.10.18")"
grep -q "FAILS=1 GIU=node07 node08" <<<"$OUT" && ok "compute e nodo ceph giu: prosegue e li segna" || { ko "non-control giu"; echo "$OUT" | tail -3; }
OUT="$(run_wait "10.0.10.12")"; RC=$?
grep -q "Control giu' (node02)" <<<"$OUT" && ok "control giu: si ferma" || { ko "control giu"; echo "$OUT" | tail -3; }
echo ""
echo "Risultato: ${PASS} PASS, ${FAIL} FAIL"
[ "$FAIL" = 0 ]
