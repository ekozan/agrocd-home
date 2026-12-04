# SimpleLogin — alias e-mail @ffd.link

Service d'alias e-mail anonymes ([SimpleLogin](https://github.com/simple-login/app), auto-hébergé),
adossé au **serveur Mailu existant** (VPS) pour la réception et l'envoi.

| Élément | Valeur |
|---------|--------|
| UI / API | `https://sl.ffd.link` |
| Domaine des alias | `ffd.link` (apex) → `xxx@ffd.link` |
| MX de `ffd.link` | Mailu (« relayed domain » → Postfix SimpleLogin via NetBird) |
| Postfix SimpleLogin | ClusterIP `simplelogin/simplelogin-postfix` :25, joint par le tunnel NetBird (rien d'exposé) |
| Envoi sortant | Postfix → Mailu submission 587 (compte dédié, « Allow spoofing ») |
| Images | `simplelogin/app-ci:v4.83.7`, `simplelogin/postfix:4.4.0` |
| Base | `pg-main` / base + rôle `simplelogin` (TLS verify-full côté app) |
| Login | Zitadel OIDC (« Connect with OIDC ») |

Déployé par `infra/15-simplelogin.yaml` (wave 15). Namespace créé par
`infra/init/ns.yaml`, NetworkPolicies dans `infra/network-policies/simplelogin.yaml`.

```
Réception
  Expéditeur ──MX ffd.link──> Mailu (VPS, antispam)
     ──relayed domain, tunnel NetBird──> netbird-k8s-router ──> postfix (ClusterIP :25)
     ──pgsql──> pg-main (l'alias existe ?) ──> email-handler :20381

Envoi (transfert vers ta vraie boîte, réponses depuis un alias)
  email-handler ──(DKIM)──> postfix ──:587 authentifié──> Mailu ──> destinataire

Navigateur ──> Traefik ──> sl.ffd.link (web :7777)        job-runner (tâches de fond)
```

## Prérequis (avant le 1er sync)

### 1. Secrets OpenBao (`kv/`)

```bash
# Clé DKIM (garder dkim.pub.key pour le DNS)
openssl genrsa -traditional -out dkim.key 2048
openssl rsa -in dkim.key -pubout -out dkim.pub.key
```

```bash
bao kv put kv/kubernetes/simplelogin/dkim private_key=@dkim.key
```

```bash
bao kv put kv/kubernetes/simplelogin/app flask_secret="$(openssl rand -hex 32)" partner_api_token_secret="$(openssl rand -hex 32)"
```

```bash
bao kv put kv/kubernetes/simplelogin/relay host=<hostname Mailu> port=587 username=simplelogin@<domaine géré par Mailu> password=XXX
```

```bash
bao kv put kv/kubernetes/simplelogin/zitadel client_id=XXX client_secret=XXX
```

### 2. Mailu

1. **Relayed domain** (*Admin → Relayed domains → Add*) : domaine `ffd.link`,
   remote host = **ClusterIP du Service `simplelogin-postfix`** (cf. § NetBird).
   Mailu accepte alors le courrier de `ffd.link` (avec son antispam) et le
   transmet à SimpleLogin à travers le tunnel.
2. **Compte d'envoi** : créer un utilisateur sur un **autre** domaine géré par
   Mailu (pas `ffd.link`, qui est relayé), p.ex. `simplelogin@<domaine Mailu>`, avec
   **« Allow spoofing »** coché : SimpleLogin envoie depuis des reverse-alias
   `*@ffd.link` et des adresses de bounce, refusées sinon
   (`Sender address rejected: not owned by user`). Ses identifiants vont dans
   `kv/kubernetes/simplelogin/relay`.
3. Mailu ne vérifie pas les destinataires d'un domaine relayé : un alias
   inexistant est refusé par le Postfix SimpleLogin et Mailu renvoie un bounce
   à l'expéditeur (comportement attendu).

### 3. Application OIDC Zitadel

Application Web, flux *Code*, auth *Basic/Post* (avec secret) :

- Redirect URI : `https://sl.ffd.link/auth/oidc/callback`
- Post-logout : `https://sl.ffd.link/`
- Cocher *User Info inside ID Token* (l'e-mail doit être présent).

### 4. DNS (zone ffd.link, OVH)

| Nom | Type | Valeur |
|-----|------|--------|
| `ffd.link.` | MX | `10 <hostname MX de Mailu>.` |
| `dkim._domainkey.ffd.link.` | TXT | `v=DKIM1; k=rsa; p=<clé publique>` (cf. commande ci-dessous) |
| `ffd.link.` | TXT | `v=spf1 mx -all` (le MX = Mailu = serveur d'envoi ; un seul TXT SPF par nom) |
| `_dmarc.ffd.link.` | TXT | `v=DMARC1; p=quarantine; adkim=r; aspf=r` |

Le MX de l'apex n'affecte pas les sous-domaines `*.ffd.link` (Traefik) ni le
challenge ACME DNS-01 (`_acme-challenge`).

```bash
sed "s/-----BEGIN PUBLIC KEY-----/v=DKIM1; k=rsa; p=/" dkim.pub.key | sed 's/-----END PUBLIC KEY-----//' | tr -d '\n'
```

Les mails sortants sont signés DKIM par SimpleLogin (`d=ffd.link`) ; Mailu
ne signe que ses propres domaines, il ne touche pas à cette signature.

`EMAIL_SERVERS_WITH_PRIORITY` (`config.yaml`) vaut `mx.ffd.link.` : le remplacer
par le hostname MX réel de Mailu. Il n'est affiché qu'aux domaines
personnalisés, qui doivent alors aussi être ajoutés en relayed domain dans Mailu.

### 5. NetBird (Mailu → Postfix)

Même principe que les services du reverse proxy NetBird (cf. `infra/netbird/README.md`).
Les règles côté NetBird sont créées par **`netbird-policy.sh`** (API REST, idempotent) :

- groupe `mailu` + setup key one-off (24 h) pour enrôler le VPS ;
- groupe `simplelogin-postfix` contenant la ressource `<ClusterIP>/32` du Network
  routé par `netbird-k8s-router` ;
- politique `mailu-to-simplelogin-smtp` : `mailu` → `simplelogin-postfix`, **TCP 25 uniquement**.

```bash
NB_TOKEN=nbp_xxx ./infra/simplelogin/netbird-policy.sh
```

`NB_TOKEN` : token d'accès personnel (Dashboard → Team → Users → service user
admin → Create token). `NB_NETWORK=<nom>` s'il existe plusieurs Networks,
`NO_SETUP_KEY=1` si le VPS est déjà enrôlé (l'ajouter alors au groupe `mailu`).
La ClusterIP est lue avec `kubectl` (ou `POSTFIX_IP=<ip>`).

Cette politique protège le relais : le trafic arrive masqueradé en IP de pod
(10.42.x, dans `MYNETWORKS`), donc tout pair autorisé vers cette ressource peut
envoyer du courrier par ce Postfix. Vérifier qu'aucune politique « All → All »
n'est restée active. Côté Kubernetes, `allow-netbird-smtp`
(`infra/network-policies/simplelogin.yaml`) n'ouvre le port 25 qu'au pod
`netbird-router`.

Tests :

1. Depuis le VPS : `nc -vz <ClusterIP> 25` doit répondre (bannière Postfix).
2. Si Mailu tourne en Docker, ses conteneurs passent par l'hôte : la route
   NetBird de l'hôte s'applique (vérifier avec `docker exec` dans le conteneur
   `smtp` : `nc -vz <ClusterIP> 25`).

⚠️ La ClusterIP ne change que si le Service est supprimé puis recréé : mettre
alors à jour la ressource NetBird **et** le relayed domain Mailu.

## Premier compte

Les inscriptions sont fermées (`DISABLE_REGISTRATION=1`, ce qui bloque aussi
la création de compte via OIDC). Pour créer le premier compte :

1. Commenter `DISABLE_REGISTRATION` dans `config.yaml`, commit, sync.
2. Se connecter sur `https://sl.ffd.link` via « Connect with OIDC » (Zitadel).
3. Passer le compte en premium (quota d'alias illimité) :
   ```bash
   kubectl -n database exec -it pg-main-1 -- psql -d simplelogin -c "UPDATE users SET lifetime = TRUE;"
   ```
4. Rétablir `DISABLE_REGISTRATION`, commit, sync.

## Exploitation

- Migrations : initContainer `migrate` du Deployment `simplelogin-web`
  (`alembic upgrade head && python init_app.py`), rejoué à chaque déploiement.
- Mise à jour : bumper le tag `simplelogin/app-ci` dans `app.yaml` (les 4 occurrences).
- Logs mail : `kubectl -n simplelogin logs deploy/simplelogin-postfix -f`.
- RBL Spamhaus : via un résolveur public, les requêtes `zen.spamhaus.org`
  peuvent être refusées ; renseigner `POSTFIX_DQN_KEY` (compte DQS gratuit) si
  les logs Postfix le signalent.
