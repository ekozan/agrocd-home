#!/usr/bin/env bash
# =============================================================================
# ufw-k3s-node.sh — Pare-feu hôte (UFW) d'un nœud k3s
# =============================================================================
#
# Ferme tous les ports du nœud par défaut, puis rouvre uniquement :
#   - SSH et API Kubernetes (6443) depuis les réseaux d'administration ;
#   - les flux inter-nœuds k3s (etcd, kubelet, flannel, metrics, miroir
#     de registre intégré 5001) ;
#   - BGP (179/tcp) et BFD (3784-3785/udp) depuis le pare-feu OPNsense seul ;
#   - memberlist MetalLB (7946) entre nœuds ;
#   - le trafic pods / services (CIDR k3s) en entrée et en transit (route).
#
# Ce qui est exposé via MetalLB (Traefik 80/443, LiveKit 7881/7882) arrive
# sur une IP de LoadBalancer, est DNATé par kube-proxy vers un pod, et passe
# donc par la chaîne FORWARD (autorisée vers le CIDR pods) : l'exposition des
# services reste pilotée par le cluster (Services + NetworkPolicies), pas par
# UFW. Les NodePorts ne sont pas filtrés par UFW pour la même raison : ils
# sont neutralisés par kube-proxy (nodeport-addresses) et interdits par la
# ValidatingAdmissionPolicy init/05-deny-nodeports.yaml (docs/hardening.md).
#
# Par défaut le script est en DRY-RUN : il affiche les commandes ufw sans
# rien modifier. Avec --apply, il active UFW puis programme une DÉSACTIVATION
# AUTOMATIQUE après --rollback secondes, annulée seulement si l'on confirme
# que SSH et le cluster fonctionnent encore (garde-fou anti-verrouillage).
#
# Exemples :
#   sudo ./ufw-k3s-node.sh                                    # aperçu
#   sudo ./ufw-k3s-node.sh --nodes 10.10.0.130,10.10.0.131 --apply
#   sudo ./ufw-k3s-node.sh --apply --reset --rollback 600
# =============================================================================

set -euo pipefail

# ------------------------------------------------------------------ défauts --
# ⚠️ À VÉRIFIER — reprises de docs/bootstrap.md
NODES="10.10.0.130,10.10.0.131"                  # IP de TOUS les nœuds du cluster
FIREWALL="10.10.0.1"                             # pair BGP/BFD (OPNsense)
ADMIN_NETS="10.10.0.0/16,10.5.0.0/16,100.64.0.0/10" # LAN + pairs NetBird
POD_CIDRS="10.42.0.0/16,2001:cafe:42:0::/56"
SVC_CIDRS="10.43.0.0/16,2001:cafe:42:1::/112"
SSH_PORT=22
WIREGUARD_FLANNEL=0      # 1 si flannel-backend=wireguard-native (51820-51821/udp)
APPLY=0
RESET=0
ROLLBACK=300

# ------------------------------------------------------------------ helpers --
info() { printf '[i] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
err()  { printf '[✗] %s\n' "$*" >&2; }

usage() {
  sed -n '2,/^# =====/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  cat <<EOF
Options :
  --apply              Applique réellement les règles (sinon dry-run)
  --reset              Supprime toutes les règles UFW existantes avant
  --nodes LISTE        IP des nœuds, séparées par des virgules (défaut : $NODES)
  --firewall IP        Pair BGP/BFD (défaut : $FIREWALL)
  --admin-nets LISTE   Réseaux autorisés en SSH / 6443 (défaut : $ADMIN_NETS)
  --ssh-port N         Port SSH (défaut : $SSH_PORT)
  --wireguard          flannel utilise wireguard-native au lieu de VXLAN
  --rollback SEC       Délai avant désactivation auto si non confirmé (défaut : $ROLLBACK)
  -h, --help           Cette aide
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply)       APPLY=1 ;;
    --reset)       RESET=1 ;;
    --nodes)       NODES="${2:?}"; shift ;;
    --firewall)    FIREWALL="${2:?}"; shift ;;
    --admin-nets)  ADMIN_NETS="${2:?}"; shift ;;
    --ssh-port)    SSH_PORT="${2:?}"; shift ;;
    --wireguard)   WIREGUARD_FLANNEL=1 ;;
    --rollback)    ROLLBACK="${2:?}"; shift ;;
    -h|--help)     usage; exit 0 ;;
    *) err "Option inconnue : $1"; usage; exit 1 ;;
  esac
  shift
done

if [[ $EUID -ne 0 ]]; then err "À lancer en root (sudo)."; exit 1; fi
if ! command -v ufw >/dev/null; then
  err "ufw absent : apt-get install -y ufw"; exit 1
fi

split() { tr ',' ' ' <<<"$1"; }

ufw_() {
  if [[ $APPLY -eq 1 ]]; then ufw "$@" >/dev/null; else printf '  ufw %s\n' "$*"; fi
}

# Le nœud courant doit figurer dans --nodes, sinon les règles inter-nœuds
# sont probablement fausses.
LOCAL_IPS=$(hostname -I 2>/dev/null || true)
match=0
for n in $(split "$NODES"); do
  grep -qw -- "$n" <<<"$LOCAL_IPS" && match=1
done
[[ $match -eq 1 ]] || warn "Aucune IP locale ($LOCAL_IPS) ne figure dans --nodes ($NODES)."

# ------------------------------------------------------------------- règles --
[[ $APPLY -eq 1 ]] || info "DRY-RUN — commandes qui seraient exécutées :"

if [[ $RESET -eq 1 ]]; then ufw_ --force reset; fi

ufw_ default deny incoming
ufw_ default allow outgoing
ufw_ default deny routed

# Administration : SSH + API Kubernetes
for net in $(split "$ADMIN_NETS"); do
  ufw_ allow proto tcp from "$net" to any port "$SSH_PORT" comment "ssh admin"
  ufw_ allow proto tcp from "$net" to any port 6443 comment "k8s api admin"
done

# Inter-nœuds k3s
for n in $(split "$NODES"); do
  ufw_ allow proto tcp from "$n" to any port 6443      comment "k8s api nodes"
  ufw_ allow proto tcp from "$n" to any port 2379:2380 comment "etcd"
  ufw_ allow proto tcp from "$n" to any port 10250     comment "kubelet"
  ufw_ allow proto tcp from "$n" to any port 5001      comment "k3s embedded registry p2p"
  if [[ $WIREGUARD_FLANNEL -eq 1 ]]; then
    ufw_ allow proto udp from "$n" to any port 51820:51821 comment "flannel wireguard"
  else
    ufw_ allow proto udp from "$n" to any port 8472    comment "flannel vxlan"
  fi
  ufw_ allow proto tcp from "$n" to any port 7946      comment "metallb memberlist"
  ufw_ allow proto udp from "$n" to any port 7946      comment "metallb memberlist"
done

# MetalLB ↔ OPNsense
ufw_ allow proto tcp from "$FIREWALL" to any port 179       comment "bgp"
ufw_ allow proto udp from "$FIREWALL" to any port 3784:3785 comment "bfd"

# Réseau des pods et services : accès au nœud (kubelet, metrics, DNS hostNetwork)
# et transit (trafic LoadBalancer / NodePort DNATé vers les pods).
for c in $(split "$POD_CIDRS") $(split "$SVC_CIDRS"); do
  ufw_ allow from "$c" comment "k3s cidr"
  ufw_ route allow from "$c" comment "k3s cidr"
  ufw_ route allow to "$c" comment "k3s cidr"
done

# ---------------------------------------------------------------- activation --
if [[ $APPLY -eq 0 ]]; then
  info "Rien n'a été modifié. Relancer avec --apply."
  exit 0
fi

ufw --force enable >/dev/null
ufw status numbered

# Garde-fou : désactivation automatique sans confirmation.
nohup bash -c "sleep $ROLLBACK; ufw --force disable" >/dev/null 2>&1 &
GUARD=$!
warn "UFW activé. Désactivation AUTOMATIQUE dans ${ROLLBACK}s (PID $GUARD)."
warn "Depuis une AUTRE session, vérifier : ssh vers ce nœud, kubectl get nodes,"
warn "accès HTTPS à un service, et 'show bgp summary' dans un speaker MetalLB."

ans=""
if [[ -r /dev/tty ]]; then
  read -r -t "$ROLLBACK" -p "Tout fonctionne ? Conserver les règles [o/N] " ans </dev/tty || true
fi
if [[ "$ans" =~ ^([oOyY]|oui|yes)$ ]]; then
  kill "$GUARD" 2>/dev/null || true
  info "Règles conservées. UFW reste actif."
else
  warn "Non confirmé : UFW sera désactivé par le garde-fou (ou maintenant)."
  kill "$GUARD" 2>/dev/null || true
  ufw --force disable >/dev/null
fi
