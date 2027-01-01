#!/usr/bin/env bash
# Install one Momo node:
#   1. download the rolling release binary (or copy --binary)
#   2. write <home>/config.json: node identity, gateway, A2A, peers
#   3. install deploy/momo-gateway@.service and start the gateway
#      (with --no-service the gateway is started in the background instead)
#
# Run once per node with a distinct --node-id, --port and --home.
set -euo pipefail

RELEASE_BASE="${MOMO_RELEASE_BASE:-https://github.com/10xdev4u-alt/momo/releases/download/latest}"
ASSET_DEFAULT="momo-linux-x86_64"
ASSET_TEAM="momo-linux-x86_64-team"
ASSET_UI_EVENTS="momo-linux-x86_64-ui-events"

TEAM=0
NODE_ID="${MOMO_NODE_ID:-$(hostname -s 2>/dev/null || hostname)}"
NODE_NAME=""
TEAM_ID=""
HOST=127.0.0.1
PORT=3000
HOME_DIR=""
WITH_BIN_DIR=/usr/local/bin
WITH_BIN_PATH=""
PROVIDER=""
MODEL=""
API_KEY="${MOMO_API_KEY:-}"
PEER_TOKEN=""
MEMORY_BACKEND=sqlite
MEMORY_INSTANCE=""
NO_SERVICE=0
LOCAL_BINARY=""
SERVICE_USER="${MOMO_USER:-momo}"
SERVICE_DIR=/etc/systemd/system
ENV_DIR=/etc/momo/nodes
PEERS=()
INSTALL=1

usage() {
  cat <<'EOF'
Usage: install.sh [options]

Node:
  --node-id ID           node identity (server.node_id). Default: hostname
  --port PORT            gateway port (default 3000)
  --host HOST            gateway bind host (default 127.0.0.1)
  --home DIR             data directory / NULLCLAW_HOME (default /var/lib/momo/<node-id>)
  --team-id ID           server.team_id metadata shared by the team
  --peer SPEC            peer entry, repeatable. SPEC is id=URL or id=URL|TOKEN
  --peer-token TOKEN     bearer token this node accepts from peers
                         (sets gateway.require_pairing=true)

Model (required: the gateway will not start without a default model):
  --provider PROVIDER    model provider, e.g. custom:https://host/v1 or openrouter
  --model MODEL          model id for the default agent
  --api-key KEY          provider API key (or env MOMO_API_KEY)

Memory:
  --memory-backend NAME  memory.backend (default sqlite)
  --memory-instance ID   memory.instance_id shared by team nodes

Binary:
  --team                 install the flags-on build (momo-linux-x86_64-team, else -ui-events)
  --binary PATH          install this local binary instead of downloading
  --bin-path PATH        destination path (default /usr/local/bin/momo)
  --release-base URL     release download base (default GitHub rolling release)
  --no-install           do not install the binary; run the existing one

Service:
  --no-service           do not install systemd unit; background the gateway
  --user NAME            service user (default momo)
  -h, --help             show this help
EOF
}

die() { echo "install.sh: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --node-id) NODE_ID="${2:?}"; shift 2 ;;
    --name) NODE_NAME="${2:?}"; shift 2 ;;
    --port) PORT="${2:?}"; shift 2 ;;
    --host) HOST="${2:?}"; shift 2 ;;
    --home) HOME_DIR="${2:?}"; shift 2 ;;
    --team-id) TEAM_ID="${2:?}"; shift 2 ;;
    --peer) PEERS+=("${2:?}"); shift 2 ;;
    --peer-token) PEER_TOKEN="${2:?}"; shift 2 ;;
    --provider) PROVIDER="${2:?}"; shift 2 ;;
    --model) MODEL="${2:?}"; shift 2 ;;
    --api-key) API_KEY="${2:?}"; shift 2 ;;
    --memory-backend) MEMORY_BACKEND="${2:?}"; shift 2 ;;
    --memory-instance) MEMORY_INSTANCE="${2:?}"; shift 2 ;;
    --team) TEAM=1; shift ;;
    --binary) LOCAL_BINARY="${2:?}"; shift 2 ;;
    --bin-path) WITH_BIN_PATH="${2:?}"; shift 2 ;;
    --release-base) RELEASE_BASE="${2:?}"; shift 2 ;;
    --no-install) INSTALL=0; shift ;;
    --no-service) NO_SERVICE=1; shift ;;
    --user) SERVICE_USER="${2:?}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
done

[ -n "$NODE_ID" ] || die "empty node id"
case "$PORT" in (*[!0-9]*|'') die "--port must be a number" ;; esac
if [ -z "$HOME_DIR" ]; then HOME_DIR="/var/lib/momo/${NODE_ID}"; fi
if [ -z "$NODE_NAME" ]; then NODE_NAME="$NODE_ID"; fi
if [ -z "$WITH_BIN_PATH" ]; then WITH_BIN_PATH="${WITH_BIN_DIR}/momo"; fi
if [ -z "$PROVIDER" ] || [ -z "$MODEL" ]; then
  die "the gateway refuses to start without a default model: pass --provider and --model"
fi
BASE_URL="http://${HOST}:${PORT}"

# JSON string safety: the config writer below does no escaping.
check_json() { case "$2" in (*'"'*|*'\'*|*$'\n'*) die "$1 must not contain quotes, backslashes or newlines" ;; esac; }
check_json "node id" "$NODE_ID"
check_json "team id" "$TEAM_ID"
check_json "provider" "$PROVIDER"
check_json "model" "$MODEL"
check_json "api key" "$API_KEY"
check_json "peer token" "$PEER_TOKEN"
check_json "memory instance" "$MEMORY_INSTANCE"

# ── 1. Binary ────────────────────────────────────────────────
if [ "$INSTALL" = 1 ]; then
  tmp_bin="$(mktemp)"
  if [ -n "$LOCAL_BINARY" ]; then
    cp "$LOCAL_BINARY" "$tmp_bin"
    src="$LOCAL_BINARY"
  else
    if [ "$TEAM" = 1 ]; then
      # Both assets are the same flags-on build; prefer the team name and fall
      # back to the ui-events name.
      url=""
      for asset in "$ASSET_TEAM" "$ASSET_UI_EVENTS"; do
        candidate="${RELEASE_BASE}/${asset}"
        if curl -fsSL -o "$tmp_bin" "$candidate" 2>/dev/null; then url="$candidate"; break; fi
      done
      [ -n "$url" ] || die "download failed: ${RELEASE_BASE}/${ASSET_TEAM} and ${RELEASE_BASE}/${ASSET_UI_EVENTS}"
    else
      url="${RELEASE_BASE}/${ASSET_DEFAULT}"
      curl -fsSL -o "$tmp_bin" "$url" || die "download failed: $url"
    fi
    src="$url"
  fi
  chmod +x "$tmp_bin"
  mkdir -p "$(dirname "$WITH_BIN_PATH")"
  install -m 0755 "$tmp_bin" "$WITH_BIN_PATH"
  rm -f "$tmp_bin"
  echo "installed binary: $WITH_BIN_PATH ($(wc -c < "$WITH_BIN_PATH") bytes) from $src"
fi
[ -x "$WITH_BIN_PATH" ] || die "no executable at $WITH_BIN_PATH"
BIN="$WITH_BIN_PATH"

# ── 2. Data directory and config ─────────────────────────────
mkdir -p "$HOME_DIR"
CONFIG="$HOME_DIR/config.json"

peers_json=""
for spec in "${PEERS[@]:-}"; do
  [ -n "$spec" ] || continue
  pid="${spec%%=*}"
  rest="${spec#*=}"
  [ -n "$pid" ] && [ "$rest" != "$spec" ] || die "bad --peer '$spec' (expected id=URL or id=URL|TOKEN)"
  purl="${rest%%|*}"
  ptoken=""
  case "$rest" in (*'|'*) ptoken="${rest#*|}";; esac
  check_json "peer id" "$pid"
  check_json "peer url" "$purl"
  check_json "peer token" "$ptoken"
  if [ -n "$peers_json" ]; then peers_json="${peers_json},"; fi
  peers_json="${peers_json}{\"id\":\"${pid}\",\"url\":\"${purl}\",\"agents\":[\"main\"]"
  if [ -n "$ptoken" ]; then peers_json="${peers_json},\"token\":\"${ptoken}\""; fi
  peers_json="${peers_json}}"
done

{
  echo "{"
  if [ -n "$API_KEY" ]; then
    printf '  "models": { "providers": { "%s": { "api_key": "%s" } } },\n' "$PROVIDER" "$API_KEY"
  else
    printf '  "models": { "providers": { "%s": {} } },\n' "$PROVIDER"
  fi
  printf '  "agents": { "defaults": { "model": { "provider": "%s", "primary": "%s" } } },\n' "$PROVIDER" "$MODEL"
  public_bind=""
  case "$HOST" in
    (127.*|::1|localhost) ;;
    (*) public_bind=', "allow_public_bind": true' ;;
  esac
  if [ -n "$PEER_TOKEN" ]; then
    printf '  "gateway": { "host": "%s", "port": %s, "require_pairing": true, "paired_tokens": ["%s"]%s },\n' "$HOST" "$PORT" "$PEER_TOKEN" "$public_bind"
  else
    printf '  "gateway": { "host": "%s", "port": %s, "require_pairing": false%s },\n' "$HOST" "$PORT" "$public_bind"
  fi
  printf '  "a2a": { "enabled": true, "name": "%s", "url": "%s" },\n' "$NODE_NAME" "$BASE_URL"
  printf '  "server": { "node_id": "%s", "name": "%s", "base_url": "%s"' "$NODE_ID" "$NODE_NAME" "$BASE_URL"
  if [ -n "$TEAM_ID" ]; then printf ', "team_id": "%s"' "$TEAM_ID"; fi
  printf ' },\n'
  printf '  "peers": [%s],\n' "$peers_json"
  printf '  "memory": { "backend": "%s"' "$MEMORY_BACKEND"
  if [ -n "$MEMORY_INSTANCE" ]; then printf ', "instance_id": "%s"' "$MEMORY_INSTANCE"; fi
  printf ' }\n'
  echo "}"
} > "$CONFIG"
echo "wrote $CONFIG"

# ── 3. Start ─────────────────────────────────────────────────
if [ "$NO_SERVICE" = 0 ] && command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  here="$(cd "$(dirname "$0")" && pwd)"
  if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    useradd --system --home-dir /var/lib/momo --shell /usr/sbin/nologin "$SERVICE_USER" \
      || useradd --system --home-dir /var/lib/momo --shell /sbin/nologin "$SERVICE_USER"
  fi
  mkdir -p "$ENV_DIR"
  printf 'NULLCLAW_HOME=%s\nMOMO_HOST=%s\nMOMO_PORT=%s\n' "$HOME_DIR" "$HOST" "$PORT" > "${ENV_DIR}/${NODE_ID}.env"
  chown -R "$SERVICE_USER:" "$HOME_DIR" 2>/dev/null || true
  install -m 0644 "${here}/momo-gateway@.service" "${SERVICE_DIR}/momo-gateway@.service"
  systemctl daemon-reload
  systemctl enable --now "momo-gateway@${NODE_ID}"
  echo "started momo-gateway@${NODE_ID}"
else
  log="${HOME_DIR}/gateway.log"
  if [ -f "${HOME_DIR}/gateway.pid" ]; then
    old="$(cat "${HOME_DIR}/gateway.pid" 2>/dev/null || true)"
    if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
      echo "gateway already running (pid $old); restart it to pick up the new config" >&2
      else
        NULLCLAW_HOME="$HOME_DIR" setsid nohup "$BIN" gateway --host "$HOST" --port "$PORT" > "$log" 2>&1 < /dev/null &
        echo $! > "${HOME_DIR}/gateway.pid"
        echo "started gateway pid $(cat "${HOME_DIR}/gateway.pid"), log $log"
      fi
  else
    NULLCLAW_HOME="$HOME_DIR" setsid nohup "$BIN" gateway --host "$HOST" --port "$PORT" > "$log" 2>&1 < /dev/null &
    echo $! > "${HOME_DIR}/gateway.pid"
    echo "started gateway pid $(cat "${HOME_DIR}/gateway.pid"), log $log"
  fi
fi

for _ in $(seq 1 50); do
  if curl -fsS -m 2 "http://${HOST}:${PORT}/health" >/dev/null 2>&1; then
    echo "healthy: http://${HOST}:${PORT}/health"
    exit 0
  fi
  sleep 0.2
done
die "gateway did not become healthy on http://${HOST}:${PORT}/health"
