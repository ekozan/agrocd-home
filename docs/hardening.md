# Durcissement — état des lieux et plan

Inventaire des mesures de sécurité **en place**, **ajoutées** et **restant à
faire**, de l'hôte jusqu'aux applications. Complète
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
| 8472 | udp | nœuds | flannel VXLAN (`--wireguard` → 51820-51821) |
| 7946 | tcp+udp | nœuds | memberlist MetalLB |
| 179 | tcp | OPNsense | BGP |
| 3784-3785 | udp | OPNsense | BFD |
| CIDR pods / services | tout | — | trafic interne + LoadBalancer DNATé |

> **Ce qu'UFW ne filtre pas.** Le trafic vers les IP MetalLB et les NodePorts
> est DNATé par kube-proxy *avant* la chaîne INPUT : il est gouverné par les
> Services et les NetworkPolicies, pas par UFW. Exposer un service = créer un
> `LoadBalancer`/`NodePort`, donc à relire en revue. Le filtrage Internet →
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

## Reste à faire (non implémenté)

Classé par rapport gain / risque. Les items « hôte » se font sur les nœuds ;
les autres sont des manifests à ajouter ici.

| # | Priorité | Action | Pourquoi / note |
|---|----------|--------|-----------------|
| 1 | Haute | **SSH** : `PasswordAuthentication no`, `PermitRootLogin no`, clés uniquement | Complète UFW ; à faire avant `--apply` |
| 2 | Haute | **Chiffrement des Secrets dans etcd** : `k3s secrets-encrypt status`, sinon `--secrets-encryption` | Les snapshots etcd contiennent sinon tous les Secrets en clair |
| 3 | Haute | **NetworkPolicies manquantes** : `argocd`, `netbird`, `kasm`, `kelos-agents`, `mermaid-live`, `serviceredirect`, `external-secrets` | `argocd` en priorité (repo-server / redis = prise de contrôle du cluster) |
| 4 | Haute | **Règles OPNsense** : n'autoriser vers le VLAN des nœuds que 80/443/7881-7882 vers le pool MetalLB depuis le WAN | UFW ne voit pas ce trafic (cf. plus haut) |
| 5 | Moyenne | **Pod Security Admission** : labels `pod-security.kubernetes.io/warn=restricted` + `audit=restricted` sur les namespaces applicatifs, puis `enforce=baseline` | Commencer en `warn` (aucune casse), lire les avertissements, puis durcir |
| 6 | Moyenne | **Egress** default-deny sur `kelos-agents`, `gitea` (runners), `kasm` | Ce sont les namespaces qui exécutent du code non fiable |
| 7 | Moyenne | **Mises à jour auto de l'OS** (`unattended-upgrades`, sécurité seule, sans reboot auto) | |
| 8 | Moyenne | **Audit log k3s** (`--kube-apiserver-arg=audit-log-path=…` + policy) | Traçabilité des `exec` / lectures de Secrets |
| 9 | Moyenne | **Sauvegarde chiffrée hors nœud** des snapshots etcd et de `pg-main` | Ransomware / perte de disque (cf. incident disques pleins) |
| 10 | Basse | **Signature des commits** (`signatureKeys` dans `appproject.yaml`) | Déjà préparé en commentaire |
| 11 | Basse | Resserrer `clusterResourceWhitelist` de l'AppProject | |
| 12 | Basse | 3ᵉ master (quorum etcd) | Disponibilité plus que sécurité |
