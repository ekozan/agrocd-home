#!/usr/bin/env bash
# =============================================================================
# k3s-node-tuning.sh — Réglages système d'un nœud k3s
# =============================================================================
#
# 1. inotify : corrige « Failed to allocate directory watch: Too many open
#    files » (journalctl -f, kubectl logs -f, systemd, Longhorn, controllers).
#    Chaque pod / conteneur / watcher consomme des instances inotify ; la
#    limite par utilisateur (128 par défaut) est vite atteinte par root sur un
#    nœud k3s. Écrit /etc/sysctl.d/99-k3s.conf et l'applique à chaud. Les
#    processus déjà en échec (k3s, journald…) doivent être redémarrés pour
#    réessayer leurs watches.
#
# 2. Cache d'images entre nœuds : miroir de registre intégré à k3s (Spegel).
#    Une image déjà présente sur un nœud est servie aux autres en P2P au lieu
#    d'être re-téléchargée (Docker Hub : limites de débit ; ghcr.io : pannes).
#    Écrit /etc/rancher/k3s/registries.yaml et ajoute `embedded-registry: true`
#    à /etc/rancher/k3s/config.yaml (nœuds server). Nécessite un redémarrage
#    de k3s (--restart, ou à la main), un nœud à la fois.
#    Ports requis entre nœuds : 5001/tcp (P2P) et 6443/tcp
#    (cf. scripts/ufw-k3s-node.sh).
#
#    + Cache persistant Zot sur le NAS (--cache URL, défaut ci-dessous) :
#    chaque registre reçoit l'endpoint Zot avec un préfixe
#    (`docker.io/library/nginx` → `<zot>/docker.io/library/nginx`), Zot
#    télécharge à la demande chez l'amont correspondant. Ordre de recherche
#    de containerd : autres nœuds (Spegel) → Zot → registre d'origine (secours
#    si le NAS est indisponible). Config Zot attendue : docs/bootstrap.md.
#
# Par défaut le script est en DRY-RUN : il affiche ce qu'il ferait.
#
# Exemples :
#   sudo ./k3s-node-tuning.sh                          # aperçu
#   sudo ./k3s-node-tuning.sh --apply                  # écrit, sans redémarrer k3s
#   sudo ./k3s-node-tuning.sh --apply --restart        # + redémarre k3s
#   sudo ./k3s-node-tuning.sh --apply --only inotify   # sysctl seulement
#   sudo ./k3s-node-tuning.sh --apply --no-cache       # Spegel seul, sans Zot
#   sudo ./k3s-node-tuning.sh --apply --role server    # avant l'installation de k3s
# =============================================================================

set -euo pipefail

APPLY=0
RESTART=0
FORCE=0
ROLE=""
# ⚠️ À VÉRIFIER : URL du registre Zot du NAS (port, http/https).
CACHE_URL="http://10.10.0.245:5000"
SECTIONS="inotify,registry"
MAX_USER_INSTANCES=8192    # défaut noyau : 128
MAX_USER_WATCHES=1048576   # défaut noyau : 8192 à 1048576 selon la RAM
MAX_QUEUED_EVENTS=16384    # défaut noyau : 16384 (fixé explicitement)

SYSCTL_FILE=/etc/sysctl.d/99-k3s.conf
REG_FILE=/etc/rancher/k3s/registries.yaml
CFG_FILE=/etc/rancher/k3s/config.yaml

# Registres dont les images sont partagées entre nœuds. Ceux utilisés par le
# repo et les charts ; en ajouter au besoin (puis relancer le script).
MIRRORED_REGISTRIES=(docker.io ghcr.io registry.k8s.io quay.io)

info() { printf '[i] %s\n' "$*"; }
ok()   { printf '[✓] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
err()  { printf '[✗] %s\n' "$*" >&2; }

usage() {
  sed -n '2,/^# =====/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  cat <<EOF
Options :
  --apply           Écrit les fichiers (sinon dry-run)
  --restart         Redémarre k3s (ou k3s-agent) après écriture (registry)
  --force           Remplace un registries.yaml existant (sauvegarde .bak)
  --cache URL       Endpoint du cache Zot (défaut : $CACHE_URL)
  --no-cache        Pas de cache Zot : partage P2P entre nœuds seulement
  --role R          server|agent, si k3s n'est pas encore installé
  --only LISTE      Sections : inotify,registry (défaut : les deux)
  -h, --help        Cette aide
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply)   APPLY=1 ;;
    --restart) RESTART=1 ;;
    --force)   FORCE=1 ;;
    --cache)   CACHE_URL="${2:?}"; shift ;;
    --no-cache) CACHE_URL="" ;;
    --role)    ROLE="${2:?}"; shift ;;
    --only)    SECTIONS="${2:?}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) err "Option inconnue : $1"; usage; exit 1 ;;
  esac
  shift
done

if [[ $EUID -ne 0 ]]; then err "À lancer en root (sudo)."; exit 1; fi
want() { [[ ",$SECTIONS," == *",$1,"* ]]; }

# Écrit $2 dans le fichier $1 (ou l'affiche en dry-run).
write_file() {
  local path="$1" content="$2"
  if [[ $APPLY -eq 1 ]]; then
    install -d -m 755 "$(dirname "$path")"
    printf '%s\n' "$content" > "$path"
    chmod "${3:-600}" "$path"
    ok "Écrit : $path"
  else
    printf -- '--- %s (dry-run) ---\n%s\n' "$path" "$content"
  fi
}

# ------------------------------------------------------------------ inotify --
if want inotify; then
  info "inotify actuel : instances=$(sysctl -n fs.inotify.max_user_instances)" \
       "watches=$(sysctl -n fs.inotify.max_user_watches)"
  write_file "$SYSCTL_FILE" "# Géré par scripts/k3s-node-tuning.sh (agrocd-home)
# Évite « Failed to allocate directory watch: Too many open files ».
fs.inotify.max_user_instances = $MAX_USER_INSTANCES
fs.inotify.max_user_watches = $MAX_USER_WATCHES
fs.inotify.max_queued_events = $MAX_QUEUED_EVENTS" 644
  if [[ $APPLY -eq 1 ]]; then
    sysctl -q -p "$SYSCTL_FILE"
    ok "Appliqué à chaud : instances=$(sysctl -n fs.inotify.max_user_instances)" \
       "watches=$(sysctl -n fs.inotify.max_user_watches)"
  fi
fi

# ----------------------------------------------------------------- registry --
if want registry; then
  if [[ -z "$ROLE" ]]; then
    if [[ -d /var/lib/rancher/k3s/server ]]; then ROLE=server
    elif [[ -d /var/lib/rancher/k3s/agent ]]; then ROLE=agent
    else err "k3s non détecté : préciser --role server|agent."; exit 1; fi
  fi
  case "$ROLE" in
    server) UNIT=k3s ;;
    agent)  UNIT=k3s-agent ;;
    *) err "--role : server ou agent"; exit 1 ;;
  esac
  info "Rôle : $ROLE"

  content="# Géré par scripts/k3s-node-tuning.sh (agrocd-home)
# Miroir de registre intégré (Spegel) : registres partagés entre nœuds.
# Ordre : autres nœuds (Spegel) → cache Zot du NAS (si endpoint) → registre
# d'origine. Les tags \`latest\` ne sont jamais partagés entre nœuds.
mirrors:"
  for r in "${MIRRORED_REGISTRIES[@]}"; do
    content+=$'\n'"  $r:"
    if [[ -n "$CACHE_URL" ]]; then
      content+=$'\n'"    endpoint:"
      content+=$'\n'"      - \"$CACHE_URL\""
      content+=$'\n'"    rewrite:"
      content+=$'\n'"      \"^(.*)\$\": \"$r/\$1\""
    fi
  done
  if [[ -n "$CACHE_URL" ]]; then
    if curl -fsS -m 5 "$CACHE_URL/v2/" >/dev/null 2>&1; then
      ok "Cache Zot joignable : $CACHE_URL"
    else
      warn "Cache Zot injoignable ($CACHE_URL/v2/) : containerd retombera sur les registres d'origine."
    fi
  fi

  if [[ -f "$REG_FILE" ]]; then
    if diff -q <(printf '%s\n' "$content") "$REG_FILE" >/dev/null; then
      ok "$REG_FILE déjà à jour."
      content=""
    elif [[ $FORCE -eq 0 ]]; then
      warn "$REG_FILE existe déjà et diffère (identifiants de registre privé ?)."
      warn "Fusionner à la main les entrées 'mirrors' ci-dessous, ou relancer avec --force"
      warn "(sauvegarde en $REG_FILE.bak)."
      printf '%s\n' "$content"
      content=""
    else
      [[ $APPLY -eq 1 ]] && cp -a "$REG_FILE" "$REG_FILE.bak" && info "Sauvegarde : $REG_FILE.bak"
    fi
  fi
  [[ -n "$content" ]] && write_file "$REG_FILE" "$content"

  if [[ $ROLE == server ]]; then
    if [[ -f "$CFG_FILE" ]] && grep -qE '^embedded-registry:' "$CFG_FILE"; then
      grep -qE '^embedded-registry: *true' "$CFG_FILE" \
        && ok "embedded-registry déjà activé dans $CFG_FILE." \
        || warn "embedded-registry présent mais pas à true dans $CFG_FILE : corriger à la main."
    elif [[ $APPLY -eq 1 ]]; then
      printf '\n# Miroir de registre intégré (scripts/k3s-node-tuning.sh)\nembedded-registry: true\n' >> "$CFG_FILE"
      chmod 600 "$CFG_FILE"
      ok "Ajouté à $CFG_FILE : embedded-registry: true"
    else
      printf -- '--- %s (dry-run, ajout) ---\nembedded-registry: true\n' "$CFG_FILE"
    fi
  fi

  if [[ $APPLY -eq 1 && $RESTART -eq 1 ]]; then
    info "Redémarrage de $UNIT…"
    systemctl restart "$UNIT"
    ok "$UNIT redémarré. Vérifier : kubectl get nodes (attendre Ready avant le nœud suivant)."
  elif [[ $APPLY -eq 1 ]]; then
    warn "Redémarrer k3s pour prendre en compte le miroir : systemctl restart $UNIT"
  fi
fi

[[ $APPLY -eq 1 ]] || info "Rien n'a été modifié. Relancer avec --apply."
