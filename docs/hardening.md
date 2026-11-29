# Durcissement — état des lieux et plan

Inventaire des mesures de sécurité **en place**, **ajoutées** et **restant à
faire**, de l'hôte jusqu'aux applications. L'audit détaillé contrôle par contrôle (CIS k3s,
NSA/CISA, OWASP) est dans [`audit-securite.md`](audit-securite.md). Complète
[`docs/bootstrap.md`](bootstrap.md) (couche hors ArgoCD).

## Déjà en place

| Couche | Mesure | Où |
|--------|--------|----|
| Bord | CrowdSec (agent + AppSec WAF), LAPI sur OPNsense, bouncer Traefik | `init/01-crowdsec*.yaml`, README § CrowdSec |
| Ingress | Middleware `local-only` (ipAllowList LAN + NetBird) sur ArgoCD, CrowdSec UI… | `init/03-traefik-middlewares.yaml` |
| Ingress | `oidc-auth` (Zitadel) devant les services sans auth propre | idem |
| Réseau cluster | NetworkPolicies default-deny ingress : crowdsec, matrix, zitadel, gitea, coder, litellm, oxicloud, euro-office ; console Kelos limitée à NetBird | `infra/network-policies/`, `dev/kelos/networkpolicy.yaml` |
| Secrets | OpenBao + External-Secrets (aucun secret en clair dans Git) | `infra/post-externalsecrets/` |
| Supply-chain | AppProject `homelab` (liste blanche des dépôts sources) ; Renovate | `appproject.yaml`, `renovate.json` |
| TLS | cert-manager (ACME OVH), trust-manager, TLS PostgreSQL | `infra/02 post-certmanager.yaml`, `infra/postgres/` |
| Ressources | LimitRanges + PriorityClasses | `init/resource-policies/` |

## Ajouté par ce changement

### 1. Pare-feu hôte (UFW) — `scripts/ufw-k3s-node.sh`

Les nœuds n'avaient aucun filtrage local : SSH, l'API (6443), etcd
(2379-2380), le kubelet (10250) et BGP étaient joignables depuis tout le LAN
(et au-delà si une règle OPNsense est trop large). Le script :

- ferme tout en entrée et en transit, puis rouvre le strict nécessaire ;
- limite **SSH et 6443** aux réseaux d'admin (`10.10.0.0/16`, `10.5.0.0/16`,
  NetBird `100.64.0.0/10`) ;
- limite **etcd, kubelet, flannel, memberlist** aux seuls autres nœuds ;
- limite **BGP / BFD** à l'IP de l'OPNsense ;
- laisse passer le trafic pods / services (sinon le cluster casse).

| Port | Proto | Source autorisée | Usage |
|------|-------|------------------|-------|
| 22 | tcp | réseaux admin | SSH |
| 6443 | tcp | réseaux admin + nœuds | API Kubernetes |
| 2379-2380 | tcp | nœuds | etcd embarqué |
| 10250 | tcp | nœuds + pods | kubelet (logs, exec, metrics-server) |
| 5001 | tcp | nœuds | miroir de registre intégré k3s (P2P Spegel) |
| 8472 | udp | nœuds | flannel VXLAN (`--wireguard` → 51820-51821) |
| 7946 | tcp+udp | nœuds | memberlist MetalLB |
| 179 | tcp | OPNsense | BGP |
| 3784-3785 | udp | OPNsense | BFD |
| CIDR pods / services | tout | — | trafic interne + LoadBalancer DNATé |

> **Ce qu'UFW ne filtre pas.** Le trafic vers les IP MetalLB et les NodePorts
> est DNATé par kube-proxy *avant* la chaîne INPUT : il est gouverné par les
> Services et les NetworkPolicies, pas par UFW. Les NodePorts sont traités
> au [§ 3](#3-nodeports--trois-niveaux). Le filtrage Internet →
> `10.99.0.0/24` se fait sur l'OPNsense (seuls 80/443 et 7881-7882 doivent être
> NATés).

Déploiement, **un nœud à la fois**, depuis une console de secours (IPMI /
Proxmox) si possible :

```bash
sudo ./scripts/ufw-k3s-node.sh --nodes <ip1>,<ip2>            # relire le dry-run
sudo ./scripts/ufw-k3s-node.sh --nodes <ip1>,<ip2> --apply    # garde-fou 5 min
```

Avec `--apply`, UFW est **désactivé automatiquement** au bout de 5 min si l'on
ne confirme pas : tester entre-temps SSH depuis une autre session,
`kubectl get nodes`, un service HTTPS et `show bgp summary` dans un speaker
MetalLB.

### 2. NetworkPolicy sur la base partagée — `infra/network-policies/database.yaml`

`pg-main` héberge les bases de Zitadel, Gitea, OxiCloud, Euro-Office (+ LiteLLM
et Coder désactivés) mais **n'avait aucune policy** : un job CI Gitea, un agent
Kelos ou un workspace Kasm compromis pouvait attaquer directement le 5432.
Désormais seuls ces namespaces atteignent le 5432, et l'opérateur
(`cnpg-system`) le port 8000.

> Tout nouveau consommateur de `pg-main` doit être ajouté à
> `allow-db-clients`, sinon sa connexion expire (timeout, pas d'erreur
> d'authentification).

### 3. NodePorts — trois niveaux

Un NodePort ouvre un port 30000-32767 sur **toutes les IP de tous les
nœuds**, hors UFW. Dans un namespace sans NetworkPolicy, le service est alors
joignable par tout le LAN, NetBird et tous les pods. Et tout Service
`LoadBalancer` en alloue un **implicitement** (c'était le cas de Traefik et de
LiveKit).

| Niveau | Mesure | Où | Effet |
|--------|--------|----|-------|
| 1 — nœud | `kube-proxy-arg: nodeport-addresses=127.0.0.1/32,::1/128` | `/etc/rancher/k3s/config.yaml` | Les NodePorts ne répondent plus que sur la loopback, quel que soit le Service |
| 2 — Services | `allocateLoadBalancerNodePorts: false` | `init/00-traefik3.yaml`, `chat/element-call.yaml` | Traefik et LiveKit n'allouent plus de NodePort |
| 3 — admission | `ValidatingAdmissionPolicy` `deny-nodeports` | `init/05-deny-nodeports.yaml` | Signale (puis refuse) tout `NodePort` et tout `LoadBalancer` avec NodePort |

Exception ponctuelle au niveau 3 : label `ffd.link/allow-nodeport: "true"` sur
le Service (le niveau 1 le rend de toute façon injoignable depuis le réseau).

#### Migration (cluster existant)

**a. Niveau 1, un nœud à la fois** (k3s ≥ 1.29 recommandé) :

```bash
sudo tee -a /etc/rancher/k3s/config.yaml <<'YAML'
kube-proxy-arg:
  - "nodeport-addresses=127.0.0.1/32,::1/128"
YAML
# si config.yaml contient déjà une clé kube-proxy-arg, y ajouter l'entrée
sudo systemctl restart k3s
kubectl get nodes      # attendre Ready avant le nœud suivant
```

Vérifier depuis une autre machine du LAN qu'un NodePort ne répond plus :
`nc -vz <IP nœud> <nodePort>` (récupérer un port avec `kubectl get svc -A | grep -E '3[0-9]{4}'`).

**b. Niveau 2 — retirer les NodePorts déjà alloués.** Passer
`allocateLoadBalancerNodePorts` à `false` **ne libère pas** les ports déjà
attribués (comportement Kubernetes), et ArgoCD ne les retire pas non plus
(champ absent des manifests). Après le sync ArgoCD, une seule fois :

```bash
for svc in traefik/traefik3 matrix/livekit-media; do
  ns=${svc%/*}; name=${svc#*/}
  n=$(kubectl -n "$ns" get svc "$name" -o json | jq '.spec.ports | length')
  ops=$(for i in $(seq 0 $((n-1))); do printf '{"op":"remove","path":"/spec/ports/%d/nodePort"},' "$i"; done)
  kubectl -n "$ns" patch svc "$name" --type json -p "[${ops%,}]"
done
kubectl get svc -A -o wide | grep LoadBalancer   # colonne PORT(S) sans :3xxxx
```

Le nom exact du Service Traefik dépend du chart : vérifier avec
`kubectl -n traefik get svc`.

**c. Niveau 3 — passer en `Deny`.** La policy est livrée en
`validationActions: [Warn, Audit]` : elle n'interrompt aucun sync, mais
`kubectl apply` affiche un avertissement et l'audit log trace l'écart. Lister
les Services encore non conformes :

```bash
kubectl get svc -A -o json | jq -r '.items[]
  | select(.metadata.namespace != "kube-system")
  | select(.metadata.labels["ffd.link/allow-nodeport"] != "true")
  | select(.spec.type == "NodePort" or (.spec.type == "LoadBalancer"
      and (.spec.allocateLoadBalancerNodePorts != false
           or ([.spec.ports[] | select(.nodePort)] | length > 0))))
  | "\(.metadata.namespace)/\(.metadata.name) \(.spec.type)"'
```

Quand la liste est vide, remplacer `[Warn, Audit]` par `[Deny]` dans
`init/05-deny-nodeports.yaml`. Un chart qui créerait ensuite un NodePort fera
échouer le sync ArgoCD (message explicite) au lieu de s'ouvrir en silence.

> La policy nécessite Kubernetes ≥ 1.30 (`admissionregistration.k8s.io/v1`).
> Sur une version antérieure, le sync de l'app `clusterinit` échoue sur ce
> fichier : mettre k3s à jour d'abord.

### 4. NetworkPolicy `argocd` — `infra/network-policies/argocd.yaml`

Default-deny ingress, flux internes autorisés, `argocd-server` joignable
seulement depuis Traefik (déjà limité au LAN + NetBird). La policy
`argocd-server-network-policy` d'install.yaml, ouverte à tous, est remplacée
sous le même nom. Retour arrière d'urgence en tête du fichier.

### 5. Sauvegarde `pg-main` → TrueNAS S3

Plugin Barman Cloud (`infra/03-barman-cloud-plugin.yaml`), `ObjectStore` et
`ScheduledBackup` dans `infra/postgres/`. Prérequis, mise en service et
restauration : [`infra/postgres/README.md`](../infra/postgres/README.md#sauvegardes-truenas-s3).

## Reste à faire (non implémenté)

Classé par rapport gain / risque. Les items « hôte » se font sur les nœuds ;
les autres sont des manifests à ajouter ici.

| # | Priorité | Action | Pourquoi / note |
|---|----------|--------|-----------------|
| 1 | Haute | **SSH** : `PasswordAuthentication no`, `PermitRootLogin no`, clés uniquement | Complète UFW ; à faire avant `--apply` |
| 2 | Haute | **Chiffrement des Secrets dans etcd** : `k3s secrets-encrypt status`, sinon `--secrets-encryption` | Les snapshots etcd contiennent sinon tous les Secrets en clair |
| 3 | Haute | **NetworkPolicies manquantes** : `argocd`, `netbird`, `kasm`, `kelos-agents`, `mermaid-live`, `serviceredirect`, `external-secrets` | `argocd` en priorité (repo-server / redis = prise de contrôle du cluster) |
| 4 | Haute | **Règles OPNsense** : n'autoriser vers le VLAN des nœuds que 80/443/7881-7882 vers le pool MetalLB depuis le WAN | UFW ne voit pas ce trafic (cf. plus haut) |
| 5 | Moyenne | **Pod Security Admission** : la phase A (`warn` + `audit` = `restricted`) couvre déjà la plupart des namespaces. Reste : `argocd`, `database`, `cnpg-system`, `kelos-*`, `serviceredirect`, puis la phase B `enforce=baseline` | Lire les avertissements avant d'imposer |
| 6 | Moyenne | **Egress** default-deny sur `kelos-agents`, `gitea` (runners), `kasm` | Ce sont les namespaces qui exécutent du code non fiable |
| 7 | Moyenne | **Mises à jour auto de l'OS** (`unattended-upgrades`, sécurité seule, sans reboot auto) | |
| 8 | Moyenne | **Audit log k3s** (`--kube-apiserver-arg=audit-log-path=…` + policy) | Traçabilité des `exec` / lectures de Secrets |
| 9 | Moyenne | **Sauvegarde chiffrée hors nœud** des snapshots etcd et de `pg-main` | Ransomware / perte de disque (cf. incident disques pleins) |
| 10 | Basse | **Signature des commits** (`signatureKeys` dans `appproject.yaml`) | Déjà préparé en commentaire |
| 11 | Basse | Resserrer `clusterResourceWhitelist` de l'AppProject | |
| 12 | Basse | 3ᵉ master (quorum etcd) | Disponibilité plus que sécurité |
