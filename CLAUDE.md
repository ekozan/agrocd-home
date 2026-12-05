# Consignes pour les agents (Claude Code)

## Descriptions de pull requests

Toute référence à un fichier du dépôt dans une description de PR (ou un
commentaire de PR) doit être un **lien qui fonctionne sans cloner le dépôt**,
au format `raw.githubusercontent.com` :

```
https://raw.githubusercontent.com/ekozan/agrocd-home/<sha>/<chemin>
```

- `<sha>` : SHA complet du commit de tête de la PR au moment où le texte est
  écrit (pas le nom de la branche : elle est supprimée après le merge et le
  lien casserait). Mettre les liens à jour quand la description est modifiée
  après de nouveaux commits.
- `<chemin>` : encoder les caractères spéciaux, en particulier les espaces
  (`infra/04 zitadel db.yaml` → `infra/04%20zitadel%20db.yaml`).
- Texte du lien : le chemin du fichier, ex.
  ``[`infra/jellyfin/README.md`](https://raw.githubusercontent.com/ekozan/agrocd-home/<sha>/infra/jellyfin/README.md)``.
- Pas de chemin nu (`infra/x.yaml`) ni de lien relatif dans une PR.
