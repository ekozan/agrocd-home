# NetworkPolicies — segmentation réseau (durcissement #1)

Objectif : **casser le mouvement latéral est-ouest**. Sans policy, le réseau du
cluster est plat : tout pod compromis peut joindre directement PostgreSQL, le
LAPI CrowdSec, OpenBao, etc. Ces manifests posent un **default-deny en ingress**
par namespace, puis rouvrent explicitement les seuls flux légitimes.

## Choix de conception

- **Ingress par défaut**. On bloque les connexions *entrantes* non autorisées
  vers chaque service, ce qui limite le mouvement latéral sans risquer de
  casser DNS, l'accès à OpenBao/ACME ni le pull des charts Helm.
- **Egress seulement pour le code non fiable** (agents Kelos, runners CI) :
  voir [Egress](#egress--code-non-fiable) plus bas.
- **`traefik` n'est pas inclus** : c'est l'ingress controller, exposé à Internet
  par design (gain de sécurité faible, risque de casse élevé). En revanche
  chaque backend autorise explicitement `traefik → service`.
- Sélection des namespaces sources via le label automatique
  `kubernetes.io/metadata.name` (présent sur tout namespace depuis k8s 1.21),
  donc aucun label custom à ajouter.

## Périmètre couvert

| Namespace | Flux entrants autorisés |
|-----------|-------------------------|
| `crowdsec` | LAPI ← Traefik (bouncer) ; intra-namespace (agent → LAPI) |
| `matrix` | Traefik → tuwunel/livekit/lk-jwt ; média LiveKit ← Internet (7881/7882) ; intra-namespace |
| `zitadel` | Traefik → namespace ; intra-namespace (zitadel/login → PostgreSQL) |
| `gitea` | Traefik → namespace ; intra-namespace (gitea/runner → PostgreSQL/Valkey) |
| `coder` | Traefik → namespace ; intra-namespace (coder → PostgreSQL) |
| `litellm` | intra-namespace ; `coder` → :4000 *(hypothèse, à valider)* |

## Egress — code non fiable

Les workloads qui exécutent du code arbitraire ont aussi une policy **egress
default-deny**. Ils ne joignent que le DNS du cluster et **Internet public** ;
le LAN (OPNsense, NAS / OpenBao `10.10.0.245`, nœuds), le CGNAT / NetBird, les
pods et services du cluster et l'API Kubernetes leur sont fermés.

| Fichier | Pods visés | Autorisé en plus de DNS + Internet public |
|---------|-----------|-------------------------------------------|
| `egress-kelos-agents.yaml` | tout `kelos-agents` | — (API Kubernetes : bloc commenté si besoin) |
| `egress-gitea-runner.yaml` | runners act (`app.kubernetes.io/name: actions-act-runner`) | serveur Gitea `:3000`/`:2222`, Traefik `:8000`/`:8443` |

« Internet public » = `0.0.0.0/0` et `::/0` **sauf** `10.0.0.0/8`,
`172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`, `169.254.0.0/16`,
`fc00::/7`, `fe80::/10`, le réseau IPv6 des pods/services k3s
(`2001:cafe:42::/48`, adresses **publiques** non routées, donc à exclure
explicitement) et le préfixe IPv6 public du LAN (`2a01:e0a:9dd:4f80::/60`, qui contient le
/64 `2a01:e0a:9dd:4f83::/64` des nœuds et les autres /64 délégués), sans quoi
les hôtes du LAN restent joignables en IPv6. **Si le FAI change le préfixe
délégué, mettre ces valeurs à jour.**

Points d'attention :

- **NAT reflection** : un pod peut viser l'IP publique de la box/OPNsense
  (`git.ffd.link`, `argocd.ffd.link`…). Si l'OPNsense fait de la réflexion NAT
  avec SNAT, la requête revient à Traefik avec une IP source du LAN et passe le
  middleware `local-only`. À neutraliser côté OPNsense (pas de reflection pour
  le VLAN des nœuds) ou en ajoutant l'IP publique aux `except`.
- Les policies egress sont évaluées après le DNAT des Services : on autorise
  donc les **pods** cibles (CoreDNS, Gitea, Traefik) et leurs **ports conteneur**,
  pas les ClusterIP.
- Runners : le conteneur `dind` est **privilégié** (chart). L'egress limite le
  réseau, pas une évasion vers le nœud ; préférer un runner rootless ou des
  nœuds dédiés à terme.

Vérifier après le sync :

```bash
# depuis un agent Kelos (ou un job CI) :
curl -sI https://github.com | head -1                 # doit répondre
curl -s -m 5 http://10.10.0.245:14000/v1/sys/health   # doit expirer (OpenBao)
curl -sk -m 5 https://kubernetes.default.svc/version  # doit expirer
```
