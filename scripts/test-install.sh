#!/bin/sh
# INIT_OPT est volontairement découpé en mots (vide ou "--init systemd").
# shellcheck disable=SC2086
# Test de bout en bout de install.sh.
#
#   scripts/test-install.sh IMAGE ARCHIVE     dans un conteneur jetable
#   ex. scripts/test-install.sh alpine:3.20 dist/mcp-shell-0.2.0-x86_64-linux.tar.gz
#
#   scripts/test-install.sh --local ARCHIVE   SUR CETTE MACHINE, en root (sudo)
#   Installe, démarre puis purge réellement mcp-shell, et y pose de faux pct, qm,
#   pveversion et certbot : à réserver à une machine jetable (CI). C'est le seul mode qui
#   teste le service sous un vrai systemd, cloisonnement du profil full compris.
#
# Déroulé : simulation, première installation (profil linux, détecté), certificat
# Let's Encrypt (faux certbot) et son renouvellement, passage au profil proxmox, serveur
# démarré et appels MCP réels (dont une commande via sudo et les regex sudoers), mise à jour
# idempotente, sudoers modifié non écrasé, passage au profil full (accès complet) puis
# retour au profil linux, désinstallation, purge, détection d'un hôte Proxmox.
set -eu

if [ "${1:-}" = --local ]; then
    ARCHIVE=${2:?archive de release attendue}
    SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
    sudo cp "$ARCHIVE" /tmp/mcp-shell.tar.gz
    exec sudo sh "$SELF" --inside
elif [ "${1:-}" != --inside ]; then
    IMAGE=${1:?image Docker attendue (debian:12, alpine:3.20…)}
    ARCHIVE=${2:?archive de release attendue}
    ARCHIVE=$(cd "$(dirname "$ARCHIVE")" && pwd)/$(basename "$ARCHIVE")
    SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
    exec docker run --rm \
        -v "$ARCHIVE:/tmp/mcp-shell.tar.gz:ro" \
        -v "$SELF:/tmp/test-install.sh:ro" \
        "$IMAGE" sh /tmp/test-install.sh --inside
fi

# ------------------------------------------------------------- sur la machine de test ------

fail() { printf '\nÉCHEC : %s\n' "$*" >&2; exit 1; }
pass() { printf '  ✓ %s\n' "$*"; }
title() { printf '\n### %s\n' "$*"; }
perm() { stat -c '%a %U:%G' "$1"; }

# install LOG OPTIONS… : lance install.sh, affiche son journal, échoue s'il échoue.
install() {
    log=$1; shift
    ./install.sh $INIT_OPT "$@" > "$log" 2>&1 || { cat "$log"; fail "install.sh $*"; }
    cat "$log"
}

# sudo et bash ne sont PAS installés ici : c'est à install.sh de le faire, selon le profil.
# REAL=1 : le service est démarré par un vrai systemd, avec le cloisonnement de son unité.
title "Dépendances"
REAL=0
if command -v apk >/dev/null 2>&1; then
    apk add -q curl openssl openrc logrotate >/dev/null || fail "apk add"
    INIT_OPT=          # détection automatique : OpenRC
    EXPECT_SERVICE=/etc/init.d/mcp-shell
    ALPINE=1
elif [ -d /run/systemd/system ]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null || fail "apt-get update"
    apt-get install -y -qq curl openssl logrotate procps >/dev/null || fail "apt-get install"
    INIT_OPT=          # détection automatique : systemd
    EXPECT_SERVICE=/etc/systemd/system/mcp-shell.service
    ALPINE=0
    REAL=1
else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null || fail "apt-get update"
    apt-get install -y -qq curl openssl logrotate procps >/dev/null || fail "apt-get install"
    INIT_OPT="--init systemd"   # pas de systemd dans le conteneur : unité installée, non activée
    EXPECT_SERVICE=/etc/systemd/system/mcp-shell.service
    ALPINE=0
fi
grep -E '^(PRETTY_NAME)=' /etc/os-release
# Sur une machine réelle, sudo est en général déjà là : son installation par install.sh
# n'est vérifiée que dans les conteneurs.
HAD_SUDO=0
if command -v sudo >/dev/null 2>&1; then
    [ $REAL = 1 ] || fail "sudo déjà présent : le test ne prouverait rien"
    HAD_SUDO=1
    # Le sudoers du profil proxmox (regex) fait partie du test : il faut le sudo d'origine.
    if sudo -V 2>/dev/null | sed -n 1p | grep -q '^sudo-rs'; then
        fail "le sudo de cette machine est sudo-rs : test à lancer avec le sudo d'origine (Debian, Ubuntu 24.04)"
    fi
fi
[ ! -e /etc/mcp-shell ] || fail "/etc/mcp-shell existe déjà : cette machine n'est pas vierge"
id mcp-shell >/dev/null 2>&1 && fail "le compte mcp-shell existe déjà : cette machine n'est pas vierge"
FAKES="/usr/sbin/pct /usr/sbin/qm /usr/bin/pveversion /usr/local/bin/certbot /usr/local/bin/sudo"
for f in $FAKES /etc/letsencrypt; do
    [ ! -e "$f" ] || fail "$f existe déjà : le test y poserait un faux, cette machine n'est pas vierge"
done
# Ce que le test a posé hors de mcp-shell est retiré, quoi qu'il arrive.
cleanup() {
    set +e
    # shellcheck disable=SC2086 # liste de fichiers
    rm -rf $FAKES /etc/letsencrypt /tmp/a /tmp/certbot.args
    mountpoint -q /mnt/mcp-shell-test && umount /mnt/mcp-shell-test
    rmdir /mnt/mcp-shell-test 2>/dev/null
}
trap cleanup EXIT

HOST=mcp-ci.exemple.org
C=/etc/mcp-shell/config.toml
S=/etc/sudoers.d/mcp-shell
DROPIN=/etc/systemd/system/mcp-shell.service.d/10-profil.conf
LIVE=/etc/letsencrypt/live/$HOST
HOOK=/etc/letsencrypt/renewal-hooks/deploy/mcp-shell

rm -rf /tmp/a && mkdir -p /tmp/a && tar xzf /tmp/mcp-shell.tar.gz -C /tmp/a
cd /tmp/a/mcp-shell-*
[ -x install.sh ] || fail "install.sh absent de l'archive"

title "Simulation"
./install.sh --dry-run $INIT_OPT --profile full --host $HOST --letsencrypt admin@exemple.fr --start \
    > /tmp/dry.log 2>&1 || { cat /tmp/dry.log; fail "simulation"; }
[ ! -e /etc/mcp-shell ] || fail "la simulation a créé /etc/mcp-shell"
[ ! -e /usr/local/bin/mcp-shell ] || fail "la simulation a installé le binaire"
[ ! -e /etc/letsencrypt ] || fail "la simulation a créé /etc/letsencrypt"
id mcp-shell >/dev/null 2>&1 && fail "la simulation a créé l'utilisateur"
[ $HAD_SUDO = 1 ] || { command -v sudo >/dev/null 2>&1 && fail "la simulation a installé sudo"; }
command -v certbot >/dev/null 2>&1 && fail "la simulation a installé certbot"
grep -q 'rien ne sera modifié' /tmp/dry.log || fail "message de simulation absent"
grep -q 'profil : full' /tmp/dry.log || { cat /tmp/dry.log; fail "profil absent de la simulation"; }
pass "rien n'est modifié"

title "Options refusées avant toute modification"
refused() { # refused MESSAGE OPTIONS…
    msg=$1; shift
    if ./install.sh $INIT_OPT "$@" > /tmp/bad-opt.log 2>&1; then
        cat /tmp/bad-opt.log; fail "options acceptées : $*"
    fi
    grep -q -e "$msg" /tmp/bad-opt.log || { cat /tmp/bad-opt.log; fail "message pour : $*"; }
}
refused 'valeur invalide' --client 'a"b'
refused 'valeur invalide' --server-name 'a&b'
refused 'valeur invalide' --host 'a/b'
refused 'valeur invalide' --allow-ip '10.0.0.1/32"'
refused 'valeur invalide' --host $HOST --letsencrypt 'a b@exemple.fr'
refused '--profile' --profile root
refused 'demande --host' --letsencrypt admin@exemple.fr
refused "l'un ou l'autre" --host $HOST --letsencrypt admin@exemple.fr --pve-cert
id mcp-shell >/dev/null 2>&1 && fail "utilisateur créé malgré le refus"
[ ! -e $C ] || fail "configuration écrite malgré le refus"
pass "valeurs invalides refusées"

title "Première installation : profil linux détecté (pas un hôte Proxmox)"
install /tmp/install.log --client ci --server-name ci-test --host $HOST \
    --allow-ip 127.0.0.1/32 --allow-ip 203.0.113.0/24
TOKEN=$(sed -n 's/^  \([0-9a-f]\{64\}\)$/\1/p' /tmp/install.log)
[ ${#TOKEN} -eq 64 ] || fail "jeton non affiché"
pass "jeton affiché"

[ "$(perm /usr/local/bin/mcp-shell)" = "755 root:root" ] || fail "binaire : $(perm /usr/local/bin/mcp-shell)"
[ "$(perm /etc/mcp-shell)" = "750 root:mcp-shell" ] || fail "/etc/mcp-shell : $(perm /etc/mcp-shell)"
[ "$(perm $C)" = "640 root:mcp-shell" ] || fail "config : $(perm $C)"
[ "$(perm /var/log/mcp-shell)" = "750 mcp-shell:mcp-shell" ] || fail "journaux : $(perm /var/log/mcp-shell)"
[ -f "$EXPECT_SERVICE" ] || fail "service absent : $EXPECT_SERVICE"
[ -f /etc/logrotate.d/mcp-shell ] || fail "logrotate absent"
logrotate -d /etc/logrotate.d/mcp-shell >/dev/null 2>&1 || fail "logrotate refuse la configuration"
if [ $REAL = 1 ]; then
    systemd-analyze verify "$EXPECT_SERVICE" || fail "systemd refuse l'unité"
    [ "$(systemctl is-enabled mcp-shell)" = enabled ] || fail "service non activé au démarrage"
    systemctl is-active --quiet mcp-shell && fail "le service a été démarré sans --start"
fi
pass "fichiers et droits"

HASH=$(printf '%s' "$TOKEN" | sha256sum | cut -d' ' -f1)
has_settings() { # les réglages de la première installation sont (toujours) là
    grep -q "^sha256 = \"$HASH\"" $C || fail "empreinte du jeton absente de la configuration"
    grep -q '^name = "ci"' $C || fail "nom du client"
    grep -q '^server_name = "ci-test"' $C || fail "server_name"
    grep -q "^allowed_hosts = \[\"$HOST\", \"$HOST:8443\"\]" $C || fail "allowed_hosts"
    grep -q '^allowed_ips = \["127.0.0.1/32", "203.0.113.0/24"\]' $C || fail "allowed_ips"
    [ "$(grep -c '^\[exec\]' $C)" = 1 ] || fail "section [exec] absente ou en double"
    /usr/local/bin/mcp-shell check -c $C > /dev/null || fail "mcp-shell check"
}
has_settings
grep -q 'certificat TLS absent' /tmp/install.log || fail "le certificat manquant n'est pas signalé"
grep -q "allowed_ips : remplacer" /tmp/install.log && fail "faux rappel allowed_ips (valeurs fournies par --allow-ip)"
grep -q "n'est PAS démarré" /tmp/install.log || fail "le service ne doit pas être démarré"
pass "configuration générée et valide"

[ "$(sed -n 1p $C)" = "# profil mcp-shell : linux" ] || fail "profil : $(sed -n 1p $C)"
[ ! -e $S ] || fail "profil linux : sudoers installé"
[ $HAD_SUDO = 1 ] || { command -v sudo >/dev/null 2>&1 && fail "profil linux : sudo installé sans raison"; }
[ -x /bin/bash ] || fail "bash (shell des commandes) non installé"
check() { /usr/local/bin/mcp-shell check -c $C --command "$1" >/dev/null 2>&1; }
check 'uptime' || fail "profil linux : uptime refusée"
check 'cat /etc/os-release | grep -i name' || fail "profil linux : filtre refusé"
check 'sudo -n /usr/sbin/pct list' && fail "profil linux : commande sudo acceptée"
check 'cat /etc/shadow' && fail "profil linux : lecture hors liste acceptée"
pass "profil linux : lecture seule, ni sudo ni sudoers"

title "Certificat Let's Encrypt (faux certbot : certificat auto-signé)"
cat > /usr/local/bin/certbot <<'EOF'
#!/bin/sh
echo "$*" >> /tmp/certbot.args
issue() { # issue NOM
    mkdir -p "/etc/letsencrypt/live/$1"
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$1" \
        -addext "subjectAltName=DNS:$1" -keyout "/etc/letsencrypt/live/$1/privkey.pem" \
        -out "/etc/letsencrypt/live/$1/fullchain.pem" 2>/dev/null
}
case "$1" in
    certonly)
        while [ $# -gt 0 ]; do [ "$1" = -d ] && name=$2; shift; done
        issue "$name" ;;
    renew) # comme le vrai : renouvelle tout, puis lance les scripts deploy pour chacun
        for d in /etc/letsencrypt/live/*; do
            issue "$(basename "$d")"
            for h in /etc/letsencrypt/renewal-hooks/deploy/*; do RENEWED_LINEAGE=$d "$h"; done
        done ;;
esac
EOF
chmod 0755 /usr/local/bin/certbot
SUM_BEFORE=$(sha256sum $C)
install /tmp/le.log --host $HOST --letsencrypt admin@exemple.fr
grep -q -- "certonly --standalone --non-interactive --agree-tos -m admin@exemple.fr -d $HOST" /tmp/certbot.args \
    || { cat /tmp/certbot.args; fail "appel de certbot"; }
for f in fullchain.pem privkey.pem; do
    cmp -s $LIVE/$f /etc/mcp-shell/$f || fail "$f non copié"
    [ "$(perm /etc/mcp-shell/$f)" = "640 root:mcp-shell" ] || fail "$f : $(perm /etc/mcp-shell/$f)"
done
[ "$(perm $HOOK)" = "755 root:root" ] || fail "script de renouvellement : $(perm $HOOK)"
[ "$(sha256sum $C)" = "$SUM_BEFORE" ] || fail "la configuration a été modifiée"
grep -q 'certificat TLS absent' /tmp/le.log && fail "certificat encore signalé absent"
if [ $ALPINE = 1 ]; then
    [ -x /etc/periodic/daily/mcp-shell-certbot ] || fail "Alpine : tâche de renouvellement absente"
else
    [ ! -e /etc/periodic/daily/mcp-shell-certbot ] || fail "Debian : tâche de renouvellement en trop"
fi
pass "certificat obtenu et copié (640 root:mcp-shell)"

certbot renew --quiet
cmp -s $LIVE/fullchain.pem /etc/mcp-shell/fullchain.pem || fail "renouvellement : certificat non recopié"
cmp -s $LIVE/privkey.pem /etc/mcp-shell/privkey.pem || fail "renouvellement : clé non recopiée"
echo témoin > /etc/mcp-shell/fullchain.pem
RENEWED_LINEAGE=/etc/letsencrypt/live/autre.exemple.org $HOOK
[ "$(cat /etc/mcp-shell/fullchain.pem)" = témoin ] || fail "le renouvellement d'un autre certificat a déclenché une copie"
RENEWED_LINEAGE=$LIVE $HOOK
cmp -s $LIVE/fullchain.pem /etc/mcp-shell/fullchain.pem || fail "copie après renouvellement"
pass "renouvellement : certificat recopié, les autres certificats sont ignorés"

install /tmp/le2.log --host $HOST --letsencrypt admin@exemple.fr
[ "$(grep -c certonly /tmp/certbot.args)" = 1 ] || fail "certificat redemandé alors qu'il existe"
pass "relance : certificat existant réutilisé"

title "Changement de profil : linux -> proxmox"
# Faux outils Proxmox pour tester sudo de bout en bout.
for b in pct qm; do
    printf '#!/bin/sh\necho "%s-factice $*"\n' "$b" > /usr/sbin/$b
    chmod 0755 /usr/sbin/$b
done
install /tmp/proxmox.log --profile proxmox
[ "$(sed -n 1p $C)" = "# profil mcp-shell : proxmox" ] || fail "profil : $(sed -n 1p $C)"
has_settings
[ $HAD_SUDO = 1 ] || grep -q 'sudo installé' /tmp/proxmox.log || fail "sudo non installé par install.sh"
sudo -V | head -n 1
[ "$(perm $S)" = "440 root:root" ] || fail "sudoers : $(perm $S)"
cmp -s packaging/sudoers.mcp-shell $S || fail "sudoers du profil proxmox"
ls /etc/mcp-shell/config.toml.avant-* >/dev/null 2>&1 || fail "ancienne configuration non sauvegardée"
grep -q '^# profil mcp-shell : linux' /etc/mcp-shell/config.toml.avant-* || fail "sauvegarde : mauvais contenu"
grep -Eq '^  [0-9a-f]{64}$' /tmp/proxmox.log && fail "un nouveau jeton a été affiché"
check 'sudo -n /usr/sbin/pct list' || fail "profil proxmox : pct list refusée"
pass "section [exec] et sudoers du profil proxmox, réglages conservés, sauvegarde"

URL=https://$HOST:8443
CURL="curl -sS --cacert /etc/mcp-shell/fullchain.pem --resolve $HOST:8443:127.0.0.1"
H_JSON='Content-Type: application/json'
H_ACC='Accept: application/json, text/event-stream'
AUTH="Authorization: Bearer $TOKEN"
server_log() {
    if [ $REAL = 1 ]; then journalctl -u mcp-shell -n 30 --no-pager; else cat /tmp/serve.log; fi
}
start_server() { # démarre le serveur sous l'utilisateur du service et ouvre une session MCP
    if [ $REAL = 1 ]; then
        systemctl start mcp-shell || { server_log; fail "systemctl start mcp-shell"; }
        [ "$(ps -o user= -p "$(systemctl show -p MainPID --value mcp-shell)")" = mcp-shell ] \
            || fail "le service ne tourne pas sous le compte mcp-shell"
    else
        su -s /bin/sh mcp-shell -c '/usr/local/bin/mcp-shell serve -c /etc/mcp-shell/config.toml' \
            > /tmp/serve.log 2>&1 &
        SERVER_PID=$!
    fi
    i=0
    until $CURL $URL/health >/dev/null 2>&1; do
        i=$((i + 1)); [ $i -lt 50 ] || { server_log; fail "le serveur ne répond pas"; }
        sleep 0.2
    done
    SID=$($CURL -D - -o /dev/null -H "$AUTH" -H "$H_JSON" -H "$H_ACC" $URL/mcp \
        -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"ci","version":"1"}}}' \
        | awk -F': ' 'tolower($1)=="mcp-session-id"{print $2}' | tr -d '\r')
    [ -n "$SID" ] || fail "initialisation MCP"
    $CURL -o /dev/null -H "$AUTH" -H "$H_JSON" -H "$H_ACC" -H "mcp-session-id: $SID" $URL/mcp \
        -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'
}
stop_server() { # su peut laisser le serveur derrière lui : on vise aussi le serveur
    if [ $REAL = 1 ]; then
        systemctl stop mcp-shell
    else
        kill $SERVER_PID 2>/dev/null || true
        pkill -f '/usr/local/bin/mcp-shell serve' 2>/dev/null || true
        wait $SERVER_PID 2>/dev/null || true
    fi
    i=0
    while $CURL $URL/health >/dev/null 2>&1; do
        i=$((i + 1)); [ $i -lt 50 ] || fail "le serveur ne s'arrête pas"
        sleep 0.2
    done
}
call() {
    $CURL -H "$AUTH" -H "$H_JSON" -H "$H_ACC" -H "mcp-session-id: $SID" $URL/mcp \
        -d "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"run_command\",\"arguments\":{\"command\":\"$1\"}}}"
}

title "Serveur démarré avec le certificat obtenu (profil proxmox)"
start_server
[ "$($CURL $URL/health)" = ok ] || fail "/health"
pass "HTTPS, /health"

code=$($CURL -o /dev/null -w '%{http_code}' -H "Authorization: Bearer mauvais" -H "$H_JSON" -H "$H_ACC" \
    $URL/mcp -d '{}')
[ "$code" = 401 ] || fail "mauvais jeton : HTTP $code au lieu de 401"
pass "mauvais jeton refusé (401)"

call 'sudo -n /usr/sbin/pct config 100' | grep -q 'pct-factice config 100' \
    || { call 'sudo -n /usr/sbin/pct config 100'; fail "commande via sudo"; }
pass "run_command via sudo (regex sudoers acceptée)"
call 'sudo -n /usr/sbin/pct config 100 --current' | grep -q '"denied":true' || fail "commande hors liste blanche"
pass "commande hors liste blanche refusée"
su -s /bin/sh mcp-shell -c 'sudo -n /usr/sbin/pct config 100 --current' >/dev/null 2>&1 \
    && fail "sudoers accepte des arguments supplémentaires"
pass "sudoers refuse les arguments supplémentaires"
# Contournements de la liste blanche, de bout en bout (le shell réel est celui de la config).
# shellcheck disable=SC2016 # les $ doivent arriver tels quels au serveur
for cmd in 'df -h $HOME' 'df -h ${HOME}' 'grep -re.' 'systemctl status -Hroot@203.0.113.9 --no-pager'; do
    call "$cmd" | grep -q '"denied":true' || { call "$cmd"; fail "aurait dû être refusée : $cmd"; }
done
pass "expansions \$ et options injectées refusées"

A=/var/log/mcp-shell/audit.jsonl
grep -q '"outcome":"executed"' $A || fail "journal d'audit"
# Chaque commande exécutée est d'abord tracée « started », avec le même id.
id=$(sed -n 's/.*"id":"\([0-9a-f]*\)".*"outcome":"executed".*/\1/p' $A | head -n 1)
[ -n "$id" ] || fail "audit : id absent"
[ "$(grep "\"id\":\"$id\"" $A | sed -n 's/.*"outcome":"\([a-z]*\)".*/\1/p' | tr '\n' ' ')" = "started executed " ] \
    || { cat $A; fail "audit : ligne started avant executed"; }
[ "$(perm $A)" = "640 mcp-shell:mcp-shell" ] || fail "audit : $(perm $A)"
pass "journal d'audit (started puis executed, mode 640)"

# Sans journal d'audit, aucune commande n'est exécutée.
chmod 0550 /var/log/mcp-shell && mv $A $A.bak
call 'hostname' | grep -q 'commande non exécutée' || { call 'hostname'; fail "exécution sans audit"; }
mv $A.bak $A && chmod 0750 /var/log/mcp-shell
call 'hostname' | grep -q '"exit_code":0' || fail "reprise après retour de l'audit"
pass "pas d'audit, pas d'exécution"
stop_server

title "Relance (mise à jour) : rien n'est écrasé"
SUM_BEFORE=$(sha256sum $C)
echo "# modification locale" >> $S
install /tmp/upgrade.log
[ "$(sha256sum $C)" = "$SUM_BEFORE" ] || fail "la configuration a été modifiée"
grep -q 'modification locale' $S || fail "le sudoers local a été écrasé"
grep -q 'NON modifié' /tmp/upgrade.log || fail "différence sudoers non signalée"
grep -Eq '^  [0-9a-f]{64}$' /tmp/upgrade.log && fail "un nouveau jeton a été affiché"
grep -q 'déjà à jour' /tmp/upgrade.log || fail "binaire signalé comme modifié"
grep -q 'profil : proxmox' /tmp/upgrade.log || fail "profil non reconnu à la relance"
install /tmp/upgrade2.log --profile proxmox
[ "$(sha256sum $C)" = "$SUM_BEFORE" ] || fail "--profile identique : configuration modifiée"
grep -q 'modification locale' $S || fail "--profile identique : sudoers écrasé"
pass "configuration et sudoers conservés, pas de nouveau jeton"

title "Configuration refusée par la nouvelle version : rien n'est touché"
cp $C /tmp/config.bak
echo 'option_inconnue = 1' >> $C
cp /usr/local/bin/mcp-shell /tmp/bin.bak
if ./install.sh $INIT_OPT --profile full > /tmp/bad.log 2>&1; then cat /tmp/bad.log; fail "config invalide acceptée"; fi
grep -q "rien n'a été modifié" /tmp/bad.log || { cat /tmp/bad.log; fail "message d'arrêt"; }
cmp -s /usr/local/bin/mcp-shell /tmp/bin.bak || fail "binaire modifié malgré l'erreur"
grep -q 'modification locale' $S || fail "sudoers modifié malgré l'erreur"
cp /tmp/config.bak $C
pass "arrêt avant toute modification"

title "Changement de profil : proxmox -> full (accès complet)"
install /tmp/full.log --profile full
[ "$(sed -n 1p $C)" = "# profil mcp-shell : full" ] || fail "profil : $(sed -n 1p $C)"
has_settings
grep -q '^allow_all = true' $C || fail "profil full : allow_all"
grep -q 'accès ROOT' /tmp/full.log || fail "profil full : avertissement absent"
cmp -s packaging/sudoers.full $S || fail "sudoers du profil full"
[ "$(perm $S)" = "440 root:root" ] || fail "sudoers : $(perm $S)"
grep -q 'modification locale' /etc/mcp-shell/sudoers.avant-* || fail "ancien sudoers non sauvegardé"
if [ $ALPINE = 0 ]; then [ -f $DROPIN ] || fail "complément systemd du profil full absent"; fi
start_server
call 'sudo -n id -un | tr a-z A-Z' | grep -q 'ROOT' || { call 'sudo -n id -un'; fail "profil full : sudo"; }
call 'echo ok > /var/lib/mcp-shell/t' >/dev/null
[ "$(cat /var/lib/mcp-shell/t 2>/dev/null)" = ok ] || fail "profil full : redirection"
pass "toute commande, root compris ; ancien sudoers sauvegardé"
if [ $REAL = 1 ]; then
    # En accès complet, les commandes agissent sur la machine, pas sur une vue cloisonnée
    # du service : même espace de montage que l'hôte, et un montage fait par une commande
    # (ce que font pct create, zfs create, mount…) est visible de l'hôte.
    HOST_NS=$(readlink /proc/1/ns/mnt)
    call 'readlink /proc/self/ns/mnt' | grep -qF "$HOST_NS" \
        || { call 'readlink /proc/self/ns/mnt'; fail "profil full : espace de montage différent de celui de l'hôte ($HOST_NS)"; }
    mkdir -p /mnt/mcp-shell-test
    call 'sudo -n mount -t tmpfs none /mnt/mcp-shell-test' | grep -q '"exit_code":0' \
        || { call 'sudo -n mount -t tmpfs none /mnt/mcp-shell-test'; fail "profil full : mount"; }
    mountpoint -q /mnt/mcp-shell-test || fail "profil full : un montage fait par une commande est invisible de l'hôte"
    umount /mnt/mcp-shell-test
    call 'ls /tmp/a' | grep -q 'mcp-shell-' || fail "profil full : /tmp du service différent de celui de l'hôte"
    pass "profil full sous systemd : espace de montage et /tmp de l'hôte"
fi
stop_server

title "Changement de profil : full -> linux"
install /tmp/linux.log --profile linux
[ "$(sed -n 1p $C)" = "# profil mcp-shell : linux" ] || fail "profil : $(sed -n 1p $C)"
has_settings
grep -q '^allow_all' $C && fail "allow_all encore présent"
[ ! -e $S ] || fail "le sudoers de l'accès complet est resté en place"
[ ! -e $DROPIN ] || fail "le complément systemd du profil full est resté en place"
su -s /bin/sh mcp-shell -c 'sudo -n true' >/dev/null 2>&1 && fail "sudo encore possible"
check 'sudo -n id' && fail "profil linux : commande sudo acceptée"
check 'uptime' || fail "profil linux : uptime refusée"
pass "accès complet retiré (configuration, sudoers, systemd)"

title "Désinstallation"
./install.sh --uninstall $INIT_OPT > /tmp/un.log 2>&1 || { cat /tmp/un.log; fail "désinstallation"; }
[ ! -e /usr/local/bin/mcp-shell ] || fail "binaire encore présent"
[ ! -e $S ] || fail "sudoers encore présent"
[ ! -e "$EXPECT_SERVICE" ] || fail "service encore présent"
[ ! -e $HOOK ] || fail "script de renouvellement encore présent"
[ ! -e /etc/periodic/daily/mcp-shell-certbot ] || fail "tâche de renouvellement encore présente"
[ -f $C ] || fail "la configuration ne devait pas être supprimée"
id mcp-shell >/dev/null 2>&1 || fail "l'utilisateur ne devait pas être supprimé"
pass "binaire, service, sudoers, renouvellement retirés ; configuration et utilisateur conservés"

./install.sh --uninstall --purge $INIT_OPT > /tmp/purge.log 2>&1 || { cat /tmp/purge.log; fail "purge"; }
[ ! -e /etc/mcp-shell ] || fail "/etc/mcp-shell encore présent"
[ ! -e /var/log/mcp-shell ] || fail "/var/log/mcp-shell encore présent"
id mcp-shell >/dev/null 2>&1 && fail "utilisateur encore présent"
grep -q '^mcp-shell:' /etc/group && fail "groupe encore présent"
pass "purge complète"

title "Hôte Proxmox avec sudo-rs : le sudoers à regex n'est pas installé"
printf '#!/bin/sh\necho pve-manager/factice\n' > /usr/bin/pveversion
chmod 0755 /usr/bin/pveversion
# Faux sudo qui se présente comme sudo-rs (le sudo par défaut d'Ubuntu depuis la 25.10),
# placé avant le vrai dans le PATH. Le vrai sudo et visudo, installés plus haut, restent là.
# shellcheck disable=SC2016 # le $1 est celui du faux sudo
printf '#!/bin/sh\n[ "$1" = -V ] && { echo "sudo-rs 0.2.13"; exit 0; }\nexit 1\n' > /usr/local/bin/sudo
chmod 0755 /usr/local/bin/sudo
hash -r   # ce shell a déjà lancé le vrai sudo : il en a retenu le chemin
[ "$(command -v sudo)" = /usr/local/bin/sudo ] || fail "le faux sudo-rs n'est pas le premier du PATH"
install /tmp/rs.log --host $HOST --allow-ip 127.0.0.1/32
[ "$(sed -n 1p $C)" = "# profil mcp-shell : proxmox" ] || fail "profil : $(sed -n 1p $C)"
[ ! -e $S ] || fail "sudo-rs : un sudoers à regex a été installé"
grep -q 'sudo-rs, qui ne gère pas les regex' /tmp/rs.log || fail "sudo-rs non signalé"
grep -q "sudo d'origine.*puis relancer ./install.sh" /tmp/rs.log || fail "sudo-rs : pas de marche à suivre"
grep -q 'mettre sudo à jour' /tmp/rs.log && fail "sudo-rs : conseil de mise à jour hors sujet"
rm -f /usr/local/bin/sudo
hash -r
pass "sudo-rs reconnu, aucun sudoers installé, marche à suivre affichée"

title "Hôte Proxmox : relance avec le sudo d'origine ; --start sans certificat ne démarre rien"
install /tmp/pve.log --host $HOST --allow-ip 127.0.0.1/32 --start
[ "$(sed -n 1p $C)" = "# profil mcp-shell : proxmox" ] || fail "profil : $(sed -n 1p $C)"
cmp -s packaging/sudoers.mcp-shell $S || fail "sudoers du profil proxmox"
# Hors ligne de profil, la configuration du profil proxmox est l'exemple livré.
/usr/local/bin/mcp-shell check -c $C --command 'pveversion -v' >/dev/null || fail "pveversion refusée"
grep -q 'service NON démarré' /tmp/pve.log || fail "--start sans certificat : pas d'avertissement"
grep -q 'certificat TLS absent' /tmp/pve.log || fail "le certificat manquant n'est pas signalé"
pass "profil proxmox, service non démarré tant qu'il manque le certificat"
./install.sh --uninstall --purge $INIT_OPT > /tmp/purge.log 2>&1 || { cat /tmp/purge.log; fail "purge"; }

printf '\n%s\n' "TOUS LES TESTS D'INSTALLATION ONT RÉUSSI"
