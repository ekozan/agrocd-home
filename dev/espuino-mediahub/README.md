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

Si un ESPuino ne gère pas le HTTPS, prévoir une exposition HTTP dédiée
(ex. Service LoadBalancer MetalLB) — non fait ici.

## Vérification

```bash
kubectl -n espuino-mediahub get pods,pvc,ingress
curl -s https://espuino.ffd.link/health
```

## Mise à jour

Image épinglée par digest (`latest` + tags `sha-<commit>` seulement sur ghcr.io).
Renovate propose les changements de digest.
