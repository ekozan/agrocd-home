# Bootstrap du cluster (hors ArgoCD)

Ce document regroupe la **couche de base** du cluster, celle qui doit exister
*avant* qu'ArgoCD et les Applications de ce repo puissent fonctionner :
installation k3s, MetalLB (BGP + BFD), Longhorn et ArgoCD lui-même.

Il remplace les notes de l'ancien dépôt `ekozan/K3s-Config` (2023 – 2025),
qui décrivait un état antérieur (pfSense, Flux, Authentik, Traefik v2,
cert-manager installé à la main). Tout ce qui est désormais géré par ArgoCD
(Traefik 3, cert-manager, trust-manager, external-secrets, replicator,
Zitadel…) **n'est plus à installer à la main** : voir le [README](../README.md).

> ⚠️ **Valeurs à vérifier.** Les adresses, ASN et versions ci-dessous sont
> reprises de l'ancien dépôt et n'ont pas été confrontées au cluster réel.
> Elles sont signalées par `# À VÉRIFIER`. Commandes pour relever les
> valeurs actuelles : voir [Vérifier l'existant](#vérifier-lexistant).

---

## Topologie réseau

```
              Internet
                 │
        ┌────────▼─────────┐
        │ OPNsense         │  LAN 10.5.0.1 (LAPI CrowdSec :8080)
        │ FRR (BGP 65000)  │  VLAN 10 : 10.10.0.0/24
        └───┬──────────┬───┘
       BGP+BFD      BGP+BFD
        ┌───▼───┐  ┌───▼───┐
        │ kube1 │  │ kube2 │   speakers MetalLB (BGP 65002)
        └───────┘  └───────┘
   Pool LoadBalancer annoncé : 10.99.0.0/24 + fc00:99::/32
```

| Élément | Valeur | Statut |
|---------|--------|--------|
| Pare-feu / routeur BGP | OPNsense (plugin `os-frr`), `10.5.0.1` | confirmé par `init/01-crowdsec.yaml` |
| Réseaux LAN autorisés | `10.10.0.0/16`, `10.5.0.0/16` | confirmé (middleware `local-only`) |
| Nœuds (`10.5.0.0/24`, passerelle `10.5.0.1`) | masters `kube1` `10.5.0.80`, `kube3` `10.5.0.158`, `kube4` `10.5.0.82` ; agent `kube5` `10.5.0.85` | confirmé (`kubectl get nodes`, 03/12/2026) |
| IPv6 du LAN | `2a01:e0a:9dd:4f83::/64` (fin d'adresse = dernier octet IPv4, ex. `::85`) | confirmé sur kube5 |
| Version k3s | `v1.31.14+k3s1` (**hors support** : prévoir la montée de version, une mineure à la fois) | confirmé |
| ASN pare-feu / MetalLB | `65000` / `65002` | À VÉRIFIER |
| Pool MetalLB | `10.99.0.0/24`, `fc00:99::/32` | À VÉRIFIER |
| Pod CIDR | `10.42.0.0/16`, `2001:cafe:42:0::/56` | À VÉRIFIER |
| Service CIDR | `10.43.0.0/16`, `2001:cafe:42:1::/112` (DNS cluster `10.43.0.10`) | À VÉRIFIER |

> L'ancien `metallb.md` utilisait les ASN `64500/64502` : c'était une
> tentative abandonnée, les valeurs retenues étaient `65000/65002`.

---

## 1. Prérequis sur chaque nœud

```bash
# Longhorn (iSCSI + NFS pour les volumes RWX / backups)
sudo apt-get install -y open-iscsi nfs-common
sudo systemctl enable --now iscsid
```

### Réglages système (inotify)

Sans cela, au-delà de quelques dizaines de pods : `Failed to allocate
directory watch: Too many open files` (journalctl, `kubectl logs -f`,
contrôleurs, Longhorn). La limite par défaut `fs.inotify.max_user_instances`
vaut 128 et est partagée par tous les processus root du nœud.

```bash
sudo ./scripts/k3s-node-tuning.sh --apply --only inotify
# équivalent manuel :
sudo tee /etc/sysctl.d/99-k3s.conf >/dev/null <<'SYSCTL'
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 1048576
fs.inotify.max_queued_events = 16384
SYSCTL
sudo sysctl --system | grep inotify
```

Les valeurs s'appliquent à chaud ; redémarrer k3s (et `systemd-journald` si
besoin) pour que les processus déjà en échec réessaient.

---

## Ajouter un nœud : script interactif

Sur le **nouveau** nœud (Ubuntu) :

```bash
curl -fsSLo k3s-join.sh https://raw.githubusercontent.com/ekozan/agrocd-home/main/scripts/k3s-join.sh
sudo bash k3s-join.sh
```

À chaque question, `q` quitte (rien n'est modifié avant la confirmation
finale). La forme `curl … | sudo bash` marche aussi, mais `Ctrl+C` peut y être
bloqué par `sudo` (option `use_pty` des Ubuntu récents) : utiliser `q`.

Le script demande le token (`sudo cat /var/lib/rancher/k3s/server/token` sur
un master), propose les IPv4/IPv6 de la machine (adresses IPv6 temporaires
écartées), le rôle (agent ou master), le master à contacter et la version k3s,
affiche un récapitulatif, puis seulement après confirmation : paquets
Longhorn, inotify, `config.yaml` + `registries.yaml` (cache Zot), installation
de k3s à la même version que le cluster. Ensuite : voisin BGP sur l'OPNsense et
IP ajoutée à `--nodes` d'UFW sur tous les nœuds (rappelés en fin de script).

> `curl | sudo bash` exécute en root ce qui est sur `main` : quiconque peut
> pousser sur `main` peut exécuter du code sur le nouveau nœud. Pour figer la
> version exécutée, remplacer `main` par un SHA de commit dans l'URL.

Le détail manuel des étapes suit.

## 2. Installation k3s

Traefik et ServiceLB (klipper) sont désactivés : Traefik 3 est déployé par
ArgoCD (`init/00-traefik3.yaml`) et MetalLB fournit les LoadBalancer.

Choisir une version k3s **encore supportée** (l'ancienne doc figeait
`v1.30.7+k3s1`, fin de support) et la même sur tous les nœuds.

```bash
K3S_VERSION="v1.31.14+k3s1"  # version du cluster au 03/12/2026
COMMON_ARGS="--disable traefik,servicelb \
  --cluster-cidr=10.42.0.0/16,2001:cafe:42:0::/56 \
  --service-cidr=10.43.0.0/16,2001:cafe:42:1::/112 \
  --kube-proxy-arg=nodeport-addresses=127.0.0.1/32,::1/128"
```

> `nodeport-addresses` restreint les NodePorts à la loopback : aucun port
> 30000-32767 n'est joignable depuis le réseau (UFW ne peut pas les filtrer).
> Les IP MetalLB ne sont pas concernées. Les **deux** familles doivent être
> listées : une famille absente de la liste signifie « toutes les adresses ».

Premier master (initialise etcd embarqué) :

```bash
curl -sfL https://get.k3s.io | K3S_KUBECONFIG_MODE="644" \
  INSTALL_K3S_VERSION="$K3S_VERSION" \
  sh -s - server --cluster-init $COMMON_ARGS
```

Masters suivants (le token est dans `/var/lib/rancher/k3s/server/token` du
premier nœud) :

```bash
curl -sfL https://get.k3s.io | K3S_KUBECONFIG_MODE="644" \
  INSTALL_K3S_VERSION="$K3S_VERSION" K3S_TOKEN="$TOKEN" \
  sh -s - server --server https://10.5.0.80:6443 $COMMON_ARGS
```

> `--cluster-init` ne doit être passé **qu'au premier** nœud ; les suivants
> rejoignent via `--server`.

### Cache d'images entre nœuds (miroir de registre intégré)

k3s embarque [Spegel](https://docs.k3s.io/installation/registry-mirror) : une
image déjà présente sur un nœud est servie aux autres en P2P au lieu d'être
re-téléchargée depuis Docker Hub / ghcr.io (limites de débit, pannes amont,
redémarrage plus rapide d'un nœud). Rien à déployer dans le cluster.

```bash
sudo ./scripts/k3s-node-tuning.sh --only registry                    # aperçu
sudo ./scripts/k3s-node-tuning.sh --apply --only registry --restart  # un nœud à la fois
```

Le script écrit `/etc/rancher/k3s/registries.yaml` (registres partagés :
`docker.io`, `ghcr.io`, `registry.k8s.io`, `quay.io`) et ajoute
`embedded-registry: true` à `config.yaml` sur les servers. Un
`registries.yaml` existant n'est pas écrasé sans `--force`.

| Point | Détail |
|-------|--------|
| Ports | 5001/tcp (P2P) et 6443/tcp entre nœuds, ouverts par `scripts/ufw-k3s-node.sh` |
| Pas un cache persistant | Seules les images **présentes** sur au moins un nœud sont partagées. Le GC d'images du kubelet et `scripts/clean-master-node.sh --only images` les retirent ; si tous les nœuds ont purgé une image, elle revient de l'upstream |
| `latest` | Jamais partagé (les images du repo sont épinglées) |
| Sécurité | Accès authentifié (certificats de la CA du cluster, clé P2P). Le modèle suppose une **confiance égale entre nœuds** : un nœud compromis peut servir une image piégée aux autres pour un même tag. Épingler par digest les images sensibles |
| Vérifier | `sudo k3s crictl pull <image>` sur un nœud puis sur un autre : le second doit être quasi instantané ; `journalctl -u k3s \| grep -i spegel` |

### Cache persistant : Zot sur le NAS (`10.10.0.245`)

Spegel ne partage que ce qui est encore sur un nœud. Le registre **Zot** du
NAS garde une copie de chaque image tirée : elle survit aux purges, aux
réinstallations de nœuds et aux pannes ou limites de Docker Hub.

Le script configure par défaut chaque registre avec l'endpoint Zot et un
**préfixe** égal au nom du registre (`--cache URL` pour changer l'URL,
`--no-cache` pour s'en passer) :

```yaml
mirrors:
  docker.io:
    endpoint:
      - "http://10.10.0.245:5000"      # ⚠️ port à vérifier
    rewrite:
      "^(.*)$": "docker.io/$1"         # library/nginx → docker.io/library/nginx
  ghcr.io:
    endpoint:
      - "http://10.10.0.245:5000"
    rewrite:
      "^(.*)$": "ghcr.io/$1"
  # … registry.k8s.io, quay.io
```

Ordre de recherche de containerd : **autres nœuds** (Spegel) → **Zot** →
**registre d'origine** (secours automatique si le NAS est arrêté).

Côté Zot, l'extension `sync` doit télécharger **à la demande** et ranger
chaque amont sous le préfixe correspondant (extrait de `config.json`) :

```json
"extensions": {
  "sync": {
    "enable": true,
    "registries": [
      { "urls": ["https://registry-1.docker.io"], "onDemand": true, "tlsVerify": true,
        "content": [{ "prefix": "**", "destination": "/docker.io" }] },
      { "urls": ["https://ghcr.io"], "onDemand": true, "tlsVerify": true,
        "content": [{ "prefix": "**", "destination": "/ghcr.io" }] },
      { "urls": ["https://registry.k8s.io"], "onDemand": true, "tlsVerify": true,
        "content": [{ "prefix": "**", "destination": "/registry.k8s.io" }] },
      { "urls": ["https://quay.io"], "onDemand": true, "tlsVerify": true,
        "content": [{ "prefix": "**", "destination": "/quay.io" }] }
    ]
  }
}
```

Docker Hub : ajouter `"credentialsFile"` (compte gratuit) relève la limite de
téléchargements anonymes. Si ton Zot range déjà les images autrement (une
instance ou un port par amont, sans préfixe), adapter les `rewrite` ou les
endpoints dans `registries.yaml`.

Vérifier depuis un nœud :

```bash
curl -s http://10.10.0.245:5000/v2/ && echo OK                    # API Zot
curl -s http://10.10.0.245:5000/v2/docker.io/library/alpine/tags/list
sudo k3s crictl pull docker.io/library/alpine:3.20                # passe par Zot
curl -s http://10.10.0.245:5000/v2/_catalog                       # l'image doit apparaître
```

> Le flux nœuds → NAS est en HTTP clair sur le LAN (comme OpenBao). Les
> images sont publiques, mais un équipement du LAN pourrait en servir une
> modifiée. Avec un certificat sur Zot, passer en `https://` et déclarer la
> CA dans `registries.yaml` (`configs: {"10.10.0.245:5000": {tls: {ca_file: …}}}`).

Récupérer le kubeconfig :

```bash
scp kube1:/etc/rancher/k3s/k3s.yaml ~/.kube/config
sed -i 's/127.0.0.1/kube1/' ~/.kube/config
```

> etcd à 2 nœuds n'a **pas** de tolérance de panne (quorum = 2). Un
> troisième master (même léger) est nécessaire pour survivre à la perte d'un
> nœud.

---

## 3. MetalLB (BGP + BFD)

MetalLB n'est pas (encore) géré par ArgoCD. Il est utilisé notamment par
`chat/element-call.yaml` (média WebRTC UDP 7882 / TCP 7881).

```bash
helm repo add metallb https://metallb.github.io/metallb
helm upgrade --install metallb metallb/metallb \
  -n metallb-system --create-namespace \
  --set speaker.frr.enabled=true        # mode FRR requis pour BFD
```

```yaml
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: home
  namespace: metallb-system
spec:
  addresses:
    - 10.99.0.0/24        # À VÉRIFIER
    - fc00:99::/32        # À VÉRIFIER
  avoidBuggyIPs: true
---
apiVersion: metallb.io/v1beta1
kind: BFDProfile
metadata:
  name: std
  namespace: metallb-system
spec:
  receiveInterval: 300
  transmitInterval: 300
  detectMultiplier: 3
---
apiVersion: metallb.io/v1beta2
kind: BGPPeer
metadata:
  name: firewall-v4
  namespace: metallb-system
spec:
  myASN: 65002            # À VÉRIFIER
  peerASN: 65000          # À VÉRIFIER
  peerAddress: 10.5.0.1   # OPNsense (passerelle des nœuds)
  bfdProfile: std
  # Ne PAS fixer routerID : chaque speaker doit utiliser l'IP de son nœud.
  # L'ancienne config avait router-id = IP du pare-feu → session BGP/BFD KO.
---
apiVersion: metallb.io/v1beta1
kind: BGPAdvertisement
metadata:
  name: home
  namespace: metallb-system
spec:
  ipAddressPools:
    - home
  peers:
    - firewall-v4
```

> IPv6 : l'ancienne config déclarait un second `BGPPeer` vers
> `2a01:e0a:a66:5141::2`. À réintroduire seulement si le pool IPv6 est
> réellement annoncé (le préfixe `fc00::/7` n'est pas routable sur Internet).

### Côté OPNsense (Routing → BGP, plugin `os-frr`)

Équivalent FRR attendu :

```
router bgp 65000
 bgp router-id 10.5.0.1
 no bgp ebgp-requires-policy
 neighbor metallb peer-group
 neighbor metallb remote-as 65002
 neighbor metallb bfd
 neighbor <IP kube1> peer-group metallb
 neighbor <IP kube2> peer-group metallb
 address-family ipv4 unicast
  neighbor metallb activate
 exit-address-family
!
bfd
 profile std
  detect-multiplier 3
  receive-interval 300
  transmit-interval 300
```

Le pare-feu **reçoit** les /32 annoncés par MetalLB : il n'a pas besoin
d'annoncer lui-même `network 10.99.0.0/24`.

Diagnostic :

```bash
SPEAKER=$(kubectl -n metallb-system get pod -l app.kubernetes.io/component=speaker -o name | head -1)
kubectl -n metallb-system exec "$SPEAKER" -c frr -- vtysh -c "show bgp summary"
kubectl -n metallb-system exec "$SPEAKER" -c frr -- vtysh -c "show bfd peers brief"
```

---

## 4. Longhorn

Classe de stockage `longhorn` utilisée par `dev/kasm.yaml` et `dev/kelos/*`.
Également non géré par ArgoCD à ce jour.

```bash
helm repo add longhorn https://charts.longhorn.io
helm upgrade --install longhorn longhorn/longhorn \
  -n longhorn-system --create-namespace
```

Le nettoyage des volumes orphelins est couvert par
[`scripts/clean-master-node.sh`](../scripts/clean-master-node.sh)
(`--only longhorn`).

---

## 5. ArgoCD

```bash
kubectl create namespace argocd
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
```

Puis suivre la section **Installation** du [README](../README.md)
(`appproject.yaml`, `init.yaml`, `infra.yaml`, `dev.yaml`, `chat.yaml`).

---

## Vérifier l'existant

À lancer sur le cluster pour remplacer les `À VÉRIFIER` par les vraies
valeurs :

```bash
kubectl get nodes -o wide                                   # IP + version k3s
ssh kube1 'sudo cat /etc/systemd/system/k3s.service'        # flags d'install
kubectl get svc -n default kubernetes -o jsonpath='{.spec.clusterIPs}'
helm list -A | grep -Ei 'metallb|longhorn'                  # versions installées
kubectl -n metallb-system get ipaddresspools,bgppeers,bfdprofiles,bgpadvertisements -o yaml
kubectl get sc
```

---

## Pistes

- Passer MetalLB et Longhorn sous ArgoCD (Application dans `init/`, wave
  négative) une fois les valeurs ci-dessus confirmées — en adoptant les
  releases Helm existantes plutôt qu'en réinstallant.
- Ajouter un troisième master pour un quorum etcd tolérant aux pannes.
