#!/usr/bin/env bash
# Phase 5 team-of-agents end-to-end check.
# Starts two Momo gateway instances (node A and node B), a mock OpenAI provider,
# delegates a task from A to B, verifies B's transcript records the agent sender
# and origin node, and verifies portable session export/import round-trips.
set -euo pipefail

BIN=${1:-./zig-out/bin/nullclaw}
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
PIDS=()

cleanup() {
  for pid in "${PIDS[@]:-}"; do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

free_port() {
  python3 - <<'EOF'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
EOF
}

MOCK_PORT=$(free_port)
PORT_A=$(free_port)
PORT_B=$(free_port)

python3 "$HERE/mock_openai.py" "$MOCK_PORT" &
PIDS+=($!)

write_config() {
  local home="$1" name="$2" port="$3"
  mkdir -p "$home"
  cat > "$home/config.json" <<EOF
{
  "models": {
    "providers": {
      "custom:http://127.0.0.1:${MOCK_PORT}/v1": { "api_key": "mock-key" }
    }
  },
  "agents": {
    "defaults": {
      "model": {
        "provider": "custom:http://127.0.0.1:${MOCK_PORT}/v1",
        "primary": "mock-model"
      }
    }
  },
  "gateway": {
    "host": "127.0.0.1",
    "port": ${port},
    "require_pairing": false
  },
  "a2a": {
    "enabled": true,
    "name": "${name}",
    "url": "http://127.0.0.1:${port}"
  },
  "server": {
    "node_id": "${name}",
    "name": "${name}",
    "base_url": "http://127.0.0.1:${port}",
    "team_id": "team-e2e"
  },
  "peers": [
    { "id": "${name}", "url": "http://127.0.0.1:${port}", "agents": ["main"] }
  ],
  "memory": { "backend": "sqlite" }
}
EOF
}

# Both configs declare both peers so either node can reach the other.
write_config "$WORK/node-a" node-a "$PORT_A"
write_config "$WORK/node-b" node-b "$PORT_B"
python3 - "$WORK/node-a/config.json" node-b "$PORT_B" <<'EOF'
import json, sys
path, peer_id, port = sys.argv[1], sys.argv[2], sys.argv[3]
cfg = json.load(open(path))
cfg["peers"].append({"id": peer_id, "url": f"http://127.0.0.1:{port}", "agents": ["main"]})
json.dump(cfg, open(path, "w"), indent=2)
EOF
python3 - "$WORK/node-b/config.json" node-a "$PORT_A" <<'EOF'
import json, sys
path, peer_id, port = sys.argv[1], sys.argv[2], sys.argv[3]
cfg = json.load(open(path))
cfg["peers"].append({"id": peer_id, "url": f"http://127.0.0.1:{port}", "agents": ["main"]})
json.dump(cfg, open(path, "w"), indent=2)
EOF

wait_health() {
  local port="$1"
  for _ in $(seq 1 100); do
    if curl -fsS "http://127.0.0.1:${port}/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.2
  done
  echo "gateway on port ${port} did not become healthy" >&2
  return 1
}

NULLCLAW_HOME="$WORK/node-a" "$BIN" gateway --port "$PORT_A" >"$WORK/node-a.log" 2>&1 &
PIDS+=($!)
NULLCLAW_HOME="$WORK/node-b" "$BIN" gateway --port "$PORT_B" >"$WORK/node-b.log" 2>&1 &
PIDS+=($!)

wait_health "$PORT_A"
wait_health "$PORT_B"

echo "== node identity =="
NODE_B=$(curl -fsS "http://127.0.0.1:${PORT_B}/api/v1/node")
echo "$NODE_B"
echo "$NODE_B" | grep -q '"node_id":"node-b"'
PEERS_B=$(curl -fsS "http://127.0.0.1:${PORT_B}/api/v1/peers")
echo "$PEERS_B"
echo "$PEERS_B" | grep -q '"id":"node-a"'

echo "== delegate from A to B =="
REPORT=$(NULLCLAW_HOME="$WORK/node-a" "$BIN" team delegate node-b --prompt "What is 2+2?" --session sess-demo)
echo "$REPORT"
echo "$REPORT" | grep -q "B report: received task"
echo "$REPORT" | grep -q "What is 2+2"

echo "== B transcript records agent sender + origin node =="
EXPORT_B=$(NULLCLAW_HOME="$WORK/node-b" "$BIN" team export "peer:node-a:agent:main:sess-demo")
echo "$EXPORT_B" > "$WORK/b-delegated.json"
grep -q '"kind":"agent"' "$WORK/b-delegated.json"
grep -q '"node_id":"node-a"' "$WORK/b-delegated.json"
grep -q '"origin_node_id":"node-a"' "$WORK/b-delegated.json"
python3 - "$WORK/b-delegated.json" <<'EOF'
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["format"] == "momo.session.v1"
assert any(e["kind"] == "user" and e.get("sender", {}).get("kind") == "agent"
           and e.get("sender", {}).get("node_id") == "node-a"
           and e.get("origin_node_id") == "node-a" for e in doc["entries"]), doc
print("B transcript entries:", len(doc["entries"]))
EOF

echo "== export a local session from A and import on B =="
NULLCLAW_HOME="$WORK/node-a" "$BIN" agent invoke --message "remember alpha" --session sess-local --json > "$WORK/invoke-a.json"
NULLCLAW_HOME="$WORK/node-a" "$BIN" team export sess-local --out "$WORK/session-a.json"
NULLCLAW_HOME="$WORK/node-b" "$BIN" team import sess-local --in "$WORK/session-a.json"
NULLCLAW_HOME="$WORK/node-b" "$BIN" team export sess-local --out "$WORK/session-b.json"
python3 - "$WORK/session-a.json" "$WORK/session-b.json" <<'EOF'
import json, sys
a = json.load(open(sys.argv[1]))
b = json.load(open(sys.argv[2]))
assert len(a["entries"]) > 0, "expected exported entries"
assert a["entries"] == b["entries"], "imported entries differ from exported entries"
print("exported/imported entries identical:", len(a["entries"]))
EOF

echo "TEAM E2E OK"
