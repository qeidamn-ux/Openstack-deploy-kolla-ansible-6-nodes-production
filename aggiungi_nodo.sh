#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Davide Marino
# SPDX-License-Identifier: GPL-3.0-or-later
## DAVE
# =============================================================================
# aggiungi_nodo.sh — aggiunge nodi a un cluster GIA' IN ESERCIZIO, con un ruolo
#   preciso. Gira DALL'HOST di deploy (o da node01 dentro tmux/screen), come gli
#   altri script. Topologia da lib_topology.sh (profilo 3/6/9 + nodi aggiunti).
#
#   RUOLI (--ruolo)
#     compute     Nova + OVN controller. I DISCHI DECIDONO DA SOLI (fase dischi):
#                   solo il disco di boot          -> compute e basta (nessun OSD)
#                   dischi dati vuoti              -> compute + OSD Ceph su quei dischi
#     ceph        solo OSD Ceph: serve ad AGGIUNGERE SPAZIO. Niente Kolla (il nodo resta
#                 fuori dall'inventory OpenStack); senza dischi dati liberi si rifiuta.
#                 Il ribilanciamento e' controllato (vedi fase ceph). (alias: storage)
#     controller  control plane (Galera, RabbitMQ, OVN DB, HAProxy/keepalived, API) +
#                 MON Ceph + OSD se ha dischi dati. A COPPIE: il totale dei control deve restare DISPARI
#                 (3 -> 5 -> 7), altrimenti lo script si rifiuta. Il deploy Kolla gira
#                 su TUTTO il cluster (cambiano Galera, RabbitMQ, HAProxy su tutti i
#                 control): va fatto in una finestra di manutenzione. (alias: control)
#
#   Uno o piu' nodi per lancio, tutti con lo stesso ruolo: --nome/--ip ripetuti, in coppia.
#
#   ESEMPI
#     # un compute
#     sudo LAB_MODE=0 SSH_PASS='...' bash aggiungi_nodo.sh --ruolo compute --nome node07 --ip 10.0.10.17
#     # tre compute insieme
#     sudo LAB_MODE=0 SSH_PASS='...' bash aggiungi_nodo.sh --ruolo compute \
#          --nome node07 --ip 10.0.10.17 --nome node08 --ip 10.0.10.18 --nome node09 --ip 10.0.10.19
#     # un nodo Ceph
#     sudo LAB_MODE=0 SSH_PASS='...' bash aggiungi_nodo.sh --ruolo ceph --nome node10 --ip 10.0.10.20
#     # due controller (3 -> 5)
#     sudo LAB_MODE=0 SSH_PASS='...' bash aggiungi_nodo.sh --ruolo controller \
#          --nome node11 --ip 10.0.10.21 --nome node12 --ip 10.0.10.22
#
#   FASI (in ordine; ognuna si puo' riprendere con --da <fase>)
#     topologia     valida la topologia nuova (quorum dispari, IP duplicati, VIP, subnet) e
#                   scrive le righe dei nodi in nodi_aggiunti.conf (la lib le somma al profilo)
#     rete          00 --node <nodo> per ogni nodo: chiavi, bond/VLAN, hostname, NTP, verifiche;
#                   poi aggiunge i nodi a /etc/hosts dei nodi gia' presenti
#     dischi        analizza i dischi dei nodi nuovi (sola lettura). Nessun disco dati libero:
#                   compute/controller SENZA OSD (riga 'topo_no_osd' in nodi_aggiunti.conf),
#                   ceph -> errore. Dischi liberi: il gruppo migliore (nvme > ssd > rot, stessa
#                   taglia) diventa la finestra del nodo in osd_disks.conf (DATA_DISK_WIN)
#     preparazione  01 --node <nodo>: Docker, Python, libvirt host spento (solo i nodi nuovi)
#     inventory     01 --inventory-only: chiave kolla verso tutti, inventory Kolla rigenerato
#                   (i nodi ceph NON ci entrano: la chiave serve a cephadm)
#     bootstrap     [non per i nodi ceph] 02 --config-only (globals + reservation Nova) e
#                   kolla-ansible bootstrap-servers --limit <nodi nuovi>. Gira PRIMA di Ceph:
#                   riconfigura Docker solo sui nodi nuovi, che non hanno ancora daemon Ceph
#                   (nessun rischio di processi Ceph orfani sui nodi in esercizio)
#     ceph          01b (idempotente): host in cephadm, OSD sui loro dischi, MON sui nuovi
#                   controller e ceph.conf dei client Kolla aggiornato. Se arrivano OSD nuovi il
#                   ribilanciamento e' CONTROLLATO: flag norebalance durante la creazione (un solo
#                   spostamento di dati alla fine, non uno per disco) e mClock high_client_ops
#                   (le VM hanno la precedenza sul backfill). A dati spostati:
#                   bash aggiungi_nodo.sh --fine-ribilanciamento
#     deploy        [non per i nodi ceph] kolla-ansible prechecks/pull --limit <nodi nuovi>, poi
#                     compute      : deploy --limit <nodi nuovi> + discover_hosts
#                     controller   : deploy SENZA --limit (tutto il cluster) + controllo cluster
#                                    Galera/RabbitMQ con il numero di membri atteso
#     verifica      host in Ceph e OSD (se previsti); compute: nova-compute e agent OVN 'up';
#                   controller: MON in quorum, Galera Synced con tutti i membri
#
#   USO
#     sudo LAB_MODE=0 bash aggiungi_nodo.sh --ruolo compute|ceph|controller --nome N --ip IP [--nome N --ip IP ...]
#         [--overlay-ip IP] [--cephpub-ip IP] [--cephclu-ip IP]   (un solo nodo) IP fuori schema
#         [--da FASE] [--fino-a FASE]   riprende / si ferma a una fase
#         [--zap-osd]                   passato al 01b: riusa dischi con dati (li CANCELLA)
#         [--dry-run]                   mostra cosa farebbe, non tocca nulla (nemmeno i file)
#         [--yes]                       niente conferma interattiva
#     bash aggiungi_nodo.sh --elenco    nodi aggiunti finora e ruoli di tutti i nodi
#     bash aggiungi_nodo.sh --fine-ribilanciamento
#                                       dopo un'aggiunta con OSD: se il backfill e' finito toglie
#                                       mClock high_client_ops, altrimenti mostra a che punto e'
#
#   Variabili utili: SSH_USER/SSH_PASS (00, accesso iniziale ai nodi nuovi), OSD_ENCRYPT (01b).
#   I log di ogni fase vanno in ./logs-aggiungi-<data>/.
# =============================================================================
set -uo pipefail
# shellcheck disable=SC2329  # le fasi sono chiamate per nome: "fase_${FASE}"

DIR="$(cd "$(dirname "$0")" && pwd)"
FASI=(topologia rete dischi preparazione inventory bootstrap ceph deploy verifica)
VENV_PATH="/opt/kolla-venv"
INVENTORY="/etc/kolla/multinode"
OPENRC="/root/admin-openrc.sh"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
log_step()  { echo -e "\n${BLUE}=== $* ===${NC}"; }
log_ok()    { echo -e "  ${GREEN}[OK]${NC} $*"; }
log_fail()  { echo -e "  ${RED}[FAIL]${NC} $*"; }

usage() { awk '/^# =====/{c++; next} c==1' "$0"; }   # il blocco di commento in testa

NOMI=(); IPS=(); RUOLO_IN=""; OV_IP=""; CP_IP=""; CC_IP=""
DA="topologia"; FINO_A="verifica"; DRY=0; ASSUME_YES=0; ELENCO=0; ZAP_OSD=0; FINE_RIB=0
while [ $# -gt 0 ]; do
  case "$1" in
    --nome)        NOMI+=("${2:-}"); shift ;;
    --ip)          IPS+=("${2:-}"); shift ;;
    --ruolo)       RUOLO_IN="${2:-}"; shift ;;
    --overlay-ip)  OV_IP="${2:-}"; shift ;;
    --cephpub-ip)  CP_IP="${2:-}"; shift ;;
    --cephclu-ip)  CC_IP="${2:-}"; shift ;;
    --da)          DA="${2:-}"; shift ;;
    --fino-a)      FINO_A="${2:-}"; shift ;;
    --zap-osd)     ZAP_OSD=1 ;;
    --dry-run)     DRY=1 ;;
    --yes)         ASSUME_YES=1 ;;
    --elenco)      ELENCO=1 ;;
    --fine-ribilanciamento) FINE_RIB=1 ;;
    --help|-h)     usage; exit 0 ;;
    *) log_error "Opzione sconosciuta: $1 (vedi --help)"; exit 1 ;;
  esac
  shift
done

LAB_MODE_ESPLICITO=0; [ -n "${LAB_MODE:-}" ] && LAB_MODE_ESPLICITO=1
# shellcheck source=lib_topology.sh
source "$DIR/lib_topology.sh"
CONF="$_NODI_AGGIUNTI_CONF"
OSD_DISKS_CONF="${OSD_DISKS_CONF:-$DIR/osd_disks.conf}"

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=20)
# ssh con ritentativi sugli errori di CONNESSIONE (rc 255: nodo nuovo che si riavvia per cloud-init
# o per il cutover); un errore del comando remoto torna subito. Dal lab 6 nodi (ssh_exec).
ssh_node() {
  local ip="$1"; shift
  local a rc
  for a in 1 2 3 4 5 6; do
    ssh "${SSH_OPTS[@]}" -i "$DEPLOY_KEY" "root@${ip}" "$@"; rc=$?
    [ "$rc" -ne 255 ] && return "$rc"
    [ "$a" -lt 6 ] && { echo "  [ssh] ${ip} non raggiungibile (tentativo ${a}/6), riprovo fra 10 s" >&2; sleep 10; }
  done
  return 255
}
ssh_dep()  { ssh_node "$DEPLOY_NODE_IP" "$@"; }
kolla()    { ssh_dep "source ${VENV_PATH}/bin/activate; kolla-ansible $* -i ${INVENTORY} --configdir /etc/kolla" </dev/null; }
osc()      { ssh_dep "source ${VENV_PATH}/bin/activate; source ${OPENRC}; $*" </dev/null; }
tb() { awk -v b="$1" 'BEGIN{printf "%.2f", b/1e12}'; }

# ----------------------------------------------------------------------------
# --fine-ribilanciamento: chiude il ribilanciamento controllato della fase ceph
# ----------------------------------------------------------------------------
if [ "$FINE_RIB" = 1 ]; then
  [ "$(id -u)" = 0 ] || { log_error "serve root (deploy key in /root/.ssh)"; exit 1; }
  log_step "Ribilanciamento Ceph dopo l'aggiunta di OSD"
  st="$(ssh_dep "ceph pg stat 2>/dev/null" </dev/null)" || { log_error "Ceph non raggiungibile da ${DEPLOY_NODE}"; exit 1; }
  log_info "PG: ${st}"
  if ssh_dep "ceph osd dump 2>/dev/null | grep -q '^flags.*norebalance'" </dev/null; then
    log_warn "flag norebalance ancora attivo (fase ceph interrotta?): lo tolgo, i dati iniziano a spostarsi ora"
    ssh_dep "ceph osd unset norebalance" </dev/null >/dev/null 2>&1
    exit 0
  fi
  if grep -Eq 'backfill|remapped|recover|degraded|peering' <<<"$st"; then
    log_info "Spostamento dati ancora in corso: lascio mClock high_client_ops (le VM hanno la precedenza)."
    log_info "  Rilancia piu' tardi:  sudo bash $0 --fine-ribilanciamento   (avanzamento: ceph -s)"
    exit 0
  fi
  ssh_dep "ceph config rm osd osd_mclock_profile" </dev/null >/dev/null 2>&1 || true
  log_ok "Ribilanciamento finito: mClock tornato al profilo di default (balanced). Ceph: $(ssh_dep "ceph health" </dev/null 2>/dev/null)"
  exit 0
fi

# ----------------------------------------------------------------------------
# --elenco: sola lettura
# ----------------------------------------------------------------------------
if [ "$ELENCO" = 1 ]; then
  log_step "Topologia attuale (profilo ${TOPO_PROFILO}, ${#ALL_NODES[@]} nodi)"
  topo_summary
  echo ""
  printf '  %-10s %-16s %s\n' NODO IP-MGMT RUOLO
  for n in "${ALL_NODES[@]}"; do
    printf '  %-10s %-16s %s%s\n' "$n" "$(mgmt_ip "$n")" "$(topo_node_role "$n")" "$(topo_has_osd "$n" || echo ' (senza OSD)')"
  done
  echo ""
  if [ -f "$CONF" ] && grep -q '^topo_add_node ' "$CONF"; then
    echo "  Nodi aggiunti dopo il deploy (${CONF}):"; grep -E '^topo_(add_node|no_osd) ' "$CONF" | sed 's/^topo_add_node /    /; s/^topo_no_osd \(.*\)/    \1 senza OSD/'
  else
    echo "  Nessun nodo aggiunto dopo il deploy (${CONF} assente o vuoto)."
  fi
  exit 0
fi

# ----------------------------------------------------------------------------
# Validazione degli argomenti
# ----------------------------------------------------------------------------
fase_idx() { local i; for i in "${!FASI[@]}"; do [ "${FASI[$i]}" = "$1" ] && { echo "$i"; return 0; }; done; return 1; }
ip_valid() {
  local ip="$1" o x
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -r -a o <<< "$ip"
  for x in "${o[@]}"; do [ "$((10#$x))" -le 255 ] || return 1; done
}
ip_int() { local a b c d; IFS=. read -r a b c d <<< "$1"; echo $(( (10#$a<<24) + (10#$b<<16) + (10#$c<<8) + 10#$d )); }
in_subnet() {   # $1 ip  $2 rete (a.b.c.d)  $3 prefisso
  local mask=$(( $3 == 0 ? 0 : (0xFFFFFFFF << (32 - $3)) & 0xFFFFFFFF ))
  [ $(( $(ip_int "$1") & mask )) -eq $(( $(ip_int "$2") & mask )) ]
}
csv() { local IFS=,; echo "$*"; }

DA_I="$(fase_idx "$DA")"       || { log_error "--da '${DA}': fase sconosciuta (${FASI[*]})"; exit 1; }
FINO_I="$(fase_idx "$FINO_A")" || { log_error "--fino-a '${FINO_A}': fase sconosciuta (${FASI[*]})"; exit 1; }
[ "$DA_I" -le "$FINO_I" ] || { log_error "--da ${DA} viene dopo --fino-a ${FINO_A}"; exit 1; }

case "$RUOLO_IN" in
  compute)            RUOLO=compute ;;
  ceph|storage)       RUOLO=storage ;;
  controller|control) RUOLO=control ;;
  "") log_error "manca --ruolo compute|ceph|controller"; exit 1 ;;
  *)  log_error "--ruolo '${RUOLO_IN}' non valido: compute | ceph | controller"; exit 1 ;;
esac
case "$RUOLO" in compute) RUOLO_TXT="compute" ;; storage) RUOLO_TXT="ceph (solo storage)" ;; control) RUOLO_TXT="controller" ;; esac

[ "${#NOMI[@]}" -ge 1 ] || { log_error "manca --nome <nodo> (es. node07)"; exit 1; }
ERR=0
declare -A _visti=()
for n in "${NOMI[@]}"; do
  if ! [[ "$n" =~ ^[a-z][a-z0-9-]{0,62}$ ]]; then
    log_error "--nome '${n}': serve un hostname CORTO (minuscole, cifre, '-'; niente punti: e' anche il nome del chassis OVN e dell'host Nova)"; ERR=1
  fi
  [ -n "${_visti[$n]:-}" ] && { log_error "--nome ${n} ripetuto"; ERR=1; }
  _visti[$n]=1
done
[ "$ERR" = 0 ] || exit 1
if [ "${#NOMI[@]}" -gt 1 ] && [ -n "$OV_IP$CP_IP$CC_IP" ]; then
  log_error "--overlay-ip/--cephpub-ip/--cephclu-ip valgono per un solo nodo: aggiungi i nodi uno alla volta"; exit 1
fi

# nodi gia' in topologia: va bene solo se e' la ripresa di un'aggiunta fatta da questo script
NOTI=0
for n in "${NOMI[@]}"; do _in_array "$n" "${ALL_NODES[@]}" && NOTI=$((NOTI+1)); done
if [ "$NOTI" -gt 0 ] && [ "$NOTI" -lt "${#NOMI[@]}" ]; then
  log_error "alcuni nodi sono gia' nella topologia e altri no: lanciali separatamente"; exit 1
fi
RIPRESA=0
if [ "$NOTI" -gt 0 ]; then
  RIPRESA=1
  for k in "${!NOMI[@]}"; do
    n="${NOMI[$k]}"
    riga="$([ -f "$CONF" ] && awk -v n="$n" '$1=="topo_add_node" && $2==n' "$CONF")"
    [ -n "$riga" ] || { log_error "${n} fa gia' parte della topologia di base (profilo / topology.conf): non e' un nodo da aggiungere"; exit 1; }
    [ -n "${IPS[$k]:-}" ] || IPS[$k]="$(mgmt_ip "$n")"
    [ "${IPS[$k]}" = "$(mgmt_ip "$n")" ] || { log_error "${n} e' gia' in ${CONF} con IP $(mgmt_ip "$n"), non ${IPS[$k]}"; exit 1; }
    [ "$(awk '{print $4}' <<<"$riga")" = "$RUOLO" ] || { log_error "${n} e' gia' in ${CONF} con ruolo $(awk '{print $4}' <<<"$riga"), non ${RUOLO}"; exit 1; }
  done
  if [ "$DA_I" -eq 0 ]; then
    log_warn "$(csv "${NOMI[@]}") gia' in ${CONF}: la fase topologia e' fatta, riprendo dalla rete"
    DA_I=1
  fi
else
  [ "$DA_I" -eq 0 ] || { log_error "$(csv "${NOMI[@]}") non e' nella topologia: --da ${DA} richiede che la fase topologia sia gia' stata fatta"; exit 1; }
  [ "${#IPS[@]}" -eq "${#NOMI[@]}" ] || { log_error "servono tanti --ip quanti --nome (${#NOMI[@]} nomi, ${#IPS[@]} IP)"; exit 1; }
fi

for v in "${IPS[@]}" "$OV_IP" "$CP_IP" "$CC_IP"; do
  [ -z "$v" ] || ip_valid "$v" || { log_error "indirizzo IP non valido: '${v}'"; ERR=1; }
done
[ "$ERR" = 0 ] || exit 1
for ip in "${IPS[@]}"; do
  in_subnet "$ip" "${MGMT_NET}.0" "${MGMT_PREFIX:-24}" || { log_error "${ip} non e' nella rete di management ${MGMT_NET}.0/${MGMT_PREFIX:-24}"; exit 1; }
done

if [ "$RUOLO" = control ]; then
  tot=$(( ${#CONTROL_NODES[@]} + (RIPRESA == 1 ? 0 : ${#NOMI[@]}) ))
  if [ $(( tot % 2 )) -eq 0 ]; then
    log_error "Con ${#NOMI[@]} controller nuovi i control diventerebbero ${tot}: deve restare un numero DISPARI."
    log_error "  Galera, RabbitMQ, OVN DB e MON Ceph decidono a maggioranza: con un numero pari un guasto"
    log_error "  di rete che divide il cluster a meta' blocca tutto. Aggiungi i controller a coppie (3 -> 5 -> 7)."
    exit 1
  fi
fi

if [ "$DRY" = 0 ]; then
  [ "$(id -u)" = 0 ] || { log_error "serve root (deploy key in /root/.ssh): sudo LAB_MODE=${LAB_MODE:-0} bash $0 ..."; exit 1; }
  # come run_all.sh: LAB_MODE esplicito, mai un default silenzioso sul ferro
  [ "$LAB_MODE_ESPLICITO" = 1 ] || { log_error "LAB_MODE non impostato: sudo LAB_MODE=0 bash $0 ... (1 = lab)"; exit 1; }
fi

# ----------------------------------------------------------------------------
# Topologia CANDIDATA: conf attuale + righe nuove, validata in un processo a parte
# (stessa lib e stessa topo_validate del deploy reale)
# ----------------------------------------------------------------------------
righe_nuove() {
  local k r
  for k in "${!NOMI[@]}"; do
    r="topo_add_node $(printf '%q %q %q' "${NOMI[$k]}" "${IPS[$k]}" "$RUOLO")"
    if [ -n "$OV_IP$CP_IP$CC_IP" ]; then r+=" $(printf '%q %q %q' "$OV_IP" "$CP_IP" "$CC_IP")"; fi
    echo "$r"
  done
}
CAND="$(mktemp)"; trap 'rm -f "$CAND"' EXIT
[ -f "$CONF" ] && cat "$CONF" > "$CAND"
[ "$RIPRESA" = 0 ] && righe_nuove >> "$CAND"

CAND_OUT="$(NODI_AGGIUNTI_CONF="$CAND" TOPO_FORCE_SELF="${SELF:-}" bash -c '
  source "$1/lib_topology.sh" || exit 1
  topo_validate || exit 1
  topo_summary' _ "$DIR" 2>&1)"; CAND_RC=$?

NUOVI="$(csv "${NOMI[@]}")"
log_step "Aggiunta di ${#NOMI[@]} nodo/i come ${RUOLO_TXT}: ${NUOVI}"
sed 's/^/  /' <<<"$CAND_OUT"
[ "$CAND_RC" = 0 ] || { log_error "La topologia con i nodi nuovi non e' valida (vedi sopra): nulla e' stato modificato"; exit 1; }

# ----------------------------------------------------------------------------
# Esecuzione delle fasi
# ----------------------------------------------------------------------------

FN_ARGS=(); [ -n "${SELF:-}" ] && FN_ARGS+=(--from-node)
OSD_ARGS=(); [ "$ZAP_OSD" = 1 ] && OSD_ARGS+=(--zap-osd)
LOG_DIR="${LOG_DIR:-$PWD/logs-aggiungi-$(date +%Y%m%d-%H%M%S)}"

# controllo dischi del 00 sui nodi nuovi: per compute/controller i dischi dati sono facoltativi
# (decide la fase dischi), per un nodo ceph ne serve almeno uno
dischi_attesi() { if [ "$RUOLO" = storage ]; then echo "${EXPECTED_DATA_DISKS:-auto}"; else echo opzionale; fi; }

cmd_fase() {   # comandi di una fase, come testo (piano iniziale e --dry-run)
  local n
  case "$1" in
    topologia)    echo "scrive in ${CONF}:"; righe_nuove | sed 's/^/  /' ;;
    rete)         for n in "${NOMI[@]}"; do echo "EXPECTED_DATA_DISKS=$(dischi_attesi) bash 00_bootstrap_baremetal_v2.sh --node ${n} ${FN_ARGS[*]}"; done
                  echo "/etc/hosts dei nodi esistenti += ${NUOVI}" ;;
    dischi)       echo "analisi dischi su ${NUOVI} (sola lettura)"
                  if [ "$RUOLO" = storage ]; then echo "nessun disco dati libero -> errore (un nodo ceph serve ad aggiungere spazio)"
                  else echo "solo disco di boot -> 'topo_no_osd <nodo>' in ${CONF} (${RUOLO_TXT} senza OSD)"; fi
                  echo "dischi dati liberi -> DATA_DISK_WIN[<nodo>] in ${OSD_DISKS_CONF}" ;;
    preparazione) for n in "${NOMI[@]}"; do echo "bash 01_prepare_nodes_3NODE.sh --node ${n}"; done ;;
    inventory)    echo "bash 01_prepare_nodes_3NODE.sh --inventory-only"
                  [ "$RUOLO" = storage ] && echo "(i nodi ceph restano fuori dall'inventory Kolla: la chiave serve a cephadm)" ;;
    bootstrap)    if [ "$RUOLO" = storage ]; then echo "niente: i nodi ceph non hanno servizi Kolla"; return 0; fi
                  echo "bash 02_deploy_openstack_3NODE.sh --config-only"
                  echo "kolla-ansible bootstrap-servers --limit ${NUOVI}" ;;
    ceph)         echo "se arrivano OSD nuovi: ceph osd set norebalance + osd_mclock_profile=high_client_ops"
                  echo "bash 01b_setup_ceph_3NODE.sh ${OSD_ARGS[*]}"
                  echo "ceph osd unset norebalance (i dati si spostano una volta sola, a OSD creati)" ;;
    deploy)       if [ "$RUOLO" = storage ]; then echo "niente: i nodi ceph non hanno servizi Kolla"; return 0; fi
                  echo "kolla-ansible prechecks --limit ${NUOVI}"
                  echo "kolla-ansible pull --limit ${NUOVI}"
                  if [ "$RUOLO" = control ]; then
                    echo "kolla-ansible deploy   (TUTTO il cluster: cambiano Galera/RabbitMQ/HAProxy su tutti i control)"
                    echo "controllo Galera e RabbitMQ con tutti i control come membri"
                  else
                    echo "kolla-ansible deploy --limit ${NUOVI}"
                  fi
                  [ "$RUOLO" = compute ] && echo "nova-manage cell_v2 discover_hosts --by-service" ;;
    verifica)     echo "ceph orch host ls / ceph osd ls-tree <nodo> (se il nodo ha OSD)"
                  [ "$RUOLO" = compute ] && echo "openstack compute service list / network agent list --host <nodo>"
                  [ "$RUOLO" = control ] && echo "ceph quorum_status / wsrep_cluster_size Galera / RabbitMQ" ;;
  esac
  return 0
}

echo ""
echo "  Piano (fasi ${FASI[$DA_I]} -> ${FASI[$FINO_I]}):"
for ((i=DA_I; i<=FINO_I; i++)); do
  echo "    [${FASI[$i]}]"; cmd_fase "${FASI[$i]}" | sed 's/^/        /'
done
[ "$RUOLO" = control ] && { echo ""; log_warn "Controller: il deploy tocca TUTTI i control (riavvii a rotazione dei servizi). Finestra di manutenzione."; }

if [ "$DRY" = 1 ]; then
  echo ""; log_info "--dry-run: nessuna modifica (ne' file ne' nodi)."
  exit 0
fi

if [ "$ASSUME_YES" = 0 ]; then
  if [ -t 0 ]; then
    read -r -p "Procedo con l'aggiunta di ${NUOVI} (${RUOLO_TXT})? [s/N] " ans
    case "$ans" in s|S|si|SI|y|Y) ;; *) log_info "Annullato."; exit 0 ;; esac
  else
    log_error "nessun terminale per la conferma: rilancia con --yes"; exit 1
  fi
fi
topo_in_persistent_session || log_warn "non risulti in tmux/screen/nohup: se la sessione cade, riprendi con --da <fase>"

mkdir -p "$LOG_DIR"
exec 9>/var/lock/aggiungi_nodo.lock 2>/dev/null || exec 9>/tmp/aggiungi_nodo.lock
flock -n 9 || { log_error "un altro aggiungi_nodo.sh e' in corso"; exit 1; }

FASE_CORRENTE=""
NOREBAL=0   # 1 = questo lancio ha messo il flag norebalance (va tolto anche se qualcosa fallisce)
fallita() {
  local riprendi="" n
  if [ "$NOREBAL" = 1 ]; then
    ssh_dep "ceph osd unset norebalance" </dev/null >/dev/null 2>&1 \
      && log_warn "flag norebalance tolto: Ceph ribilancia gli OSD gia' creati" \
      || log_error "flag norebalance ANCORA ATTIVO: toglilo a mano (ceph osd unset norebalance)"
    NOREBAL=0
  fi
  for n in "${NOMI[@]}"; do riprendi+=" --nome ${n}"; done
  log_error "Fase '${FASE_CORRENTE}' fallita: $*"
  log_error "  Log: ${LOG_DIR}/"
  log_error "  Corretto il problema, riprendi con:"
  log_error "    sudo LAB_MODE=${LAB_MODE:-0} bash $0 --ruolo ${RUOLO_IN}${riprendi} --da ${FASE_CORRENTE}"
  exit 1
}
# lancia uno script del pacchetto con log; ritorna il suo exit code
run_logged() {
  local name="$1"; shift
  echo "  \$ $*" | tee -a "$LOG_DIR/${name}.log"
  "$@" 2>&1 | tee -a "$LOG_DIR/${name}.log"
  return "${PIPESTATUS[0]}"
}
kolla_logged() {   # kolla_logged <log> <argomenti kolla-ansible>
  local name="$1"; shift
  echo "  \$ kolla-ansible $*" | tee -a "$LOG_DIR/${name}.log"
  kolla "$@" 2>&1 | tee -a "$LOG_DIR/${name}.log"
  return "${PIPESTATUS[0]}"
}

fase_topologia() {
  if [ ! -f "$CONF" ]; then
    { echo "# nodi_aggiunti.conf — GENERATO da aggiungi_nodo.sh: un nodo per riga."
      echo "# Sommato da lib_topology.sh al profilo (TOPO_PROFILO) e a topology.conf."
      echo "# Formato: topo_add_node <nome> <ip-mgmt> <compute|storage|control> [overlay cephpub cephclu]"
      echo "#          topo_no_osd <nome>   (nodo senza dischi dati: niente OSD; la scrive la fase dischi)"
    } > "$CONF"
  else
    cp -p "$CONF" "${CONF}.bak.$(date +%Y%m%d-%H%M%S)"
  fi
  { echo "# $(date '+%F %T') — ${NUOVI} (${RUOLO_TXT})"; righe_nuove; } >> "$CONF"
  log_ok "${NUOVI} scritti in ${CONF}"
  # da qui in avanti la topologia del processo e' quella nuova
  # shellcheck source=lib_topology.sh
  source "$DIR/lib_topology.sh"
  local n
  for n in "${NOMI[@]}"; do _in_array "$n" "${ALL_NODES[@]}" || fallita "${n} non risulta nella topologia dopo la scrittura"; done
}

fase_rete() {
  local n m k bad=0 righe=""
  for n in "${NOMI[@]}"; do
    run_logged rete env EXPECTED_DATA_DISKS="$(dischi_attesi)" bash "$DIR/00_bootstrap_baremetal_v2.sh" --node "$n" "${FN_ARGS[@]}" \
      || fallita "00 --node ${n} non ha chiuso [OK]"
  done
  for k in "${!NOMI[@]}"; do righe+="${IPS[$k]} ${NOMI[$k]} ${NOMI[$k]}.${DOMAIN}"$'\n'; done
  for m in "${ALL_NODES[@]}"; do
    _in_array "$m" "${NOMI[@]}" && continue
    # toglie righe vecchie con gli stessi nomi, poi aggiunge quelle nuove
    if { for n in "${NOMI[@]}"; do echo "sed -i -E '/[[:space:]]${n}([[:space:]]|\$)/d' /etc/hosts"; done
         printf 'cat >> /etc/hosts <<"H"\n%sH\n' "$righe"
         for n in "${NOMI[@]}"; do echo "getent hosts ${n} >/dev/null || exit 1"; done
       } | ssh_node "$(mgmt_ip "$m")" bash -s; then
      log_ok "${m}: /etc/hosts conosce ${NUOVI}"
    else
      log_fail "${m}: /etc/hosts non aggiornato"; bad=1
    fi
  done
  [ "$bad" = 0 ] || fallita "/etc/hosts dei nodi esistenti"
}

# riga 'topo_no_osd <nodo>' in nodi_aggiunti.conf: $2 = 1 la mette, 0 la toglie
conf_no_osd() {
  local n="$1" on="$2" tmp
  tmp="$(mktemp)"
  grep -vxF "topo_no_osd ${n}" "$CONF" > "$tmp" || true
  [ "$on" = 1 ] && echo "topo_no_osd ${n}" >> "$tmp"
  cat "$tmp" > "$CONF"; rm -f "$tmp"
}
# finestra dischi del nodo in osd_disks.conf (letta dal 01b): DATA_DISK_WIN[<nodo>]="min max"
osd_win_set() {
  local n="$1" lo="$2" hi="$3" tmp
  if [ ! -f "$OSD_DISKS_CONF" ]; then
    { echo "# osd_disks.conf — finestre di dimensione (byte) dei dischi OSD"
      echo "# Senza DATA_DISK_MIN/MAX qui vale il default del 01b (1.7-2.1 TB) per i nodi senza riga."
    } > "$OSD_DISKS_CONF"
  fi
  tmp="$(mktemp)"
  grep -vF "DATA_DISK_WIN[${n}]=" "$OSD_DISKS_CONF" > "$tmp" || true
  echo "DATA_DISK_WIN[${n}]=\"${lo} ${hi}\"   # $(date '+%F') aggiungi_nodo.sh: $(tb "$lo")-$(tb "$hi") TB" >> "$tmp"
  cat "$tmp" > "$OSD_DISKS_CONF"; rm -f "$tmp"
}

fase_dischi() {
  local n f g t b c lo hi bad=0 dir="$LOG_DIR/dischi"
  mkdir -p "$dir"
  NUOVI_OSD=()
  for n in "${NOMI[@]}"; do
    f="$dir/$n"
    if ! ssh_node "$(mgmt_ip "$n")" python3 - <<<"$TOPO_DISK_SCAN_PY" > "$f" 2>/dev/null || [ ! -s "$f" ]; then
      fallita "${n}: analisi dei dischi non riuscita (python3 sul nodo?)"
    fi
    echo "  ${n}:"
    awk -F'|' '{printf "      %-10s %9.2f TB  %-5s %-26.26s %s\n", $1, $2/1e12, $3, $4, $5}' "$f"
    if grep -q '|dati$' "$f" && [ "$ZAP_OSD" = 0 ]; then
      log_warn "  ${n}: dischi con partizioni o dati: NON li uso (--zap-osd per riusarli: li CANCELLA)"
    fi
    g="$(topo_pick_osd_group "$f" "$ZAP_OSD")"
    if [ -z "$g" ]; then
      if [ "$RUOLO" = storage ]; then
        log_fail "${n}: nessun disco dati libero. Un nodo ceph serve ad aggiungere spazio: senza dischi non ha senso"; bad=1
      else
        conf_no_osd "$n" 1
        log_ok "${n}: solo il disco di sistema -> ${RUOLO_TXT} SENZA OSD (topo_no_osd in ${CONF##*/})"
      fi
      continue
    fi
    IFS='|' read -r t b c <<<"$g"
    lo="$(awk -v b="$b" 'BEGIN{printf "%.0f", b*0.95}')"
    hi="$(awk -v b="$b" 'BEGIN{printf "%.0f", b*1.05}')"
    conf_no_osd "$n" 0
    osd_win_set "$n" "$lo" "$hi"
    NUOVI_OSD+=("$n")
    log_ok "${n}: ${c} disco/hi ${t} da $(tb "$b") TB liberi -> ${RUOLO_TXT} CON OSD (finestra in ${OSD_DISKS_CONF##*/})"
    [ "$(awk -F'|' '$5=="libero"' "$f" | wc -l)" -gt "$c" ] && \
      log_warn "  ${n}: altri dischi liberi di tipo/taglia diversa restano inutilizzati (un pool non mischia i tipi)"
  done
  [ "$bad" = 0 ] || fallita "nodi ceph senza dischi dati"
  # shellcheck source=lib_topology.sh
  source "$DIR/lib_topology.sh"
  topo_validate >/dev/null || { topo_validate; fallita "topologia non valida dopo l'analisi dei dischi"; }
  [ "${#NUOVI_OSD[@]}" -gt 0 ] && log_info "OSD previsti su: ${NUOVI_OSD[*]}"
  return 0
}

fase_preparazione() {
  local n
  for n in "${NOMI[@]}"; do
    run_logged preparazione bash "$DIR/01_prepare_nodes_3NODE.sh" --node "$n" || fallita "01 --node ${n}"
  done
}

fase_inventory() {
  local n
  run_logged inventory bash "$DIR/01_prepare_nodes_3NODE.sh" --inventory-only || fallita "01 --inventory-only"
  if [ "$RUOLO" = storage ]; then
    for n in "${NOMI[@]}"; do
      ssh_dep "grep -qE '^${n}[[:space:]]' ${INVENTORY}" </dev/null && fallita "${n} (nodo ceph) e' finito nell'inventory Kolla"
    done
    log_ok "chiave di ${DEPLOY_NODE} su ${NUOVI}; nodi ceph fuori dall'inventory Kolla (come previsto)"
    return 0
  fi
  for n in "${NOMI[@]}"; do
    ssh_dep "grep -qE '^${n}[[:space:]]' ${INVENTORY}" </dev/null || fallita "${n} assente da ${INVENTORY} dopo la rigenerazione"
  done
  log_ok "${NUOVI} nell'inventory Kolla"
}

fase_bootstrap() {
  local n
  [ "$RUOLO" = storage ] && { log_info "nodi ceph: nessun servizio Kolla, niente bootstrap-servers"; return 0; }
  run_logged bootstrap bash "$DIR/02_deploy_openstack_3NODE.sh" --config-only || fallita "02 --config-only"
  # i nodi nuovi non devono avere gia' daemon Ceph: bootstrap-servers riavvia Docker
  for n in "${NOMI[@]}"; do
    if ssh_node "$(mgmt_ip "$n")" "systemctl list-units 'ceph-*' --no-legend 2>/dev/null | grep -q ." </dev/null; then
      fallita "${n} ha gia' unit Ceph: bootstrap-servers riavvierebbe Docker sotto Ceph. Usa riavvia-docker-ceph o il 02 completo"
    fi
  done
  kolla_logged bootstrap bootstrap-servers --limit "$NUOVI" || fallita "bootstrap-servers --limit ${NUOVI}"
  log_ok "bootstrap-servers su ${NUOVI}"
}

fase_ceph() {
  local h; h="$(ssh_dep "ceph health 2>/dev/null" </dev/null || true)"
  case "$h" in
    HEALTH_OK*|HEALTH_WARN*) log_info "Ceph prima dell'aggiunta: ${h}" ;;
    *) fallita "Ceph non sano o non raggiungibile ('${h}'): non aggiungo host a un cluster in errore" ;;
  esac
  # OSD nuovi in arrivo? (dalla topologia: i nodi nuovi senza topo_no_osd)
  local n con_osd=()
  for n in "${NOMI[@]}"; do topo_has_osd "$n" && con_osd+=("$n"); done
  if [ "${#con_osd[@]}" -gt 0 ]; then
    # Ribilanciamento controllato: senza norebalance ogni OSD che sale fa ripartire lo spostamento
    # dei dati (N dischi = N ondate). Con il flag i PG si rimappano ma i dati si muovono una
    # volta sola, a fine fase. mClock high_client_ops: il backfill cede banda all'I/O delle VM.
    log_info "OSD in arrivo su ${con_osd[*]}: ribilanciamento controllato"
    ssh_dep "ceph osd set norebalance" </dev/null >/dev/null 2>&1 && NOREBAL=1 \
      || fallita "impossibile impostare il flag norebalance"
    ssh_dep "ceph config set osd osd_mclock_profile high_client_ops" </dev/null >/dev/null 2>&1 \
      && log_ok "norebalance + mClock high_client_ops" \
      || log_warn "osd_mclock_profile non impostato (Ceph senza mClock?): proseguo"
  else
    log_info "nessun OSD nuovo (${NUOVI} senza dischi dati): Ceph aggiunge solo l'host, niente ribilanciamento"
  fi
  run_logged ceph bash "$DIR/01b_setup_ceph_3NODE.sh" "${OSD_ARGS[@]}" || fallita "01b (aggiunta host/OSD/MON)"
  if [ "$NOREBAL" = 1 ]; then
    ssh_dep "ceph osd unset norebalance" </dev/null >/dev/null 2>&1 && NOREBAL=0 \
      || fallita "flag norebalance non tolto: ceph osd unset norebalance"
    log_ok "norebalance tolto: Ceph sposta ora i dati sui nuovi OSD (in background, ore se i dischi sono pieni)"
    log_info "  Avanzamento: ceph -s. A spostamento finito:  sudo bash $0 --fine-ribilanciamento"
  fi
}

# Galera: tutti i control Synced con cluster_size = numero dei control
galera_ok() {
  local n out bad=0 pw
  pw="$(ssh_dep "awk '/^database_password:/{print \$2}' /etc/kolla/passwords.yml" </dev/null 2>/dev/null)"
  for n in "${CONTROL_NODES[@]}"; do
    out="$(ssh_node "$(mgmt_ip "$n")" "docker exec mariadb mariadb -uroot -p'${pw}' -N -e \"SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_size','wsrep_local_state_comment')\"" </dev/null 2>/dev/null | awk '{printf "%s=%s ", $1, $2}')"
    if grep -q "wsrep_cluster_size=${#CONTROL_NODES[@]} " <<<"$out" && grep -q "wsrep_local_state_comment=Synced " <<<"$out"; then
      log_ok "Galera ${n}: ${out}"
    else
      log_fail "Galera ${n}: ${out:-nessuna risposta} (attesi ${#CONTROL_NODES[@]} membri, Synced)"; bad=1
    fi
  done
  return "$bad"
}
rabbit_ok() {
  local n
  n="$(ssh_node "$(mgmt_ip "${CONTROL_NODES[0]}")" "docker exec rabbitmq rabbitmqctl cluster_status --formatter json" </dev/null 2>/dev/null \
       | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("running_nodes",[])))' 2>/dev/null)"
  if [ "${n:-0}" -eq "${#CONTROL_NODES[@]}" ]; then log_ok "RabbitMQ: ${n} nodi in esecuzione"; return 0; fi
  log_fail "RabbitMQ: ${n:-0} nodi in esecuzione, attesi ${#CONTROL_NODES[@]}"; return 1
}

fase_deploy() {
  [ "$RUOLO" = storage ] && { log_info "nodi ceph: nessun servizio Kolla da installare"; return 0; }
  topo_ensure_ovs_hostname || fallita "globals.yml senza openvswitch_hostname (chassis OVN col nome corto)"
  kolla_logged deploy prechecks --limit "$NUOVI" || fallita "kolla-ansible prechecks --limit ${NUOVI}"
  kolla_logged deploy pull --limit "$NUOVI"      || fallita "kolla-ansible pull --limit ${NUOVI} (egress verso il registry?)"
  if [ "$RUOLO" = control ]; then
    # Nuovi membri di Galera/RabbitMQ/OVN DB e nuova lista backend di HAProxy su TUTTI i control:
    # la documentazione Kolla vieta --limit nel deploy quando si aggiungono controller.
    kolla_logged deploy deploy || fallita "kolla-ansible deploy (cluster intero)"
    galera_ok  || fallita "Galera non ha tutti i ${#CONTROL_NODES[@]} membri Synced (07_ripartenza_cluster.sh --verifica)"
    rabbit_ok  || fallita "RabbitMQ senza tutti i membri (vedi 02: deploy --tags common,haproxy,rabbitmq)"
  else
    kolla_logged deploy deploy --limit "$NUOVI" || fallita "kolla-ansible deploy --limit ${NUOVI}"
  fi
  log_ok "kolla-ansible deploy"
  if [ "$RUOLO" = compute ]; then
    if ssh_dep "docker exec nova_api nova-manage cell_v2 discover_hosts --by-service" </dev/null 2>&1 | tee -a "$LOG_DIR/deploy.log"; then
      log_ok "nova-manage cell_v2 discover_hosts"
    else
      log_warn "discover_hosts non riuscito: Kolla lo fa anche da solo, controlla 'openstack hypervisor list'"
    fi
  fi
}

fase_verifica() {
  local bad=0 out n_osd n
  for n in "${NOMI[@]}"; do
    if ssh_dep "ceph orch host ls 2>/dev/null | awk 'NR>1{print \$1}' | grep -qx ${n}" </dev/null; then
      log_ok "Ceph: ${n} nell'orchestratore"
    else log_fail "Ceph: ${n} non e' tra gli host di cephadm"; bad=1; fi
    n_osd="$(ssh_dep "ceph osd ls-tree ${n} 2>/dev/null | wc -l" </dev/null || echo 0)"
    if ! topo_has_osd "$n"; then
      log_ok "Ceph: ${n} senza OSD (solo disco di sistema), come previsto"
    elif [ "${n_osd:-0}" -gt 0 ]; then log_ok "Ceph: ${n_osd} OSD su ${n}"
    else log_fail "Ceph: nessun OSD su ${n} (dischi? vedi 01b --discover-disks)"; bad=1; fi
  done
  log_info "Ceph: $(ssh_dep "ceph health 2>/dev/null" </dev/null || echo '?') (un rebalance in corso e' normale)"

  if [ "$RUOLO" = control ]; then
    out="$(ssh_dep "ceph quorum_status -f json 2>/dev/null" </dev/null | python3 -c 'import json,sys; print(" ".join(json.load(sys.stdin).get("quorum_names",[])))' 2>/dev/null)"
    for n in "${NOMI[@]}"; do
      if grep -qw "$n" <<<"$out"; then log_ok "Ceph: MON ${n} in quorum (${out})"
      else log_fail "Ceph: MON ${n} non in quorum (quorum: ${out:-?})"; bad=1; fi
    done
    galera_ok || bad=1
    rabbit_ok || bad=1
  fi

  if [ "$RUOLO" = compute ]; then
    if ! ssh_dep "test -f ${OPENRC}" </dev/null; then
      log_warn "${OPENRC} assente (03 non ancora eseguito?): salto la verifica Nova/OVN"
    else
      for n in "${NOMI[@]}"; do
        out="$(osc "openstack compute service list --service nova-compute --host ${n} -f value -c State" 2>/dev/null)"
        if [ "$out" = up ]; then log_ok "Nova: nova-compute su ${n} up"
        else log_fail "Nova: nova-compute su ${n} '${out:-assente}'"; bad=1; fi
        out="$(osc "openstack network agent list --host ${n} -f value -c Alive" 2>/dev/null)"
        if grep -qE 'True|:-\)' <<<"$out"; then log_ok "Neutron/OVN: agent su ${n} vivi"
        else log_fail "Neutron/OVN: nessun agent vivo su ${n} (chassis col nome corto?)"; bad=1; fi
      done
    fi
  fi
  [ "$bad" = 0 ] || fallita "verifiche non superate"
}

for ((i=DA_I; i<=FINO_I; i++)); do
  FASE_CORRENTE="${FASI[$i]}"
  log_step "Fase ${FASE_CORRENTE} ($((i+1))/${#FASI[@]})"
  "fase_${FASE_CORRENTE}"
done

# ----------------------------------------------------------------------------
# Riepilogo e passi successivi
# ----------------------------------------------------------------------------
echo ""
log_step "Fatto: ${NUOVI} aggiunti come ${RUOLO_TXT} — fasi ${FASI[$DA_I]} -> ${FASI[$FINO_I]}"
topo_summary
if [ "$FINO_I" -ge "$(fase_idx deploy)" ] && ssh_dep "grep -Eq '^enable_masakari: *\"yes\"' /etc/kolla/globals.yml" </dev/null 2>/dev/null; then
  case "$RUOLO" in
    compute) log_warn "Masakari attivo: ${NUOVI} non ancora protetti. Rilancia:  sudo LAB_MODE=${LAB_MODE:-0} bash 04_masakari.sh" ;;
    control) log_warn "Masakari attivo: il cluster Pacemaker va riallineato ai nuovi control. Rilancia:  sudo LAB_MODE=${LAB_MODE:-0} bash 04_masakari.sh" ;;
  esac
fi
exit 0
