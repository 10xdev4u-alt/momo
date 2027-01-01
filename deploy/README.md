# Deploy Momo

Packaging for a single Momo node and for a team of Momo nodes.

| File | What it does |
|------|--------------|
| `install.sh` | Downloads the rolling release binary, writes `<home>/config.json` (node identity, gateway, A2A, peers), installs `momo-gateway@.service` and starts the gateway. |
| `momo-gateway@.service` | systemd template unit; one instance per node (`momo-gateway@node-a`). Reads `/etc/momo/nodes/<node>.env` for `NULLCLAW_HOME`, `MOMO_HOST`, `MOMO_PORT`. |
| `Dockerfile` | Alpine image around the static musl binary pulled from the rolling release. |

The full walkthrough (node identity, peer registry, `delegate_to_peer`, session
export/import, shared memory) is in the main README section
[Run a team of Momo nodes](../README.md#run-a-team-of-momo-nodes).

## Single node on a server (systemd)

```bash
git clone https://github.com/10xdev4u-alt/momo /opt/momo
sudo bash /opt/momo/deploy/install.sh \
  --team --node-id node-a --port 3000 --team-id team-1 \
  --peer-token token-a \
  --peer 'node-b=http://10.0.0.6:3001|token-b' \
  --provider openrouter --model anthropic/claude-sonnet-4 --api-key "$OPENROUTER_API_KEY" \
  --memory-backend postgres
```

`--team` selects the flags-on asset (`momo-linux-x86_64-team`, falling back to
the same build published as `momo-linux-x86_64-ui-events`; both are built with
`-Denable_team=true -Dweb_ui_events=true`). Omit it to install the default
flags-off `momo-linux-x86_64`.

The node lives in `/var/lib/momo/<node-id>` (that directory is
`NULLCLAW_HOME`), the unit is `momo-gateway@<node-id>`:

```bash
systemctl status momo-gateway@node-a
journalctl -u momo-gateway@node-a -f
curl http://127.0.0.1:3000/health
```

Without systemd (containers, sandboxes) pass `--no-service`; the gateway is
started with `setsid` and logged to `<home>/gateway.log`. Use `--binary PATH`
to install a locally built binary instead of downloading one.

Run `bash deploy/install.sh --help` for every option.

## Docker

```bash
docker build -f deploy/Dockerfile -t momo:latest .
docker build -f deploy/Dockerfile \
  --build-arg MOMO_ASSET=momo-linux-x86_64-team -t momo:team .

# one node: /srv/momo/node-a/config.json is the node config (write it with install.sh --no-install --home ...)
docker run -d --name momo-a \
  -v /srv/momo/node-a:/data \
  -p 127.0.0.1:3000:3000 \
  momo:team
```

The image runs as uid 1000 (`momo`), keeps all state under `/data`
(`NULLCLAW_HOME=/data`) and defaults to `gateway --host 0.0.0.0 --port 3000`.
For a team, run one container per node with its own `/data` directory and a
`peers[]` entry pointing at the other container.
