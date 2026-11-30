# SimpleLogin — alias e-mail @ffd.link

Service d'alias e-mail anonymes ([SimpleLogin](https://github.com/simple-login/app), auto-hébergé).

| Élément | Valeur |
|---------|--------|
| UI / API | `https://sl.ffd.link` |
| Domaine des alias | `ffd.link` (apex) → `xxx@ffd.link` |
| MX | `mx.ffd.link` → NAT 25/TCP → LoadBalancer MetalLB `simplelogin-smtp` |
| Images | `simplelogin/app-ci:v4.83.7`, `simplelogin/postfix:4.4.0` |
| Base | `pg-main` / base + rôle `simplelogin` (TLS verify-full côté app) |
| Envoi sortant | Postfix → smarthost SMTP (`RELAY_*`, OpenBao) |
| Login | Zitadel OIDC (« Connect with OIDC ») |

Déployé par `infra/15-simplelogin.yaml` (wave 15). Namespace créé par
`infra/init/ns.yaml`, NetworkPolicies dans `infra/network-policies/simplelogin.yaml`.

```
Internet ──:25──> MetalLB ──> postfix ──pgsql──> pg-main (alias/domaines ?)
                                 └──:20381──> email-handler ──:25──> postfix ──> smarthost ──> destinataire
Navigateur ──> Traefik ──> sl.ffd.link (web :7777)        job-runner (tâches de fond)
```

> ⚠️ Le MX de **ffd.link** pointe désormais vers SimpleLogin : toute autre
> messagerie existante sur `@ffd.link` cesse de recevoir.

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
bao kv put kv/kubernetes/simplelogin/relay host=smtp-relay.brevo.com port=587 username=XXX password=XXX
```

```bash
bao kv put kv/kubernetes/simplelogin/zitadel client_id=XXX client_secret=XXX
```

### 2. Application OIDC Zitadel

Application Web, flux *Code*, auth *Basic/Post* (avec secret) :

- Redirect URI : `https://sl.ffd.link/auth/oidc/callback`
- Post-logout : `https://sl.ffd.link/`
- Cocher *User Info inside ID Token* (l'e-mail doit être présent).

### 3. DNS (zone ffd.link, OVH)

| Nom | Type | Valeur |
|-----|------|--------|
| `mx.ffd.link.` | A | IP publique du homelab |
| `ffd.link.` | MX | `10 mx.ffd.link.` |
| `dkim._domainkey.ffd.link.` | TXT | `v=DKIM1; k=rsa; p=<clé publique>` (cf. commande ci-dessous) |
| `ffd.link.` | TXT | `v=spf1 mx include:<spf du smarthost> ~all` |
| `_dmarc.ffd.link.` | TXT | `v=DMARC1; p=quarantine; adkim=r; aspf=r` |

```bash
sed "s/-----BEGIN PUBLIC KEY-----/v=DKIM1; k=rsa; p=/" dkim.pub.key | sed 's/-----END PUBLIC KEY-----//' | tr -d '\n'
```

Le domaine expéditeur doit aussi être **validé chez le smarthost** (souvent un
enregistrement DKIM/TXT supplémentaire propre au fournisseur). Le PTR de l'IP
publique n'a d'importance que pour la réception (pas d'envoi direct).

### 4. Réseau

- Le Service `simplelogin-smtp` (LoadBalancer) reçoit une IP MetalLB :
  `kubectl -n simplelogin get svc simplelogin-smtp`. La figer via l'annotation
  `metallb.universe.tf/loadBalancerIPs`, puis NAT **25/TCP** du routeur → cette IP.
- `externalTrafficPolicy: Local` préserve l'IP source : indispensable, car
  Postfix autorise le relais depuis `10.42.0.0/16` (pods). Si le routeur fait du
  masquerade (SNAT) vers une IP de ce réseau, le serveur devient un open relay.
  Tester : `swaks --to test@gmail.com --server mx.ffd.link` depuis l'extérieur
  doit être **refusé** (`Relay access denied`).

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
