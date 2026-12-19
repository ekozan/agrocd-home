# ESPuino MediaHub

Hub local qui gère, pour plusieurs ESPuino (lecteurs audio ESP32), l'association
carte RFID → contenu, sert les manifests par carte et une UI d'administration
(Flask/Gunicorn, port 8080). Projet : <https://github.com/biologist79/ESPuino-Mediahub>.

## Stockage

| Montage | PVC | Classe | Contenu |
|---------|-----|--------|---------|
| `/data` | `espuino-mediahub-data` (1 Gi, RWO) | `longhorn` | `db.json` (appareils, cartes, affectations, réglages) + `secret.key` |
| `/media` | `espuino-mediahub-media` → PV statique `espuino-mediahub-arrmedia` (ROX, **lecture seule**, Retain) | export NFS du dataset `arrmedia` (TrueNAS `10.10.0.245`) | bibliothèque audio |

Pas de base externe. Le hub ne copie ni n'écrit jamais dans `/media`.

### Export NFS `arrmedia` (TrueNAS, une fois)

Le dataset `arrmedia` est déjà partagé en SMB ; on lui ajoute un export NFS
(les deux coexistent) :

1. **Shares → NFS → Add** : chemin `/mnt/Erebor/arr/media/audiobook-enfant/clean`,
   **Read Only** coché, réseau autorisé `10.5.0.0/24` (nœuds du cluster).
2. Droits : le hub lit en UID/GID 33 (www-data). Dataset en ACL NFSv4
   (preset SMB) → soit **Mapall User** = un utilisateur qui a le droit de lire,
   soit une entrée ACL `everyone@` en lecture (Read + Traverse).
3. Chemin repris dans `spec.nfs.path` du PV `espuino-mediahub-arrmedia`
   (`espuino-mediahub.yaml`).
   ⚠️ Le chemin d'un PV est immuable : après la 1re sync, le changer impose de
   supprimer PV + PVC (ArgoCD les recrée ; les fichiers du NAS ne bougent pas).

Test depuis un nœud : `showmount -e 10.10.0.245`.

## Accès : `https://espuino.ffd.link` (LAN / NetBird uniquement)

Ingress Traefik avec le middleware `local-only` : les ESPuino du LAN doivent
pouvoir joindre le hub, donc pas de SSO devant. Définir un **mot de passe du hub**
dans l'UI (Réglages) à la première connexion. `/health` reste public.

## Accès HTTP direct pour les ESPuino : `http://<IP MetalLB>/`

Le Service `espuino-mediahub-lan` (LoadBalancer MetalLB, pool `10.99.0.0/24`)
expose le hub en HTTP simple sur le port 80, pour les ESPuino qui ne gèrent
pas le HTTPS. Restreint à `10.10.0.0/16`, `10.5.0.0/16` et `10.30.0.0/16`
(Wi-Fi IoT `hmiot`, où sont les boîtes)
(`loadBalancerSourceRanges` + NetworkPolicy) ; ne pas ouvrir de port-forward
WAN vers cette IP. Les pairs NetBird passent par `https://espuino.ffd.link`.

```bash
kubectl -n espuino-mediahub get svc espuino-mediahub-lan \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}{"\n"}'
```

Pour une IP stable (conseillé, c'est elle qu'on saisit sur les ESPuino) :
choisir une adresse libre du pool et décommenter l'annotation
`metallb.universe.tf/loadBalancerIPs` du Service. Optionnel : un enregistrement
DNS local (OPNsense, ex. `espuino.lan`) vers cette IP.

## Vérification

```bash
kubectl -n espuino-mediahub get pods,pvc,ingress
curl -s https://espuino.ffd.link/health
curl -s http://<IP MetalLB>/health
```

## Mise à jour

Image épinglée par digest (`latest` + tags `sha-<commit>` seulement sur ghcr.io).
Renovate propose les changements de digest.
