#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Davide Marino
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2034  # variabili consumate dagli script che fanno source di questa lib
# =============================================================================
# lib_topology.sh — SORGENTE UNICA della topologia.
#   Sourced da 00/01/01b/02/03. Definisce QUALI nodi esistono e CHE RUOLO hanno,
#   e deriva da qui IP, inventory Kolla, host-map cephadm, reservation Nova.
#
#   DIMENSIONE = profilo TOPO_PROFILO (3, 6 o 9 nodi) in topology.conf o da ambiente:
#   nessun valore hardcoded sparso negli script, nessun blocco da scommentare.
#   A CLUSTER GIA' ATTIVO i nodi si aggiungono con aggiungi_nodo.sh (compute, ceph,
#   controller a coppie), che scrive nodi_aggiunti.conf (vedi sotto) e non questo file.
#
#   DECISIONI DI PROGETTO:
#     - control plane e MON restano DISPARI (quorum): 3 fino a 6 nodi, 5 a 9 nodi.
#     - "control isolato" dai 6 nodi: i nodi di controllo NON fanno compute
#       (ma restano OSD/storage). A 3 nodi e' l'eccezione: fanno tutto per forza.
#     - OSD su tutti i nodi TRANNE quelli in NO_OSD_NODES (compute senza dischi dati,
#       ruolo 'compute-solo' di aggiungi_nodo.sh). I nodi "solo ceph" (ruolo storage)
#       hanno solo OSD: restano FUORI dall'inventory Kolla.
#     - gruppo [storage] di Kolla (cinder-volume/backup) = nodi di controllo.
# =============================================================================

# ============================================================================
# PROFILO DI TOPOLOGIA — quanti nodi e con che ruolo (si applica DOPO topology.conf,
# vedi topo_apply_profile piu' sotto). Si sceglie con TOPO_PROFILO:
#   variabile d'ambiente > topology.conf (TOPO_PROFILO=6) > default 3.
#
#   3  iperconvergente: node01-03 fanno tutto (control + MON + compute + OSD)
#   6  control ISOLATO: node01-03 control + MON (NON compute), node04-06 compute
#   9  node01-05 control + MON, node06-09 compute; MGR su 3 nodi
#   OSD = tutti i nodi meno NO_OSD_NODES (derivato).
#
#   IP di default: ${MGMT_NET}.11, .12, ... (node01, node02, ...). Gli IP reali li scrive
#   configura_topologia.sh in topology.conf. Ruoli personalizzati: definire in topology.conf
#   CONTROL_NODES/MON_NODES/MGR_NODES/COMPUTE_NODES (hanno la precedenza sul profilo).
#   Nodi aggiunti DOPO il deploy: aggiungi_nodo.sh (nodi_aggiunti.conf), non qui.
# ============================================================================
_TOPO_PROFILO_ENV="${TOPO_PROFILO:-}"
# si riparte puliti a ogni source (ruoli e IP li rimettono topology.conf e il profilo)
unset CONTROL_NODES MON_NODES MGR_NODES COMPUTE_NODES NO_OSD_NODES TOPO_PROFILO
declare -gA NODE_MGMT_IP=()

# ============================================================================
# COSTANTI DI RETE (uguali in tutte le fasi)
# ============================================================================
DEPLOY_KEY="/root/.ssh/id_ed25519_os_3node"

# --- VLAN ID: devono COMBACIARE con quelli configurati sullo switch di rete. ---
# Questi sono solo valori di ripiego (placeholder 'xxN', ordine:
# overlay=..2, external=..3, ceph-public=..4, ceph-cluster=..5). Appena il
# Quando si hanno i VID reali, si cambiano QUI: il tag netplan, i nomi interfaccia
# (vlanNNNN) e i riferimenti in globals si aggiornano tutti di conseguenza.
# I valori sotto sono PROVVISORI finche' non arrivano i VID definitivi.
MGMT_NET="10.0.10";    VLAN_MGMT=10;     MGMT_GW="10.0.10.1"   # <-- VID mgmt (VRF di management) DA CONFERMARE
OVERLAY_NET="10.0.20"; VLAN_OVERLAY=20                          # <-- VID overlay (..2) DA CONFERMARE
VLAN_EXT=30                                       # external/provider: nessun IP host <-- VID external (..3) DA CONFERMARE
CEPHPUB_NET="10.0.40"; VLAN_CEPHPUB=40                          # <-- VID ceph-public (..4) DA CONFERMARE
CEPHCLU_NET="10.0.50"; VLAN_CEPHCLU=50                          # <-- VID ceph-cluster (..5) DA CONFERMARE
DNS_SERVERS="8.8.8.8, 1.1.1.1"
VIP="10.0.10.100"
## DAVE
# Router id VRRP di keepalived (1-255): deve essere unico nella VLAN di management. Cambialo in
# topology.conf se un altro cluster nella stessa VLAN usa gia' 51 (vedi la procedura).
VRRP_ROUTER_ID="${VRRP_ROUTER_ID:-51}"
## DAVE
DOMAIN="openstack.local"

## DAVE - PIANO IP DA FILE. Gli IP reali dei nodi (e la rete) possono non essere quelli sopra e non
## seguire lo schema "stesso ultimo ottetto, /24". topology.conf (accanto a questo file) li
## sovrascrive: lo scrive "configura_topologia.sh" guardando i nodi, non va modificato a mano.
## Puo' contenere: NODE_MGMT_IP e NODE_OVERLAY_IP / NODE_CEPHPUB_IP / NODE_CEPHCLU_IP (un IP per nodo),
## MGMT_NET, MGMT_GW, VIP, DNS_SERVERS, VLAN_*, *_PREFIX, CEPH_PUBLIC_CIDR, CEPH_CLUSTER_CIDR.
## Senza il file valgono i valori di default sopra (IP per nodo = rete + ultimo ottetto dell'IP di management).
MGMT_PREFIX=24; OVERLAY_PREFIX=24; CEPHPUB_PREFIX=24; CEPHCLU_PREFIX=24
declare -gA NODE_OVERLAY_IP=() NODE_CEPHPUB_IP=() NODE_CEPHCLU_IP=()
_TOPOLOGY_CONF="${TOPOLOGY_CONF:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/topology.conf}"
# shellcheck disable=SC1090
[ -f "$_TOPOLOGY_CONF" ] && source "$_TOPOLOGY_CONF"

## DAVE - NODI AGGIUNTI DOPO IL PRIMO DEPLOY. nodi_aggiunti.conf (accanto a questo file) lo scrive
## "aggiungi_nodo.sh": una riga 'topo_add_node <nome> <ip-mgmt> <ruolo> [overlay cephpub cephclu]'
## per ogni nodo aggiunto a caldo. Si somma al profilo e a topology.conf, senza doverli modificare.
## Ruoli: compute (Nova + OSD) | storage (solo OSD, "nodo ceph": fuori da Kolla) |
## control (control plane + MON + OSD; a coppie, il totale dei control resta dispari: 3 -> 5 -> 7).
## Una riga 'topo_no_osd <nome>' toglie gli OSD a un nodo compute/control: aggiungi_nodo.sh la
## scrive da solo quando il nodo ha solo il disco di boot (compute "e basta").
topo_add_node() {
  local n="$1" ip="$2" role="$3" ov="${4:-}" cp="${5:-}" cc="${6:-}" e found=0
  if [ -z "$n" ] || [ -z "$ip" ] || [ -z "$role" ]; then
    echo "[TOPO][ERR] topo_add_node: servono nome, IP di management e ruolo ('$*')"; TOPO_CONF_ERR=1; return 1
  fi
  if [ -n "${NODE_MGMT_IP[$n]:-}" ] && [ "${NODE_MGMT_IP[$n]}" != "$ip" ]; then
    echo "[TOPO][ERR] $n: IP ${ip} in nodi_aggiunti.conf ma ${NODE_MGMT_IP[$n]} nella topologia"; TOPO_CONF_ERR=1; return 1
  fi
  case "$role" in
    compute) for e in "${COMPUTE_NODES[@]}"; do [ "$e" = "$n" ] && found=1; done
             [ "$found" = 1 ] || COMPUTE_NODES+=("$n") ;;
    storage) ;;   # solo OSD (derivato: OSD = tutti meno NO_OSD_NODES): basta che il nodo esista
    control) # control plane + MON Ceph (il totale deve restare dispari: lo controlla topo_validate)
             for e in "${CONTROL_NODES[@]}"; do [ "$e" = "$n" ] && found=1; done
             [ "$found" = 1 ] || CONTROL_NODES+=("$n")
             found=0; for e in "${MON_NODES[@]}"; do [ "$e" = "$n" ] && found=1; done
             [ "$found" = 1 ] || MON_NODES+=("$n") ;;
    *) echo "[TOPO][ERR] $n: ruolo '${role}' non valido (compute|storage|control)"; TOPO_CONF_ERR=1; return 1 ;;
  esac
  NODE_MGMT_IP[$n]="$ip"
  [ -n "$ov" ] && NODE_OVERLAY_IP[$n]="$ov"
  [ -n "$cp" ] && NODE_CEPHPUB_IP[$n]="$cp"
  [ -n "$cc" ] && NODE_CEPHCLU_IP[$n]="$cc"
  return 0
}
# topo_no_osd <nome>: nodo SENZA OSD (nessun disco dati). Vale per compute e control.
topo_no_osd() {
  [ -n "${1:-}" ] || { echo "[TOPO][ERR] topo_no_osd: manca il nome del nodo"; TOPO_CONF_ERR=1; return 1; }
  local e; for e in "${NO_OSD_NODES[@]}"; do [ "$e" = "$1" ] && return 0; done
  NO_OSD_NODES+=("$1")
}
## DAVE - applica il PROFILO (dopo topology.conf, che puo' fissare TOPO_PROFILO, gli IP e i ruoli)
TOPO_PROFILO="${_TOPO_PROFILO_ENV:-${TOPO_PROFILO:-3}}"
export TOPO_PROFILO   # gli script lanciati da questo (es. aggiungi_nodo -> 00/01/02) vedono lo stesso profilo
declare -gA NODE_MGMT_IP 2>/dev/null || true
topo_apply_profile() {
  local nn nc nmgr i n names=()
  case "$TOPO_PROFILO" in
    3) nn=3; nc=3; nmgr=2 ;;
    6) nn=6; nc=3; nmgr=2 ;;
    9) nn=9; nc=5; nmgr=3 ;;
    *) echo "[TOPO][ERR] TOPO_PROFILO='${TOPO_PROFILO}' non valido (3|6|9)"; TOPO_CONF_ERR=1; nn=3; nc=3; nmgr=2 ;;
  esac
  for ((i=1; i<=nn; i++)); do
    n="$(printf 'node%02d' "$i")"; names+=("$n")
    [ -n "${NODE_MGMT_IP[$n]:-}" ] || NODE_MGMT_IP[$n]="${MGMT_NET}.$((10+i))"
  done
  [ -n "${CONTROL_NODES+x}" ] || CONTROL_NODES=("${names[@]:0:nc}")
  [ -n "${MON_NODES+x}" ]     || MON_NODES=("${names[@]:0:nc}")
  [ -n "${MGR_NODES+x}" ]     || MGR_NODES=("${names[@]:0:nmgr}")
  if [ -z "${COMPUTE_NODES+x}" ]; then
    if [ "$nn" -eq 3 ]; then COMPUTE_NODES=("${names[@]}")        # a 3 nodi servono compute anche i control
    else COMPUTE_NODES=("${names[@]:nc}"); fi                       # control isolato
  fi
}
TOPO_CONF_ERR=0
[ -n "${NO_OSD_NODES+x}" ] || NO_OSD_NODES=()   # topology.conf puo' fissarlo: nodi senza OSD
topo_apply_profile
## DAVE

_NODI_AGGIUNTI_CONF="${NODI_AGGIUNTI_CONF:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/nodi_aggiunti.conf}"
# shellcheck disable=SC1090
[ -f "$_NODI_AGGIUNTI_CONF" ] && source "$_NODI_AGGIUNTI_CONF"
## DAVE
CEPH_PUBLIC_CIDR="${CEPH_PUBLIC_CIDR:-${CEPHPUB_NET}.0/24}"
CEPH_CLUSTER_CIDR="${CEPH_CLUSTER_CIDR:-${CEPHCLU_NET}.0/24}"
## DAVE

## DAVE - NOMI delle interfacce di rete (bond e VLAN). I VLAN ID sono sopra; qui i NOMI, che
## sul sistema possono essere qualunque (vlan10, bond0.10, mgmt, ...). Default: bond0/bond1 e
## vlan<ID>. Priorita': variabile d'ambiente > ifaces.conf > default. Il file ifaces.conf
## (accanto a questo) lo scrive da solo "00_bootstrap_baremetal_v2.sh --detect-ifaces" (e il
## lancio con --from-node) guardando i nodi: non va modificato a mano.
_IFACES_CONF="${IFACES_CONF:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ifaces.conf}"
# shellcheck disable=SC1090
[ -f "$_IFACES_CONF" ] && source "$_IFACES_CONF"
IF_BOND0="${IF_BOND0:-bond0}"                     # OpenStack: mgmt + overlay + external
IF_BOND1="${IF_BOND1:-bond1}"                     # Ceph: public + cluster
IF_MGMT="${IF_MGMT:-vlan${VLAN_MGMT}}"            # management / API (porta l'IP del nodo)
IF_OVERLAY="${IF_OVERLAY:-vlan${VLAN_OVERLAY}}"   # tenant / Geneve
IF_EXT="${IF_EXT:-vlan${VLAN_EXT}}"               # external / provider (senza IP)
IF_CEPHPUB="${IF_CEPHPUB:-vlan${VLAN_CEPHPUB}}"   # Ceph public
IF_CEPHCLU="${IF_CEPHCLU:-vlan${VLAN_CEPHCLU}}"   # Ceph cluster
## DAVE

# ============================================================================
# LAB_MODE — 1 = lab con VM annidate (non baremetal). Attiva con:  LAB_MODE=1 ...
#   Sul ferro (default 0): bond LACP 802.3ad, Nova virt_type kvm, reservation piena.
#   In lab: bond active-backup (i bridge Linux NON negoziano LACP), virt_type qemu
#   (se manca la virt annidata), reservation ridotta (le VM di lab hanno poca RAM).
# ============================================================================
LAB_MODE="${LAB_MODE:-0}"
# LAB_KVM — solo con LAB_MODE=1: 1 = lab creato da lab_create_vms.sh su KVM
# (VM nate con bond+VLAN gia' configurati, schede e0a/e0b...); 0 = VM gia' esistenti
# su un altro hypervisor (es. VMware): si comporta come il ferro per IP e
# schede, ma con le taglie da lab. Default: uguale a LAB_MODE.
LAB_KVM="${LAB_KVM:-$LAB_MODE}"
if [ "$LAB_MODE" = 1 ]; then
  BOND_PARAMS='{mode: active-backup, mii-monitor-interval: 100}'
else
  ## DAVE - lacp-rate: default 'slow' (funziona con lo switch sia a 'slow' che a 'fast'; con 'fast' sul
  ## server e 'slow' sullo switch il bond puo' flappare). LACP_RATE=fast in topology.conf se lo switch e' a fast.
  LACP_RATE="${LACP_RATE:-slow}"
  case "$LACP_RATE" in slow|fast) ;; *) echo "[WARN] LACP_RATE='$LACP_RATE' non valido: uso slow" >&2; LACP_RATE=slow ;; esac
  BOND_PARAMS="{mode: 802.3ad, lacp-rate: ${LACP_RATE}, mii-monitor-interval: 100, transmit-hash-policy: layer3+4}"
  ## DAVE
fi

# ============================================================================
# DERIVATI (non modificare)
# ============================================================================
# ultimo ottetto dell'IP mgmt -> deriva gli IP sulle altre VLAN
node_octet()   { echo "${NODE_MGMT_IP[$1]##*.}"; }
mgmt_ip()      { echo "${NODE_MGMT_IP[$1]}"; }
overlay_ip()   { echo "${NODE_OVERLAY_IP[$1]:-${OVERLAY_NET}.$(node_octet "$1")}"; }
cephpub_ip()   { echo "${NODE_CEPHPUB_IP[$1]:-${CEPHPUB_NET}.$(node_octet "$1")}"; }
cephclu_ip()   { echo "${NODE_CEPHCLU_IP[$1]:-${CEPHCLU_NET}.$(node_octet "$1")}"; }

# topo_derive: ricalcola gli array/valori derivati dagli elenchi di ruolo.
# E' una funzione (non codice inline) cosi' un test puo' sovrascrivere i ruoli
# e ri-derivare, esercitando la stessa logica del deploy reale.
topo_derive() {
  ALL_NODES=("${!NODE_MGMT_IP[@]}")
  IFS=$'\n' ALL_NODES=($(sort <<<"${ALL_NODES[*]}")); unset IFS
  ## DAVE - OSD = tutti i nodi meno NO_OSD_NODES; [storage] Kolla (cinder-volume) = control;
  ## KOLLA_NODES = nodi nell'inventory Kolla (control + compute): i nodi "solo ceph" ne restano fuori.
  local _n
  OSD_NODES=(); KOLLA_NODES=()
  for _n in "${ALL_NODES[@]}"; do
    _in_array "$_n" "${NO_OSD_NODES[@]}" || OSD_NODES+=("$_n")
    _in_array "$_n" "${CONTROL_NODES[@]}" "${COMPUTE_NODES[@]}" && KOLLA_NODES+=("$_n")
  done
  STORAGE_NODES=("${CONTROL_NODES[@]}") # gruppo [storage] di Kolla: cinder-volume/backup sul control
  ## DAVE
  NETWORK_NODES=("${CONTROL_NODES[@]}") # OVN gateway + HAProxy/Keepalived sul control
  DEPLOY_NODE="${CONTROL_NODES[0]}"     # dove girano Kolla e cephadm
  DEPLOY_NODE_IP="$(mgmt_ip "$DEPLOY_NODE")"
  BOOTSTRAP_MON_IP="$(cephpub_ip "${MON_NODES[0]}")"   # IP ceph-public del MON di bootstrap
}
_in_array() { local x="$1"; shift; local e; for e in "$@"; do [ "$e" = "$x" ] && return 0; done; return 1; }
_is_odd()   { [ $(( $1 % 2 )) -eq 1 ]; }
topo_derive

## DAVE
# ============================================================================
# "STO GIRANDO SU UN NODO DEL CLUSTER?" — SELF
#   SELF = nome del nodo su cui gira lo script ("" = host esterno / bastion).
#   Si riconosce dall'IP di management presente sull'host (poi dall'hostname).
#   Serve a 00 e 05: sono le due fasi che possono tagliare il ramo su cui si
#   siedono (00 riconfigura la rete, 05 ripulisce i nodi). Con --from-node lo
#   script dichiara di sapere che parte da un nodo e adotta le protezioni.
#   TOPO_FORCE_SELF=<nodo> forza il risultato ("" = forza host esterno): solo test.
# ============================================================================
topo_detect_self() {
  SELF=""
  if [ "${TOPO_FORCE_SELF+x}" = x ]; then SELF="$TOPO_FORCE_SELF"; return 0; fi
  local n ips h
  ips=" $(ip -o -4 addr show 2>/dev/null | awk '{sub(/\/.*/,"",$4); printf "%s ", $4}') "
  for n in "${ALL_NODES[@]}"; do
    case "$ips" in *" $(mgmt_ip "$n") "*) SELF="$n"; return 0 ;; esac
  done
  h="$(hostname -s 2>/dev/null)"
  if [ -n "$h" ] && _in_array "$h" "${ALL_NODES[@]}"; then SELF="$h"; fi
  return 0
}
topo_detect_self

# La cartella del pacchetto NON deve stare dove un reset cancella (/etc/kolla,
# dati Docker/Ceph, venv): su un nodo del cluster il 05 si taglierebbe il ramo.
topo_pkg_dir_safe() {
  local d; d="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  case "$d/" in
    /etc/kolla/*|/etc/ceph/*|/var/lib/docker/*|/var/lib/ceph/*|/var/lib/kolla/*|/var/log/kolla/*|/var/log/ceph/*|/opt/kolla-venv/*)
      echo "$d"; return 1 ;;
  esac
  return 0
}

# Sessione che sopravvive alla caduta della console (tmux, screen, nohup, no tty)?
# Si risale la catena dei processi padre: sudo ripulisce $TMUX, ma non il processo.
topo_in_persistent_session() {
  [ -n "${TMUX:-}${STY:-}" ] && return 0
  [ ! -t 0 ] && return 0
  local p=$$ c i=0
  while [ "$p" -gt 1 ] && [ "$i" -lt 30 ]; do
    c="$(ps -o comm= -p "$p" 2>/dev/null | tr -d ' ')"
    case "$c" in tmux*|screen|SCREEN|nohup|tmux:*) return 0 ;; esac
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"; [ -n "$p" ] || break; i=$((i+1))
  done
  return 1
}
## DAVE

## DAVE
# ============================================================================
# NOME DEL CHASSIS OVN = nome CORTO del nodo (come l'host di Nova)
#   Kolla (ruolo openvswitch) scrive external_ids:hostname da ansible_facts.fqdn. Con
#   /etc/hosts del 00 ("IP node01 node01.<dominio>") il fqdn e' node01.<dominio>: ogni
#   deploy/reconfigure che tocca openvswitch rimette il FQDN, gli agent OVN si registrano
#   come node01.<dominio> mentre Nova usa node01 -> PortBindingFailed su tutte le VM.
#   La chiave nel globals vale per OGNI kolla-ansible (02, 04, 06, reconfigure a mano).
#   topo_ensure_ovs_hostname: la aggiunge al globals se manca (richiede ssh_dep).
# ============================================================================
OVS_HOSTNAME_LINE='openvswitch_hostname: "{{ ansible_facts.hostname }}"'
topo_ensure_ovs_hostname() {
  ssh_dep "grep -qxF '${OVS_HOSTNAME_LINE}' /etc/kolla/globals.yml || { sed -i '/^openvswitch_hostname:/d' /etc/kolla/globals.yml; printf '%s\n' '${OVS_HOSTNAME_LINE}' >> /etc/kolla/globals.yml; }; grep -qxF '${OVS_HOSTNAME_LINE}' /etc/kolla/globals.yml" </dev/null
}
## DAVE

# ============================================================================
# VALIDAZIONE — chiamala all'inizio di ogni script (topo_validate)
# ============================================================================
topo_validate() {
  local err=0 n
  # ogni nodo di ruolo deve esistere in NODE_MGMT_IP
  for n in "${CONTROL_NODES[@]}" "${MON_NODES[@]}" "${MGR_NODES[@]}" "${COMPUTE_NODES[@]}" "${NO_OSD_NODES[@]}"; do
    _in_array "$n" "${ALL_NODES[@]}" || { echo "[TOPO][ERR] '$n' in un ruolo ma assente da NODE_MGMT_IP"; err=1; }
  done
  ## DAVE - errori in nodi_aggiunti.conf, IP di management duplicati o uguali al VIP
  [ "${TOPO_CONF_ERR:-0}" = 0 ] || { echo "[TOPO][ERR] profilo o nodi_aggiunti.conf non validi (vedi sopra)"; err=1; }
  local -A _seen=()
  local ip
  for n in "${ALL_NODES[@]}"; do
    ip="$(mgmt_ip "$n")"
    if [ -n "${_seen[$ip]:-}" ]; then echo "[TOPO][ERR] IP ${ip} usato da '${_seen[$ip]}' e da '$n'"; err=1; fi
    _seen[$ip]="$n"
    [ -n "${VIP:-}" ] && [ "$ip" = "$VIP" ] && { echo "[TOPO][ERR] '$n' ha l'IP del VIP (${VIP})"; err=1; }
  done
  ## DAVE
  # control plane e MON dispari e >=3 (quorum)
  _is_odd "${#CONTROL_NODES[@]}" || { echo "[TOPO][ERR] CONTROL_NODES=${#CONTROL_NODES[@]}: dev'essere dispari (3 o 5)"; err=1; }
  _is_odd "${#MON_NODES[@]}"     || { echo "[TOPO][ERR] MON_NODES=${#MON_NODES[@]}: dev'essere dispari (3 o 5)"; err=1; }
  [ "${#CONTROL_NODES[@]}" -ge 3 ] || { echo "[TOPO][ERR] servono >=3 control"; err=1; }
  [ "${#MON_NODES[@]}"     -ge 3 ] || { echo "[TOPO][ERR] servono >=3 MON"; err=1; }
  [ "${#MGR_NODES[@]}"     -ge 1 ] || { echo "[TOPO][ERR] serve >=1 MGR"; err=1; }
  [ "${#COMPUTE_NODES[@]}" -ge 1 ] || { echo "[TOPO][ERR] serve >=1 nodo compute"; err=1; }
  ## DAVE - repliche size=3 con failure domain host: servono almeno 3 nodi con OSD
  [ "${#OSD_NODES[@]}" -ge 3 ] || { echo "[TOPO][ERR] nodi con OSD=${#OSD_NODES[@]}: ne servono almeno 3 (size=3, un host per replica)"; err=1; }
  for n in "${NO_OSD_NODES[@]}"; do
    _in_array "$n" "${COMPUTE_NODES[@]}" "${CONTROL_NODES[@]}" \
      || { echo "[TOPO][ERR] '$n' senza OSD e senza altri ruoli: un nodo ceph senza dischi non serve"; err=1; }
  done
  ## DAVE

  # policy "control isolato": oltre i 3 nodi, control e compute NON si sovrappongono
  if [ "${#ALL_NODES[@]}" -gt 3 ]; then
    for n in "${CONTROL_NODES[@]}"; do
      _in_array "$n" "${COMPUTE_NODES[@]}" && { echo "[TOPO][WARN] '$n' e' sia control sia compute: 'control isolato' previsto dai 6 nodi"; }
    done
  fi
  return $err
}

topo_summary() {
  echo "  Nodi totali : ${#ALL_NODES[@]}  (${ALL_NODES[*]})"
  echo "  control     : ${CONTROL_NODES[*]}"
  echo "  MON / MGR   : ${MON_NODES[*]}  /  ${MGR_NODES[*]}"
  echo "  compute     : ${COMPUTE_NODES[*]}"
  ## DAVE
  if [ "${#NO_OSD_NODES[@]}" -eq 0 ]; then echo "  OSD Ceph    : tutti (${#OSD_NODES[@]})"
  else echo "  OSD Ceph    : ${OSD_NODES[*]}  (senza OSD: ${NO_OSD_NODES[*]})"; fi
  local so; so="$(topo_storage_only_nodes)"
  [ -n "$so" ] && echo "  solo ceph   : ${so}  (fuori dall'inventory Kolla)"
  ## DAVE
  echo "  deploy node : ${DEPLOY_NODE} (${DEPLOY_NODE_IP})"
}

# ============================================================================
# EMISSIONE GRUPPI INVENTORY — consumato dal 01 (splice nel template Kolla)
#   Formato: '@@GROUP <nome>' seguito dalle righe host complete.
# ============================================================================
topo_emit_inventory() {
  _emit() {
    local g="$1"; shift; echo "@@GROUP $g"
    local n; for n in "$@"; do
      echo "$n ansible_host=$(mgmt_ip "$n") ansible_user=root ansible_python_interpreter=/usr/bin/python3"
    done
  }
  _emit control    "${CONTROL_NODES[@]}"
  _emit network    "${NETWORK_NODES[@]}"
  _emit compute    "${COMPUTE_NODES[@]}"
  _emit storage    "${STORAGE_NODES[@]}"
  _emit monitoring "${CONTROL_NODES[@]}"
}

# ============================================================================
# HOST-MAP cephadm — consumato dal 01b (declare -A H nei blocchi remoti).
#   Stampa: declare -A H=( [node01]=10.0.10.11 ... )
# ============================================================================
topo_emit_cephadm_hostmap() {
  local out="declare -A H=("
  local n; for n in "${ALL_NODES[@]}"; do out+=" [$n]=$(mgmt_ip "$n")"; done
  echo "$out )"
}

## DAVE
# ruolo "principale" di un nodo, per messaggi e per aggiungi_nodo.sh:
#   control (anche se fa compute) | compute | storage (solo OSD) | "" (nodo sconosciuto)
#   (compute senza OSD resta "compute": vedi topo_has_osd)
topo_node_role() {
  _in_array "$1" "${ALL_NODES[@]}"     || { echo ""; return 1; }
  _in_array "$1" "${CONTROL_NODES[@]}" && { echo control; return 0; }
  _in_array "$1" "${COMPUTE_NODES[@]}" && { echo compute; return 0; }
  echo storage
}
# nodi che non sono ne' control ne' compute (solo OSD), separati da spazio
topo_storage_only_nodes() {
  local n out=()
  for n in "${ALL_NODES[@]}"; do [ "$(topo_node_role "$n")" = storage ] && out+=("$n"); done
  echo "${out[*]}"
}
## DAVE

# il nodo ospita OSD? (no per i compute in NO_OSD_NODES)
topo_has_osd() { _in_array "$1" "${OSD_NODES[@]}"; }
# nodi gestiti da Kolla (inventory: control + compute), separati da spazio
topo_kolla_nodes() { echo "${KOLLA_NODES[*]}"; }
## DAVE

# nodi con Open vSwitch / ovn-controller = network (control) + compute; NON i nodi solo storage
topo_ovn_nodes() {
  local n out=()
  for n in "${ALL_NODES[@]}"; do
    _in_array "$n" "${NETWORK_NODES[@]}" "${COMPUTE_NODES[@]}" && out+=("$n")
  done
  echo "${out[*]}"
}

## DAVE
# ============================================================================
# SCANSIONE DISCHI (sola lettura) — programma python3 da eseguire SUL NODO
#   (ssh ... python3 - <<<"$TOPO_DISK_SCAN_PY"). Una riga per disco:
#     nome|byte|tipo|modello|stato
#   tipo : nvme | ssd | rot   ('rot' secondo il controller: dietro un RAID anche
#          gli SSD possono risultare rotazionali, fa fede il modello)
#   stato: libero | osd (gia' OSD Ceph) | sistema (OS, BOSS, montato) |
#          dati (partizioni/filesystem) | piccolo (<100 GB) | rimovibile
#   Usato dal 01b (scelta OSD) e da aggiungi_nodo.sh (compute con o senza OSD).
# ============================================================================
read -r -d '' TOPO_DISK_SCAN_PY <<'PY' || true
import json, subprocess
raw = subprocess.run(["lsblk", "-J", "-b", "-o",
                      "NAME,SIZE,TYPE,ROTA,TRAN,MODEL,RM,MOUNTPOINTS,FSTYPE"],
                     capture_output=True, text=True).stdout
def walk(n):
    yield n
    for c in n.get("children") or []:
        yield from walk(c)
def true(v):
    return v in (True, 1, "1", "true")
for d in json.loads(raw).get("blockdevices", []):
    if d.get("type") != "disk":
        continue
    name  = d["name"]
    size  = int(d.get("size") or 0)
    model = (d.get("model") or "-").strip().replace("|", "/") or "-"
    tree  = list(walk(d))
    mnts  = [m for n in tree for m in (n.get("mountpoints") or []) if m]
    fs    = [n.get("fstype") for n in tree if n.get("fstype")]
    if name.startswith("nvme") or (d.get("tran") or "") == "nvme":
        tipo = "nvme"
    elif not true(d.get("rota")):
        tipo = "ssd"
    else:
        tipo = "rot"
    if true(d.get("rm")):
        stato = "rimovibile"
    elif mnts or "BOSS" in model.upper():
        stato = "sistema"
    elif any("ceph--" in n["name"] for n in tree):
        stato = "osd"
    elif len(tree) > 1 or fs:
        stato = "dati"
    elif size < 100 * 10**9:
        stato = "piccolo"
    else:
        stato = "libero"
    print(f"{name}|{size}|{tipo}|{model}|{stato}")
PY

# topo_pick_osd_group <file-scansione> [zap]: il gruppo di dischi da usare come OSD su UN nodo
#   (stesso tipo e stessa taglia a +-10 GB, liberi o gia' OSD; con zap=1 anche quelli con dati).
#   Preferisce nvme > ssd > rot, poi la capacita' totale. Stampa "tipo|byte_min|quanti"
#   oppure niente se il nodo ha solo il disco di sistema.
topo_pick_osd_group() {
  awk -F'|' -v zap="${2:-0}" '
    $5=="libero" || $5=="osd" || (zap==1 && $5=="dati") {
      k = $3 ":" int($2/1e10 + 0.5); c[k]++; t[k] = $3
      if (!(k in sz) || $2+0 < sz[k]) sz[k] = $2+0
    }
    END { for (k in c) { r = (t[k]=="nvme") ? 0 : (t[k]=="ssd") ? 1 : 2
                         printf "%d|%.0f|%s|%.0f|%d\n", r, c[k]*sz[k], t[k], sz[k], c[k] } }' "$1" |
    sort -t'|' -k1,1n -k2,2nr | head -n1 | cut -d'|' -f3-
}
## DAVE

# lista CSV dei MON/MGR per 'ceph orch apply' (es. "node01,node02,node03")
topo_mon_csv() { local IFS=,; echo "${MON_NODES[*]}"; }
topo_mgr_csv() { local IFS=,; echo "${MGR_NODES[*]}"; }

## DAVE
# ============================================================================
# PROXY (uscita internet solo tramite proxy)
#   PROXY_URL (topology.conf) oppure http(s)_proxy gia' presenti nell'ambiente.
#   topo_no_proxy: elenco NO_PROXY che tiene FUORI dal proxy tutto il traffico del cluster
#   (nodi, VIP, subnet): senza, API OpenStack, Ceph e CLI passerebbero dal proxy e si rompono.
#   NO_PROXY_EXTRA (topology.conf) aggiunge voci (es. un registry interno).
# ============================================================================
topo_proxy_url() { echo "${PROXY_URL:-${https_proxy:-${HTTPS_PROXY:-${http_proxy:-${HTTP_PROXY:-}}}}}"; }
topo_no_proxy() {
  local l="localhost,127.0.0.1,::1,.local,${DOMAIN}" n
  [ -n "${VIP:-}" ] && l+=",${VIP}"
  for n in "${ALL_NODES[@]}"; do
    l+=",${n},$(mgmt_ip "$n"),$(overlay_ip "$n"),$(cephpub_ip "$n"),$(cephclu_ip "$n")"
  done
  l+=",${MGMT_NET}.0/${MGMT_PREFIX:-24},${OVERLAY_NET}.0/${OVERLAY_PREFIX:-24},${CEPHPUB_NET}.0/${CEPHPUB_PREFIX:-24},${CEPHCLU_NET}.0/${CEPHCLU_PREFIX:-24}"
  [ -n "${NO_PROXY_EXTRA:-}" ] && l+=",${NO_PROXY_EXTRA}"
  echo "$l"
}
## DAVE
