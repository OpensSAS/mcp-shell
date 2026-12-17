#!/bin/sh
# Installation, mise à jour et désinstallation de mcp-shell.
#
# À lancer en root depuis l'archive de release extraite :
#   tar xzf mcp-shell-X.Y.Z-x86_64-linux.tar.gz && cd mcp-shell-X.Y.Z && ./install.sh
#
# Première installation : utilisateur, binaire, configuration avec un jeton neuf, sudoers,
# service, selon un profil (--profile proxmox, linux ou full), et au besoin le certificat
# (--letsencrypt, --pve-cert). Le service n'est PAS démarré, sauf avec --start : ce qui
# reste à faire est affiché à la fin.
# Mise à jour : remplace le binaire et le service, redémarre le service s'il tournait.
# Ne modifie jamais une configuration ni un sudoers existants, sauf changement de profil
# demandé par --profile : l'ancienne configuration et l'ancien sudoers sont alors
# sauvegardés dans /etc/mcp-shell.
#
# POSIX sh : fonctionne avec dash (Debian/Proxmox) et ash/busybox (Alpine).
set -eu

# --- Emplacements -------------------------------------------------------------------------

SRC_DIR=$(cd "$(dirname "$0")" && pwd)
NEW_BIN="$SRC_DIR/bin/mcp-shell"
PKG="$SRC_DIR/packaging"

USER_NAME=mcp-shell
BIN=/usr/local/bin/mcp-shell
ETC=/etc/mcp-shell
CONFIG=$ETC/config.toml
LOG_DIR=/var/log/mcp-shell
HOME_DIR=/var/lib/mcp-shell
SUDOERS=/etc/sudoers.d/mcp-shell
UNIT=/etc/systemd/system/mcp-shell.service
INITD=/etc/init.d/mcp-shell
LOGROTATE=/etc/logrotate.d/mcp-shell
PVE_CERT_CRON=/etc/cron.daily/mcp-shell-cert
DROPIN_DIR=/etc/systemd/system/mcp-shell.service.d
DROPIN=$DROPIN_DIR/10-profil.conf
LE_HOOK=/etc/letsencrypt/renewal-hooks/deploy/mcp-shell
LE_CRON=/etc/periodic/daily/mcp-shell-certbot

# --- Options ------------------------------------------------------------------------------

DRY_RUN=0
ACTION=install
PURGE=0
INIT=auto
CLIENT=paperclip
SERVER_NAME=$(hostname 2>/dev/null || echo serveur)
HOST=
ALLOW_IPS=
PROFILE=
LE_EMAIL=
PVE_CERT=0
RESTART=1
START=0

usage() {
    cat <<'EOF'
Usage : ./install.sh [options]

  --dry-run             affiche ce qui serait fait, sans rien modifier
  --profile PROFIL      ce que l'agent pourra faire :
                          proxmox  lecture seule d'un hôte Proxmox (pct, qm, zfs… via sudo)
                          linux    lecture seule d'un serveur Linux, aucune commande root
                          full     ACCÈS COMPLET : toute commande, root compris (sudo)
                        Par défaut : proxmox sur un hôte Proxmox, sinon linux.
                        Sur une installation existante : change de profil (section [exec]
                        et sudoers remplacés, anciens fichiers sauvegardés).
  --client NOM          nom du client pour le premier jeton (défaut : paperclip)
  --server-name NOM     nom annoncé à l'agent (défaut : nom de la machine)
  --host NOM            nom DNS utilisé par le client (allowed_hosts), ex. mcp.exemple.fr
  --allow-ip CIDR       réseau autorisé à se connecter (répétable), ex. 203.0.113.10/32
  --letsencrypt EMAIL   certificat Let's Encrypt pour --host : obtenu, renouvelé et recopié
                        automatiquement (certbot ; port 80 joignable depuis Internet)
  --pve-cert            Proxmox : copie quotidienne du certificat ACME de pveproxy
  --start               démarre le service à la fin, si plus rien ne l'empêche
  --init TYPE           auto (défaut), systemd, openrc ou none
  --no-restart          mise à jour : ne pas redémarrer le service
  --uninstall           retire binaire, service, sudoers (garde configuration et journaux)
  --purge               avec --uninstall : retire aussi configuration, journaux, utilisateur
  -h, --help            cette aide

--client, --server-name et --allow-ip ne servent qu'à la première installation : hors
changement de profil, une configuration existante n'est jamais modifiée.

Exemple, serveur Debian avec accès complet, prêt à l'emploi :
  ./install.sh --profile full --host mcp.exemple.fr --allow-ip 203.0.113.10/32 \
      --letsencrypt admin@exemple.fr --start
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --uninstall) ACTION=uninstall ;;
        --purge) PURGE=1 ;;
        --pve-cert) PVE_CERT=1 ;;
        --no-restart) RESTART=0 ;;
        --start) START=1 ;;
        --profile) PROFILE=${2:?--profile attend proxmox, linux ou full}; shift ;;
        --letsencrypt) LE_EMAIL=${2:?--letsencrypt attend une adresse électronique}; shift ;;
        --client) CLIENT=${2:?--client attend un nom}; shift ;;
        --server-name) SERVER_NAME=${2:?--server-name attend un nom}; shift ;;
        --host) HOST=${2:?--host attend un nom}; shift ;;
        --allow-ip) ALLOW_IPS="$ALLOW_IPS ${2:?--allow-ip attend un réseau}"; shift ;;
        --init) INIT=${2:?--init attend systemd, openrc, none ou auto}; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "option inconnue : $1" >&2; usage >&2; exit 64 ;;
    esac
    shift
done

# --- Utilitaires --------------------------------------------------------------------------

TODO=
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM

say()  { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
ok()   { printf '    ok : %s\n' "$*"; }
warn() { printf '    ATTENTION : %s\n' "$*" >&2; }
die()  { printf '\nERREUR : %s\n' "$*" >&2; exit 1; }
todo() { TODO="$TODO
  - $*"; }

# Exécute une commande qui modifie le système, ou l'affiche en simulation.
run() {
    if [ "$DRY_RUN" = 1 ]; then
        printf '    [simulation] %s\n' "$*"
    else
        "$@"
    fi
}

# put SOURCE DESTINATION MODE PROPRIÉTAIRE GROUPE : copie atomique (fichier temporaire + mv).
put() {
    run install -m "$3" -o "$4" -g "$5" "$1" "$2.mcp-shell-tmp"
    run mv -f "$2.mcp-shell-tmp" "$2"
}

same_file() { [ -f "$2" ] && cmp -s "$1" "$2"; }

# check_value OPTION VALEUR CARACTÈRES : la valeur est insérée telle quelle dans
# config.toml (par sed) ; un guillemet, un `&` ou un `/` y casserait la configuration.
check_value() {
    # shellcheck disable=SC2254 # $3 est bien une liste de caractères pour le motif
    case "$2" in
        ''|*[!$3]*) die "$1 : valeur invalide '$2' (caractères permis : $3)" ;;
    esac
}

# pkg_install PAQUET : installe un paquet de la distribution (apt ou apk).
APT_UPDATED=0
pkg_install() {
    if [ "$DRY_RUN" = 1 ]; then
        printf '    [simulation] installation du paquet %s\n' "$1"
    elif command -v apt-get >/dev/null 2>&1; then
        if [ "$APT_UPDATED" = 0 ]; then
            apt-get update -q >/dev/null 2>&1 || true
            APT_UPDATED=1
        fi
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$1" >/dev/null 2>"$WORK/pkg.err" \
            || { cat "$WORK/pkg.err" >&2; return 1; }
    elif command -v apk >/dev/null 2>&1; then
        apk add -q "$1" >/dev/null 2>"$WORK/pkg.err" || { cat "$WORK/pkg.err" >&2; return 1; }
    else
        return 1
    fi
}

json_list() { # json_list a b c -> "a", "b", "c"
    out=
    for x in "$@"; do out="$out${out:+, }\"$x\""; done
    printf '%s' "$out"
}

detect_init() {
    [ "$INIT" != auto ] && return
    if [ -d /run/systemd/system ]; then INIT=systemd
    elif command -v rc-update >/dev/null 2>&1; then INIT=openrc
    elif command -v systemctl >/dev/null 2>&1; then INIT=systemd
    else INIT=none
    fi
}

systemd_running() { [ -d /run/systemd/system ]; }

service_active() {
    case "$INIT" in
        systemd) systemd_running && systemctl is-active --quiet mcp-shell ;;
        openrc) rc-service mcp-shell status >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

service_start() {
    case "$INIT" in
        systemd) systemd_running && systemctl start mcp-shell || return 1 ;;
        openrc) rc-service mcp-shell start >/dev/null 2>&1 || return 1 ;;
        *) return 1 ;;
    esac
    sleep 2
    service_active
}

service_stop() {
    case "$INIT" in
        systemd)
            if systemd_running; then run systemctl disable --now mcp-shell 2>/dev/null || true; fi ;;
        openrc)
            run rc-service mcp-shell stop 2>/dev/null || true
            run rc-update del mcp-shell default 2>/dev/null || true ;;
    esac
}

# Valeur d'une clé simple de config.toml : toml_get cert -> /etc/mcp-shell/fullchain.pem
toml_get() {
    [ -f "$CONFIG" ] || return 0
    sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$CONFIG" | head -n 1
}

# build_config SOURCE : la configuration SOURCE (l'exemple, ou la configuration en place)
# où la section [exec] est celle du profil ; le profil est noté sur la première ligne.
build_config() {
    printf '# profil mcp-shell : %s\n' "$PROFILE"
    awk '
        /^# profil mcp-shell : / { next }
        /^\[/ { skip = ($0 ~ /^\[exec\]/) }
        skip { next }
        /^[[:space:]]*$/ { blank = blank "\n"; next }
        { printf "%s%s\n", blank, $0; blank = "" }
    ' "$1"
    printf '\n'
    if [ -n "$EXEC_SRC" ]; then cat "$EXEC_SRC"
    else sed -n '/^\[exec\]/,$p' "$PKG/config.example.toml"; fi
}

# sudo-rs (le sudo par défaut d'Ubuntu depuis la 25.10) refuse les regex dans un sudoers.
sudo_is_rs() { sudo -V 2>/dev/null | sed -n 1p | grep -q '^sudo-rs'; }

sudo_supports_regex() { # sudo d'origine >= 1.9.10
    v=$(sudo -V 2>/dev/null | sed -n '1s/^Sudo version \([0-9][0-9.]*\).*/\1/p')
    [ -n "$v" ] || return 1
    major=$(echo "$v" | cut -d. -f1); minor=$(echo "$v" | cut -d. -f2); patch=$(echo "$v" | cut -d. -f3)
    [ "$major" -gt 1 ] && return 0
    [ "$major" -eq 1 ] && [ "$minor" -gt 9 ] && return 0
    [ "$major" -eq 1 ] && [ "$minor" -eq 9 ] && [ "${patch:-0}" -ge 10 ] && return 0
    return 1
}

# --- Vérifications communes ---------------------------------------------------------------

if [ "$(id -u)" != 0 ]; then
    [ "$DRY_RUN" = 1 ] || die "à lancer en root (sudo ./install.sh)"
    warn "simulation sans root : certaines vérifications peuvent être incomplètes"
fi
detect_init
case "$INIT" in systemd|openrc|none) ;; *) die "--init : systemd, openrc, none ou auto" ;; esac
case "$PROFILE" in ''|auto|proxmox|linux|full) ;; *) die "--profile : proxmox, linux ou full" ;; esac
if [ -n "$LE_EMAIL" ]; then
    [ "$PVE_CERT" = 0 ] || die "--letsencrypt et --pve-cert : choisir l'un ou l'autre"
    [ -n "$HOST" ] || die "--letsencrypt demande --host (le nom DNS du certificat)"
    check_value --letsencrypt "$LE_EMAIL" 'A-Za-z0-9._%+@-'
    check_value --host "$HOST" 'A-Za-z0-9._-'
fi
[ "$DRY_RUN" = 1 ] && say "Mode simulation : rien ne sera modifié."

# --- Désinstallation ----------------------------------------------------------------------

if [ "$ACTION" = uninstall ]; then
    step "Arrêt du service ($INIT)"
    service_stop
    step "Suppression des fichiers installés"
    for f in "$BIN" "$UNIT" "$DROPIN" "$INITD" "$SUDOERS" "$LOGROTATE" "$PVE_CERT_CRON" \
        "$LE_HOOK" "$LE_CRON"; do
        if [ -e "$f" ]; then run rm -f "$f"; ok "$f supprimé"; fi
    done
    [ -d "$DROPIN_DIR" ] && { run rmdir "$DROPIN_DIR" 2>/dev/null || true; }
    [ "$INIT" = systemd ] && systemd_running && run systemctl daemon-reload
    if [ "$PURGE" = 1 ]; then
        step "Purge : configuration, journaux, utilisateur"
        for d in "$ETC" "$LOG_DIR" "$HOME_DIR"; do
            if [ -e "$d" ]; then run rm -rf "$d"; ok "$d supprimé"; fi
        done
        if id "$USER_NAME" >/dev/null 2>&1; then
            # Un processus encore sous ce compte (session ouverte par su, par exemple)
            # empêcherait de le supprimer.
            if [ "$DRY_RUN" = 0 ] && command -v pkill >/dev/null 2>&1; then
                pkill -u "$USER_NAME" 2>/dev/null || true
                n=0
                while pgrep -u "$USER_NAME" >/dev/null 2>&1 && [ "$n" -lt 10 ]; do
                    sleep 1; n=$((n + 1))
                done
                pkill -KILL -u "$USER_NAME" 2>/dev/null || true
            fi
            if command -v userdel >/dev/null 2>&1; then run userdel "$USER_NAME"
            else run deluser "$USER_NAME"; fi
            grep -q "^$USER_NAME:" /etc/group 2>/dev/null && {
                if command -v groupdel >/dev/null 2>&1; then run groupdel "$USER_NAME"
                else run delgroup "$USER_NAME"; fi
            }
            ok "utilisateur $USER_NAME supprimé"
        fi
    else
        say ""
        say "Conservés : $ETC (configuration, jetons), $LOG_DIR (audit), utilisateur $USER_NAME."
        say "Les paquets installés (sudo, bash, certbot) et le certificat Let's Encrypt restent en place."
        say "Pour tout retirer : ./install.sh --uninstall --purge"
    fi
    say ""
    say "mcp-shell désinstallé."
    exit 0
fi

# --- Installation / mise à jour -----------------------------------------------------------

step "Vérification de l'archive"
[ -x "$NEW_BIN" ] || die "binaire introuvable : $NEW_BIN (lancer le script depuis l'archive extraite)"
if [ -f "$NEW_BIN.sha256" ]; then
    (cd "$(dirname "$NEW_BIN")" && sha256sum -c mcp-shell.sha256 >/dev/null 2>&1) \
        || die "empreinte SHA-256 du binaire incorrecte : archive corrompue ?"
    ok "empreinte SHA-256 du binaire"
fi
NEW_VERSION=$("$NEW_BIN" --version) || die "le binaire ne s'exécute pas sur cette machine"
ok "$NEW_VERSION"

FIRST_INSTALL=1
[ -f "$CONFIG" ] && FIRST_INSTALL=0
SWITCH=0   # changement de profil sur une installation existante
if [ "$FIRST_INSTALL" = 0 ]; then
    OLD_VERSION=$("$BIN" --version 2>/dev/null || echo "aucune")
    say "    mise à jour : $OLD_VERSION -> $NEW_VERSION ($CONFIG existant, non modifié)"
    # La nouvelle version doit accepter la configuration AVANT de toucher à quoi que ce soit.
    "$NEW_BIN" check -c "$CONFIG" >/dev/null 2>"$WORK/check.err" || {
        cat "$WORK/check.err" >&2
        die "$NEW_VERSION refuse la configuration actuelle : rien n'a été modifié (voir CHANGELOG.md)"
    }
    ok "la configuration actuelle est valide pour $NEW_VERSION"
    # Le profil est noté en tête de la configuration. Sans cette ligne (installation
    # antérieure aux profils), c'était le profil proxmox.
    CUR_PROFILE=$(sed -n '1,5s/^# profil mcp-shell : \([a-z]*\)$/\1/p' "$CONFIG" | head -n 1)
    case "$CUR_PROFILE" in proxmox|linux|full) ;; *) CUR_PROFILE=proxmox ;; esac
    case "$PROFILE" in
        ''|auto|"$CUR_PROFILE") PROFILE=$CUR_PROFILE; say "    profil : $PROFILE" ;;
        *) SWITCH=1; say "    changement de profil demandé : $CUR_PROFILE -> $PROFILE" ;;
    esac
else
    case "$PROFILE" in ''|auto)
        if command -v pveversion >/dev/null 2>&1; then PROFILE=proxmox; else PROFILE=linux; fi ;;
    esac
    say "    première installation, profil : $PROFILE"
    # Avant toute modification : les valeurs qui iront dans la configuration.
    check_value --client "$CLIENT" 'A-Za-z0-9._-'
    check_value --server-name "$SERVER_NAME" 'A-Za-z0-9._-'
    [ -z "$HOST" ] || check_value --host "$HOST" 'A-Za-z0-9._-'
    for net in $ALLOW_IPS; do check_value --allow-ip "$net" '0-9A-Fa-f:./'; done
fi

# Fichiers du profil : section [exec] de la configuration (vide : celle de l'exemple) et
# sudoers (vide : aucune commande root).
case "$PROFILE" in
    proxmox) EXEC_SRC= ; SUDOERS_SRC=$PKG/sudoers.mcp-shell ;;
    linux)   EXEC_SRC=$PKG/exec.linux.toml ; SUDOERS_SRC= ;;
    full)    EXEC_SRC=$PKG/exec.full.toml ; SUDOERS_SRC=$PKG/sudoers.full ;;
esac
for f in $EXEC_SRC $SUDOERS_SRC; do
    [ -f "$f" ] || die "fichier du profil $PROFILE introuvable : $f"
done
if [ "$PROFILE" = full ] && { [ "$FIRST_INSTALL" = 1 ] || [ "$SWITCH" = 1 ]; }; then
    warn "profil full : le jeton de ce serveur vaudra un accès ROOT à la machine"
    warn "(toute commande acceptée, sudo sans restriction). Voir README, « Modèle de sécurité »."
fi
STAMP=$(date +%Y%m%d-%H%M%S)   # suffixe des sauvegardes

WAS_ACTIVE=0
service_active && WAS_ACTIVE=1

step "Utilisateur $USER_NAME"
if id "$USER_NAME" >/dev/null 2>&1; then
    ok "existe déjà"
else
    if command -v useradd >/dev/null 2>&1; then
        run useradd --system --home-dir "$HOME_DIR" --create-home --shell /usr/sbin/nologin "$USER_NAME"
    else
        run addgroup -S "$USER_NAME"
        run adduser -S -D -H -h "$HOME_DIR" -s /sbin/nologin -G "$USER_NAME" "$USER_NAME"
    fi
    ok "créé (système, sans shell de connexion)"
fi
if grep -q '^systemd-journal:' /etc/group 2>/dev/null && command -v usermod >/dev/null 2>&1; then
    if ! id -nG "$USER_NAME" 2>/dev/null | tr ' ' '\n' | grep -qx systemd-journal; then
        run usermod -aG systemd-journal "$USER_NAME"
        ok "ajouté au groupe systemd-journal (journalctl)"
    fi
fi

step "Répertoires"
run install -d -m 0750 -o root -g "$USER_NAME" "$ETC"
run install -d -m 0750 -o "$USER_NAME" -g "$USER_NAME" "$LOG_DIR"
run install -d -m 0750 -o "$USER_NAME" -g "$USER_NAME" "$HOME_DIR"
ok "$ETC, $LOG_DIR, $HOME_DIR"

step "Binaire $BIN"
BIN_CHANGED=0
if same_file "$NEW_BIN" "$BIN"; then
    ok "déjà à jour"
else
    put "$NEW_BIN" "$BIN" 0755 root root
    BIN_CHANGED=1
    ok "installé ($NEW_VERSION)"
fi

step "Configuration $CONFIG"
TOKEN=
CFG_CHANGED=0
if [ "$FIRST_INSTALL" = 0 ] && [ "$SWITCH" = 0 ]; then
    ok "existante, non modifiée"
elif [ "$FIRST_INSTALL" = 0 ]; then
    # Changement de profil : seule la section [exec] est remplacée ; jetons, TLS et
    # réglages réseau sont repris tels quels.
    build_config "$CONFIG" > "$WORK/config.toml"
    [ "$(grep -c '^\[exec\]' "$WORK/config.toml")" = 1 ] \
        || die "section [exec] introuvable ou en double : rien n'a été modifié"
    "$NEW_BIN" check -c "$WORK/config.toml" >/dev/null 2>"$WORK/check.err" || {
        cat "$WORK/check.err" >&2
        die "la configuration du profil $PROFILE est invalide : rien n'a été modifié"
    }
    run cp -p "$CONFIG" "$ETC/config.toml.avant-$STAMP"
    put "$WORK/config.toml" "$CONFIG" 0640 root "$USER_NAME"
    CFG_CHANGED=1
    ok "section [exec] remplacée par celle du profil $PROFILE (jetons, TLS, réseau inchangés)"
    ok "ancienne configuration : $ETC/config.toml.avant-$STAMP"
else
    TOKEN=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
    [ ${#TOKEN} -eq 64 ] || die "génération du jeton impossible"
    HASH=$(printf '%s' "$TOKEN" | sha256sum | cut -d' ' -f1)
    build_config "$PKG/config.example.toml" > "$WORK/config.toml"
    sed -i \
        -e "s/^server_name = \"[^\"]*\"/server_name = \"$SERVER_NAME\"/" \
        -e "s/^name = \"paperclip\"/name = \"$CLIENT\"/" \
        -e "s/^sha256 = \"0\{64\}\"/sha256 = \"$HASH\"/" \
        "$WORK/config.toml"
    if [ -n "$HOST" ]; then
        port=$(sed -n 's/^listen = "[^"]*:\([0-9]*\)".*/\1/p' "$WORK/config.toml")
        sed -i "s/^allowed_hosts = .*/allowed_hosts = [$(json_list "$HOST" "$HOST:$port")]/" "$WORK/config.toml"
    fi
    if [ -n "$ALLOW_IPS" ]; then
        # shellcheck disable=SC2086 # découpage voulu
        sed -i "s|^allowed_ips = .*|allowed_ips = [$(json_list $ALLOW_IPS)]|" "$WORK/config.toml"
    fi
    "$NEW_BIN" check -c "$WORK/config.toml" >/dev/null 2>"$WORK/check.err" || {
        cat "$WORK/check.err" >&2
        die "la configuration générée est invalide (option --host ou --allow-ip incorrecte ?)"
    }
    put "$WORK/config.toml" "$CONFIG" 0640 root "$USER_NAME"
    ok "créée (profil $PROFILE), avec un jeton neuf pour le client '$CLIENT'"
fi
if [ -f "$WORK/config.toml" ]; then
    # Le shell des commandes (bash par défaut) n'est pas toujours installé (Alpine).
    SHELL_PATH=$(sed -n 's/^shell = "\([^"]*\)".*/\1/p' "$WORK/config.toml" | head -n 1)
    if [ "$SHELL_PATH" = /bin/bash ] && [ ! -x /bin/bash ]; then
        if pkg_install bash; then ok "bash installé (shell des commandes)"
        else warn "bash n'a pas pu être installé"; fi
    fi
fi

step "sudoers $SUDOERS"
# WANT : le sudoers à installer ; vide si le profil n'en a pas ou s'il est inutilisable ici.
WANT=$SUDOERS_SRC
if [ -n "$WANT" ] && ! command -v visudo >/dev/null 2>&1; then
    if pkg_install sudo; then ok "sudo installé"; fi
fi
if [ -z "$WANT" ]; then
    :
elif [ "$DRY_RUN" = 1 ] && ! command -v visudo >/dev/null 2>&1; then
    say "    [simulation] installation de $SUDOERS (profil $PROFILE)"
    WANT=
elif ! command -v sudo >/dev/null 2>&1 || ! command -v visudo >/dev/null 2>&1; then
    warn "sudo n'a pas pu être installé : commandes root impossibles"
    todo "installer sudo (apt install sudo / apk add sudo), puis relancer ./install.sh"
    WANT=
elif [ "$PROFILE" = proxmox ] && sudo_is_rs; then
    warn "le sudo de cette machine est sudo-rs, qui ne gère pas les regex ^…\$ du profil proxmox"
    if [ -x /usr/bin/sudo.ws ]; then
        todo "revenir au sudo d'origine (update-alternatives --set sudo /usr/bin/sudo.ws), puis relancer ./install.sh"
    else
        todo "installer le sudo d'origine (>= 1.9.10) à la place de sudo-rs, puis relancer ./install.sh"
    fi
    WANT=
elif [ "$PROFILE" = proxmox ] && ! sudo_supports_regex; then
    warn "$(sudo -V 2>/dev/null | sed -n 1p) : les regex ^…\$ du profil proxmox demandent sudo >= 1.9.10"
    todo "mettre sudo à jour (>= 1.9.10), puis relancer ./install.sh"
    WANT=
elif ! visudo -cf "$WANT" >/dev/null 2>&1; then
    die "$WANT invalide selon visudo : rien n'a été installé pour sudo"
fi
if [ ! -f "$SUDOERS" ]; then
    if [ -n "$WANT" ]; then
        put "$WANT" "$SUDOERS" 0440 root root
        ok "installé (profil $PROFILE, validé par visudo)"
    elif [ -z "$SUDOERS_SRC" ]; then
        ok "profil $PROFILE : aucune commande root, pas de sudoers"
    fi
elif [ -n "$WANT" ] && same_file "$WANT" "$SUDOERS"; then
    ok "identique à celui de l'archive (profil $PROFILE)"
elif [ "$SWITCH" = 1 ]; then
    # Changement de profil : l'ancien sudoers ne doit pas survivre au profil qu'il servait.
    run install -m 0440 -o root -g root "$SUDOERS" "$ETC/sudoers.avant-$STAMP"
    if [ -n "$WANT" ]; then
        put "$WANT" "$SUDOERS" 0440 root root
        ok "remplacé par celui du profil $PROFILE (validé par visudo)"
    else
        run rm -f "$SUDOERS"
        ok "retiré (profil $PROFILE)"
    fi
    ok "ancien sudoers : $ETC/sudoers.avant-$STAMP"
elif [ -z "$SUDOERS_SRC" ]; then
    ok "existant, NON modifié (le profil $PROFILE n'en demande pas)"
elif [ -n "$WANT" ]; then
    ok "existant, NON modifié ; différences avec celui de l'archive (profil $PROFILE) :"
    diff -u "$SUDOERS" "$WANT" | sed 's/^/      /' || true
    todo "comparer $SUDOERS avec packaging/$(basename "$WANT") (diff ci-dessus), puis visudo -cf $SUDOERS"
else
    ok "existant, NON modifié"
fi

step "Service ($INIT)"
SVC_CHANGED=0
case "$INIT" in
    systemd)
        if same_file "$PKG/mcp-shell.service" "$UNIT"; then ok "$UNIT déjà à jour"
        else put "$PKG/mcp-shell.service" "$UNIT" 0644 root root; SVC_CHANGED=1; ok "$UNIT installé"; fi
        # Profil full : lève le cloisonnement de /home, /root et /tmp, que les commandes
        # lancées par sudo hériteraient du service.
        if [ "$PROFILE" = full ]; then
            if same_file "$PKG/mcp-shell.full.conf" "$DROPIN"; then ok "$DROPIN déjà à jour"
            else
                run install -d -m 0755 "$DROPIN_DIR"
                put "$PKG/mcp-shell.full.conf" "$DROPIN" 0644 root root
                SVC_CHANGED=1
                ok "$DROPIN installé (profil full)"
            fi
        elif [ -f "$DROPIN" ]; then
            run rm -f "$DROPIN"
            SVC_CHANGED=1
            ok "$DROPIN retiré (profil $PROFILE)"
        fi
        if systemd_running; then
            run systemctl daemon-reload
            run systemctl enable mcp-shell >/dev/null 2>&1
            ok "activé au démarrage"
        else
            warn "systemd ne tourne pas : unité installée mais non activée"
        fi
        say "    personnalisation : systemctl edit mcp-shell (le fichier installé est remplacé à chaque mise à jour)"
        ;;
    openrc)
        if same_file "$PKG/mcp-shell.openrc" "$INITD"; then ok "$INITD déjà à jour"
        else put "$PKG/mcp-shell.openrc" "$INITD" 0755 root root; SVC_CHANGED=1; ok "$INITD installé"; fi
        run rc-update add mcp-shell default >/dev/null 2>&1 || true
        ok "activé au démarrage (runlevel default)"
        ;;
    none)
        warn "aucun gestionnaire de services détecté : à lancer soi-même"
        todo "lancer le service : su -s /bin/sh $USER_NAME -c '$BIN serve -c $CONFIG'"
        ;;
esac

step "Rotation des journaux"
if [ -d /etc/logrotate.d ]; then
    if same_file "$PKG/mcp-shell.logrotate" "$LOGROTATE"; then ok "déjà à jour"
    else put "$PKG/mcp-shell.logrotate" "$LOGROTATE" 0644 root root; ok "$LOGROTATE installé"; fi
else
    ok "logrotate absent : rien à faire (penser à la rotation de $LOG_DIR/audit.jsonl)"
fi

if [ "$PVE_CERT" = 1 ]; then
    step "Certificat Proxmox"
    [ -f /etc/pve/local/pveproxy-ssl.pem ] \
        || die "/etc/pve/local/pveproxy-ssl.pem absent : configurer d'abord ACME (Datacenter -> ACME)"
    cat > "$WORK/cert" <<EOF
#!/bin/sh
# Installé par mcp-shell/install.sh : copie le certificat ACME de Proxmox pour mcp-shell.
# mcp-shell le recharge à chaud (reload_interval_secs).
install -m 0640 -g $USER_NAME /etc/pve/local/pveproxy-ssl.pem $ETC/fullchain.pem
install -m 0640 -g $USER_NAME /etc/pve/local/pveproxy-ssl.key $ETC/privkey.pem
EOF
    put "$WORK/cert" "$PVE_CERT_CRON" 0755 root root
    run "$PVE_CERT_CRON"
    ok "certificat copié ; copie quotidienne via $PVE_CERT_CRON"
fi

if [ -n "$LE_EMAIL" ]; then
    step "Certificat Let's Encrypt ($HOST)"
    if ! command -v certbot >/dev/null 2>&1; then
        pkg_install certbot || die "certbot n'a pas pu être installé : l'installer, puis relancer"
        ok "certbot installé"
    fi
    LIVE=/etc/letsencrypt/live/$HOST
    CERT_DST=$(toml_get cert); CERT_DST=${CERT_DST:-$ETC/fullchain.pem}
    KEY_DST=$(toml_get key); KEY_DST=${KEY_DST:-$ETC/privkey.pem}
    check_value "[tls].cert" "$CERT_DST" 'A-Za-z0-9._/-'
    check_value "[tls].key" "$KEY_DST" 'A-Za-z0-9._/-'
    # Lancé par certbot après chaque renouvellement réussi : copie le certificat là où
    # mcp-shell le lit ; mcp-shell le recharge à chaud (reload_interval_secs).
    cat > "$WORK/le-hook" <<HOOK
#!/bin/sh
# Installé par mcp-shell/install.sh : copie le certificat Let's Encrypt pour mcp-shell.
[ "\${RENEWED_LINEAGE:-}" = "$LIVE" ] || exit 0
install -m 0640 -g $USER_NAME "$LIVE/fullchain.pem" "$CERT_DST"
install -m 0640 -g $USER_NAME "$LIVE/privkey.pem" "$KEY_DST"
HOOK
    run install -d -m 0755 "$(dirname "$LE_HOOK")"
    put "$WORK/le-hook" "$LE_HOOK" 0755 root root
    if [ "$DRY_RUN" = 1 ]; then
        say "    [simulation] certbot certonly --standalone -m $LE_EMAIL -d $HOST, copie vers $CERT_DST"
    else
        if [ -f "$LIVE/fullchain.pem" ]; then
            ok "certificat déjà présent dans $LIVE"
        elif certbot certonly --standalone --non-interactive --agree-tos \
                -m "$LE_EMAIL" -d "$HOST"; then
            ok "certificat obtenu"
        else
            warn "certbot n'a pas obtenu le certificat (message ci-dessus)"
            todo "certificat : $HOST doit pointer vers cette machine, et le port 80 être libre et joignable depuis Internet. Si un serveur web occupe le port 80, obtenir le certificat avec lui (certbot --nginx -d $HOST, ou --webroot). Puis relancer : ./install.sh --host $HOST --letsencrypt $LE_EMAIL"
        fi
        if [ -f "$LIVE/fullchain.pem" ]; then
            if RENEWED_LINEAGE="$LIVE" "$LE_HOOK"; then
                ok "certificat copié ($CERT_DST) ; recopié à chaque renouvellement par $LE_HOOK"
            else
                warn "copie du certificat impossible"
                todo "copier le certificat : RENEWED_LINEAGE=$LIVE $LE_HOOK"
            fi
        fi
    fi
    # Debian : le paquet certbot fournit son renouvellement périodique (timer systemd, cron).
    # Alpine : rien de tel, d'où cette tâche quotidienne.
    if [ -d "$(dirname "$LE_CRON")" ] && ! systemd_running; then
        printf '#!/bin/sh\n# Installé par mcp-shell/install.sh : renouvellement Let'"'"'s Encrypt.\nexec certbot renew --quiet\n' > "$WORK/le-cron"
        put "$WORK/le-cron" "$LE_CRON" 0755 root root
        ok "renouvellement quotidien : $LE_CRON"
        todo "vérifier que crond tourne : rc-update add crond default && rc-service crond start"
    fi
    if [ -f "$CONFIG" ] && ! grep -q "^allowed_hosts = .*\"$HOST\"" "$CONFIG"; then
        todo "allowed_hosts : ajouter \"$HOST\" dans $CONFIG (nom utilisé par le client)"
    fi
    todo "pare-feu : garder le port 80 joignable depuis Internet (renouvellement du certificat)"
fi

# --- Démarrage / redémarrage --------------------------------------------------------------

if [ "$FIRST_INSTALL" = 0 ]; then
    if [ "$WAS_ACTIVE" = 1 ] && [ "$BIN_CHANGED" = 0 ] && [ "$SVC_CHANGED" = 0 ] \
        && [ "$CFG_CHANGED" = 0 ]; then
        say ""
        say "    binaire, service et configuration inchangés : pas de redémarrage"
    elif [ "$WAS_ACTIVE" = 1 ] && [ "$RESTART" = 1 ]; then
        step "Redémarrage du service"
        case "$INIT" in
            systemd) run systemctl restart mcp-shell ;;
            openrc) run rc-service mcp-shell restart ;;
        esac
        ok "redémarré"
    elif [ "$WAS_ACTIVE" = 1 ]; then
        todo "redémarrer le service pour appliquer les changements"
    fi
fi

# --- Ce qui reste à faire -----------------------------------------------------------------

READY=1   # plus rien n'empêche de démarrer le service ?
if [ -f "$CONFIG" ] && [ "$DRY_RUN" = 0 ]; then
    CERT=$(toml_get cert)
    SHELL_PATH=$(toml_get shell)
    if grep -q '^\[tls\]' "$CONFIG"; then
        if [ ! -f "$CERT" ]; then
            READY=0
            [ -n "$LE_EMAIL" ] || todo "certificat TLS absent ($CERT) : relancer avec --host NOM --letsencrypt EMAIL (ou --pve-cert sur Proxmox), ou reverse proxy local (README §3)"
        elif ! su -s /bin/sh "$USER_NAME" -c "test -r '$CERT'" 2>/dev/null; then
            READY=0
            todo "$CERT illisible par l'utilisateur $USER_NAME (groupe $USER_NAME, mode 0640)"
        fi
    fi
    if grep -q '^allowed_hosts = .*exemple\.fr' "$CONFIG"; then
        READY=0
        todo "allowed_hosts : remplacer mcp-pve.exemple.fr par le nom réel dans $CONFIG"
    fi
    if grep -q '"203\.0\.113\.10/32"' "$CONFIG"; then
        READY=0
        todo "allowed_ips : remplacer 203.0.113.10/32 (adresse d'exemple) par l'IP du client dans $CONFIG"
    fi
    if [ -n "$SHELL_PATH" ] && [ ! -x "$SHELL_PATH" ]; then
        READY=0
        todo "shell $SHELL_PATH absent (apt install bash / apk add bash) ou changer [exec].shell"
    fi
fi
if [ "$FIRST_INSTALL" = 1 ] || [ "$SWITCH" = 1 ]; then
    if [ "$PROFILE" = full ]; then
        todo "profil full : le jeton vaut un accès root. Limiter allowed_ips dans $CONFIG et le pare-feu à l'adresse du client"
    else
        todo "relire [exec].allow et deny dans $CONFIG${SUDOERS_SRC:+, et $SUDOERS en cohérence} (README §5)"
    fi
fi
[ "$FIRST_INSTALL" = 1 ] && todo "tester : $BIN check -c $CONFIG --command 'uptime'"

STARTED=0
if [ "$WAS_ACTIVE" = 0 ] && [ "$INIT" != none ]; then
    case "$INIT" in
        systemd) HOW="systemctl start mcp-shell && journalctl -u mcp-shell -n 20" ;;
        openrc) HOW="rc-service mcp-shell start && tail $LOG_DIR/service.log" ;;
    esac
    if [ "$START" = 1 ] && [ "$DRY_RUN" = 1 ]; then
        say ""
        say "    [simulation] démarrage du service si plus rien ne l'empêche"
    elif [ "$START" = 1 ] && [ "$READY" = 1 ]; then
        step "Démarrage du service"
        if service_start; then
            STARTED=1
            ok "démarré"
        else
            warn "le service n'a pas démarré"
            todo "démarrer : $HOW"
        fi
    elif [ "$START" = 1 ]; then
        warn "--start : service NON démarré, voir « Reste à faire »"
        todo "puis démarrer : $HOW (ou relancer ./install.sh --start)"
    elif [ "$FIRST_INSTALL" = 1 ]; then
        todo "démarrer : $HOW (ou relancer ./install.sh --start)"
    fi
fi

say ""
say "==========================================================================="
if [ "$DRY_RUN" = 1 ]; then
    say "Simulation terminée : rien n'a été modifié."
elif [ "$STARTED" = 1 ]; then
    say "$NEW_VERSION installé, profil $PROFILE. Le service est démarré."
elif [ "$FIRST_INSTALL" = 1 ]; then
    say "$NEW_VERSION installé, profil $PROFILE. Le service n'est PAS démarré."
elif [ "$SWITCH" = 1 ]; then
    say "$NEW_VERSION : profil $PROFILE appliqué."
else
    say "$NEW_VERSION installé (mise à jour)."
fi

if [ -n "$TOKEN" ] && [ "$DRY_RUN" = 0 ]; then
    url_host=${HOST:-<nom-du-serveur>}
    port=$(sed -n 's/^listen = "[^"]*:\([0-9]*\)".*/\1/p' "$CONFIG")
    say ""
    say "Jeton du client '$CLIENT' (affiché une seule fois, seule son empreinte est stockée) :"
    say ""
    say "  $TOKEN"
    say ""
    say "Déclaration côté client (Claude Code) :"
    say "  claude mcp add --transport http --scope project $SERVER_NAME \\"
    say "    https://$url_host:$port/mcp \\"
    say "    --header \"Authorization: Bearer $TOKEN\""
fi

if [ -n "$TODO" ]; then
    say ""
    say "Reste à faire :$TODO"
fi
say "==========================================================================="
