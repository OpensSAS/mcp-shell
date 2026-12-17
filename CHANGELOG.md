# Changelog

Format : [Keep a Changelog](https://keepachangelog.com/fr/1.1.0/), versions [SemVer](https://semver.org/lang/fr/).
Chaque version publiée correspond à un tag `vX.Y.Z` et à une Release GitHub construite par la CI.

## [Non publié]

### À reporter sur vos serveurs
- **Accès complet ouvert à la main** (`allow_all = true` et sudoers élargi, sans
  `./install.sh --profile full`) : les commandes de l'agent s'exécutent dans l'espace de
  montage privé du service. Un volume monté par une commande reste invisible de la machine ;
  sur Proxmox, un conteneur créé par l'agent refuse alors de démarrer. Lancez
  `./install.sh --profile full` : le complément systemd du profil lève ce cloisonnement.
  Les installations faites avec `--profile full` ne sont pas concernées.

### Corrigé
- `install.sh --uninstall --purge` n'échoue plus quand un processus tourne encore sous le
  compte `mcp-shell` (session laissée par `su`, par exemple) : il est arrêté avant la
  suppression du compte.
- `install.sh --profile proxmox` sur une machine dont le `sudo` est sudo-rs (le sudo par
  défaut d'Ubuntu depuis la 25.10) : sudo-rs ne gère pas les regex `^…$` du sudoers de ce
  profil. Le sudoers n'était déjà pas installé, mais le message conseillait à tort de
  « mettre sudo à jour ». L'installateur nomme maintenant sudo-rs et indique comment revenir
  au sudo d'origine (`update-alternatives --set sudo /usr/bin/sudo.ws` sur Ubuntu). Les
  profils `linux` et `full` ne sont pas concernés.

### Modifié
- `scripts/test-install.sh --local` : le scénario d'installation se déroule aussi sous un
  vrai systemd (job `install-systemd` de la CI, et à la publication). Il vérifie l'unité,
  et qu'en profil `full` les commandes partagent l'espace de montage et le `/tmp` de la
  machine.
- Le moteur de filtrage des commandes devient une bibliothèque du dépôt
  (`crates/mcp-shell-policy`), pour être partagé avec `mcp-ssh-gateway`. Aucun changement de
  comportement : mêmes règles, mêmes tests de contournement. Rien à reporter sur vos serveurs.

## [0.2.0] - 2026-12-17

L'installateur couvre maintenant tout le déploiement, sur un hôte Proxmox comme sur un
serveur Debian ou Alpine quelconque : profil d'accès, certificat, démarrage. Le binaire
`mcp-shell` lui-même ne change pas.

### À reporter sur vos serveurs
Rien d'obligatoire : une mise à jour (`./install.sh`) ne modifie ni la configuration ni le
sudoers, et une installation existante est traitée comme le profil `proxmox`.
- **Vous aviez ouvert l'accès à la main** (`allow_all = true`, sudoers élargi) : lancez
  `./install.sh --profile full`. La section `[exec]` et le sudoers sont remplacés par ceux
  du profil (jetons, TLS et réseau inchangés), les anciens fichiers sont gardés dans
  `/etc/mcp-shell/*.avant-<date>`, et les prochaines mises à jour reconnaîtront le profil.
- **Certificat géré à la main** : `./install.sh --host NOM --letsencrypt EMAIL` reprend un
  certificat certbot existant pour ce nom et installe la recopie automatique.

### Ajouté
- **Profils** (`install.sh --profile`) : `linux` (lecture seule d'un serveur Linux, aucune
  commande root, pas de sudoers), `proxmox` (le profil historique) et `full` (accès
  complet : `allow_all`, `sudo` sans restriction, complément systemd). Sans l'option :
  `proxmox` sur un hôte Proxmox, `linux` ailleurs ; `full` n'est jamais pris par défaut.
  Fichiers livrés : `packaging/exec.linux.toml`, `exec.full.toml`, `sudoers.full`,
  `mcp-shell.full.conf`.
- **Changement de profil** sur une installation existante (`./install.sh --profile …`) :
  seuls la section `[exec]` et le sudoers sont remplacés, après validation et avec
  sauvegarde ; le service est redémarré. Sert aussi à retirer un accès complet.
- **Certificat Let's Encrypt automatique** (`--host NOM --letsencrypt EMAIL`) : installation
  de `certbot`, obtention, copie dans `/etc/mcp-shell`, recopie après chaque renouvellement
  (`/etc/letsencrypt/renewal-hooks/deploy/mcp-shell`), renouvellement quotidien sur Alpine.
- **`--start`** : démarre le service à la fin de l'installation si plus rien ne l'empêche
  (certificat présent et lisible, aucune adresse d'exemple dans la configuration).
- L'installateur installe lui-même les paquets manquants : `bash` (shell des commandes),
  `sudo` (profils `proxmox` et `full`), `certbot` (`--letsencrypt`).

### Modifié
- Hors hôte Proxmox, le profil par défaut d'une **nouvelle** installation est `linux` et
  non plus la configuration Proxmox (ses commandes `pct`, `qm`… n'y existaient pas).
- La première ligne de la configuration générée note le profil (`# profil mcp-shell : …`).
- `--uninstall` retire aussi le complément systemd et les scripts de renouvellement du
  certificat ; les paquets installés et le certificat restent en place.

## [0.1.4] - 2026-12-16

Version de sécurité, issue d'un audit du projet. **Mise à jour recommandée pour tous**,
indispensable si vous utilisez la liste blanche avec `shell = "/bin/bash"`.

### À reporter sur vos serveurs
`install.sh` ne modifie ni votre configuration ni votre sudoers. Après la mise à jour :
- **`[exec].allow`** : comparez vos motifs à ceux de `packaging/config.example.toml`. Remplacez
  ceux qui laissent un argument commencer par `-` ou qui utilisent `\S`, `\w`, `\d` :
  - `df -h( \S+)?` → `df -h( /[A-Za-z0-9_./-]*)?`
  - `systemctl status [\w.@-]+ --no-pager` → `systemctl status [A-Za-z0-9_@][A-Za-z0-9_.@-]* --no-pager`
  - `journalctl -u [\w.@-]+ -n \d+ --no-pager` → `journalctl -u [A-Za-z0-9_@][A-Za-z0-9_.@-]* -n [0-9]+ --no-pager`
  - `grep( -[iEv]+)? [\w.\-]+` → `grep( -[iEv]+)? [A-Za-z0-9_.][A-Za-z0-9_.-]*`
  - `\d` → `[0-9]` partout.
- **Outils qui lisent `audit.jsonl`** : nouveau champ `id` et nouvelle valeur
  `"outcome":"started"` (une commande exécutée produit désormais deux lignes).
- **Commandes contenant `$VAR`** : elles sont maintenant refusées sous liste blanche ;
  écrivez la valeur en clair. Sans effet avec `allow_all = true`.
- **Client hors `allowed_ips`** : la connexion est fermée sans réponse (plus de 403).
- Sudoers : rien à changer.

### Sécurité
- **Liste blanche contournable avec bash (critique)** : interdire `$(` ne suffisait pas. Une
  expansion de paramètre permettait d'exécuter n'importe quelle commande sous l'utilisateur du
  service dès qu'un motif de `allow` acceptait un argument libre (`df -h( \S+)?` de la
  configuration d'exemple), par exemple `${x:=\$\(id\)}${x@P}` ou `${HOME:x}`. La liste
  `deny` et `allow_redirections = false` étaient contournées du même coup. Désormais toute
  expansion `$…` est refusée sous liste blanche ; un `$` n'est accepté qu'en fin de mot.
- **Options injectées dans la configuration d'exemple** : `grep [\w.\-]+` acceptait
  `grep -re.` (lecture de tous les fichiers du répertoire de travail, choisi par le client :
  clé TLS comprise) ; `systemctl status [\w.@-]+` acceptait `-Hroot@hôte` (connexion SSH
  sortante). Motifs d'exemple resserrés.
- **Caractères ambigus refusés** sous liste blanche : caractères de contrôle, espaces et
  chiffres non ASCII. `\d` acceptait `١٢٣`, et une espace insécable en fin de commande était
  ignorée par la vérification mais pas par le shell.
- **Audit** : une commande qui arrêtait le service (ou la machine) ne laissait aucune trace,
  la ligne étant écrite après l'exécution. Une ligne `started` est maintenant écrite et
  vidée sur disque **avant** l'exécution ; si elle ne peut pas l'être, la commande n'est pas
  exécutée. Les erreurs d'écriture (disque plein) n'étaient pas détectées.
- **Mémoire du service** : une commande pouvait lire `/proc/<pid>/mem` du service (même
  utilisateur) et y trouver le jeton d'un autre client. Le service n'est plus lisible ainsi.
- **Capacités** : les commandes héritaient de `CAP_NET_BIND_SERVICE` (unité systemd) et
  pouvaient écouter sur un port < 1024. Elles n'héritent plus d'aucune capacité.
- **Filtre IP appliqué à la connexion**, avant TLS : `/health` répondait à toute Internet, et
  une IP non autorisée pouvait négocier TLS et garder des connexions ouvertes.
- **Connexions muettes** : une connexion qui n'envoyait pas ses en-têtes restait ouverte
  indéfiniment, avant authentification. Fermée après 30 s.
- **Journal d'audit lisible par tous** sous systemd (`LogsDirectory` remettait le répertoire
  en 0755, fichier en 0644) : `LogsDirectoryMode=0750`, fichier créé en 0640.
- `&>` refusé : bash y lit une redirection, dash (`/bin/sh`) une mise en arrière-plan.
- Journal du service : la commande y est écrite échappée (un retour ligne ne peut plus forger
  une fausse ligne).
- Avertissement au démarrage si la configuration ou son répertoire sont modifiables par
  l'utilisateur du service, et si le HTTP en clair écoute sur une adresse non locale.
- Dépendances : `serde_json` 1.0.157 (RUSTSEC-2026-0649, -0650, -0659 : dépassement de pile
  sur une entrée JSON piégée), `rmcp` 3.15, `rustls` 0.23.49 ; `chrono` (non maintenu,
  RUSTSEC-2026-0543) remplacé par `jiff`.
- Release : le jeton du workflow n'est plus laissé dans `.git/config` pendant la compilation,
  et le workflow de publication n'utilise plus d'action tierce.

### Corrigé
- `allowed_ips` : une IPv4 vue par une écoute IPv6 (`listen = "[::]:8443"`,
  `::ffff:203.0.113.10`) n'était jamais reconnue.
- `get_policy` : le texte `rules` décrit correctement le cas `allow_all = true`.
- `install.sh` : `--client`, `--server-name`, `--host` et `--allow-ip` sont validés avant
  toute modification (un `&` ou un `/` cassait la configuration générée).

### Modifié
- Dépendances Rust : `toml` 1.2, `sha2` 0.11, `getrandom` 0.4, `clap` 4.6, `anyhow` 1.0.105
  (aucun changement de comportement ; les options inconnues de la configuration restent refusées).
- Actions GitHub : `checkout` v7, `upload-artifact` v7, `download-artifact` v8,
  `attest-build-provenance` v4.

## [0.1.3] - 2026-11-27

### Ajouté
- **Script d'installation `install.sh`**, livré à la racine de l'archive de release
  (Debian/Proxmox avec systemd, Alpine avec OpenRC) :
  - première installation : utilisateur, répertoires et droits, binaire, configuration avec
    un jeton neuf (affiché une fois, avec la commande `claude mcp add`), sudoers validé par
    `visudo -cf`, service, rotation des journaux ; le service n'est pas démarré et la liste de
    ce qui reste à faire est affichée (certificat, liste blanche, démarrage) ;
  - mise à jour : configuration existante vérifiée par la nouvelle version avant toute
    modification ; binaire et service remplacés ; redémarrage si le service tournait ;
    configuration et sudoers existants jamais modifiés (différence sudoers affichée) ;
  - options `--host`, `--allow-ip`, `--client`, `--server-name`, `--pve-cert` (certificat
    ACME de Proxmox), `--dry-run`, `--uninstall [--purge]`.
- `packaging/mcp-shell.logrotate`.
- CI : shellcheck, et test d'installation de bout en bout dans des conteneurs Debian 12 et
  Alpine 3.20 (aussi exécuté avant chaque release).
- Release lançable depuis l'onglet Actions (« Run workflow ») : le workflow crée lui-même
  le tag d'après `Cargo.toml`.

## [0.1.2] - 2026-11-27

### Sécurité
- **Timeout contournable** : le timeout ne couvrait que l'attente du shell, pas la lecture
  de sa sortie. Une commande mise en arrière-plan (`sleep 3600 &`) gardait stdout ouvert :
  la requête restait bloquée jusqu'à la fin du processus, avec `timed_out: false`, et le
  processus survivait à la requête. Désormais une échéance unique couvre toute l'exécution,
  et le groupe de processus est tué à la fin même si le shell s'est terminé normalement.
- **Mise en arrière-plan refusée** : `&` seul est refusé par la politique (`&&`, `|&`,
  `2>&1`, `&>` restent acceptés).
- **sudoers** : l'exemple utilisait des jokers (`pct config [0-9]*`) ; dans sudoers `*`
  accepte aussi les espaces, donc des options supplémentaires. Remplacés par des regex
  ancrées `^…$` (sudo ≥ 1.9.10). **À reporter dans `/etc/sudoers.d/mcp-shell`.**

### Modifié
- Le schéma `Bearer` de l'en-tête `Authorization` est insensible à la casse (RFC 9110).
- Binaire de release lié statiquement avec musl (au lieu de glibc statique).
- Version minimale de Rust : 1.89 (déclarée dans `Cargo.toml`, vérifiée par la CI).

### Projet
- `Cargo.lock` versionné ; archives binaires retirées du dépôt (publiées en Releases).
- CI GitHub Actions : format, clippy, tests, version minimale de Rust, build musl.
- Release automatique sur tag `v*`, avec sha256 et attestation de provenance.
- Tests : 4 → 15 (exécution, timeout, arrière-plan, troncature, environnement, jetons).
- `LICENSE` (MIT), `CHANGELOG.md`, `CLAUDE.md`, Dependabot.

## [0.1.1] - 2026-11-25

### Ajouté
- Annotations MCP : `run_command` déclaré en écriture et destructif, `get_policy` en lecture seule.

### Modifié
- Le service refuse de démarrer tant qu'une empreinte de jeton vaut `000…0` (valeur d'exemple).
- Documentation : `gen-token`, annotations, dépannage.

## [0.1.0] - 2026-11-20

Première version : serveur MCP HTTP streamable avec TLS (rechargement à chaud), jetons Bearer
(empreintes SHA-256), filtrage IP et `Host`, liste blanche/noire par segment, exécution avec
timeout et sortie plafonnée, journal d'audit JSON lines, sous-commandes `serve`, `gen-token`,
`check`, fichiers systemd/OpenRC/sudoers.

[0.1.3]: https://github.com/openssas/mcp-shell/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/openssas/mcp-shell/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/openssas/mcp-shell/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/openssas/mcp-shell/releases/tag/v0.1.0
