#!/usr/bin/env bash
# gardn split in two: the PAGE on GitHub Pages (gardn/docs of the gardn repository), the SERVER on an
# Oracle (or any Linux) machine. Nothing of rrolf, no master, no database there: the server talks to the
# real master through https://api-game.<domain> with a "Read and write" key. Run it here on the Mac.
#
#   scripts/setup-gardn-host.sh <user@ip>               first time: asks the secrets, builds, writes
#                                                       gardn/docs, sets the machine up, starts the server
#   scripts/setup-gardn-host.sh <user@ip>               later: the same, without questions (an update)
#   scripts/setup-gardn-host.sh <user@ip> --push        also commit gardn/docs and push it (the page goes live)
#   scripts/setup-gardn-host.sh <user@ip> --update      no installing on the machine: build, docs, send, restart
#   scripts/setup-gardn-host.sh <user@ip> --docs-only   only build and write gardn/docs (no machine)
#   scripts/setup-gardn-host.sh <user@ip> --no-build    use what was built last time
#   scripts/setup-gardn-host.sh <user@ip> --secrets     ask the secrets again
#   scripts/setup-gardn-host.sh <user@ip> --key ~/.ssh/other_key     (default ~/.ssh/id_c1)
#
# Page and server are one version: push gardn/docs whenever the server is updated (--push), or the
# page and the server do not match.
#
# The secrets are asked once and kept in secrets/gardn-host.env (secrets/ is not in git):
#   GARDN_HOST        the name of the server for the websocket (wss:// needs a name with a certificate).
#                     Default <ip>.sslip.io: a free name that points at the ip, no DNS to set up
#   PAGES_URL         where GitHub serves gardn/docs, default https://<user>.github.io/gardn/
#   MASTER_URL        default https://api-game.<DOMAIN of secrets/common.env>
#   SERVER_SECRET     a "Read and write" key (rys_w_...), made in scripts/admin-ui.sh
#   SUMMON_PASSWORD   the "/summon" chat command password (default: the one in secrets/gardn.env)
#   TLS               auto = Let's Encrypt (the name points straight here); internal = self-signed
#                     (only behind Cloudflare with SSL mode "Full")
# On the machine they go only into /opt/gardn/app/.env (mode 600, user gardn), never on a command line.
#
# GitHub, once: the gardn repository > Settings > Pages > Deploy from a branch > master, folder /docs.
# The machine needs: ssh with the key, sudo without a password (opc / ubuntu have it), ports 80 and 443
# open in the cloud firewall (Oracle: an ingress rule in the NSG / security list). Port 80 is for the
# certificate. The build needs emcc (brew install emscripten) and node/npm here.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
KEY="${SSH_KEY:-$HOME/.ssh/id_c1}"
HOSTARG=""; ASK=0; BUILD=1; INSTALL=1; SERVER=1; PUSH=0
while [ $# -gt 0 ]; do
    case "$1" in
    --secrets) ASK=1 ;;
    --no-build) BUILD=0 ;;
    --update) INSTALL=0 ;;
    --docs-only) SERVER=0 ;;
    --push) PUSH=1 ;;
    --key) shift; KEY="${1:?}" ;;
    -h | --help) sed -n 2,/^set/p "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option $1 (see --help)" >&2; exit 2 ;;
    *) HOSTARG="$1" ;;
    esac
    shift
done
[ -n "$HOSTARG" ] || { echo "usage: scripts/setup-gardn-host.sh <user@ip> [options] (see --help)" >&2; exit 2; }

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nerror: %s\n' "$*" >&2; exit 1; }
getv() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }
SSH=(ssh -i "$KEY" -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=30 -o ServerAliveInterval=30 -o StrictHostKeyChecking=accept-new)
on() { "${SSH[@]}" "$HOSTARG" "$@"; }

S="$ROOT/secrets/gardn-host.env"
SC="$ROOT/scripts/common/servers.conf"
DOCS="$ROOT/gardn/docs"
DOMAIN="$(getv secrets/common.env DOMAIN)"; DOMAIN="${DOMAIN:-parshwa.blog}"
PORT="$(awk '$1 !~ /^#/ && $2 == "gardn" { print $4 }' "$SC")"; PORT="${PORT:-9001}"
IP="${HOSTARG#*@}"

# ------------------------------------------------------------------ secrets
if [ "$ASK" = 1 ] || [ ! -f "$S" ]; then
    say "secrets (kept in secrets/gardn-host.env)"
    gh_user="$(git -C gardn remote get-url parshwa 2>/dev/null | sed -nE 's#.*github\.com[:/]([^/]+)/.*#\1#p')"
    d_host="$(getv "$S" GARDN_HOST)"; d_host="${d_host:-$IP.sslip.io}"
    d_pages="$(getv "$S" PAGES_URL)"; d_pages="${d_pages:-https://${gh_user:-USER}.github.io/gardn/}"
    d_url="$(getv "$S" MASTER_URL)"; d_url="${d_url:-https://api-game.$DOMAIN}"
    d_tls="$(getv "$S" TLS)"; d_tls="${d_tls:-auto}"
    read -rp "Server name for the websocket [$d_host]: " host; host="${host:-$d_host}"
    read -rp "GitHub Pages address of the page [$d_pages]: " pages; pages="${pages:-$d_pages}"
    read -rp "Master URL [$d_url]: " url; url="${url:-$d_url}"
    read -rsp "Read and write key, rys_w_... [Enter = keep the old one]: " secret; echo
    [ -n "$secret" ] || secret="$(getv "$S" SERVER_SECRET)"
    case "$secret" in rys_w_*) ;; *) die "that is not a read and write key (rys_w_...): make one in scripts/admin-ui.sh" ;; esac
    read -rsp "Summon password [Enter = keep / the one in secrets/gardn.env]: " summon; echo
    [ -n "$summon" ] || summon="$(getv "$S" SUMMON_PASSWORD)"
    [ -n "$summon" ] || summon="$(getv secrets/gardn.env SUMMON_PASSWORD)"
    read -rp "TLS: auto (Let's Encrypt) or internal (self-signed, behind Cloudflare \"Full\") [$d_tls]: " tls
    tls="${tls:-$d_tls}"
    case "$tls" in auto | internal) ;; *) die "TLS is auto or internal" ;; esac
    mkdir -p "$ROOT/secrets"
    (umask 077; printf 'GARDN_HOST=%s\nPAGES_URL=%s\nMASTER_URL=%s\nSERVER_SECRET=%s\nSUMMON_PASSWORD=%s\nTLS=%s\n' \
        "$host" "$pages" "${url%/}" "$secret" "$summon" "$tls" >"$S")
fi
GHOST="$(getv "$S" GARDN_HOST)"; PAGES="$(getv "$S" PAGES_URL)"; MURL="$(getv "$S" MASTER_URL)"; TLS="$(getv "$S" TLS)"
[ -n "$GHOST" ] && [ -n "$PAGES" ] && [ -n "$MURL" ] && [ -n "$(getv "$S" SERVER_SECRET)" ] || die "$S is incomplete: run with --secrets"

if [ "$SERVER" = 1 ]; then
    say "checking the key against $MURL"
    code="$(printf 'X-Server-Secret: %s\n' "$(getv "$S" SERVER_SECRET)" |
        curl -s -m 15 -o /dev/null -w '%{http_code}' -H @- "$MURL/srv/leaderboard/top?board=gardn_top_scores" || true)"
    [ "$code" = 200 ] || die "the master said $code to this key (401 = wrong or revoked key, 000 = no connection): run with --secrets"
fi

# ------------------------------------------------------------------ build
g="$ROOT/builds/remote-amd64/gardn"
[ "$BUILD" = 0 ] || scripts/deploy-gardn.sh --build-only
for f in gardn-server.js gardn-server.wasm gardn-client.js gardn-client.wasm index.html node_modules/ws; do
    [ -e "$g/$f" ] || die "$g/$f is missing: run without --no-build"
done

# ------------------------------------------------------------------ the page: gardn/docs
say "writing the page into gardn/docs"
mkdir -p "$DOCS"
cp "$g/gardn-client.js" "$g/gardn-client.wasm" "$DOCS/"
: >"$DOCS/.nojekyll"
# told where the server is, where the master is and where logging in happens
sed -e "s|const serverWs = '';|const serverWs = 'wss://$GHOST/';|" \
    -e "s|const testApi = '';|const testApi = '$MURL';|" \
    -e "s|const loginPage = '';|const loginPage = 'https://game.$DOMAIN/login?next=/gardn/';|" \
    "$g/index.html" >"$DOCS/index.html"
for k in "serverWs = 'wss://$GHOST/'" "testApi = '$MURL'" "loginPage = 'https://game.$DOMAIN/"; do
    grep -qF "const $k" "$DOCS/index.html" || die "could not set $k in gardn/docs/index.html (is gardn/Client/public/index.html up to date?)"
done
if [ "$PUSH" = 1 ]; then
    say "pushing gardn/docs (the page goes live in a minute or two)"
    git -C gardn add docs
    if git -C gardn diff --cached --quiet -- docs; then
        echo "  gardn/docs did not change"
    else
        git -C gardn commit -q -m "page for GitHub Pages ($(date +%Y-%m-%d))" -- docs
        git -C gardn push -q parshwa HEAD:master
    fi
fi
[ "$SERVER" = 1 ] || { say "done: gardn/docs written (--docs-only)"; exit 0; }

# ------------------------------------------------------------------ the server: what is sent
stage="$ROOT/builds/gardn-host"
rm -rf "$stage"; mkdir -p "$stage"
cp -R "$g/gardn-server.js" "$g/gardn-server.wasm" "$g/node_modules" "$stage/"
[ -f "$g/package.json" ] && cp "$g/package.json" "$stage/"
# who opens the server's own address in a browser is sent to the page
printf '<!DOCTYPE html><meta http-equiv="refresh" content="0; url=%s"><a href="%s">gardn</a>\n' "$PAGES" "$PAGES" >"$stage/index.html"

# ------------------------------------------------------------------ install (node, caddy, user, service)
on 'sudo -n true' 2>/dev/null || die "cannot log in to $HOSTARG with $KEY, or sudo there asks for a password"
if [ "$INSTALL" = 1 ]; then
    say "installing Caddy, Node and the gardn service on $HOSTARG"
    on "sudo GHOST='$GHOST' TLS='$TLS' PORT='$PORT' bash -s" <<'EOF'
set -euo pipefail
if command -v apt-get >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get -qq update
    apt-get -qq install -y rsync curl xz-utils debian-keyring debian-archive-keyring apt-transport-https gnupg >/dev/null
    if ! command -v caddy >/dev/null; then
        curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --batch --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
        curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt >/etc/apt/sources.list.d/caddy-stable.list
        apt-get -qq update && apt-get -qq install -y caddy >/dev/null
    fi
elif command -v dnf >/dev/null; then
    dnf -y -q install rsync curl xz tar
    if ! command -v caddy >/dev/null; then
        dnf -y -q install 'dnf-command(copr)' && dnf -y -q copr enable @caddy/caddy && dnf -y -q install caddy ||
            { echo "could not install Caddy with dnf: install it by hand (caddyserver.com/docs/install), then run again" >&2; exit 1; }
    fi
else
    echo "neither apt-get nor dnf: this script knows Debian/Ubuntu and Oracle Linux/RHEL/Fedora" >&2; exit 1
fi

id gardn >/dev/null 2>&1 || useradd --system --home-dir /opt/gardn --shell /usr/sbin/nologin gardn
mkdir -p /opt/gardn/app
chown -R gardn:gardn /opt/gardn

cat >/etc/systemd/system/gardn.service <<UNIT
[Unit]
Description=gardn game server
After=network-online.target
Wants=network-online.target

[Service]
User=gardn
WorkingDirectory=/opt/gardn/app
Environment=NODE_ENV=production
ExecStart=/usr/local/bin/node gardn-server.js
# on TERM it sends what is not saved yet to the master before it stops
KillSignal=SIGTERM
TimeoutStopSec=25
Restart=always
RestartSec=3
NoNewPrivileges=yes
ProtectSystem=full
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable gardn >/dev/null 2>&1

# Caddy: HTTPS in front of the server, the websocket included (the page on GitHub connects here)
tls_line=""; [ "$TLS" = internal ] && tls_line="	tls internal"
cat >/etc/caddy/gardn.caddy <<CADDY
# written by scripts/setup-gardn-host.sh: do not edit
$GHOST {
$tls_line
	encode gzip
	reverse_proxy 127.0.0.1:$PORT {
		flush_interval -1
	}
}
CADDY
touch /etc/caddy/Caddyfile
grep -q '^import /etc/caddy/gardn.caddy' /etc/caddy/Caddyfile ||
    printf '\n# gardn (scripts/setup-gardn-host.sh)\nimport /etc/caddy/gardn.caddy\n' >>/etc/caddy/Caddyfile
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
systemctl enable --now caddy >/dev/null 2>&1
systemctl reload caddy

# the machine's own firewall (the cloud one is set in the Oracle console)
if command -v firewall-cmd >/dev/null && systemctl is-active -q firewalld; then
    firewall-cmd -q --permanent --add-service=http --add-service=https && firewall-cmd -q --reload
elif command -v ufw >/dev/null && ufw status | grep -q active; then
    ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
fi
# Oracle's Ubuntu images block in iptables directly
if [ -f /etc/iptables/rules.v4 ] && grep -q 'REJECT' /etc/iptables/rules.v4 && ! grep -q -- '--dport 443' /etc/iptables/rules.v4; then
    iptables -I INPUT 5 -p tcp --dport 80 -j ACCEPT; iptables -I INPUT 5 -p tcp --dport 443 -j ACCEPT
    iptables-save >/etc/iptables/rules.v4
fi
EOF
    # (after the packages: it needs curl and xz)
    on 'sudo bash -s -- v26.15.1' <scripts/install-node.sh
fi

# ------------------------------------------------------------------ send + secrets + restart
say "sending the gardn server to $HOSTARG"
on 'test -d /opt/gardn/app' || die "$HOSTARG is not set up: run without --update"
rsync -rlzc --delete --exclude .env -e "${SSH[*]}" --rsync-path="sudo rsync" "$stage/" "$HOSTARG:/opt/gardn/app/"
# .env from the secrets (through stdin, never a command line)
{
    echo "SERVER_SECRET=$(getv "$S" SERVER_SECRET)"
    echo "MASTER_URL=$MURL"
    echo "SUMMON_PASSWORD=$(getv "$S" SUMMON_PASSWORD)"
} | on 'sudo install -m 600 -o gardn -g gardn /dev/stdin /opt/gardn/app/.env.new && sudo mv /opt/gardn/app/.env.new /opt/gardn/app/.env'
on 'sudo chown -R gardn:gardn /opt/gardn/app && { sudo restorecon -R /opt/gardn 2>/dev/null || true; }'

say "restarting gardn"
on "PORT='$PORT' GHOST='$GHOST' bash -s" <<'EOF'
set -eo pipefail
sudo systemctl restart gardn
sleep 4
systemctl is-active -q gardn && echo "  gardn: running" || { echo "  gardn: NOT running"; sudo journalctl -u gardn -n 20 --no-pager; exit 1; }
echo "  gardn on port $PORT: $(curl -s -m 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" || true)"
echo "  https://$GHOST/ through Caddy: $(curl -sk -m 20 -o /dev/null -w '%{http_code}' --resolve "$GHOST:443:127.0.0.1" "https://$GHOST/" || true)"
EOF
say "done: server wss://$GHOST/, page $PAGES"
[ "$PUSH" = 1 ] || echo "   (the page goes live when gardn/docs is pushed: run again with --push, or commit and push the gardn repo)"
echo "   logs: ssh -i $KEY $HOSTARG sudo journalctl -u gardn -f"
