# mcp-shell

Serveur MCP qui donne à un agent IA un accès shell **restreint** à une machine : HTTPS natif, authentification par jeton, liste blanche de commandes, journal d'audit. Un binaire statique unique, sans dépendance, à installer sur chaque serveur à maintenir.

## 1. Présentation

### Principe

```
Agent (Paperclip / Claude Code)
        │  HTTPS + Authorization: Bearer <jeton>
        ▼
mcp-shell (sur le serveur cible, utilisateur mcp-shell)
        │  filtre IP → jeton → liste noire → liste blanche
        ▼
/bin/bash -c "<commande>"   (sudo -n pour les commandes root déclarées)
```

L'agent ne détient ni clé SSH ni mot de passe : seulement l'URL et un jeton. Il ne peut exécuter que ce que la configuration autorise, et chaque appel est journalisé.

### Outils MCP exposés

| Outil | Rôle |
|---|---|
| `get_policy` | Renvoie le nom du serveur, les regex autorisées et interdites, les limites. L'agent l'appelle avant d'agir. |
| `run_command` | Exécute une commande (déclarée en écriture et destructive dans les annotations MCP : les clients peuvent exiger une approbation). Paramètres : `command`, `workdir` (optionnel, absolu), `timeout_secs` (optionnel). Renvoie `exit_code`, `stdout`, `stderr`, `truncated`, `timed_out`, `duration_ms`. Une commande refusée renvoie une erreur d'outil avec la raison. |

### Règles de filtrage

Dans l'ordre :

1. **IP** : hors `allowed_ips` → connexion fermée dès son ouverture, avant TLS et avant toute requête (y compris `/health`).
2. **Jeton** : absent ou inconnu → 401 (après 500 ms, contre la force brute).
3. **Liste noire** (`deny`) : regex cherchées dans la commande entière. Un motif trouvé = refus, quoi que dise la liste blanche.
4. **Caractères ambigus** : caractères de contrôle, espaces et chiffres non ASCII (que `\s` et `\d` accepteraient, mais que le shell lit autrement) : refusés.
5. **Expansions du shell** : `$(…)`, `` `…` ``, `<(…)`, `>(…)`, mais aussi `$VAR`, `${…}`, `$[…]`, `$'…'` : toujours refusées. Un `$` n'est accepté qu'en fin de mot (`grep "erreur$"`). Interdire `$(` ne suffirait pas : bash sait exécuter une commande à partir d'une simple expansion de variable.
6. **Redirections** `>` `<` : refusées sauf `allow_redirections = true`.
7. **Mise en arrière-plan** `&` : toujours refusée, ainsi que `&>` (`&&`, `|&`, `2>&1` restent possibles).
8. **Liste blanche** (`allow`) : la commande est découpée sur `|` `|&` `;` `&&` `||` et retour ligne. **Chaque segment** doit correspondre **entièrement** à une regex (l'ancrage `^…$` est ajouté automatiquement).

Avec `allow_all = true`, seules les règles 1 à 3 s'appliquent : voir [Modèle de sécurité et limites](#modèle-de-sécurité-et-limites).

Exemple avec `allow = ['sudo -n /usr/sbin/pct list', 'grep -i [A-Za-z0-9_]+']` :

| Commande | Résultat |
|---|---|
| `sudo -n /usr/sbin/pct list \| grep -i running` | autorisée |
| `sudo -n /usr/sbin/pct list; reboot` | refusée (`reboot`) |
| `sudo -n /usr/sbin/pct list $(id)` | refusée (substitution) |
| `sudo -n /usr/sbin/pct list \| grep -i $HOME` | refusée (expansion) |
| `sudo -n /usr/sbin/pct list &` | refusée (arrière-plan) |

Le découpage ignore les guillemets : il ne peut que rendre la vérification plus stricte.

### Exécution

- Shell lancé avec un environnement vidé (`PATH` fixé par la config, `LANG=C.UTF-8`), stdin fermé.
- **Timeout** : une échéance unique couvre l'exécution et la lecture de la sortie. À l'échéance, ou dès que le shell se termine, tout le groupe de processus est tué (le shell et ses enfants) : rien ne survit à la requête.
- **Sortie** plafonnée à `max_output_bytes` par flux ; le reste est lu et jeté.
- **Audit avant exécution** : la commande est inscrite au journal d'audit (`started`) avant d'être lancée. Si le journal ne peut pas être écrit (disque plein, droits), la commande n'est pas exécutée.
- Les capacités du service (`CAP_NET_BIND_SERVICE` de l'unité systemd) ne sont pas transmises aux commandes.

### Modèle de sécurité et limites

Ce que mcp-shell garantit, et ce qu'il ne garantit pas :

- **Le jeton vaut ce que la liste blanche et sudoers permettent.** Avec `allow_all = true` et un sudoers large (`NOPASSWD: ALL`), le jeton est un accès root à la machine : il n'y a plus que le filtre IP, TLS et le secret du jeton. La liste `deny` n'est pas une barrière (elle se contourne : `r\m`, `/bin/r?`…).
- **Un agent IA suit ce qu'il lit.** S'il consulte des pages web, des tickets, des courriels ou des journaux contenant un texte piégé, ce texte peut lui faire lancer des commandes (injection d'instructions). Plus ses droits sont larges, plus c'est grave : gardez la liste blanche pour les agents qui lisent du contenu extérieur, et une approbation humaine pour les actions.
- **Les commandes tournent sous le même utilisateur que le service** (`mcp-shell`). Elles peuvent donc lire ce que le service lit : la clé privée TLS (avec `--pve-cert`, c'est celle de l'interface Proxmox) et la configuration (les empreintes des jetons, pas les jetons). Elles peuvent aussi arrêter le service, et modifier ou effacer `audit.jsonl`. Le service protège sa mémoire (jetons des requêtes en cours) contre la lecture par ces commandes, et sous liste blanche aucune des commandes d'exemple ne lit de fichier ; ces points comptent dès que vous autorisez `cat`, `tail fichier`, ou `allow_all`.
- **Audit infalsifiable** : sous systemd, chaque commande est aussi tracée dans le journal du service (`journalctl -u mcp-shell`, lignes « commande lancée » et « commande terminée »), que l'utilisateur `mcp-shell` ne peut pas réécrire. Si l'agent a un accès root, envoyez le journal hors de la machine (`journald` vers un serveur distant, ou `rsyslog`).
- **Processus détachés** : une commande autorisée à lancer `setsid`, `nohup`, `systemd-run` ou un service laisse des processus qui survivent à la requête. C'est voulu pour une tâche longue, mais ils échappent au timeout.
- **Répertoire de travail** : le client choisit `workdir`. Une regex qui accepte un chemin relatif ou une option (`grep -r`) lit donc où il veut.

## 2. Installation

### Récupérer et vérifier une version

Les binaires sont publiés dans les [Releases GitHub](https://github.com/openssas/mcp-shell/releases), construits par la CI à partir du tag (binaire statique musl, Debian/Proxmox et Alpine).

```bash
V=0.1.3
curl -fsSLO https://github.com/openssas/mcp-shell/releases/download/v$V/mcp-shell-$V-x86_64-linux.tar.gz
curl -fsSLO https://github.com/openssas/mcp-shell/releases/download/v$V/mcp-shell-$V-x86_64-linux.tar.gz.sha256
sha256sum -c mcp-shell-$V-x86_64-linux.tar.gz.sha256
# Optionnel, depuis un poste avec gh : prouve que l'archive a été construite par la CI du dépôt
gh attestation verify mcp-shell-$V-x86_64-linux.tar.gz -R openssas/mcp-shell
tar xzf mcp-shell-$V-x86_64-linux.tar.gz && cd mcp-shell-$V
```

### Installation par script (recommandé)

Depuis l'archive extraite, en root. Le script installe lui-même ce qui manque (`bash`, et selon les options `sudo` et `certbot`).

```bash
./install.sh --dry-run                       # voir ce qui serait fait
# Serveur prêt à l'emploi en une commande : profil, certificat, démarrage
./install.sh --profile linux --host mcp.exemple.fr --allow-ip 203.0.113.10/32 \
    --letsencrypt admin@exemple.fr --start
```

**Profils** (`--profile`) : ce que l'agent pourra faire sur la machine.

| Profil | Commandes acceptées | Root | Pour |
|---|---|---|---|
| `linux` | lecture seule : état du système, services, journaux | aucune commande root, pas de sudoers | un serveur Debian ou Alpine quelconque |
| `proxmox` | lecture seule, plus `pct`, `qm`, `pvesm`, `zpool`, `zfs`, `smartctl` | ces outils seulement, un par un dans sudoers | un hôte Proxmox |
| `full` | **toutes** (`allow_all = true`) | **toutes** (`sudo` sans restriction) | un agent de confiance qui administre la machine |

Sans `--profile`, le script choisit `proxmox` sur un hôte Proxmox et `linux` ailleurs. Le profil `full` ne se prend jamais par défaut : avec lui, **le jeton vaut un accès root** (voir « Modèle de sécurité et limites »). Les profils `linux` et `proxmox` sont un point de départ : ajustez ensuite `[exec].allow` (§5).

**Changer de profil** sur un serveur déjà installé : `./install.sh --profile full` (ou `linux`, `proxmox`). La section `[exec]` de la configuration et le sudoers sont remplacés par ceux du profil ; les jetons, le TLS et les réglages réseau ne changent pas ; les anciens fichiers sont gardés dans `/etc/mcp-shell/config.toml.avant-<date>` et `sudoers.avant-<date>` ; le service est redémarré. C'est aussi la façon de retirer un accès complet.

| Option | Rôle |
|---|---|
| `--profile linux\|proxmox\|full` | profil (ci-dessus) |
| `--host NOM` | nom DNS utilisé par le client (`allowed_hosts`) |
| `--allow-ip CIDR` | réseau autorisé (répétable) |
| `--letsencrypt EMAIL` | certificat Let's Encrypt pour `--host`, renouvelé et recopié automatiquement (§3) |
| `--pve-cert` | Proxmox : copie quotidienne du certificat ACME de pveproxy (§3) |
| `--start` | démarre le service à la fin, si plus rien ne l'empêche (certificat présent, pas d'adresse d'exemple) |
| `--client NOM` | nom du client du premier jeton (défaut `paperclip`) |
| `--server-name NOM` | nom annoncé à l'agent (défaut : nom de la machine) |
| `--init systemd\|openrc\|none` | forcer le gestionnaire de services (détecté sinon) |
| `--dry-run` | simulation, rien n'est modifié |
| `--uninstall [--purge]` | désinstaller (`--purge` : aussi configuration, journaux, utilisateur) |

**Première installation** : le script crée l'utilisateur `mcp-shell`, les répertoires et leurs droits, installe le binaire, génère la configuration du profil **avec un jeton neuf** (affiché une seule fois, avec la commande `claude mcp add` à lancer côté client), installe le sudoers du profil après validation par `visudo -cf`, le service (systemd ou OpenRC) et la rotation des journaux. Sans `--start`, il **ne démarre pas** le service : il affiche ce qui reste à faire.

**Mise à jour** : relancer `./install.sh` depuis la nouvelle archive. La nouvelle version vérifie d'abord la configuration existante (sinon arrêt, rien n'est modifié), remplace binaire et service, redémarre le service s'il tournait. Hors changement de profil demandé par `--profile`, la configuration et le sudoers existants ne sont **jamais** modifiés ; si le sudoers livré diffère, la différence est affichée. Une installation antérieure aux profils est considérée comme `proxmox`.

Le script est testé à chaque modification dans des conteneurs Debian 12 et Alpine 3.20 (installation, certificat, changements de profil, appels MCP réels via sudo, mise à jour, désinstallation).

### Installation manuelle

Détail de ce que fait le script, pour une installation à la main. Les commandes supposent le binaire copié dans `/tmp/mcp-shell` et les fichiers de `packaging/` dans le répertoire courant :

```bash
cp bin/mcp-shell /tmp/mcp-shell && cp packaging/* .
```

#### Sur un hôte Proxmox (Debian, systemd)

```bash
# Utilisateur dédié, sans shell de connexion
useradd --system --home-dir /var/lib/mcp-shell --create-home --shell /usr/sbin/nologin mcp-shell
usermod -aG systemd-journal mcp-shell        # pour journalctl

# Binaire
install -m 0755 /tmp/mcp-shell /usr/local/bin/mcp-shell
mcp-shell --version

# Configuration
install -d -m 0750 -g mcp-shell /etc/mcp-shell
install -m 0640 -g mcp-shell config.example.toml /etc/mcp-shell/config.toml
install -d -m 0750 -o mcp-shell -g mcp-shell /var/log/mcp-shell

# Droits root limités
install -m 0440 sudoers.mcp-shell /etc/sudoers.d/mcp-shell
visudo -cf /etc/sudoers.d/mcp-shell

# Service
install -m 0644 mcp-shell.service /etc/systemd/system/mcp-shell.service
systemctl daemon-reload
```

Ne démarrez le service qu'après les étapes 3 (certificat) et 4 (jeton).

#### Sur Alpine (OpenRC)

```bash
apk add bash sudo
addgroup -S mcp-shell && adduser -S -D -H -h /var/lib/mcp-shell -s /sbin/nologin -G mcp-shell mcp-shell

install -m 0755 /tmp/mcp-shell /usr/local/bin/mcp-shell
install -d -m 0750 -g mcp-shell /etc/mcp-shell
install -m 0640 -g mcp-shell config.example.toml /etc/mcp-shell/config.toml
install -m 0440 sudoers.mcp-shell /etc/sudoers.d/mcp-shell   # adapter les chemins (sudo >= 1.9.10)
install -m 0755 mcp-shell.openrc /etc/init.d/mcp-shell
rc-update add mcp-shell default
```

Le binaire est lié statiquement (musl) : il tourne tel quel sur Alpine comme sur Debian.

## 3. Certificat TLS

Le client (Claude Code dans Paperclip) doit faire confiance au certificat : utilisez un certificat Let's Encrypt pour le nom déclaré dans `allowed_hosts`.

Le service relit le certificat dès que le fichier change (vérification toutes les `reload_interval_secs`), sans redémarrage.

**Let's Encrypt, automatique** : `./install.sh --host mcp.exemple.fr --letsencrypt admin@exemple.fr` (à la première installation ou plus tard). Le script installe `certbot` si besoin, obtient le certificat, le copie dans `/etc/mcp-shell` (lisible par le service seulement) et installe `/etc/letsencrypt/renewal-hooks/deploy/mcp-shell`, qui le recopie après chaque renouvellement ; sur Alpine, il ajoute aussi le renouvellement quotidien (`/etc/periodic/daily/mcp-shell-certbot`). Conditions : le nom pointe vers la machine, et le port 80 est libre et joignable depuis Internet, à l'installation comme aux renouvellements. Si un serveur web occupe déjà le port 80, obtenez le certificat avec lui (`certbot --nginx -d mcp.exemple.fr`, ou `--webroot`), puis relancez la même commande : un certificat certbot existant pour ce nom est réutilisé tel quel.

**Réutiliser le certificat ACME de Proxmox** (Datacenter → ACME) : copiez-le après chaque renouvellement plutôt que d'ouvrir `/etc/pve` à l'utilisateur `mcp-shell`.

```bash
cat > /etc/cron.daily/mcp-shell-cert <<'EOF'
#!/bin/sh
install -m 0640 -g mcp-shell /etc/pve/local/pveproxy-ssl.pem /etc/mcp-shell/fullchain.pem
install -m 0640 -g mcp-shell /etc/pve/local/pveproxy-ssl.key /etc/mcp-shell/privkey.pem
EOF
chmod 0755 /etc/cron.daily/mcp-shell-cert && /etc/cron.daily/mcp-shell-cert
```

**Derrière un reverse proxy** : supprimez `[tls]`, mettez `allow_plain_http = true` et `listen = "127.0.0.1:8443"`. Le filtrage `allowed_ips` voit alors l'IP du proxy : filtrez les IP au niveau du proxy.

## 4. Jetons

```bash
mcp-shell gen-token
```

La commande **n'écrit rien** : elle affiche le jeton (à donner au client, il n'est stocké nulle part) et le bloc à recopier dans la configuration, à la place de l'exemple. Le service refuse de démarrer tant qu'une empreinte vaut encore `000…0`.

```toml
[[tokens]]
name = "paperclip"
sha256 = "…"
```

Un bloc par client, avec un `name` distinct : il apparaît dans l'audit et permet de révoquer un client seul (supprimer son bloc, redémarrer).

## 5. Liste blanche

### Régler et tester

```bash
mcp-shell check -c /etc/mcp-shell/config.toml
mcp-shell check -c /etc/mcp-shell/config.toml --command "sudo -n /usr/sbin/pct list | grep -i running"
```

`check` valide la configuration et indique si une commande serait acceptée, sans l'exécuter. Code retour 2 si refusée.

### Bonnes pratiques

- Écrivez des regex **étroites** : `pct config [0-9]+` plutôt que `pct .*`.
- Préférez des classes de caractères **explicites** (`[0-9]`, `[A-Za-z0-9_.-]`) à `\S`, `.`, `\w`, `\d` : `\S` et `.` acceptent guillemets, antislash et jokers du shell (`*`, `?`), `\w` et `\d` acceptent toutes les écritures Unicode.
- Un argument libre ne doit **pas pouvoir commencer par `-`** : ce serait une option. `grep [\w.-]+` accepte `grep -re.` (lecture de tous les fichiers du répertoire courant) ; `systemctl status [\w.@-]+` accepte `-Hroot@hôte` (connexion SSH sortante). Imposez le premier caractère : `[A-Za-z0-9_.][A-Za-z0-9_.-]*`.
- Pas de chemin relatif dans un motif : le client choisit le répertoire de travail.
- Les commandes root passent par `sudo -n /chemin/absolu` et doivent figurer **à l'identique** dans `/etc/sudoers.d/mcp-shell`. La liste blanche filtre ce que l'agent demande ; sudoers limite ce que le système accepte.
- Dans sudoers, n'utilisez **pas** le joker `*` dans les arguments : il accepte aussi les espaces, donc des options en plus (`pct config [0-9]*` laisse passer `pct config 100 --current`). Utilisez une regex ancrée, équivalente à celle de `allow` : `/usr/sbin/pct ^config [0-9]+$` (sudo ≥ 1.9.10 : Debian 12 / Proxmox 8, Alpine 3.16+ ; sudo-rs, le sudo par défaut d'Ubuntu depuis la 25.10, ne gère pas ces regex : `install.sh` le signale et n'installe pas le sudoers du profil `proxmox`, revenez au sudo d'origine avec `update-alternatives --set sudo /usr/bin/sudo.ws`). Testez avec `sudo -l -U mcp-shell /usr/sbin/pct config 100`.
- N'autorisez jamais un interpréteur ou un lanceur générique : `bash`, `sh`, `python`, `perl`, `eval`, `xargs`, `find -exec`, `pct exec`, `pct enter`, `qm guest exec`. Chacun contourne la liste blanche.
- Gardez une liste noire de sécurité (`rm`, `dd`, `mkfs`, `reboot`, `curl`, `wget`…) même si la liste blanche ne les autorise pas : elle rattrape une regex trop large ajoutée plus tard. Ce n'est qu'un garde-fou contre les erreurs, pas une protection contre un agent qui cherche à la contourner.

### Passer aux actions (phase 2)

Ajoutez une à une les commandes d'action, par exemple :

```toml
'sudo -n /usr/sbin/pct snapshot [0-9]+ agent-[0-9]{8}-[0-9]{4}',
'sudo -n /usr/sbin/pct start [0-9]+',
```

avec les entrées sudoers correspondantes, par exemple :

```
/usr/sbin/pct ^snapshot [0-9]+ agent-[0-9]{8}-[0-9]{4}$, /usr/sbin/pct ^start [0-9]+$
```

Côté Paperclip, exigez une approbation avant les tâches qui les utilisent.

### Accès complet (profil `full`)

Pour un agent qui doit administrer la machine, pas seulement l'observer : `./install.sh --profile full` (première installation ou serveur existant, §2). Le profil installe :

- `packaging/exec.full.toml` : `allow_all = true` (plus de liste blanche), redirections autorisées, timeout maximal d'une heure ;
- `packaging/sudoers.full` : `mcp-shell ALL=(root) NOPASSWD: ALL`, l'agent préfixe par `sudo -n` ce qui demande root ;
- sous systemd, `packaging/mcp-shell.full.conf` : les commandes agissent sur la machine elle-même, pas sur une vue cloisonnée du service. Elles voient le vrai `/tmp`, peuvent écrire dans `/home` et `/root`, et partagent l'espace de montage de l'hôte : un volume monté par une commande (`pct create`, `zfs create`, `mount`…) est bien monté sur la machine.

Un serveur dont l'accès a été ouvert à la main (`allow_all = true` et sudoers élargi, sans `--profile full`) n'a pas ce complément : ses commandes restent dans l'espace de montage privé du service. Symptôme typique sur Proxmox : un conteneur créé par l'agent refuse de démarrer, son disque n'étant pas monté côté hôte. Remède : `./install.sh --profile full`.

Le jeton vaut alors un accès root. Ce qui protège encore la machine : le secret du jeton, `allowed_ips`, le pare-feu et TLS ; limitez `allowed_ips` à l'adresse du client. Réservez ce profil à un agent qui ne lit pas de contenu extérieur non maîtrisé (« Modèle de sécurité et limites »), et envoyez le journal du service hors de la machine : un agent root peut effacer `audit.jsonl`. La liste `deny` reste disponible comme garde-fou contre les erreurs (`deny = ['\bmkfs', '\bshutdown\b']`), pas comme barrière.

Revenir à un accès restreint : `./install.sh --profile linux` (ou `proxmox`) retire le sudoers et remet la liste blanche.

## 6. Démarrage et branchement Paperclip

### Démarrer

```bash
systemctl enable --now mcp-shell     # Proxmox
rc-service mcp-shell start           # Alpine
curl -s https://mcp-pve.exemple.fr:8443/health          # → ok
```

### Pare-feu

Ouvrez le port d'écoute **uniquement** depuis l'IP du VPS Paperclip (pfSense ou pare-feu Proxmox). `allowed_ips` est une seconde barrière, pas la première.

### Déclarer le serveur dans Paperclip

Dans le conteneur Paperclip, dans le répertoire de travail de l'agent concerné (un répertoire par agent pour que lui seul voie ce serveur) :

```bash
claude mcp add --transport http --scope project pve-opens \
  https://mcp-pve.exemple.fr:8443/mcp \
  --header "Authorization: Bearer <jeton>"
```

Un serveur = une entrée (`pve-opens`, `pve-qualitia`…). Dans les instructions de l'agent, indiquez : « appelle `get_policy` avant toute commande ; si une commande est refusée, ne cherche pas à la contourner, ouvre un ticket ».

## 7. Exploitation

### Journaux

| Quoi | Où |
|---|---|
| Service (démarrage, refus, erreurs) | `journalctl -u mcp-shell` (systemd) ou `/var/log/mcp-shell/service.log` (OpenRC) |
| Audit (JSON, une ligne par événement) | `/var/log/mcp-shell/audit.jsonl` |

```bash
# Commandes refusées du jour
grep '"outcome":"denied"' /var/log/mcp-shell/audit.jsonl | grep "$(date -u +%F)"
# Activité d'un client
grep '"client":"paperclip"' /var/log/mcp-shell/audit.jsonl | tail -n 20
```

Une commande refusée produit une ligne (`"outcome":"denied"`). Une commande acceptée en produit deux, avec le même `id` : `started` **avant** l'exécution, puis `executed` (code de retour, durée) ou `error`. Une ligne `started` sans suite signale une commande interrompue par l'arrêt du service ou de la machine : c'est souvent elle qui l'a provoqué.

Niveau de détail : variable `RUST_LOG` (ex. `RUST_LOG=mcp_shell=debug`) dans le service.

### Rotation de l'audit

Le fichier est rouvert à chaque écriture : une rotation simple suffit.

Fichier `packaging/mcp-shell.logrotate`, installé par `install.sh` dans `/etc/logrotate.d/mcp-shell` (rotation hebdomadaire, 12 semaines conservées, compression).

### Modifier la configuration

```bash
mcp-shell check -c /etc/mcp-shell/config.toml && systemctl restart mcp-shell
```

### Mettre à jour le binaire

Lisez d'abord le [CHANGELOG](CHANGELOG.md) : certaines versions demandent d'adapter la configuration ou le fichier sudoers.

```bash
tar xzf mcp-shell-X.Y.Z-x86_64-linux.tar.gz && cd mcp-shell-X.Y.Z && ./install.sh
```

À la main : `install -m 0755 /tmp/mcp-shell /usr/local/bin/mcp-shell && systemctl restart mcp-shell`.

## 8. Dépannage

| Symptôme | Cause probable | Action |
|---|---|---|
| Le service refuse de démarrer : « pas de section [tls] » | Ni `[tls]` ni `allow_plain_http` | Ajouter le certificat, ou passer derrière un proxy local |
| « chargement TLS » au démarrage | Chemin faux ou fichiers illisibles par `mcp-shell` | `sudo -u mcp-shell cat /etc/mcp-shell/privkey.pem >/dev/null` |
| Client : connexion fermée sans réponse (« connection reset », « empty reply ») | IP hors `allowed_ips` | Lancer avec `RUST_LOG=mcp_shell=debug` : l'IP refusée apparaît dans `journalctl -u mcp-shell` |
| `journal d'audit indisponible : commande non exécutée` | `audit.jsonl` impossible à écrire (disque plein, droits) | `df -h /var/log`, droits de `/var/log/mcp-shell` (propriétaire `mcp-shell`) |
| `expansion $ interdite` | La commande contient `$VAR`, `${…}`… | Écrire la valeur en clair ; un `$` n'est accepté qu'en fin de mot |
| Avertissement « … est modifiable par l'utilisateur du service » | Configuration appartenant à `mcp-shell` | `chown root:mcp-shell /etc/mcp-shell /etc/mcp-shell/config.toml`, modes `0750` et `0640` |
| Client : 401 | Jeton faux, ou en-tête sans `Bearer ` | Regénérer un jeton, vérifier `claude mcp list` |
| « l'empreinte vaut encore 000…0 » au démarrage | Empreinte d'exemple non remplacée | `mcp-shell gen-token`, coller la valeur `sha256` dans `[[tokens]]` |
| Client : erreur sur l'en-tête Host | Nom utilisé absent de `allowed_hosts` | Ajouter le nom, avec et sans port |
| Client : erreur de certificat | Certificat auto-signé ou nom différent | Certificat Let's Encrypt au bon nom |
| `sudo: a password is required` | Commande absente de sudoers ou arguments différents | Aligner `/etc/sudoers.d/mcp-shell` sur `allow`, `visudo -cf` |
| `journalctl` vide ou refusé | Utilisateur hors du groupe `systemd-journal` | `usermod -aG systemd-journal mcp-shell`, redémarrer le service |
| `timed_out: true` | Commande plus longue que le timeout | Passer `timeout_secs` (plafonné par `max_timeout_secs`) |
| `truncated: true` | Sortie au-delà de `max_output_bytes` | Filtrer (`\| tail -n 50`) ou augmenter la limite |
| Avertissement « le service tourne en root » | Service lancé sans `User=` | Toujours utiliser l'utilisateur `mcp-shell` |

## 9. Développement

Toolchain Rust ≥ 1.89 (champ `rust-version` de `Cargo.toml`, vérifié par la CI).

```bash
cargo fmt --check
cargo clippy --locked --workspace --all-targets -- -D warnings
cargo test --locked --workspace          # politique, exécution (timeout, arrière-plan…), jetons
shellcheck -s sh scripts/*.sh
```

### Tester le script d'installation

```bash
scripts/package.sh
scripts/test-install.sh debian:12   dist/mcp-shell-*-x86_64-linux.tar.gz
scripts/test-install.sh alpine:3.20 dist/mcp-shell-*-x86_64-linux.tar.gz
```

Docker requis. Dans un conteneur jetable : simulation, installation (profil détecté), certificat Let's Encrypt et renouvellement (faux `certbot`), changements de profil (`linux` → `proxmox` → `full` → `linux`), serveur démarré et appels MCP réels (dont une commande via `sudo` contre de faux `pct`/`qm`), relance sans écrasement, désinstallation, purge.

`scripts/test-install.sh --local dist/mcp-shell-*-x86_64-linux.tar.gz` déroule le même scénario **sur la machine elle-même**, en root, avec le service démarré par un vrai systemd : c'est le seul mode qui vérifie le cloisonnement de l'unité, et que le profil `full` agit bien dans l'espace de montage de l'hôte. Il installe puis purge réellement mcp-shell et pose de faux `pct`, `qm`, `pveversion` et `certbot` : à réserver à une machine jetable (c'est ce que fait la CI).

### Binaire de release en local

```bash
rustup target add x86_64-unknown-linux-musl
sudo apt-get install musl-tools          # fournit musl-gcc (pour ring)
scripts/package.sh
# → dist/mcp-shell-<version>-x86_64-linux.tar.gz et son .sha256
```

### Contribuer

- Une branche et une pull request par changement : la CI (`.github/workflows/ci.yml`) lance format, clippy, tests, vérification de la version minimale de Rust et build musl.
- Ne committez ni binaire ni archive : ils sont produits par la CI.
- Toute modification visible est notée dans [CHANGELOG.md](CHANGELOG.md), section de la prochaine version.

### Publier une version

1. Dans une PR : passer `version` dans `Cargo.toml` (puis `cargo update -p mcp-shell --offline` pour `Cargo.lock`), dater la section du `CHANGELOG.md`. Fusionner.
2. Onglet **Actions → Release → Run workflow** (branche `main`). Le workflow lit la version dans `Cargo.toml`, vérifie que le tag n'existe pas encore et que le CHANGELOG décrit la version, teste (Rust et installation Debian/Alpine), construit l'archive, puis crée **le tag et la Release** (sha256 + attestation de provenance).

Pousser soi-même un tag `vX.Y.Z` déclenche le même workflow, si on préfère.

Dépendances principales : `rmcp` (SDK MCP officiel), `axum`, `axum-server` + `rustls` (ring), `regex`, `sha2`, `subtle`.
