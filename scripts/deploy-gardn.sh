#!/usr/bin/env bash
# Builds ONLY gardn (its server and client, WebAssembly, on this Mac), sends it to the Oracle
# game machine and restarts only gardn there. The rrolf servers, the edge, the master and the
# Parteria client are not touched (scripts/deploy-game.sh does everything).
#
#   scripts/deploy-gardn.sh              build, send, restart gardn
#   scripts/deploy-gardn.sh --no-build   send what was built last time, restart gardn
#   scripts/deploy-gardn.sh --no-start   build and send, do not restart
#   scripts/deploy-gardn.sh --build-only only build (nothing is sent)
#
# Needs emcc (brew install emscripten) and node/npm here, and a game machine that was set up
# once with scripts/deploy-game.sh (secrets, Caddy, the "rysteria" service). The game machine
# is the "game" line of secrets/oracle.conf; the key is ~/.ssh/id_c1 (or SSH_KEY=...).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
KEY="${SSH_KEY:-$HOME/.ssh/id_c1}"
CONF="$ROOT/secrets/oracle.conf"
BUILD=1; START=1; SEND=1
while [ $# -gt 0 ]; do
    case "$1" in
    --no-build) BUILD=0 ;;
    --no-start) START=0 ;;
    --build-only) SEND=0 ;;
    --key) shift; KEY="${1:?}" ;;
    -h | --help) sed -n 2,/^set/p "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $1 (see --help)" >&2; exit 2 ;;
    esac
    shift
done

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nerror: %s\n' "$*" >&2; exit 1; }
host="$(awk '$1 !~ /^#/ && $2 == "game" { print $3; exit }' "$CONF")"
[ -n "$host" ] || die "no game machine in $CONF"
SSH=(ssh -i "$KEY" -o BatchMode=yes -o LogLevel=ERROR -o ServerAliveInterval=30)
on() { "${SSH[@]}" "$host" "$@"; }

# the same folders as deploy-game.sh, so the two scripts share what was built
OUT="$ROOT/builds/remote-amd64"
WORK="$ROOT/builds/.work/remote-wasm"
SC="$ROOT/scripts/common/servers.conf"
g="$OUT/gardn"

# ------------------------------------------------------------------ build
if [ "$BUILD" = 1 ]; then
    command -v emcc >/dev/null || die "no emcc (brew install emscripten)"
    source "$ROOT/scripts/common/lib.sh"
    RS_OS=macos; setup_build_env
    ws="$(awk -F= '$1 == "GARDN_WS_URL" { print $2 }' secrets/common.env)"
    gport="$(awk '$1 !~ /^#/ && $2 == "gardn" { print $4 }' "$SC")"
    [ -n "$ws" ] || die "no GARDN_WS_URL in secrets/common.env"
    [ -n "$gport" ] || die "no gardn line in $SC"
    hash="$(scripts/common/build-hash.sh "$ROOT")"
    jobs="$(sysctl -n hw.ncpu)"
    cb() { local src="$1" w="$2"; shift 2; cmake -S "$src" -B "$w" "$@" >/dev/null && cmake --build "$w" -j "$jobs" >/dev/null; }
    say "gardn server + client (WASM), version $hash, websocket $ws"
    cb gardn/Server "$WORK/gardn-server" -DDEBUG=0 -DWASM_SERVER=1 -DGENERAL_SPATIAL_HASH=1 -DUSE_CODEPOINT_LEN=1 \
        "-DVERSION_HASH=$hash" "-DSERVER_PORT=$gport"
    cb gardn/Client "$WORK/gardn-client" -DDEBUG=0 -DUSE_CODEPOINT_LEN=1 "-DWS_URL=$ws" "-DVERSION_HASH=$hash"

    say "assembling $g"
    mkdir -p "$g"
    cp "$WORK"/gardn-server/gardn-server.{js,wasm} "$WORK"/gardn-client/gardn-client.{js,wasm} "$g/"
    sed "s/const versionHash = '0';/const versionHash = '$hash';/" gardn/Client/public/index.html >"$g/index.html"
    if [ ! -d "$g/node_modules/ws" ]; then
        (cd "$g" && printf '{"name":"gardn-host","private":true}' >package.json && npm install --omit=dev --no-audit --no-fund ws@8 >/dev/null)
    fi
fi
for f in gardn-server.js gardn-server.wasm gardn-client.js gardn-client.wasm index.html node_modules/ws; do
    [ -e "$g/$f" ] || die "$g/$f is missing: run without --no-build"
done

[ "$SEND" = 1 ] || { say "built in $g (--build-only)"; exit 0; }

# ------------------------------------------------------------------ send
say "sending gardn to $host"
on 'test -d ~/rysteria-gardn-merged/builds/debian-amd64 && test -f ~/.rysteria-secrets/remote-master.env' ||
    die "$host is not set up: run scripts/deploy-game.sh once first"
# (its .env is written there from the secrets, it is never sent)
rsync -rlpzc -e "${SSH[*]}" --exclude .env --exclude run "$g/" "$host:rysteria-gardn-merged/builds/debian-amd64/gardn/"

# ------------------------------------------------------------------ restart gardn only
[ "$START" = 1 ] || { say "sent, not restarted (--no-start)"; exit 0; }
say "restarting gardn"
on 'bash -ls' <<'EOF'
set -eo pipefail
cd ~/rysteria-gardn-merged
source scripts/common/lib.sh; detect_platform; load_servers
compose_env gardn gardn "$RS_TARGET/gardn"
if is_running gardn; then
    pid="$(cat "$(pid_file gardn)")"; kill -TERM "$pid" 2>/dev/null || true
    # it sends what is not saved yet to the master before it stops
    for _ in $(seq 1 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
    kill -KILL "$pid" 2>/dev/null || true
fi
RS_ONLY=gardn scripts/debian/run.sh 2>&1 | tail -n 4
sleep 4
port="$(server_port gardn)"
echo "  gardn on port $port: $(curl -s -m 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/" || true)"
DOMAIN="$(env_get ~/.rysteria-secrets/common.env DOMAIN)"
echo "  https://game.$DOMAIN/gardn/ through Caddy: $(curl -sk -m 10 -o /dev/null -w '%{http_code}' --resolve "game.$DOMAIN:443:127.0.0.1" "https://game.$DOMAIN/gardn/" || true)"
ps -eo pid,etime,rss,args | grep gardn-server | grep -v grep | cut -c1-80
EOF
say "done"
