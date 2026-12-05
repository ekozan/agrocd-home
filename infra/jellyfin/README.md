# Jellyfin sur k3s — transcodage matériel Intel Quick Sync (i5-7500T)

| Élément | Fichier | Wave (app `infra`) |
|---------|---------|------|
| Node Feature Discovery (Helm 0.20.1) | `infra/16-node-feature-discovery.yaml` | 16 |
| Règles NFD + plugin GPU Intel 0.37.3 | `infra/17-intel-gpu.yaml` → `infra/intel-gpu/` | 17 |
| Jellyfin 10.11.11 | `infra/18-jellyfin.yaml` → `infra/jellyfin/` | 18 |
| Login OIDC Zitadel (plugin SSO 4.0.0.4) | `infra/jellyfin/oidc.yaml` + initContainer `sso-plugin` | 18 |

```
NFD worker ──labels──▶ nœud 7500T : intel.feature.node.kubernetes.io/gpu=true
                                    gpu.ffd.link/intel-igpu=hd630
intel-gpu-plugin (DaemonSet sur ces nœuds) ──▶ ressource gpu.intel.com/i915 (×2)
Jellyfin (nodeSelector hd630 + requête gpu.intel.com/i915: 1)
   └─ /dev/dri/renderD128 monté par le plugin → ffmpeg QSV / VA-API
```

L'iGPU du i5-7500T est une **HD Graphics 630** (Kaby Lake, Gen9.5, PCI
`8086:5912`). Capacités utiles à Jellyfin :

| Codec | Décodage | Encodage |
|-------|----------|----------|
| H.264 | ✅ | ✅ |
| HEVC 8 bits | ✅ | ✅ |
| HEVC 10 bits | ✅ | ❌ |
| VP9 8/10 bits | ✅ | ❌ (Jellyfin n'encode pas en VP9) |
| MPEG-2, VC-1 | ✅ | — |
| AV1 | ❌ (logiciel) | ❌ |

Un 7500T tient en général plusieurs transcodages 1080p simultanés, et 1 à 2
flux 4K HDR → SDR avec tone mapping.

---

## 1. Prérequis sur chaque nœud 7500T

```bash
# Pilote i915 chargé et nœud de rendu présent
lsmod | grep i915
ls -l /dev/dri/                      # card0 + renderD128, groupe render
lspci -nn | grep -i vga              # … [8086:5912] → HD 630

# GID du groupe render : doit être LE MÊME sur tous les nœuds 7500T
getent group render                  # attendu : render:x:991:
```

Reporter ce GID dans `supplementalGroups` de `infra/jellyfin/jellyfin.yaml`
(valeur actuelle `991`). S'il diffère d'un nœud à l'autre, l'aligner
(`groupmod -g <gid> render` puis redémarrage) ou garder le nœud hors de
Jellyfin.

### Firmware GuC/HuC (encodage « Low-Power »)

Sur Kaby Lake, l'encodeur basse consommation (VDEnc) exige le firmware HuC,
chargé seulement avec `enable_guc=2` :

```bash
echo "options i915 enable_guc=2" | sudo tee /etc/modprobe.d/i915.conf
sudo update-initramfs -u && sudo reboot      # un nœud à la fois (drain)
# Vérifier :
sudo cat /sys/kernel/debug/dri/0/gt/uc/huc_info | head -3   # status: RUNNING
sudo dmesg | grep -iE "huc|guc"
```

Firmware absent : paquet `linux-firmware` (Ubuntu). Sans HuC, laisser
**« Enable Intel Low-Power encoders »** décoché dans Jellyfin (§ 3).

> Ubuntu Server ne charge parfois pas `i915` sans écran branché si le BIOS
> désactive l'iGPU « headless » : vérifier dans le BIOS que l'iGPU est
> **activé** (pas « Auto ») et la mémoire partagée ≥ 64 Mo.

## 2. Valeurs à vérifier avant le merge (`⚠️ À VÉRIFIER`)

| Valeur | Fichier | Défaut |
|--------|---------|--------|
| GID `render` des nœuds | `jellyfin.yaml` → `supplementalGroups` | `991` (relevé) — à revérifier sur chaque nœud 7500T |
| UID/GID qui lisent les médias | `jellyfin.yaml` → `runAsUser/runAsGroup/fsGroup` | `568` (`apps` TrueNAS) |
| Export NFS des médias | `jellyfin.yaml` → PV `jellyfin-media` | `10.10.0.245:/mnt/Erebor/arr/media` (partage TrueNAS `jellyfin-media`, NFSv3) |

Le partage NFS doit autoriser les IP des nœuds (`10.5.0.0/24`) et être lisible
par l'UID choisi. Test depuis un nœud 7500T, avec les mêmes options que le PV :

```bash
showmount -e 10.10.0.245                     # chemin exact + réseaux autorisés
sudo mount -v -t nfs -o ro,nfsvers=3,nolock 10.10.0.245:/mnt/Erebor/arr/media /mnt && ls /mnt && sudo umount /mnt
```

| Erreur de montage | Correction |
|---|---|
| `access denied by server` | TrueNAS → *Shares → NFS* → le partage → *Networks* : ajouter `10.5.0.0/24` |
| `No such file or directory` | Chemin du PV = celui de `showmount -e` |
| Timeout | Règle OPNsense `10.5.0.0/24 → 10.10.0.245` : 111 et 2049 TCP/UDP + ports `mountd` (`rpcinfo -p 10.10.0.245`) |
| `Permission denied` sur `ls` | Droits du dataset, ou *Mapall* vers le propriétaire des médias |

Tant que le montage échoue, le pod Jellyfin reste en `ContainerCreating`
(`kubectl -n jellyfin describe pod` → événement `FailedMount`) ; le reste
(NFD, plugin GPU) se déploie normalement.

AppProject : un nouveau dépôt Helm (NFD) y a été ajouté → **à réappliquer à
la main avant la sync** :

```bash
kubectl apply -f appproject.yaml
```

## 3. Vérifier le déploiement

```bash
# Labels NFD posés sur les nœuds 7500T
kubectl get nodes -L intel.feature.node.kubernetes.io/gpu,gpu.ffd.link/intel-igpu

# Plugin GPU présent sur ces nœuds, ressource annoncée
kubectl -n intel-gpu get pods -o wide
kubectl get nodes -o custom-columns='NODE:.metadata.name,GPU:.status.allocatable.gpu\.intel\.com/i915'

# Jellyfin placé sur un nœud 7500T, GPU visible et accessible
kubectl -n jellyfin get pods -o wide
kubectl -n jellyfin exec deploy/jellyfin -- ls -l /dev/dri
kubectl -n jellyfin exec deploy/jellyfin -- id                      # groupe 991 présent
kubectl -n jellyfin exec deploy/jellyfin -- /usr/lib/jellyfin-ffmpeg/vainfo --display drm --device /dev/dri/renderD128
#   → « Driver version: Intel iHD driver … » + profils VAEntrypointVLD/EncSlice
```

Puis `https://jellyfin-k3s.ffd.link` (LAN / NetBird), assistant de première
configuration, et **Tableau de bord → Lecture → Transcodage** :

| Réglage | Valeur |
|---------|--------|
| Accélération matérielle | **Intel QuickSync (QSV)** |
| Périphérique QSV | `/dev/dri/renderD128` |
| Décodage matériel | H264, HEVC, MPEG2, VC1, VP8, VP9, **HEVC 10 bits**, **VP9 10 bits** (pas AV1) |
| Encodeurs Low-Power Intel | ✅ si HuC RUNNING (§ 1), sinon ❌ |
| Autoriser l'encodage HEVC | ✅ (8 bits uniquement sur cette génération) |
| Autoriser l'encodage AV1 | ❌ |
| Tone mapping | ✅ (OpenCL), algorithme BT.2390 |
| Chemin des transcodages | `/config/cache/transcodes` (emptyDir, défaut) |

Test : lire un film en forçant une qualité basse ; dans le tableau de bord, la
session doit afficher « Transcodage (matériel) ». Côté nœud :
`sudo intel_gpu_top` (paquet `intel-gpu-tools`) → moteur *Video* actif.

## 4. Bascule depuis le Jellyfin du NAS

Le nouveau Jellyfin démarre **vide** sur `jellyfin-k3s.ffd.link` ;
`jellyfin.ffd.link` pointe toujours sur le NAS. Deux options :

- **Repartir de zéro** (le plus simple) : recréer bibliothèques et comptes ;
  l'état de lecture se perd (ou passer par un plugin d'export).
- **Migrer `/config`** : arrêter Jellyfin sur le NAS, copier son répertoire de
  configuration dans le PVC (`kubectl -n jellyfin scale deploy/jellyfin --replicas=0`,
  pod temporaire montant `jellyfin-config`, `rsync`), puis aligner les chemins
  des bibliothèques sur `/media/...`. Même version de Jellyfin des deux côtés
  (10.11.x) pour éviter une migration de base à l'envers.

Une fois validé, dans un même commit :

1. `infra/serviceredirect/ingress.yaml` : retirer la règle `jellyfin.ffd.link`
   de `homeserveringress` (et le port `jellyfin` de `nasv2.yaml` si plus utilisé) ;
2. `infra/jellyfin/jellyfin.yaml` : Ingress `host: jellyfin.ffd.link` ;
3. arrêter Jellyfin sur le NAS.

Optionnel : reverse proxy NetBird `jellyfin.proxy.ffd.link` → désormais vers
Traefik / le Service du cluster, plus vers `10.10.0.245:8096`.

## 5. Login OIDC (Zitadel)

Plugin communautaire **SSO Authentication** (9p4/jellyfin-plugin-sso,
v4.0.0.4, compatible 10.11). L'initContainer `sso-plugin` :

1. télécharge la release épinglée, vérifie son **sha256** et l'installe dans
   `/config/plugins/SSO Authentication_<version>/` (rien à faire dans le
   catalogue d'extensions) ;
2. copie la configuration du fournisseur `zitadel` (Secret `jellyfin-oidc`,
   généré par l'ExternalSecret de `oidc.yaml`) **seulement si elle n'existe
   pas encore** : le plugin réécrit lui-même ce fichier.

Sans le secret OpenBao, l'ExternalSecret reste en erreur, le Secret n'existe
pas et **le pod ne démarre pas** : créer le secret avant la sync.

### Zitadel

1. Projet `Jellyfin` → application **Web**, flux *Code*, authentification
   *Basic* (client secret). Redirect URIs (les deux pendant la validation) :
   - `https://jellyfin-k3s.ffd.link/sso/OID/redirect/zitadel`
   - `https://jellyfin.ffd.link/sso/OID/redirect/zitadel`
2. Paramètres du projet : cocher **Assert Roles on Authentication** et
   **Check authorization on Authentication** → seuls les utilisateurs ayant un
   rôle sur le projet peuvent se connecter (le plugin ne filtre pas, `Roles`
   vide).
3. Rôles du projet : `jellyfin-user`, `jellyfin-admin` ; les attribuer
   (*Authorizations*).
4. OpenBao : `kv/kubernetes/jellyfin/zitadel` `{ client_id, client_secret }`.

### Droits admin : claim `jellyfin_roles`

Zitadel publie les rôles dans `urn:zitadel:iam:org:project:roles` sous forme
d'**objet** (`{"jellyfin-admin": {...}}`) alors que le plugin attend une
**liste**. Une Action Zitadel ajoute donc un claim plat `jellyfin_roles`
(*Actions* de l'organisation, flux **Complement Token**, déclencheurs *Pre
Userinfo creation* et *Pre access token creation*) :

```js
function jellyfinRoles(ctx, api) {
  if (ctx.v1.user.grants == undefined || ctx.v1.user.grants.count == 0) {
    return;
  }
  let roles = [];
  ctx.v1.user.grants.grants.forEach(grant => {
    grant.roles.forEach(role => roles.push(role));
  });
  api.v1.claims.setClaim('jellyfin_roles', roles);
}
```

> ⚠️ À VÉRIFIER : syntaxe « Actions v1 ». Zitadel v4 la conserve mais pousse
> les Actions v2 (webhooks) ; si l'entrée *Actions* n'apparaît plus dans la
> console, il faut un petit service cible pour Actions v2.

Sans cette Action, tout le monde se connecte en **utilisateur simple** (le
plugin remet `IsAdministrator=false` à chaque connexion SSO) : garder le
compte admin local créé par l'assistant.

### Jellyfin

- **Bouton de connexion** : *Tableau de bord → Général → Image de marque →
  Avertissement de connexion* :
  ```html
  <form action="/sso/OID/start/zitadel">
    <button class="raised block emby-button button-submit">Se connecter avec FFD Link</button>
  </form>
  ```
- **Quick Connect** (*Tableau de bord → Général*) : à activer. Les applis TV
  et mobiles n'ont pas de bouton SSO : l'appli affiche un code, validé dans
  le navigateur une fois connecté (*Profil → Quick Connect*).
- Vérifier : *Tableau de bord → Extensions* → « SSO Authentication 4.0.0.4 »
  actif ; `https://<hôte>/sso/OID/start/zitadel` renvoie vers `idp.ffd.link`.

### Modifier la configuration OIDC

Soit dans l'UI du plugin (*Extensions → SSO Authentication*), soit en
repartant de Git :

```bash
kubectl -n jellyfin exec deploy/jellyfin -- rm /config/plugins/configurations/SSO-Auth.xml
kubectl -n jellyfin rollout restart deploy/jellyfin
```

(efface aussi les liens de comptes faits dans l'UI ; les comptes Jellyfin
restent, retrouvés par nom d'utilisateur).

## Dépannage

| Symptôme | Cause probable |
|----------|----------------|
| Pod Jellyfin `Pending`, `Insufficient gpu.intel.com/i915` | Plugin absent du nœud (label NFD manquant : i915 non chargé) ou iGPU déjà pris par 2 pods |
| Pod `Pending`, `didn't match node selector` | Label `gpu.ffd.link/intel-igpu` absent : vérifier `lspci -nn` (device ≠ 5912 ?) et les logs `nfd-worker` |
| `Failed to open render node` / `vaInitialize failed` | GID `render` faux dans `supplementalGroups` |
| Transcodage en échec seulement avec Low-Power | HuC non chargé (§ 1) |
| Pod bloqué en `ContainerCreating`, `FailedMount` | Montage NFS refusé (§ 2) ou Secret `jellyfin-oidc` absent (§ 5) |
| initContainer `sso-plugin` en erreur | Téléchargement GitHub impossible ou sha256 différent (release modifiée) : `kubectl -n jellyfin logs deploy/jellyfin -c sso-plugin` |
| `redirect_uri` invalide côté Zitadel | Redirect URI absente de l'application, ou `http://` (vérifier `SchemeOverride`) |
| Bibliothèque vide / `Permission denied` sur `/media` | Export NFS (réseaux autorisés) ou UID 568 sans droit de lecture |
