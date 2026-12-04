#!/usr/bin/env bash
# Crée côté NetBird (API REST) l'accès Mailu → Postfix SimpleLogin :
#   - groupe `mailu` (le VPS Mailu)          ← setup key one-off créée et affichée
#   - groupe `simplelogin-postfix`           ← ressource <ClusterIP>/32 du Network
#   - politique `mailu-to-simplelogin-smtp`  : mailu → simplelogin-postfix, TCP 25
# Idempotent : ce qui existe déjà (même nom / même adresse) est réutilisé.
# Les NetworkPolicies Kubernetes sont, elles, dans infra/network-policies/simplelogin.yaml.
#
# Prérequis : curl, jq, kubectl (ou POSTFIX_IP), un token d'accès personnel
# NetBird (Dashboard → Team → Users → service user admin → Create token).
#
# Usage :
#   NB_TOKEN=nbp_xxx ./netbird-policy.sh
# Variables :
#   NB_TOKEN     (obligatoire) token d'accès personnel
#   NB_URL       défaut https://netbird.ffd.link
#   NB_NETWORK   nom du Network routé par netbird-k8s-router (facultatif s'il n'y en a qu'un)
#   POSTFIX_IP   ClusterIP du Postfix (défaut : lue avec kubectl)
#   NO_SETUP_KEY=1  ne pas créer de setup key (VPS déjà enrôlé : l'ajouter au groupe à la main)
set -euo pipefail

: "${NB_TOKEN:?NB_TOKEN manquant : token personnel NetBird}"
NB_URL="${NB_URL:-https://netbird.ffd.link}"
SRC_GROUP=mailu
DST_GROUP=simplelogin-postfix
POLICY=mailu-to-simplelogin-smtp
RESOURCE=simplelogin-postfix

api() { # api METHOD PATH [JSON]
  curl -fsS -X "$1" "$NB_URL/api$2" \
    -H "Authorization: Token $NB_TOKEN" -H 'Content-Type: application/json' \
    ${3:+--data "$3"}
}

group_id() { # get-or-create
  local id
  id=$(api GET /groups | jq -r --arg n "$1" '.[] | select(.name==$n) | .id' | head -n1)
  if [ -z "$id" ]; then
    id=$(api POST /groups "$(jq -nc --arg n "$1" '{name:$n}')" | jq -r .id)
    echo "groupe $1 créé ($id)" >&2
  else
    echo "groupe $1 existant ($id)" >&2
  fi
  echo "$id"
}

# 1. ClusterIP du Postfix
if [ -z "${POSTFIX_IP:-}" ]; then
  POSTFIX_IP=$(kubectl -n simplelogin get svc simplelogin-postfix -o jsonpath='{.spec.clusterIP}')
fi
echo "Postfix SimpleLogin : $POSTFIX_IP:25" >&2

# 2. Groupes
SRC_ID=$(group_id "$SRC_GROUP")
DST_ID=$(group_id "$DST_GROUP")

# 3. Network routé par netbird-k8s-router
networks=$(api GET /networks)
if [ -n "${NB_NETWORK:-}" ]; then
  NET_ID=$(jq -r --arg n "$NB_NETWORK" '.[] | select(.name==$n) | .id' <<<"$networks" | head -n1)
elif [ "$(jq length <<<"$networks")" = 1 ]; then
  NET_ID=$(jq -r '.[0].id' <<<"$networks")
else
  echo "Plusieurs Networks, préciser NB_NETWORK parmi :" >&2
  jq -r '.[].name' <<<"$networks" >&2
  exit 1
fi
[ -n "$NET_ID" ] || { echo "Network introuvable" >&2; exit 1; }

# 4. Ressource <ClusterIP>/32 dans le groupe de destination
existing=$(api GET "/networks/$NET_ID/resources" \
  | jq -r --arg a "$POSTFIX_IP" '.[] | select(.address==$a or .address==($a+"/32")) | .id' | head -n1)
if [ -z "$existing" ]; then
  api POST "/networks/$NET_ID/resources" "$(jq -nc --arg a "$POSTFIX_IP/32" --arg g "$DST_ID" --arg n "$RESOURCE" \
    '{name:$n, description:"Postfix SimpleLogin (relais Mailu)", address:$a, enabled:true, groups:[$g]}')" >/dev/null
  echo "ressource $POSTFIX_IP/32 créée" >&2
else
  echo "ressource $POSTFIX_IP existante ($existing) — vérifier qu'elle est dans le groupe $DST_GROUP" >&2
fi

# 5. Politique mailu → simplelogin-postfix, TCP 25 uniquement
if api GET /policies | jq -e --arg n "$POLICY" 'any(.[]; .name==$n)' >/dev/null; then
  echo "politique $POLICY existante" >&2
else
  api POST /policies "$(jq -nc --arg n "$POLICY" --arg s "$SRC_ID" --arg d "$DST_ID" '{
    name:$n, enabled:true,
    description:"Mailu relaie ffd.link vers le Postfix SimpleLogin",
    rules:[{name:$n, enabled:true, action:"accept", bidirectional:false,
            protocol:"tcp", ports:["25"], sources:[$s], destinations:[$d]}]}')" >/dev/null
  echo "politique $POLICY créée" >&2
fi

# 6. Setup key one-off pour enrôler le VPS Mailu dans le groupe mailu
if [ -z "${NO_SETUP_KEY:-}" ]; then
  key=$(api POST /setup-keys "$(jq -nc --arg g "$SRC_ID" \
    '{name:"mailu-vps", type:"one-off", expires_in:86400, usage_limit:1, auto_groups:[$g], ephemeral:false}')" | jq -r .key)
  echo
  echo "Setup key (valable 24 h, usage unique) — sur le VPS Mailu :"
  echo "  netbird up --management-url $NB_URL --setup-key $key"
fi
