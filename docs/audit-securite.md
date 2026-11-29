# Audit de durcissement — repo vs référentiels

*État au 29/11/2026, branche `claude/awesome-faraday-qrwit4`.*

Contrôles issus de :

- **CIS Kubernetes Benchmark v2.0**, dans sa déclinaison k3s : [guide de durcissement k3s](https://docs.k3s.io/security/hardening-guide) (mis à jour le 26/11/2026) et [auto-évaluation CIS 2.0](https://docs.k3s.io/security/self-assessment-2.0) (k3s v1.34 – v1.37) ;
- **NSA / CISA — Kubernetes Hardening Guidance** (v1.2) ;
- **OWASP Kubernetes Top 10** (K01 – K10).

Légende : ✅ conforme · ⚠️ partiel · ❌ absent · ❓ non vérifiable depuis Git
(configuration des nœuds, état du cluster) → commande de vérification fournie.

L'audit porte sur les **manifests du repo** (hors `dev/disabled/`). Les
valeurs par défaut des charts Helm (Traefik, Gitea, Zitadel, CNPG, Kasm…)
n'ont pas été rendues ; leurs conteneurs ne sont pas comptés dans le § 2.

## Synthèse

| Domaine | État | Point principal |
|---------|------|-----------------|
| 1. Plan de contrôle & nœuds k3s | ❓ | Rien n'est versionné : à vérifier sur les nœuds |
| 2. Sécurité des pods | ⚠️ | PSA en avertissement seulement (aucun `enforce`) ; 14 conteneurs sur 24 sans `securityContext` durci |
| 3. RBAC & ServiceAccounts | ✅ / ⚠️ | RBAC minimal ; token de SA monté partout sauf 7 workloads |
| 4. Réseau | ⚠️ | 9 namespaces sans NetworkPolicy (`argocd` traité) ; aucune policy egress |
| 5. Secrets | ✅ / ❓ | OpenBao + External-Secrets ; chiffrement etcd inconnu |
| 6. Supply-chain | ⚠️ | Images épinglées, sources filtrées ; pas de contrôle des registres ni de signatures |
| 7. Chiffrement des flux | ⚠️ | PostgreSQL accepte le clair ; pas d'en-têtes de sécurité HTTP |
| 8. Journalisation & détection | ⚠️ | CrowdSec au bord ; pas d'audit log versionné ni de détection runtime |
| 9. Ressources | ✅ | LimitRanges + PriorityClasses |
| 10. Sauvegarde | ⚠️ | `pg-main` : WAL continus + base quotidienne vers TrueNAS S3 (à mettre en service) ; etcd et Longhorn ❓ |

---

## 1. Plan de contrôle et nœuds (CIS § 1 – 4, guide k3s)

Rien de tout cela n'est dans Git : c'est `/etc/rancher/k3s/config.yaml`, les
sysctl et les fichiers des nœuds. Tout est donc ❓. Le guide k3s attend :

| Contrôle | Valeur attendue | Vérification |
|----------|-----------------|--------------|
| `protect-kernel-defaults: true` + sysctl | `vm.panic_on_oom=0`, `vm.overcommit_memory=1`, `kernel.panic=10`, `kernel.panic_on_oops=1` (fichier `/etc/sysctl.d/90-kubelet.conf`) | `sysctl vm.panic_on_oom vm.overcommit_memory kernel.panic kernel.panic_on_oops` |
| Chiffrement des Secrets dans etcd | `secrets-encryption: true` | `sudo k3s secrets-encrypt status` |
| Audit log de l'API | `kube-apiserver-arg`: `audit-log-path=/var/lib/rancher/k3s/server/logs/audit.log`, `audit-policy-file=…`, `audit-log-maxage=30`, `audit-log-maxbackup=10`, `audit-log-maxsize=100` | `ls /var/lib/rancher/k3s/server/logs/` |
| Pod Security Admission au niveau API | `kube-apiserver-arg: admission-control-config-file=/var/lib/rancher/k3s/server/psa.yaml` (défaut `restricted`, exemption `kube-system`) | `grep -i admission /etc/rancher/k3s/config.yaml` |
| Plugins d'admission | `enable-admission-plugins=NodeRestriction,EventRateLimit` (EventRateLimit configuré dans le même fichier `psa.yaml`) | `grep admission-plugins /etc/rancher/k3s/config.yaml` |
| **ExternalIPs** (CIS 1.2.3) | `enable-admission-plugins=…,DenyServiceExternalIPs`. Sinon, un Service avec `spec.externalIPs` détourne n'importe quelle IP (CVE-2020-8554) : même famille de risque que les NodePorts | idem |
| Jetons de ServiceAccount | `kube-apiserver-arg: service-account-extend-token-expiration=false` | idem |
| Pods terminés | `kube-controller-manager-arg: terminated-pod-gc-threshold=10` | idem |
| Kubelet | `kubelet-arg`: `streaming-connection-idle-timeout=5m`, `make-iptables-util-chains=true`, `tls-cipher-suites=TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305,TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305`, `pod-max-pids=<n>` (anti fork-bomb) ; `anonymous-auth=false` et `read-only-port=0` sont les défauts k3s | `ps -ef \| grep -o 'kubelet.*'` |
| Profiling | `profiling=false` (API server, controller-manager, scheduler) : défaut k3s ✅ | — |
| Permissions des fichiers | `server/tls/*.key` et `*.crt` en `600` (root:root) ; `server/cred/*.kubeconfig` en `600` ; `server/db/etcd` en `700` ; `agent/*.kubeconfig` et `agent/client-ca.crt` en `600` | `stat -c '%a %U %n' /var/lib/rancher/k3s/server/{tls/*.key,cred/*,db/etcd} /var/lib/rancher/k3s/agent/*.kubeconfig` |
| etcd embarqué | TLS client et pair, `client-cert-auth`, pas d'`auto-tls` : défauts k3s ✅ | — |
| ServiceAccounts par défaut (CIS 5.1.5) | `automountServiceAccountToken: false` sur le SA `default` de `default`, `kube-public`, `kube-node-lease` | `kubectl -n default get sa default -o jsonpath='{.automountServiceAccountToken}'` |
| NetworkPolicy dans **tous** les namespaces, y compris `kube-system` (CIS 5.3.2) | Intra-namespace + DNS (53 tcp/udp vers `k8s-app: kube-dns`) + metrics-server | `kubectl get netpol -A` |
| ⚠️ `K3S_KUBECONFIG_MODE="644"` | **Non conforme** si toujours en place : le kubeconfig **admin** est alors lisible par tout utilisateur du nœud | `stat -c %a /etc/rancher/k3s/k3s.yaml` → doit être `600` |
| Version supportée | k3s dans la fenêtre de support (les Jobs `alpine/kubectl:1.36.4` suggèrent un cluster en 1.36) | `kubectl version` |
| NodePorts | `kube-proxy-arg: nodeport-addresses=127.0.0.1/32,::1/128` | cf. [hardening.md § 3](hardening.md#3-nodeports--trois-niveaux) |
| Pare-feu hôte | `scripts/ufw-k3s-node.sh` appliqué | `sudo ufw status` |
| SSH | `PasswordAuthentication no`, `PermitRootLogin no` | `sudo sshd -T \| grep -E 'passwordauth\|permitroot'` |

`NodeRestriction` est actif par défaut dans k3s. Le guide propose aussi
`AlwaysPullImages`, mais il le déconseille pour un cluster isolé ou hors ligne ;
avec des images épinglées par tag, il apporte peu ici. L'ancienne doc `K3s-Config` installait avec
`K3S_KUBECONFIG_MODE="644"` : c'est le seul écart **connu** de cette section.

## 2. Sécurité des pods (CIS § 5.2, NSA « Pod security », OWASP K01)

| Contrôle | État | Détail |
|----------|------|--------|
| Labels Pod Security Admission sur les namespaces | ⚠️ | **Phase A en place** (`warn` + `audit`) : `restricted` sur traefik, crowdsec, cert-manager, external-secrets, zitadel, gitea, netbird, matrix, oxicloud, kasm, mermaid-live ; `baseline` sur euro-office ; `democratic-csi` en `enforce: privileged` (driver CSI). **Aucun `enforce`** ailleurs. Sans label : `argocd`, `database`, `cnpg-system`, `kelos-system`, `kelos-agents`, `serviceredirect` |
| Pas de conteneur `privileged` | ✅ | Aucun |
| Pas de `hostNetwork` / `hostPID` / `hostIPC` / `hostPath` / `hostPort` | ✅ | Aucun (hors charts) |
| Capacités supplémentaires | ⚠️ | `netbird-router` : `NET_ADMIN`, `SYS_RESOURCE`, `SYS_ADMIN`. `NET_ADMIN` est nécessaire à WireGuard ; **`SYS_ADMIN` est quasi-root** et à justifier ou retirer |
| `runAsNonRoot` | ⚠️ 10/24 | |
| `allowPrivilegeEscalation: false` | ⚠️ 10/24 | |
| `capabilities.drop: [ALL]` | ⚠️ 10/24 | |
| `seccompProfile: RuntimeDefault` | ⚠️ 10/24 | |
| `readOnlyRootFilesystem` | ⚠️ 9/24 | |

**Déjà conformes** (les 5 contrôles) : `livekit`, `livekit-keygen`,
`lk-jwt-service`, `kasm-keygen`, `mermaid-live`, `netbird-proxy`, les Jobs
CrowdSec (`crowdsec-lapi-secret-gen`, `crowdsec-bouncer-register`,
`crowdsec-ui-register`) et `crowdsec-web-ui` (sauf `readOnlyRootFilesystem`).

**Sans aucun durcissement** :

| Namespace | Workload |
|-----------|----------|
| `matrix` | `tuwunel` |
| `euro-office` | `euro-office` (`documentserver`, `db-schema`) |
| `netbird` | `netbird-dashboard`, `netbird-management`, `netbird-relay`, `netbird-signal`, `netbird-router` |
| `oxicloud` | `oxicloud` |
| `database` | Job `pg-secret-init` |
| `zitadel`, `gitea`, `coder`, `litellm` | Jobs `migrate-*` (ponctuels) |

## 3. RBAC et ServiceAccounts (CIS § 5.1, OWASP K03)

| Contrôle | État | Détail |
|----------|------|--------|
| Pas de `ClusterRole` / `ClusterRoleBinding` maison | ✅ | Uniquement des `Role` namespacés |
| Pas de verbes ou ressources `*` | ✅ | |
| Accès aux Secrets minimal | ✅ / ⚠️ | Jobs « generate-once » : `get`, `create`, et `resourceNames` quand c'est possible. `pg-secret-init` a `list` + `patch` sur tous les Secrets de `database` |
| `automountServiceAccountToken: false` hors besoin | ⚠️ | Seulement 7 workloads (NetBird, mermaid-live). Les autres reçoivent un token API inutile |
| Comptes ArgoCD (admin local désactivé, RBAC, SSO) | ❓ | ArgoCD n'est pas géré dans Git (`argocd-cm`, `argocd-rbac-cm` absents) : `kubectl -n argocd get cm argocd-cm -o yaml \| grep -E 'admin.enabled\|users.anonymous'` |
| Droits des agents Kelos | ❓ | À vérifier : un agent de code IA avec un token GitHub en écriture est un vecteur de compromission du repo GitOps, donc du cluster |
| AppProject `homelab` | ⚠️ | Les sources sont filtrées, mais `clusterResourceWhitelist: '*'` laisse toute Application créer des ClusterRoles |

## 4. Réseau (CIS § 5.3, NSA « Network separation », OWASP K07)

| Contrôle | État | Détail |
|----------|------|--------|
| Default-deny ingress | ⚠️ | Couverts : crowdsec, matrix, zitadel, gitea, coder, litellm, oxicloud, euro-office, database, **argocd** (server limité à Traefik). Console Kelos limitée à NetBird |
| Namespaces sans policy | ❌ | `netbird`, `kasm`, `kelos-agents`, `mermaid-live`, `serviceredirect`, `external-secrets`, `cert-manager`, `cnpg-system`, `traefik` (exclu volontairement) |
| Default-deny egress | ❌ | Aucune policy egress. Prioritaire pour `kelos-agents`, les runners Gitea et `kasm`, qui exécutent du code non fiable |
| Accès aux métadonnées / LAN depuis les pods | ❌ | Sans egress, un pod peut joindre l'OPNsense, le NAS TrueNAS, OpenBao (`10.10.0.245`) |
| NodePorts | ✅ / ⏳ | Corrigé sur cette branche (3 niveaux) ; la policy reste en `Warn` en attendant la migration |
| Pare-feu nœuds | ⏳ | Script fourni, à appliquer |

## 5. Secrets (CIS § 5.4, OWASP K08)

| Contrôle | État | Détail |
|----------|------|--------|
| Pas de secret en clair dans Git | ✅ | Seuls Secrets versionnés : déclarations de registres OCI publics, sans identifiants |
| Gestionnaire externe | ✅ | OpenBao + External-Secrets ; Jobs « generate-once » pour les clés internes |
| Secrets en fichiers plutôt qu'en variables d'environnement | ⚠️ | Plusieurs workloads (`oxicloud`, `euro-office`) passent mots de passe et DSN en variables d'environnement, visibles via `kubectl describe` et les dumps |
| Chiffrement etcd | ❓ | cf. § 1 |
| Superuser PostgreSQL | ⚠️ | `enableSuperuserAccess: true` sur `pg-main` (utilisé par Zitadel et les migrations). À désactiver une fois les migrations terminées, en donnant à Zitadel un rôle dédié |

## 6. Supply-chain (OWASP K02, NSA « Supply chain »)

| Contrôle | État | Détail |
|----------|------|--------|
| Images épinglées (pas de `:latest`) | ✅ 24/24 | Une seule épinglée par digest (`mermaid-live`) |
| Dépôts sources ArgoCD filtrés | ✅ | AppProject `homelab` |
| Mises à jour suivies | ✅ | Renovate |
| Registres d'images autorisés | ❌ | Aucune policy. Une `ValidatingAdmissionPolicy` limitant à `ghcr.io`, `docker.io/{netbirdio,livekit,alpine,diocrafts}`, etc. suffit |
| Vérification de signature des images | ❌ | Pas de Kyverno / policy-controller (cosign) |
| Commits signés vérifiés par ArgoCD | ❌ | `signatureKeys` préparé en commentaire dans `appproject.yaml` |
| Protection de la branche `main` | ❓ | Revue obligatoire, pas de push direct : à vérifier sur GitHub. C'est le point d'entrée de tout le cluster |

## 7. Chiffrement des flux

| Contrôle | État | Détail |
|----------|------|--------|
| TLS public | ✅ | cert-manager (ACME OVH), certificat wildcard répliqué |
| Version TLS minimale | ✅ | Défaut Traefik v3 : TLS 1.2 (pas de `TLSOption` nécessaire) |
| En-têtes HTTP de sécurité (HSTS, `X-Content-Type-Options`, `frame-ancestors`, `Referrer-Policy`) | ❌ | Aucun middleware `headers` dans `init/03-traefik-middlewares.yaml` |
| TLS PostgreSQL imposé | ⚠️ | `pg-main` a un certificat mais accepte encore le clair : `euro-office` se connecte avec `sslmode=disable`, Zitadel en `require` sans vérification. Seul OxiCloud est en `verify-full`. Il faudrait un `pg_hba` en `hostssl` uniquement |
| Backend ArgoCD | ⚠️ | `insecureSkipVerify: true` (certificat auto-signé d'argocd-server). Acceptable dans le cluster, mieux avec un `ServersTransport` + CA |

## 8. Journalisation et détection (OWASP K05, NSA « Audit logging »)

| Contrôle | État | Détail |
|----------|------|--------|
| Détection au bord | ✅ | CrowdSec (agent + AppSec WAF) |
| Audit log API | ❓ | cf. § 1 |
| Centralisation des logs | ❌ | Pas de Loki / collecte hors cluster : les logs disparaissent avec les pods et les nœuds |
| Détection runtime | ❌ | Pas de Falco / Tetragon (shell dans un conteneur, écriture dans `/etc`…) |
| Alerting | ❌ | Pas d'Alertmanager / ntfy pour les événements de sécurité |

## 9. Ressources (CIS § 5.7, OWASP K01)

| Contrôle | État | Détail |
|----------|------|--------|
| Requests / limits par défaut | ✅ | LimitRanges par namespace (les 11 conteneurs sans `limits` en héritent) |
| Ordre d'éviction | ✅ | PriorityClasses |
| `ResourceQuota` sur les namespaces à code non fiable | ❌ | `kelos-agents`, `kasm`, runners Gitea : sans quota, un abus peut épuiser le nœud (cf. incident disques pleins) |

## 10. Sauvegarde et reprise (NSA)

| Contrôle | État | Détail |
|----------|------|--------|
| Snapshots etcd hors nœud et chiffrés | ❓ | `k3s etcd-snapshot list` ; la cible S3 éventuelle est hors Git |
| Sauvegarde `pg-main` | ⏳ | Plugin Barman Cloud : WAL continus (PITR) + `ScheduledBackup` quotidien vers `s3://pg-backups/` (MinIO TrueNAS), rétention 30 j. Prérequis TrueNAS/OpenBao et restauration : [`infra/postgres/README.md`](../infra/postgres/README.md#sauvegardes-truenas-s3). Restauration à tester. Reste : une seule instance (`instances: 1`) et sauvegarde sur le même NAS que le stockage (pas de copie hors site) |
| Volumes Longhorn | ❓ | Cible de backup Longhorn hors Git |

---

## Plan d'action priorisé

| # | Action | Couvre | Effort | Risque de casse |
|---|--------|--------|--------|-----------------|
| 1 | ~~Sauvegarde `pg-main`~~ ⏳ livrée : créer bucket + secret, merger, **tester une restauration** | § 10 | faible | redémarrage de pg-main (~1 min) |
| 2 | Vérifier et corriger les points ❓ du § 1 : `k3s.yaml` en 600, `secrets-encryption`, audit log, `DenyServiceExternalIPs`, PSA `psa.yaml` | § 1 | faible | faible (redémarrage k3s par nœud) |
| 3 | ~~NetworkPolicy `argocd`~~ ✅ ; reste `kelos-agents`, `kasm`, `netbird` | § 4 | faible | moyen (bien lister les flux) |
| 4 | Egress default-deny sur `kelos-agents`, runners Gitea, `kasm` (bloquer `10.0.0.0/8` sauf DNS) | § 4 | moyen | moyen |
| 5 | PSA : étendre `warn` + `audit` aux 6 namespaces sans label, lire les avertissements, puis passer en `enforce: baseline` (phase B) | § 2 | faible | nul en `warn` |
| 6 | `securityContext` durci sur `tuwunel`, `oxicloud`, `euro-office`, NetBird ; justifier ou retirer `SYS_ADMIN` | § 2 | moyen | moyen (tester chaque image) |
| 7 | Middleware `security-headers` (HSTS…) chaîné par défaut sur `websecure` | § 7 | faible | faible |
| 8 | `pg_hba` `hostssl` uniquement + `sslmode=verify-full` partout | § 7 | faible | moyen |
| 9 | `automountServiceAccountToken: false` par défaut | § 3 | faible | faible |
| 10 | Registres autorisés (VAP), puis commits signés et protection de `main` | § 6 | moyen | faible |
| 11 | ResourceQuota sur les namespaces à code non fiable | § 9 | faible | faible |
| 12 | Collecte de logs hors cluster + détection runtime (Falco) | § 8 | élevé | faible |

## Commandes de vérification (à lancer sur un master)

```bash
sudo k3s secrets-encrypt status
stat -c '%a %n' /etc/rancher/k3s/k3s.yaml /etc/rancher/k3s/config.yaml
sudo cat /etc/rancher/k3s/config.yaml
ps -ef | grep -oE '(kube-apiserver|kubelet)-arg[^ ]*|enable-admission-plugins=[^ ]*'
kubectl get svc -A -o json | jq -r '.items[] | select(.spec.externalIPs) | "\(.metadata.namespace)/\(.metadata.name) \(.spec.externalIPs)"'
sysctl vm.panic_on_oom vm.overcommit_memory kernel.panic kernel.panic_on_oops
ls -l /var/lib/rancher/k3s/server/logs/ 2>/dev/null
sudo k3s etcd-snapshot list
kubectl version
kubectl get ns -L pod-security.kubernetes.io/enforce,pod-security.kubernetes.io/warn
kubectl -n argocd get cm argocd-cm -o jsonpath='{.data}' | tr ',' '\n' | grep -E 'admin|anonymous|oidc'
kubectl get clusterrolebindings -o json | jq -r '.items[] | select(.roleRef.name=="cluster-admin") | "\(.metadata.name): \([.subjects[]?.name] | join(","))"'
```

Envoyer la sortie de ces commandes permet de remplacer les ❓ par un état réel.
