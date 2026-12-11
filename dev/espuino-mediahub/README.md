# ESPuino MediaHub

Hub local qui gère, pour plusieurs ESPuino (lecteurs audio ESP32), l'association
carte RFID → contenu, sert les manifests par carte et une UI d'administration
(Flask/Gunicorn, port 8080). Projet : <https://github.com/biologist79/ESPuino-Mediahub>.

## Stockage

| Montage | PVC | Classe | Contenu |
|---------|-----|--------|---------|
| `/data` | `espuino-mediahub-data` (1 Gi, RWO) | `longhorn` | `db.json` (appareils, cartes, affectations, réglages) + `secret.key` |
| `/media` | `espuino-mediahub-media` (50 Gi, RWX, **lecture seule**) | `freenas-nfs-csi` | bibliothèque audio |

Pas de base externe. Le hub ne copie ni n'écrit jamais dans `/media` : déposer
les fichiers audio dans le dataset TrueNAS créé par democratic-csi pour le PVC
`espuino-mediahub-media` (nom visible via `kubectl get pv`).

## Accès : `https://espuino.ffd.link` (LAN / NetBird uniquement)

Ingress Traefik avec le middleware `local-only` : les ESPuino du LAN doivent
pouvoir joindre le hub, donc pas de SSO devant. Définir un **mot de passe du hub**
dans l'UI (Réglages) à la première connexion. `/health` reste public.

## Accès HTTP direct pour les ESPuino : `http://<IP MetalLB>/`

Le Service `espuino-mediahub-lan` (LoadBalancer MetalLB, pool `10.99.0.0/24`)
expose le hub en HTTP simple sur le port 80, pour les ESPuino qui ne gèrent
pas le HTTPS. Restreint à `10.10.0.0/16` et `10.5.0.0/16`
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
