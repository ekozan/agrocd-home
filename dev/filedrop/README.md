# filedrop

Partage de fichiers entre navigateurs, en WebRTC
([mat-sz/filedrop](https://github.com/mat-sz/filedrop)). Le serveur ne sert que
la page et la mise en relation : les fichiers vont directement d'un appareil à
l'autre. Aucune donnée conservée, pas de PVC, pas de secret.

Accès : <https://filedrop.ffd.link>, LAN et NetBird uniquement (`local-only`).
Pas de compte utilisateur.

## Après le premier merge (une seule fois)

Le projet ne publie pas d'image. Le workflow
[`filedrop-image`](../../.github/workflows/filedrop-image.yaml) la construit et la
pousse sur `ghcr.io/ekozan/filedrop`, où un nouveau paquet est **privé** par
défaut. Le pod reste donc en `ImagePullBackOff` jusqu'à ceci :

1. Attendre la fin du workflow (onglet Actions).
2. GitHub → profil → **Packages** → `filedrop` → **Package settings** →
   **Change visibility** → **Public**.

Le pod démarre ensuite seul (sinon :
`kubectl -n filedrop rollout restart deploy/filedrop`).

## Mise à jour

Le tag de l'image est le commit amont. Remplacer ce commit dans
`filedrop.yaml` : la PR vérifie que l'image se construit et démarre, le merge la
publie. L'ancien pod continue de servir tant que la nouvelle image n'est pas
disponible.

## Limites

- **Même VLAN** : les navigateurs masquent leur IP locale derrière un nom mDNS
  (`.local`), qui n'est pas résolu d'un VLAN à l'autre ni à travers NetBird. Entre
  deux réseaux, le transfert peut donc échouer ; il faudrait un serveur TURN
  (`TURN_SERVER`, `TURN_MODE`, `TURN_SECRET`), non déployé ici.
- **Réseaux proposés** : filedrop regroupe les clients par adresse IP, ici celle
  du pod Traefik. Il y en a un par nœud : deux appareils passés par des nœuds
  différents ne se proposent pas mutuellement leur réseau. Saisir alors le même
  nom de réseau, ou utiliser le QR code / le lien.
- **STUN** : valeur par défaut du projet (`stun1.l.google.com`). Le STUN de
  NetBird n'est pas joignable depuis le LAN (split DNS, voir
  [`infra/netbird/README.md`](../../infra/netbird/README.md)).
