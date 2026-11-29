# Instance PostgreSQL centralisée `pg-main`

Une seule instance CloudNativePG héberge **une base par application**, chacune
avec son **rôle propriétaire**.

## Layout

| Fichier | Rôle |
|---------|------|
| `00-secrets-init.yaml` | Hook PostSync : génère tout Secret `basic-auth` manquant à partir de `spec.managed.roles` (répliqué vers le namespace de l'app) |
| `00-certificate.yaml` | Certificat serveur TLS (cert-manager `my-ca-issuer`) |
| `00-ca-bundle.yaml` | ConfigMap `pg-main-ca` (CA pour `verify-full` côté client) |
| `00-backup-objectstore.yaml` | Identifiants S3 (ExternalSecret) + `ObjectStore` `truenas-s3` (MinIO TrueNAS, rétention 30 j) |
| `01-cluster.yaml` | Cluster `pg-main` + **rôles** (`spec.managed.roles`) |
| `02-db-<app>.yaml` | **Une base par application** (CRD `Database`) |
| `02-backup-schedule.yaml` | `ScheduledBackup` quotidien (02:00 UTC) |
| `migration/` | Jobs `pg_dump`/`pg_restore` one-shot (**non** synchronisés par ArgoCD) |

> Le préfixe numérique des fichiers = la valeur de `argocd.argoproj.io/sync-wave`
> (0 = secrets + cert + CA, 1 = cluster, 2 = bases).

> Le rôle et la base sont **deux objets distincts** : CNPG n'a pas de CRD `Role`,
> les rôles sont un sous-champ du `Cluster`. Le rôle vit donc dans
> `01-cluster.yaml`, la base dans son propre fichier `02-db-<app>.yaml`.

> ⚠️ L'Application ArgoCD `postgres` est en `directory.recurse: false` : seuls
> les fichiers `.yaml` **à la racine** de ce dossier sont synchronisés. Garder
> les nouvelles bases ici (pas dans un sous-dossier).

## Ajouter une nouvelle application (ex. `grafana`)

> Le mot de passe est généré **automatiquement** : le hook PostSync
> `pg-secret-init` lit `spec.managed.roles` du Cluster et crée tout Secret
> `<rôle>-db` manquant à chaque sync. Aucune commande manuelle à lancer.
> (Convention : le Secret est répliqué vers le namespace homonyme du rôle —
> `grafana` → ns `grafana`. Si le namespace de l'app diffère du nom du rôle,
> ajuster l'annotation `replicator.v1.mittwald.de/replicate-to`.)

### 1. Déclarer le rôle dans `01-cluster.yaml`

Ajouter sous `spec.managed.roles` :

```yaml
      - name: grafana
        ensure: present
        login: true
        passwordSecret:
          name: grafana-db
```

### 2. Créer le fichier de la base `02-db-grafana.yaml`

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Database
metadata:
  name: grafana
  namespace: database
  annotations:
    argocd.argoproj.io/sync-wave: "2"
spec:
  name: grafana
  owner: grafana
  cluster:
    name: pg-main
  databaseReclaimPolicy: retain
```

### 3. Commit + push

ArgoCD synchronise : le hook `pg-secret-init` génère le Secret `grafana-db`
manquant, puis CNPG crée le rôle (avec ce mot de passe) et la base. L'app se
connecte via le Secret `grafana-db` sur `pg-main-rw.database.svc/grafana`.

## Variantes utiles

- **User sans nouvelle base** : étape 1 seulement (rôle dans `01-cluster.yaml`).
- **Options de rôle** (`managed.roles`) : `superuser`, `createdb`, `createrole`,
  `inRoles: [...]`, `connectionLimit`, `ensure: absent` (suppression).
- **Supprimer une base** : `ensure: absent` dans `02-db-<app>.yaml` (protégée par
  `databaseReclaimPolicy: retain` → DROP manuel requis).

## Sauvegardes (TrueNAS S3)

Plugin **Barman Cloud** (`infra/03-barman-cloud-plugin.yaml`, namespace
`cnpg-system`) : archivage **continu des WAL** + sauvegarde de base
**quotidienne**, rétention **30 jours**, vers `s3://pg-backups/pg-main/` sur le
MinIO de TrueNAS (`10.10.0.245`). Restauration possible à n'importe quel
instant des 30 derniers jours (PITR).

### Prérequis (une fois)

1. **TrueNAS** — app MinIO (ou service S3) démarrée. Noter le port de l'API S3
   et le reporter dans `endpointURL` (`00-backup-objectstore.yaml`, `9000` par
   défaut, **à vérifier**).
2. **Bucket + utilisateur dédié** (pas le compte root MinIO) :

   ```bash
   mc alias set nas http://10.10.0.245:9000 <root-user> <root-password>
   mc mb nas/pg-backups
   mc admin user add nas pg-backup '<mot-de-passe-long>'
   cat > /tmp/pg-backup.json <<'JSON'
   {"Version":"2012-10-17","Statement":[{"Effect":"Allow",
     "Action":["s3:GetObject","s3:PutObject","s3:DeleteObject","s3:ListBucket","s3:GetBucketLocation"],
     "Resource":["arn:aws:s3:::pg-backups","arn:aws:s3:::pg-backups/*"]}]}
   JSON
   mc admin policy create nas pg-backup /tmp/pg-backup.json
   mc admin policy attach nas pg-backup --user pg-backup
   ```

   Optionnel mais recommandé : activer le **versioning** ou l'**object lock** sur
   le bucket et un **snapshot ZFS** du dataset, pour qu'un attaquant disposant
   de ces identifiants (qui peuvent supprimer) ne puisse pas effacer
   l'historique.
3. **OpenBao** — chemin `kv/kubernetes/database/backup-s3` :

   ```bash
   bao kv put kv/kubernetes/database/backup-s3 \
     access_key_id=pg-backup secret_access_key='<mot-de-passe-long>'
   ```

### Mise en service

Au sync ArgoCD, l'ajout de `spec.plugins` à `pg-main` **redémarre l'instance**
(une seule instance : coupure d'environ une minute). Faire le merge à une heure
creuse. Ensuite :

```bash
kubectl -n database get objectstore truenas-s3
kubectl -n database get cluster pg-main -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")]}'
kubectl -n database get backup                 # la sauvegarde « immediate » doit passer en completed
mc ls -r nas/pg-backups/pg-main/ | head        # base.tar.gz + WAL
```

Si `ContinuousArchiving` est `False` : identifiants (ExternalSecret
`pg-backup-s3` Ready ?), endpoint, ou bucket non vide d'une ancienne tentative
(le plugin refuse d'écrire dans un `serverName` qui contient déjà des WAL
d'un autre cluster). Logs : `kubectl -n database logs pg-main-1 -c plugin-barman-cloud`.

Sauvegarde manuelle à la demande :

```bash
kubectl cnpg backup pg-main -n database --method plugin --plugin-name barman-cloud.cloudnative-pg.io
```

### Restauration

La restauration crée un **nouveau** Cluster à partir du bucket ; on ne
restaure jamais « par-dessus » `pg-main`. Exemple au 28/11 à 18:00 UTC :

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: pg-restore
  namespace: database
spec:
  instances: 1
  imageName: ghcr.io/cloudnative-pg/postgresql:16
  storage:
    size: 10Gi
    storageClass: longhorn
  bootstrap:
    recovery:
      source: pg-main-backup
      recoveryTarget:
        targetTime: "2026-11-28 18:00:00+00"   # omettre = dernier état archivé
  externalClusters:
    - name: pg-main-backup
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: truenas-s3
          serverName: pg-main
```

Vérifier les données dans `pg-restore`, puis soit basculer les applications
(Service `pg-restore-rw`), soit recréer `pg-main` avec ce même bloc
`bootstrap.recovery`. Un Cluster restauré qui archive à son tour doit utiliser
un **autre** `serverName` pour ne pas écraser l'historique d'origine.

> **Tester la restauration** au moins une fois (et après chaque montée de
> version majeure de PostgreSQL) : une sauvegarde jamais restaurée n'est pas
> une sauvegarde.
