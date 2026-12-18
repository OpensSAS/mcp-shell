# CLAUDE.md

Guide pour travailler sur ce dépôt avec Claude Code. Documentation utilisateur : `README.md`.

## Le projet

`mcp-shell` : serveur MCP (HTTP streamable, TLS rustls) qui donne à un agent IA un accès shell
**restreint** à une machine Proxmox/Debian ou Alpine. Un binaire Rust statique (musl), deux outils
MCP : `get_policy` et `run_command`. C'est un composant de **sécurité** : un défaut ici donne un
shell root à un agent.

Langue du projet : **français** (code commenté, messages, logs, docs, commits).

## Architecture (`src/`)

| Fichier | Rôle |
|---|---|
| `main.rs` | CLI (`serve`, `gen-token`, `check`), routeur axum, TLS et rechargement du certificat, arrêt propre |
| `config.rs` | Chargement TOML (`deny_unknown_fields`) et validation ; `ExecConfig::for_tests()` pour les tests |
| `auth.rs` | Filtre IP à l'acceptation de la connexion (avant TLS), puis middleware : jeton Bearer (empreintes SHA-256, comparaison en temps constant) |
| `exec.rs` | Exécution : env vidé, capacités ambiantes retirées, groupe de processus, échéance unique (attente + lecture), sortie plafonnée |
| `tools.rs` | Outils MCP (rmcp) ; ligne d'audit `started` AVANT l'exécution (sinon pas d'exécution), puis résultat |
| `audit.rs` | Journal JSON lines (écriture vidée sur disque, fichier 0640) |

`crates/mcp-shell-policy/` : le moteur de filtrage (liste noire, caractères ambigus, expansions
`$`, redirections, `&`, découpage en segments, liste blanche), en bibliothèque du workspace.
Il est **partagé avec `mcp-ssh-gateway`**, qui en dépend par Git : toute modification vaut pour
les deux produits, et son API (`Rules`, `Policy::new`, `Policy::check`) ne change pas sans raison.

`packaging/` : configuration d'exemple, unités systemd/OpenRC, sudoers, logrotate. Ils sont
livrés dans l'archive de release : les garder cohérents avec le code.

Profils d'installation (`install.sh --profile`) : `proxmox` = `config.example.toml` +
`sudoers.mcp-shell` ; `linux` = `exec.linux.toml`, sans sudoers ; `full` (accès complet) =
`exec.full.toml` + `sudoers.full` + `mcp-shell.full.conf`. La configuration générée est
l'en-tête de `config.example.toml` suivi de la section `[exec]` du profil : `[exec]` doit
rester la **dernière** section de `config.example.toml`.

`scripts/` : `package.sh` (archive de release), `install.sh` (installé à la racine de l'archive :
installation, mise à jour, désinstallation ; POSIX sh, dash et busybox), `test-install.sh`
(test de bout en bout d'`install.sh` : dans Docker sur Debian 12 et Alpine 3.20, ou `--local` sur une
machine jetable pour le service sous un vrai systemd).

## Commandes

```bash
cargo fmt --check
cargo clippy --locked --workspace --all-targets -- -D warnings
cargo test --locked --workspace
shellcheck -s sh scripts/*.sh
scripts/package.sh            # archive de release musl dans dist/ (musl-tools requis)
scripts/test-install.sh alpine:3.20 dist/mcp-shell-*-x86_64-linux.tar.gz   # Docker requis
```

Toujours `--locked` et `--workspace` (sans lui, les tests du moteur de filtrage ne tournent
pas) : `Cargo.lock` est versionné et fait foi. Version minimale de Rust :
`rust-version` dans `Cargo.toml` (vérifiée par la CI).

## Règles

- **Sécurité d'abord.** Toute modification de `crates/mcp-shell-policy` ou d'`exec.rs` doit être accompagnée de
  tests, y compris de tests de contournement (ce qui doit être refusé). Le découpage de
  `split_segments` doit rester *plus strict* que bash, jamais plus permissif.
- Sous liste blanche, **aucune expansion du shell** ne doit passer : pas seulement `$(`, tout
  `$…` (bash exécute une commande depuis `${x:=…}${x@P}` ou `${HOME:x}`). Ce que la regex voit
  doit être ce que le shell exécute : pas de caractère que l'un et l'autre lisent différemment.
- Motifs d'exemple : classes explicites (`[0-9]`, `[A-Za-z0-9_.-]`), jamais `\S`/`\w`/`\d`, et
  un argument libre ne peut pas commencer par `-` (option injectée : `grep -re.`).
- L'audit se fait avant l'action : ne jamais exécuter une commande dont la ligne `started`
  n'a pas pu être écrite.
- Ne jamais élargir la liste blanche d'exemple avec des interpréteurs ou lanceurs génériques
  (`bash`, `sh`, `python`, `xargs`, `find -exec`, `pct exec`, `qm guest exec`…).
- sudoers : regex ancrées `^…$`, jamais de joker `*` dans les arguments (il accepte les espaces).
- Les tests de `exec.rs` lancent de vrais processus (`/bin/sh`, `sleep`, `setsid`, `pgrep`) : ils
  supposent Linux.
- Ne jamais committer de binaire, d'archive, de certificat ou de `config.toml` réel ; pas d'IP ou
  de nom d'hôte réels dans les exemples (le dépôt est public) : utiliser `203.0.113.0/24`,
  `exemple.fr`.
- Toute modification visible va dans `CHANGELOG.md` (section de la prochaine version), en
  signalant ce qu'un administrateur doit reporter sur ses serveurs (config, sudoers).
- `install.sh` ne doit jamais modifier une configuration ou un sudoers existants, ni démarrer
  le service à la première installation, sauf demande explicite de l'administrateur :
  `--profile` sur une installation existante (avec sauvegarde des anciens fichiers) et
  `--start`. Toute modification se teste avec `test-install.sh` sur les deux images.
- L'unité systemd et son complément du profil `full` se testent sous un vrai systemd
  (`test-install.sh --local`, job `install-systemd` de la CI) : en accès complet, les
  commandes partagent l'espace de montage et le `/tmp` de l'hôte. Toute option de
  cloisonnement ajoutée à l'unité (`ProtectSystem`, `PrivateDevices`, `ReadWritePaths`…)
  doit être levée dans `mcp-shell.full.conf`.
- Le profil `full` est un choix explicite : jamais par défaut, jamais déduit, toujours
  accompagné de l'avertissement « le jeton vaut un accès root ».
- C'est un produit, pas un outil pour un serveur précis : ce qu'un administrateur devrait
  faire à la main (certificat, sudoers, paquets, changement de profil) va dans `install.sh`
  et se teste, pas dans une recette à copier.
- Une branche et une PR par changement ; la CI doit être verte.

## Publier une version

1. PR : `version` dans `Cargo.toml`, `cargo update -p mcp-shell --offline`, section datée dans
   `CHANGELOG.md`. Fusion.
2. Lancer `.github/workflows/release.yml` sur `main` (onglet Actions, ou
   `gh api -X POST repos/openssas/mcp-shell/actions/workflows/release.yml/dispatches -f ref=main`).
   Il crée le tag `vX.Y.Z` d'après `Cargo.toml` : inutile (et, depuis une session cloud,
   impossible) de pousser le tag soi-même.
3. Le workflow vérifie tag/CHANGELOG, teste, construit l'archive, publie la Release
   (sha256 + attestation de provenance).
