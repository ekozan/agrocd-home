#!/usr/bin/env bash
# =============================================================================
# k3s-join.sh — Ajout interactif d'un nœud (agent ou master) au cluster k3s
# =============================================================================
#
# Usage (sur le NOUVEAU nœud, Ubuntu) :
#   curl -fsSLo k3s-join.sh https://raw.githubusercontent.com/ekozan/agrocd-home/main/scripts/k3s-join.sh
#   sudo bash k3s-join.sh
# (Ctrl+C fonctionne ; à chaque question, « q » quitte.)
# Fonctionne aussi en `curl … | sudo bash`, mais Ctrl+C peut alors être
# bloqué par sudo (use_pty) : taper « q » pour quitter.
#
# Le script demande :
#   1. le token du cluster (sudo cat /var/lib/rancher/k3s/server/token sur un master)
#   2. l'IPv4 et l'IPv6 du nœud (choix parmi les adresses de la machine)
#   3. le rôle : agent (worker) ou master (control-plane + etcd)
#   4. le master à contacter et la version k3s (détectée sur le master)
# puis, après un récapitulatif et une confirmation :
#   - paquets Longhorn (open-iscsi, nfs-common) ;
#   - limites inotify (/etc/sysctl.d/99-k3s.conf) ;
#   - /etc/rancher/k3s/config.yaml et registries.yaml (cache Zot du NAS) ;
#   - installation de k3s (get.k3s.io) à la même version que le cluster.
#
# Rien n'est modifié avant la confirmation finale.
# =============================================================================

set -euo pipefail

# ------------------------------------------------------------ paramètres --
MASTERS=("10.5.0.80:kube1" "10.5.0.158:kube3" "10.5.0.82:kube4")
DEFAULT_K3S_VERSION="v1.31.14+k3s1"
ZOT_URL="http://10.10.0.245:5000"
ZOT_REGISTRIES=(docker.io quay.io ghcr.io registry.k8s.io)
CLUSTER_CIDR="10.42.0.0/16,2001:cafe:42:0::/56"
SERVICE_CIDR="10.43.0.0/16,2001:cafe:42:1::/112"
K3S_DIR=/etc/rancher/k3s

# ---------------------------------------------------------------- affichage --
if [[ -t 2 ]]; then
  B=$'\e[1m'; R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; N=$'\e[0m'
else B=""; R=""; G=""; Y=""; C=""; N=""; fi
info()  { printf '%s[i]%s %s\n' "$C" "$N" "$*" >&2; }
ok()    { printf '%s[✓]%s %s\n' "$G" "$N" "$*" >&2; }
warn()  { printf '%s[!]%s %s\n' "$Y" "$N" "$*" >&2; }
die()   { printf '%s[✗]%s %s\n' "$R" "$N" "$*" >&2; exit 1; }
title() { printf '\n%s== %s ==%s\n' "$B" "$*" "$N" >&2; }

# Les questions lisent le terminal : stdin peut être occupé par `curl | bash`.
[[ -r /dev/tty ]] || die "Pas de terminal interactif (/dev/tty)."
# Ctrl+C / arrêt : quitter proprement (et rétablir l'écho après une saisie masquée).
trap 'stty echo </dev/tty 2>/dev/null; printf "\n" >&2; die "Interrompu (rien n’est modifié avant la confirmation finale)."' INT TERM QUIT
# « q » : les questions tournent dans des sous-shells $(…), on signale donc le
# script principal ($$) qui sort proprement.
trap 'info "Abandon, rien n’a été modifié."; exit 0' USR1
quit_if_q() { if [[ "$1" == q || "$1" == Q ]]; then kill -USR1 $$; sleep 1; exit 0; fi; return 0; }
ask() {            # ask "question" [défaut] → réponse sur stdout
  local q="$1" def="${2:-}" a
  if [[ -n "$def" ]]; then q+=" [${def}]"; fi
  read -r -p "${B}?${N} ${q} (q = quitter) : " a </dev/tty || true
  quit_if_q "$a"
  printf '%s' "${a:-$def}"
}
ask_secret() {
  local a
  read -r -s -p "${B}?${N} $1 (q = quitter) : " a </dev/tty || true
  printf '\n' >&2
  quit_if_q "$a"
  printf '%s' "$a"
}
confirm() {
  local a
  read -r -p "${B}?${N} $1 [o/N] (q = quitter) : " a </dev/tty || true
  quit_if_q "$a"
  [[ "$a" =~ ^([oOyY]|oui|yes)$ ]]
}
choose() {         # choose "titre" option1 option2 … → option choisie
  local t="$1"; shift
  local opts=("$@") i a
  printf '%s%s%s\n' "$B" "$t" "$N" >&2
  for i in "${!opts[@]}"; do printf '  %d) %s\n' "$((i+1))" "${opts[$i]}" >&2; done
  while true; do
    a=$(ask "Choix (1-${#opts[@]})" "1")
    if [[ "$a" =~ ^[0-9]+$ ]] && (( a >= 1 && a <= ${#opts[@]} )); then
      printf '%s' "${opts[$((a-1))]}"; return
    fi
    warn "Choix invalide."
  done
}

# ---------------------------------------------------------------- préalables --
[[ $EUID -eq 0 ]] || die "À lancer en root : curl … | sudo bash"
command -v curl >/dev/null || die "curl absent : apt-get install -y curl"
command -v ip   >/dev/null || die "iproute2 absent."

if [[ -e /usr/local/bin/k3s || -d /var/lib/rancher/k3s ]]; then
  warn "k3s semble déjà installé sur cette machine (/usr/local/bin/k3s ou /var/lib/rancher/k3s)."
  warn "Pour repartir de zéro : /usr/local/bin/k3s-uninstall.sh (ou k3s-agent-uninstall.sh)"
  warn "puis rm -rf /etc/rancher /var/lib/rancher, et relancer ce script."
  confirm "Continuer quand même (déconseillé) ?" || exit 1
fi

title "Ajout d'un nœud au cluster k3s"
info "Machine : $(hostname) — $(. /etc/os-release && echo "$PRETTY_NAME")"

NODE_NAME=$(ask "Nom du nœud (doit être unique dans le cluster)" "$(hostname)")
[[ "$NODE_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "Nom invalide (minuscules, chiffres, tirets)."

# -------------------------------------------------------------------- token --
title "1. Token du cluster"
info "Sur un master : sudo cat /var/lib/rancher/k3s/server/token"
TOKEN=$(ask_secret "Colle le token (masqué)")
TOKEN="${TOKEN//[[:space:]]/}"
[[ -n "$TOKEN" ]] || die "Token vide."
[[ "$TOKEN" == K10* ]] || warn "Le token ne commence pas par K10 : vérifie qu'il est complet."
ok "Token reçu (${#TOKEN} caractères)."

# ---------------------------------------------------------------------- IPv4 --
title "2. Adresses du nœud"
mapfile -t V4 < <(ip -o -4 addr show scope global | awk '{split($4,a,"/"); print a[1]" ("$2")"}')
V4+=("Autre (saisie manuelle)")
pick=$(choose "IPv4 du nœud (utilisée par k3s, etcd, flannel) :" "${V4[@]}")
if [[ "$pick" == Autre* ]]; then NODE_IP4=$(ask "IPv4"); else NODE_IP4="${pick%% *}"; fi
[[ "$NODE_IP4" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "IPv4 invalide : $NODE_IP4"

# IPv6 : adresses globales hors adresses temporaires (privacy) et dépréciées.
mapfile -t V6 < <(ip -o -6 addr show scope global | grep -vE 'temporary|deprecated' \
                  | awk '{split($4,a,"/"); print a[1]" ("$2")"}')
V6+=("Autre (saisie manuelle)" "Aucune (IPv4 seule — déconseillé, cluster en double pile)")
pick=$(choose "IPv6 du nœud (préférer l'adresse fixe, ex. …::85) :" "${V6[@]}")
case "$pick" in
  Aucune*) NODE_IP6="" ;;
  Autre*)  NODE_IP6=$(ask "IPv6") ;;
  *)       NODE_IP6="${pick%% *}" ;;
esac
if [[ -n "$NODE_IP6" && ! "$NODE_IP6" =~ : ]]; then die "IPv6 invalide : $NODE_IP6"; fi
NODE_IPS="$NODE_IP4${NODE_IP6:+,$NODE_IP6}"
ok "node-ip : $NODE_IPS"

# ---------------------------------------------------------------------- rôle --
title "3. Rôle"
info "Le cluster a 3 masters : etcd tolère déjà la perte d'un nœud. Un 4e master"
info "n'apporte rien (il faut toujours 3 masters sur 4 en vie) : choisir agent"
info "sauf pour remplacer un master ou passer à 5."
pick=$(choose "Rôle du nœud :" "agent (worker)" "master (control-plane + etcd)")
if [[ "$pick" == agent* ]]; then ROLE=agent; UNIT=k3s-agent; else ROLE=server; UNIT=k3s; fi
ok "Rôle : $ROLE"

# ------------------------------------------------------------ master + version --
title "4. Master à contacter"
OPTS=()
for m in "${MASTERS[@]}"; do OPTS+=("${m%%:*} (${m#*:})"); done
OPTS+=("Autre (saisie manuelle)")
pick=$(choose "Master pour l'enregistrement initial :" "${OPTS[@]}")
if [[ "$pick" == Autre* ]]; then MASTER_IP=$(ask "IP du master"); else MASTER_IP="${pick%% *}"; fi
SERVER_URL="https://${MASTER_IP}:6443"

if [[ "$(curl -sk -m 5 "$SERVER_URL/ping" || true)" == "pong" ]]; then
  ok "Master joignable : $SERVER_URL"
else
  warn "Pas de réponse de $SERVER_URL/ping (pare-feu ? IP ?)."
  confirm "Continuer quand même ?" || exit 1
fi

# Version du cluster : /version est lisible sans authentification par défaut.
DETECTED=$(curl -sk -m 5 "$SERVER_URL/version" | sed -n 's/.*"gitVersion": *"\([^"]*\)".*/\1/p' || true)
K3S_VERSION=$(ask "Version k3s (identique au cluster)" "${DETECTED:-$DEFAULT_K3S_VERSION}")
[[ "$K3S_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]] || die "Version invalide : $K3S_VERSION"

# ---------------------------------------------------------------- cache Zot --
USE_ZOT=1
if curl -fsS -m 5 "$ZOT_URL/v2/" >/dev/null 2>&1; then
  ok "Cache d'images Zot joignable : $ZOT_URL"
else
  warn "Cache Zot injoignable ($ZOT_URL)."
  confirm "Le configurer quand même (containerd retombera sur les registres d'origine) ?" || USE_ZOT=0
fi

# ---------------------------------------------------------------- fichiers --
CONFIG="# Généré par scripts/k3s-join.sh (agrocd-home) le $(date -Iseconds)
server: ${SERVER_URL}
token: ${TOKEN}
node-name: ${NODE_NAME}
node-ip: ${NODE_IPS}
kube-proxy-arg:
  - \"nodeport-addresses=127.0.0.1/32,::1/128\""
if [[ $ROLE == server ]]; then
  CONFIG+="
write-kubeconfig-mode: \"0600\"
disable:
  - traefik
  - servicelb
cluster-cidr: ${CLUSTER_CIDR}
service-cidr: ${SERVICE_CIDR}
embedded-registry: true"
fi

REGISTRIES="# Généré par scripts/k3s-join.sh (agrocd-home)
# Ordre : autres nœuds (Spegel) → cache Zot → registre d'origine.
mirrors:"
for r in "${ZOT_REGISTRIES[@]}"; do
  REGISTRIES+=$'\n'"  ${r}:"
  if [[ $USE_ZOT -eq 1 ]]; then
    REGISTRIES+=$'\n'"    endpoint: [\"${ZOT_URL}\"]"
    REGISTRIES+=$'\n'"    rewrite:"
    REGISTRIES+=$'\n'"      \"^(.*)\$\": \"${r}/\$1\""
  fi
done

# -------------------------------------------------------------- récapitulatif --
title "Récapitulatif"
cat >&2 <<EOF
  Nœud        : ${NODE_NAME}
  Rôle        : ${ROLE}
  node-ip     : ${NODE_IPS}
  Master      : ${SERVER_URL}
  Version k3s : ${K3S_VERSION}
  Token       : ${TOKEN:0:12}…(masqué)
  Cache Zot   : $([[ $USE_ZOT -eq 1 ]] && echo "$ZOT_URL" || echo "non")

  Actions :
    - apt-get install open-iscsi nfs-common ; iscsid activé
    - /etc/sysctl.d/99-k3s.conf (inotify) appliqué à chaud
    - ${K3S_DIR}/config.yaml et registries.yaml (600)
    - installation k3s ${K3S_VERSION} (${ROLE}) via get.k3s.io
EOF
printf '\n--- %s/config.yaml (token masqué) ---\n%s\n' "$K3S_DIR" "${CONFIG//"$TOKEN"/<token>}" >&2
confirm "Lancer l'installation ?" || { info "Annulé, rien n'a été modifié."; exit 0; }

# ------------------------------------------------------------- installation --
title "Paquets"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq open-iscsi nfs-common >/dev/null
systemctl enable --now iscsid >/dev/null 2>&1 || warn "iscsid non démarré."
ok "open-iscsi, nfs-common"

title "inotify"
cat > /etc/sysctl.d/99-k3s.conf <<'EOF'
# Évite « Failed to allocate directory watch: Too many open files ».
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 1048576
fs.inotify.max_queued_events = 16384
EOF
sysctl -q -p /etc/sysctl.d/99-k3s.conf
ok "inotify : instances=$(sysctl -n fs.inotify.max_user_instances) watches=$(sysctl -n fs.inotify.max_user_watches)"

title "Configuration k3s"
install -d -m 755 "$K3S_DIR"
for f in config.yaml registries.yaml; do
  if [[ -f "$K3S_DIR/$f" ]]; then
    cp -a "$K3S_DIR/$f" "$K3S_DIR/$f.bak.$(date +%s)"
    warn "$K3S_DIR/$f existant sauvegardé (.bak.*)."
  fi
done
( umask 077; printf '%s\n' "$CONFIG" > "$K3S_DIR/config.yaml"; printf '%s\n' "$REGISTRIES" > "$K3S_DIR/registries.yaml" )
chmod 600 "$K3S_DIR/config.yaml" "$K3S_DIR/registries.yaml"
ok "$K3S_DIR/config.yaml, registries.yaml"

title "Installation de k3s ${K3S_VERSION} (${ROLE})"
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="$K3S_VERSION" INSTALL_K3S_EXEC="$ROLE" sh -s -

title "Vérification"
for _ in $(seq 1 30); do
  systemctl is-active --quiet "$UNIT" && break
  sleep 2
done
if systemctl is-active --quiet "$UNIT"; then
  ok "Service $UNIT actif."
else
  warn "Service $UNIT inactif : journalctl -u $UNIT -n 50 --no-pager"
fi
if [[ $ROLE == server ]]; then
  for _ in $(seq 1 30); do
    k3s kubectl get node "$NODE_NAME" >/dev/null 2>&1 && break
    sleep 3
  done
  k3s kubectl get nodes -o wide || true
fi

cat >&2 <<EOF

${B}Étapes suivantes${N}
  1. Sur un master : kubectl get nodes -o wide   → ${NODE_NAME} Ready, INTERNAL-IP ${NODE_IP4}
  2. OPNsense → Routing → BGP → Neighbors : ajouter ${NODE_IP4} (AS 65002, groupe metallb, BFD)
  3. UFW : relancer scripts/ufw-k3s-node.sh sur TOUS les nœuds avec ${NODE_IP4} dans --nodes
  4. En cas de problème : journalctl -u ${UNIT} -f
EOF
