#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Davide Marino
# SPDX-License-Identifier: GPL-3.0-or-later
## DAVE
# =============================================================================
# tests/test_aggiungi_nodo.sh — prove OFFLINE di aggiungi_nodo.sh e della parte
#   "nodi aggiunti" di lib_topology.sh. Nessun SSH, nessun nodo: si usano
#   --dry-run e --fino-a topologia (che scrive solo nodi_aggiunti.conf) su file
#   temporanei. topology.conf / ifaces.conf reali vengono ignorati.
#
#   USO:  bash tests/test_aggiungi_nodo.sh      (da root: la fase topologia lo chiede)
# =============================================================================
set -uo pipefail
PKG="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

export TOPOLOGY_CONF="$T/nessuno-topology.conf" IFACES_CONF="$T/nessuno-ifaces.conf"
export NODI_AGGIUNTI_CONF="$T/nodi_aggiunti.conf" TOPO_FORCE_SELF="" LAB_MODE=0 LOG_DIR="$T/logs"
unset TOPO_PROFILO

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $*"; }
ko()  { FAIL=$((FAIL+1)); echo "  FAIL  $*"; }
add() { bash "$PKG/aggiungi_nodo.sh" "$@" 2>&1; }
# lib in un processo a parte, con la conf di prova: stampa il risultato di "$1"
lib() { bash -c 'source "$1/lib_topology.sh" >/dev/null; eval "$2"' _ "$PKG" "$1" 2>&1; }

expect_rc() {  # descrizione rc_atteso comando...
  local d="$1" want="$2"; shift 2
  local out rc; out="$("$@")"; rc=$?
  if [ "$rc" = "$want" ]; then ok "$d"; else ko "$d (rc=$rc, atteso $want)"; echo "$out" | sed 's/^/        | /' | tail -8; fi
  LAST_OUT="$out"
}
expect_in() {  # descrizione testo
  if grep -qF -- "$2" <<<"$LAST_OUT"; then ok "$1"; else ko "$1 (manca: $2)"; echo "$LAST_OUT" | sed 's/^/        | /' | tail -8; fi
}

echo "== argomenti e rifiuti"
expect_rc "senza --nome: errore"            1 add --ip 10.0.10.14 --ruolo compute --dry-run
expect_rc "nome con punto: errore"          1 add --nome node04.lan --ip 10.0.10.14 --ruolo compute --dry-run
expect_rc "1 controller (3->4): rifiutato"  1 add --nome node04 --ip 10.0.10.14 --ruolo controller --dry-run
expect_in "controller pari: spiega"         "DISPARI"
expect_rc "3 controller (3->6): rifiutato"  1 add --ruolo controller --nome node04 --ip 10.0.10.14 --nome node05 --ip 10.0.10.15 --nome node06 --ip 10.0.10.16 --dry-run
expect_rc "2 controller (3->5): ok"         0 add --ruolo controller --nome node04 --ip 10.0.10.14 --nome node05 --ip 10.0.10.15 --dry-run
expect_in "controller: deploy su tutto"     "TUTTO il cluster"
expect_in "controller: control a 5"         "control     : node01 node02 node03 node04 node05"
expect_rc "nome ripetuto: errore"           1 add --ruolo compute --nome node04 --ip 10.0.10.14 --nome node04 --ip 10.0.10.15 --dry-run
expect_rc "--ip mancante per un nodo"       1 add --ruolo compute --nome node04 --ip 10.0.10.14 --nome node05 --dry-run
expect_rc "IP fuori schema con piu' nodi"   1 add --ruolo compute --nome node04 --ip 10.0.10.14 --nome node05 --ip 10.0.10.15 --cephpub-ip 10.0.40.99 --dry-run
expect_rc "alias ceph: ok"                  0 add --nome node04 --ip 10.0.10.14 --ruolo ceph --dry-run
expect_rc "ruolo sconosciuto: errore"       1 add --nome node04 --ip 10.0.10.14 --ruolo gpu --dry-run
expect_rc "IP non valido: errore"           1 add --nome node04 --ip 10.0.10.300 --ruolo compute --dry-run
expect_rc "IP fuori dalla rete mgmt"        1 add --nome node04 --ip 10.9.9.14 --ruolo compute --dry-run
expect_rc "IP gia' di node02: errore"       1 add --nome node04 --ip 10.0.10.12 --ruolo compute --dry-run
expect_in "IP duplicato: lo dice"           "usato da 'node02'"
expect_rc "IP del VIP: errore"              1 add --nome node04 --ip 10.0.10.100 --ruolo compute --dry-run
expect_rc "nodo di base (node02): errore"   1 add --nome node02 --ip 10.0.10.12 --ruolo compute --dry-run
expect_rc "--da senza topologia: errore"    1 add --nome node04 --ip 10.0.10.14 --ruolo compute --da ceph --dry-run
expect_rc "fase sconosciuta: errore"        1 add --nome node04 --ip 10.0.10.14 --ruolo compute --da boh --dry-run

echo "== dry-run: piano, nessun file"
expect_rc "dry-run compute: ok"             0 add --nome node04 --ip 10.0.10.14 --ruolo compute --dry-run
expect_in "piano: 00 limitato al nodo"      "00_bootstrap_baremetal_v2.sh --node node04"
expect_in "piano: inventory rigenerato"     "01_prepare_nodes.sh --inventory-only"
expect_in "piano: deploy limitato"          "kolla-ansible deploy --limit node04"
expect_in "piano: discover_hosts (compute)" "discover_hosts"
expect_in "topologia candidata: 4 nodi"     "Nodi totali : 4"
[ -f "$NODI_AGGIUNTI_CONF" ] && ko "dry-run ha scritto la conf" || ok "dry-run non scrive nulla"
expect_rc "dry-run storage: ok"             0 add --nome node06 --ip 10.0.10.16 --ruolo storage --dry-run
expect_in "storage: niente Kolla"           "i nodi ceph non hanno servizi Kolla"
grep -q "deploy --limit node06" <<<"$LAST_OUT" && ko "storage: deploy Kolla non serve" || ok "storage: niente deploy Kolla"
grep -q discover_hosts <<<"$LAST_OUT" && ko "storage: discover_hosts non serve" || ok "storage: niente discover_hosts"
expect_in "storage: ribilanciamento controllato" "norebalance"
expect_in "storage: 00 pretende dischi dati"     "EXPECTED_DATA_DISKS=auto"
expect_rc "dry-run compute (dischi)"        0 add --nome node04 --ip 10.0.10.14 --ruolo compute --dry-run
expect_in "compute: fase dischi nel piano"  "solo disco di boot"
expect_in "compute: 00 con dischi facoltativi" "EXPECTED_DATA_DISKS=opzionale"

if [ "$(id -u)" = 0 ]; then
  echo "== fase topologia (scrive solo la conf di prova): da 3 a 6 nodi"
  expect_rc "node04+node05 compute"  0 add --ruolo compute --nome node04 --ip 10.0.10.14 --nome node05 --ip 10.0.10.15 --fino-a topologia --yes
  expect_rc "node06 ceph"            0 add --nome node06 --ip 10.0.10.16 --ruolo ceph --fino-a topologia --yes --cephpub-ip 10.0.40.66
  [ "$(grep -c '^topo_add_node ' "$NODI_AGGIUNTI_CONF")" = 3 ] && ok "conf: 3 righe" || ko "conf: righe attese 3"

  [ "$(lib 'echo ${#ALL_NODES[@]}')" = 6 ]               && ok "lib: 6 nodi"                 || ko "lib: 6 nodi"
  [ "$(lib 'echo ${COMPUTE_NODES[*]}')" = "node01 node02 node03 node04 node05" ] \
                                                          && ok "lib: compute = 01..05"       || ko "lib: compute ($(lib 'echo ${COMPUTE_NODES[*]}'))"
  [ "$(lib 'echo ${OSD_NODES[*]}')" = "node01 node02 node03 node04 node05 node06" ] \
                                                          && ok "lib: OSD su tutti e 6"       || ko "lib: OSD"
  [ "$(lib 'echo ${STORAGE_NODES[*]}')" = "node01 node02 node03" ] \
                                                          && ok "lib: [storage] Kolla = control" || ko "lib: storage ($(lib 'echo ${STORAGE_NODES[*]}'))"
  [ "$(lib 'echo ${KOLLA_NODES[*]}')" = "node01 node02 node03 node04 node05" ] \
                                                          && ok "lib: node06 (ceph) fuori da Kolla" || ko "lib: KOLLA_NODES ($(lib 'echo ${KOLLA_NODES[*]}'))"
  [ "$(lib 'topo_node_role node06')" = storage ]          && ok "lib: node06 solo storage"    || ko "lib: ruolo node06"
  [ "$(lib 'topo_node_role node04')" = compute ]          && ok "lib: node04 compute"         || ko "lib: ruolo node04"
  [ "$(lib 'topo_node_role node01')" = control ]          && ok "lib: node01 control"         || ko "lib: ruolo node01"
  [ "$(lib 'cephpub_ip node06')" = 10.0.40.66 ]           && ok "lib: IP ceph-public esplicito" || ko "lib: cephpub node06"
  [ "$(lib 'overlay_ip node06')" = 10.0.20.16 ]           && ok "lib: IP overlay derivato"     || ko "lib: overlay node06"
  lib 'topo_validate' >/dev/null                          && ok "lib: topo_validate a 6 nodi" || ko "lib: topo_validate a 6 nodi"
  INV="$(lib 'topo_emit_inventory')"
  awk '/^@@GROUP compute/{f=1;next} /^@@GROUP/{f=0} f' <<<"$INV" | grep -q '^node06 ' && ko "inventory: node06 in compute" || ok "inventory: node06 fuori da compute"
  grep -q '^node06 ' <<<"$INV" && ko "inventory: node06 (ceph) nell'inventory Kolla" || ok "inventory: node06 (ceph) fuori dall'inventory Kolla"
  awk '/^@@GROUP control/{f=1;next} /^@@GROUP/{f=0} f' <<<"$INV" | grep -q '^node04 ' && ko "inventory: node04 nel control" || ok "inventory: control invariato"
  lib 'topo_emit_cephadm_hostmap' | grep -q '\[node05\]=10.0.10.15' && ok "hostmap cephadm: node05" || ko "hostmap cephadm: node05"
  lib 'topo_emit_cephadm_hostmap' | grep -q '\[node06\]=10.0.10.16' && ok "hostmap cephadm: node06 (ceph)" || ko "hostmap cephadm: node06"

  echo "== compute senza dischi dati (topo_no_osd, scritto dalla fase dischi)"
  echo 'topo_no_osd node05' >> "$NODI_AGGIUNTI_CONF"
  [ "$(lib 'echo ${OSD_NODES[*]}')" = "node01 node02 node03 node04 node06" ] && ok "lib: node05 senza OSD" || ko "lib: OSD ($(lib 'echo ${OSD_NODES[*]}'))"
  [ "$(lib 'topo_node_role node05')" = compute ]          && ok "lib: node05 resta compute"   || ko "lib: ruolo node05"
  lib 'topo_has_osd node05' && ko "topo_has_osd node05" || ok "topo_has_osd: node05 no"
  lib 'topo_has_osd node04' && ok "topo_has_osd: node04 si" || ko "topo_has_osd node04"
  lib 'topo_validate' >/dev/null                          && ok "lib: valida con compute senza OSD" || ko "lib: validate con no_osd"
  grep -q "senza OSD: node05" <<<"$(lib 'topo_summary')"  && ok "riepilogo: node05 senza OSD" || ko "riepilogo no_osd"
  expect_rc "--elenco con compute senza OSD"                0 add --elenco
  expect_in "--elenco: (senza OSD)"                         "(senza OSD)"
  printf 'topo_no_osd node06\n' > "$T/no6.conf"; cat "$NODI_AGGIUNTI_CONF" "$T/no6.conf" > "$T/cand.conf"
  NODI_AGGIUNTI_CONF="$T/cand.conf" lib 'topo_validate' >/dev/null && ko "nodo ceph senza OSD accettato" || ok "nodo ceph senza OSD: rifiutato"
  printf 'TOPO_PROFILO=3\nNO_OSD_NODES=(node02 node03)\n' > "$T/no2.conf"
  TOPOLOGY_CONF="$T/no2.conf" NODI_AGGIUNTI_CONF="$T/vuoto.conf" lib 'topo_validate' >/dev/null && ko "meno di 3 nodi con OSD accettato" || ok "meno di 3 nodi con OSD: rifiutato"

  echo "== riprese e doppioni"
  expect_rc "stesso nodo di nuovo: riprende dopo topologia" 0 add --nome node04 --ruolo compute --da rete --dry-run
  expect_rc "ripresa di due nodi insieme"                   0 add --ruolo compute --nome node04 --nome node05 --da inventory --dry-run
  expect_rc "nodo nuovo + nodo noto: errore"                1 add --ruolo compute --nome node04 --ip 10.0.10.14 --nome node07 --ip 10.0.10.17 --dry-run
  expect_rc "stesso nome, IP diverso: errore"               1 add --nome node04 --ip 10.0.10.44 --ruolo compute --dry-run
  expect_rc "stesso nome, ruolo diverso: errore"            1 add --nome node04 --ruolo storage --da rete --dry-run
  expect_rc "IP gia' di node05: errore"                     1 add --nome node07 --ip 10.0.10.15 --ruolo compute --dry-run
  [ "$(grep -c '^topo_add_node ' "$NODI_AGGIUNTI_CONF")" = 3 ] && ok "conf invariata dopo i rifiuti" || ko "conf cambiata dopo i rifiuti"
  expect_rc "--elenco"                                      0 add --elenco
  expect_in "--elenco: node06 storage"                      "storage"

  echo "== controller a coppie sopra i nodi aggiunti: 3 -> 5"
  expect_rc "node07+node08 controller"  0 add --ruolo controller --nome node07 --ip 10.0.10.17 --nome node08 --ip 10.0.10.18 --fino-a topologia --yes
  [ "$(lib 'echo ${CONTROL_NODES[*]}')" = "node01 node02 node03 node07 node08" ] && ok "lib: 5 control" || ko "lib: control ($(lib 'echo ${CONTROL_NODES[*]}'))"
  [ "$(lib 'echo ${MON_NODES[*]}')" = "node01 node02 node03 node07 node08" ]     && ok "lib: 5 MON"     || ko "lib: MON"
  lib 'topo_emit_inventory' | awk '/^@@GROUP network/{f=1;next} /^@@GROUP/{f=0} f' | grep -q '^node08 ' && ok "inventory: node08 nel gruppo network" || ko "inventory: node08 network"
  [ "$(lib 'topo_ovn_nodes')" = "node01 node02 node03 node04 node05 node07 node08" ] && ok "OVN: niente chassis sul nodo ceph" || ko "OVN nodes ($(lib 'topo_ovn_nodes'))"
  lib 'topo_validate' >/dev/null && ok "lib: topo_validate a 8 nodi" || ko "lib: topo_validate a 8 nodi"
  expect_rc "1 controller in piu' (5->6): rifiutato" 1 add --ruolo controller --nome node09 --ip 10.0.10.19 --dry-run

  echo "== fase dischi con ssh finto (decide compute con/senza OSD)"
  mkdir -p "$T/bin"
  cat > "$T/bin/ssh" <<'SSH'
#!/usr/bin/env bash
# ssh finto: risponde alla scansione dischi con dischi diversi per IP
for a in "$@"; do case "$a" in root@*) ip="${a#root@}" ;; esac; done
cat >/dev/null
case "$ip" in
  10.0.10.29) echo "vda|42949672960|rot|-|sistema" ;;                                   # solo boot
  10.0.10.30) printf 'vda|42949672960|rot|-|sistema\nvdb|1920000000000|rot|-|libero\nvdc|1920000000000|rot|-|libero\n' ;;
  *) echo "vda|42949672960|rot|-|sistema" ;;
esac
SSH
  chmod +x "$T/bin/ssh"
  export OSD_DISKS_CONF="$T/osd_disks.conf"
  cp "$NODI_AGGIUNTI_CONF" "$T/conf.prima"
  expect_rc "compute node09+node10: topologia" 0 add --ruolo compute --nome node09 --ip 10.0.10.29 --nome node10 --ip 10.0.10.30 --fino-a topologia --yes
  expect_rc "compute node09+node10: dischi"    0 env PATH="$T/bin:$PATH" bash "$PKG/aggiungi_nodo.sh" --ruolo compute --nome node09 --nome node10 --da dischi --fino-a dischi --yes
  expect_in "node09: solo boot -> senza OSD"   "node09: solo il disco di sistema"
  expect_in "node10: 2 dischi -> con OSD"      "node10: 2 disco/hi rot da 1.92 TB"
  grep -qx 'topo_no_osd node09' "$NODI_AGGIUNTI_CONF" && ok "conf: topo_no_osd node09" || ko "conf: topo_no_osd node09"
  grep -q 'topo_no_osd node10' "$NODI_AGGIUNTI_CONF" && ko "conf: node10 senza OSD" || ok "conf: node10 con OSD"
  grep -q '^DATA_DISK_WIN\[node10\]="1824000000000 2016000000000"' "$OSD_DISKS_CONF" && ok "osd_disks.conf: finestra di node10 (+-5%)" || ko "osd_disks.conf: finestra node10"
  expect_rc "di nuovo la fase dischi (idempotente)" 0 env PATH="$T/bin:$PATH" bash "$PKG/aggiungi_nodo.sh" --ruolo compute --nome node09 --nome node10 --da dischi --fino-a dischi --yes
  [ "$(grep -c 'topo_no_osd node09' "$NODI_AGGIUNTI_CONF")/$(grep -c 'DATA_DISK_WIN\[node10\]' "$OSD_DISKS_CONF")" = 1/1 ] && ok "nessuna riga doppia" || ko "righe doppie"
  expect_rc "ceph node11 senza dischi: topologia" 0 add --ruolo ceph --nome node11 --ip 10.0.10.21 --fino-a topologia --yes
  expect_rc "ceph node11 senza dischi: rifiutato" 1 env PATH="$T/bin:$PATH" bash "$PKG/aggiungi_nodo.sh" --ruolo ceph --nome node11 --da dischi --fino-a dischi --yes
  expect_in "ceph senza dischi: spiega"           "serve ad aggiungere spazio"
  cp "$T/conf.prima" "$NODI_AGGIUNTI_CONF"; unset OSD_DISKS_CONF

  echo "== conf corrotta: la lib la segnala"
  echo 'topo_add_node node09 10.0.10.19 gpu' >> "$NODI_AGGIUNTI_CONF"
  lib 'topo_validate' >/dev/null && ko "ruolo non valido nella conf accettato" || ok "ruolo non valido nella conf: topo_validate fallisce"
else
  echo "  (non root: salto le prove che scrivono la conf)"
fi

echo "== profili 3/6/9 (TOPO_PROFILO)"
rm -f "$NODI_AGGIUNTI_CONF"
[ "$(lib 'echo $TOPO_PROFILO ${#ALL_NODES[@]}')" = "3 3" ] && ok "default: profilo 3" || ko "default profilo"
P6="$(TOPO_PROFILO=6 lib 'echo ${CONTROL_NODES[*]}/${COMPUTE_NODES[*]}/${#STORAGE_NODES[@]}/${MGR_NODES[*]}')"
[ "$P6" = "node01 node02 node03/node04 node05 node06/3/node01 node02" ] && ok "profilo 6: 3 control isolati + 3 compute, cinder sul control" || ko "profilo 6 ($P6)"
[ "$(TOPO_PROFILO=6 lib 'echo ${#OSD_NODES[@]}')" = 6 ] && ok "profilo 6: OSD su 6" || ko "profilo 6: OSD"
TOPO_PROFILO=6 lib 'topo_validate' >/dev/null && ok "profilo 6 valido" || ko "profilo 6 non valido"
[ "$(TOPO_PROFILO=6 lib 'mgmt_ip node06')" = 10.0.10.16 ] && ok "profilo 6: IP di default node06" || ko "profilo 6: IP node06"
P9="$(TOPO_PROFILO=9 lib 'echo ${#CONTROL_NODES[@]}/${#MON_NODES[@]}/${#MGR_NODES[@]}/${COMPUTE_NODES[*]}')"
[ "$P9" = "5/5/3/node06 node07 node08 node09" ] && ok "profilo 9: 5 control, 4 compute" || ko "profilo 9 ($P9)"
TOPO_PROFILO=7 lib 'topo_validate' >/dev/null && ko "profilo 7 accettato" || ok "profilo 7 rifiutato"
printf 'TOPO_PROFILO=6\ndeclare -gA NODE_MGMT_IP=([node01]="10.0.10.31" [node02]="10.0.10.32" [node03]="10.0.10.33" [node04]="10.0.10.34" [node05]="10.0.10.35" [node06]="10.0.10.36")\n' > "$T/topo6.conf"
R="$(TOPOLOGY_CONF="$T/topo6.conf" lib 'echo $TOPO_PROFILO $(mgmt_ip node04) ${COMPUTE_NODES[*]}')"
[ "$R" = "6 10.0.10.34 node04 node05 node06" ] && ok "topology.conf: profilo e IP reali" || ko "topology.conf ($R)"
R="$(TOPO_PROFILO=3 TOPOLOGY_CONF="$T/topo6.conf" lib 'echo $TOPO_PROFILO')"
[ "$R" = 3 ] && ok "TOPO_PROFILO da ambiente vince su topology.conf" || ko "precedenza ambiente ($R)"
printf 'TOPO_PROFILO=6\nCOMPUTE_NODES=(node03 node04 node05 node06)\n' > "$T/topo6c.conf"
R="$(TOPOLOGY_CONF="$T/topo6c.conf" lib 'echo ${COMPUTE_NODES[*]}')"
[ "$R" = "node03 node04 node05 node06" ] && ok "ruoli personalizzati in topology.conf" || ko "ruoli personalizzati ($R)"
expect_rc "profilo 6: compute node07 dry-run" 0 env TOPO_PROFILO=6 bash "$PKG/aggiungi_nodo.sh" --ruolo compute --nome node07 --ip 10.0.10.17 --dry-run
expect_in "profilo 6: 7 nodi dopo"           "Nodi totali : 7"

echo "== scelta dei dischi OSD di un nodo (topo_pick_osd_group)"
printf 'vda|42949672960|rot|-|sistema\n' > "$T/d1"
[ -z "$(lib "topo_pick_osd_group $T/d1")" ] && ok "solo disco di boot: nessun OSD" || ko "solo boot"
printf 'sda|480000000000|ssd|BOSS|sistema\nsdb|1920000000000|ssd|X|libero\nsdc|1920000000000|ssd|X|libero\nsdd|8000000000000|rot|H|libero\n' > "$T/d2"
[ "$(lib "topo_pick_osd_group $T/d2")" = "ssd|1920000000000|2" ] && ok "preferisce flash: 2 x SSD 1.92 TB" || ko "gruppo ($(lib "topo_pick_osd_group $T/d2"))"
printf 'vda|42949672960|rot|-|sistema\nvdb|500000000000|rot|-|dati\n' > "$T/d3"
[ -z "$(lib "topo_pick_osd_group $T/d3")" ] && ok "disco con dati: ignorato" || ko "dati senza zap"
[ "$(lib "topo_pick_osd_group $T/d3 1")" = "rot|500000000000|1" ] && ok "disco con dati + zap: usato" || ko "dati con zap"
printf 'vda|42949672960|rot|-|sistema\nvdb|1920000000000|rot|-|osd\n' > "$T/d4"
[ "$(lib "topo_pick_osd_group $T/d4")" = "rot|1920000000000|1" ] && ok "disco gia' OSD (ripresa): contato" || ko "osd"
lib 'python3 -c "import ast,sys; ast.parse(sys.stdin.read())" <<<"$TOPO_DISK_SCAN_PY"' >/dev/null && ok "programma di scansione: python valido" || ko "scansione python"

echo "== finestra dischi per nodo nel 01b (disk_win/select_osd_devs)"
W="$(bash -c '
  DATA_DISK_MIN=1700000000000; DATA_DISK_MAX=2100000000000; ZAP_OSD=0; declare -A DATA_DISK_WIN=([node07]="400000000000 600000000000")
  eval "$(sed -n "/^disk_win() {/,/^}/p; /^select_osd_devs() {/,/^}/p" "$1/01b_setup_ceph.sh")"
  printf "sda|480000000000|ssd|-|libero\nsdb|1920000000000|ssd|-|libero\n" > "$2/d5"
  echo "$(select_osd_devs "$2/d5" node07 | tr "\n" " ")/$(select_osd_devs "$2/d5" node01 | tr "\n" " ")"' _ "$PKG" "$T")"
[ "$W" = "/dev/sda //dev/sdb " ] && ok "01b: finestra del nodo e finestra globale" || ko "01b finestra per nodo ($W)"

echo "== keyring admin sui MON nel 01b (admin_su_mon)"
A="$(bash -c '
  log_step() { :; }; log_info() { echo "INFO $*"; }; log_warn() { echo "WARN $*"; }; sleep() { :; }
  LOGF="$2/admin.log"; CEPH_NODE_MGMT=10.0.10.11; MON_NODES=(node01 node02 node03)
  declare -A MGMT_IPS=([node01]=10.0.10.11 [node02]=10.0.10.12 [node03]=10.0.10.13)
  ssh_ceph() { echo "CEPH $*" >> "$LOGF"; case "$*" in *--version*) echo 19.2.3 ;; esac; return 0; }
  node_exec() { cat >/dev/null; echo "NODE $*" >> "$LOGF"; case "$*" in *--version*) echo 19.2.3 ;; esac; return 0; }
  _in_array() { local x="$1"; shift; for e in "$@"; do [ "$e" = "$x" ] && return 0; done; return 1; }
  eval "$(sed -n "/^admin_su_mon() {/,/^}/p" "$1/01b_setup_ceph.sh")"
  admin_su_mon < /dev/null' _ "$PKG" "$T" 2>&1)"
grep -q "label add node02 _admin" "$T/admin.log" && grep -q "label add node03 _admin" "$T/admin.log" \
  && ok "01b: label _admin su node02 e node03" || ko "01b label _admin ($(cat "$T/admin.log" 2>/dev/null | tr '\n' ';'))"
grep -q "label add node01" "$T/admin.log" && ko "01b: node01 non va rietichettato" || ok "01b: node01 saltato (bootstrap)"
grep -q "node03: _admin, 'ceph -s' funziona" <<<"$A" && ok "01b: verifica 'ceph -s' sul MON" || ko "01b verifica ceph -s ($A)"
grep -q -- "--admin-mon) ADMIN_MON_ONLY=1" "$PKG/01b_setup_ceph.sh" && grep -q "^  admin_su_mon$" "$PKG/01b_setup_ceph.sh" \
  && ok "01b: admin_su_mon nel giro completo e con --admin-mon" || ko "01b: admin_su_mon non collegato"

echo ""
echo "Risultato: ${PASS} PASS, ${FAIL} FAIL"
[ "$FAIL" = 0 ]
