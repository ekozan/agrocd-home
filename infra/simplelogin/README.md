# SimpleLogin — alias e-mail @ffd.link

Service d'alias e-mail anonymes ([SimpleLogin](https://github.com/simple-login/app), auto-hébergé),
adossé au **serveur Mailu existant** (VPS) pour la réception et l'envoi.

| Élément | Valeur |
|---------|--------|
| UI / API | `https://sl.ffd.link` |
| Domaine des alias | `ffd.link` (apex) → `xxx@ffd.link` |
| MX de `ffd.link` | Mailu (« relayed domain » → `sl-mx.ffd.link`) |
| Postfix SimpleLogin | `sl-mx.ffd.link` → NAT routeur → LoadBalancer MetalLB `simplelogin-smtp` :25 |
| Envoi sortant | Postfix → Mailu submission 587 (compte dédié, « Allow spoofing ») |
| Images | `simplelogin/app-ci:v4.83.7`, `simplelogin/postfix:4.4.0` |
| Base | `pg-main` / base + rôle `simplelogin` (TLS verify-full côté app) |
| Login | Zitadel OIDC (« Connect with OIDC ») |

Déployé par `infra/15-simplelogin.yaml` (wave 15). Namespace créé par
`infra/init/ns.yaml`, NetworkPolicies dans `infra/network-policies/simplelogin.yaml`.

```
Expéditeur ──MX──> Mailu (VPS, antispam) ──relay ffd.link──> sl-mx.ffd.link (NAT)
   ──> MetalLB ──> postfix ──pgsql──> pg-main (alias existe ?)
                     └──:20381──> email-handler ──(DKIM)──:25──> postfix ──:587──> Mailu ──> destinataire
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
   remote host `sl-mx.ffd.link` (ajouter le port si le NAT n'est pas sur 25,
   p.ex. `sl-mx.ffd.link:2525`). Mailu accepte alors le courrier de
   `ffd.link` (avec son antispam) et le transmet à SimpleLogin.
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
| `sl-mx.ffd.link.` | A | IP publique du homelab (cible du relais Mailu) |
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

### 5. Réseau

- Le Service `simplelogin-smtp` (LoadBalancer) reçoit une IP MetalLB :
  `kubectl -n simplelogin get svc simplelogin-smtp`. La figer via l'annotation
  `metallb.universe.tf/loadBalancerIPs`, puis NAT routeur
  **<port public>/TCP → <IP MetalLB>:25**. Si le FAI bloque le 25 entrant,
  prendre un autre port public (2525) et l'indiquer dans le relayed domain Mailu.
- Ne laisser passer que Mailu : filtrer l'IP du VPS sur la règle NAT et/ou
  décommenter `loadBalancerSourceRanges` (`postfix.yaml`) et restreindre
  l'`ipBlock` de `allow-smtp-internet` (`infra/network-policies/simplelogin.yaml`).
- `externalTrafficPolicy: Local` préserve l'IP source : indispensable, car
  Postfix autorise le relais depuis `10.42.0.0/16` (pods). Si le routeur fait du
  masquerade (SNAT) vers une IP de ce réseau, le serveur devient un open relay.
  Tester depuis l'extérieur : `swaks --to test@gmail.com --server sl-mx.ffd.link`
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
