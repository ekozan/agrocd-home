# Portail

Page d'accueil des services du homelab : login Zitadel, puis les liens vers les
apps, filtrés selon les rôles du compte. Un seul binaire Go, HTML et CSS
embarqués, sans JavaScript ni base de données (session dans un cookie chiffré,
12 h).

Le portail affiche des liens, il **ne protège pas** les apps : masquer une
catégorie ne bloque pas son URL, et chaque app garde son propre login.

## Aperçu local

```bash
cd portail
PORTAIL_CONFIG=../dev/portail/apps.yaml go run . -dev            # vue admin
PORTAIL_CONFIG=../dev/portail/apps.yaml go run . -dev -dev-roles=  # vue sans rôle
```

Puis <http://127.0.0.1:8080>. `-dev` saute le login et n'écoute que sur 127.0.0.1.
Tests : `go test ./...`.

## Ajouter une app

Modifier [`dev/portail/apps.yaml`](../dev/portail/apps.yaml). Une nouvelle icône
est un SVG monochrome 24x24 dans `web/icons/` (logos : simple-icons, CC0) et
demande de reconstruire l'image.

## Mise en service

1. **Zitadel** : dans un projet, créer une application *Web*, méthode **PKCE**.
   - Redirect URI : `https://portail.ffd.link/oidc/callback`
   - Post logout URI : `https://portail.ffd.link/`
   - Token settings : cocher **User roles inside ID Token**.
   - Projet : créer le rôle `admin`, cocher **Assert Roles on Authentication**,
     puis donner le rôle aux comptes voulus (*Authorizations*).
     Pour réserver le portail aux comptes ayant un rôle : **Check authorization
     on Authentication**.
2. **OpenBao** :
   ```bash
   bao kv put -mount=kv kubernetes/portail/zitadel \
     client_id="<CLIENT_ID>" session_key="$(openssl rand -hex 32)"
   ```
3. **Image** (paquet ghcr.io à rendre public, ou ajouter un `imagePullSecret`) :
   ```bash
   docker build -t ghcr.io/ekozan/portail:0.1.0 portail
   docker push ghcr.io/ekozan/portail:0.1.0
   ```
4. **ArgoCD** : `git mv dev/disabled/portail.yaml dev/portail.yaml`, puis merger.

Accès : LAN et NetBird (`local-only-cluster`), comme la plupart des apps listées.
Un rôle ajouté ou retiré est pris en compte à la connexion suivante.
