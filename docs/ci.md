# CI and prebuilt binaries

[`.github/workflows/build.yml`](../.github/workflows/build.yml) is a self-contained GitHub Actions workflow (no external reusable workflows) that runs on every push, pull request, and manual dispatch.

## Default build (flags off)

1. Checks out the repository and installs **Zig 0.16.0** exactly (downloaded from `ziglang.org`) — the version pinned in `build.zig.zon`.
2. Builds `zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl` (static musl, baseline x86_64, so it runs on any Linux host, not just the runner CPU) and prints the produced binary's size.
3. Runs the test suite (`zig build test --summary all`). If the default host target fails to link, the workflow retries the tests with `-Dtarget=x86_64-linux-musl`.
4. Builds the flags-on binary (`-Denable_team=true -Dweb_ui_events=true`) and runs `scripts/team_e2e.sh` against it.
5. Uploads the default binary as the `momo-linux-x86_64` workflow artifact.

On pushes to `main` (and manual dispatches on `main`), the `publish` job publishes that binary to the rolling `latest` release tag:

```
https://github.com/10xdev4u-alt/momo/releases/download/latest/momo-linux-x86_64
```

## Flags-on build (`web_ui_events` + `enable_team`)

The `build-ui-events` job builds the same source with `-Dweb_ui_events=true -Denable_team=true`, checks the binary, and uploads it as the `momo-linux-x86_64-ui-events` artifact. It runs on every push and pull request. The default build job is unchanged.

On pushes to `main` (and manual dispatches on `main`), `publish-ui-events` runs after `publish` and adds the second file to the same `latest` release:

```
https://github.com/10xdev4u-alt/momo/releases/download/latest/momo-linux-x86_64-ui-events
```

What each build exposes on the gateway:

| Route | Default build | Flags-on build |
|---|---|---|
| `GET /api/v1/sessions`, `/api/v1/models`, `/api/v1/agents` | 404 | 401 without pairing; 200 when `gateway.require_pairing` is false |
| `GET /api/v1/node`, `/api/v1/peers` | 404 | team node identity and peer roster |
| Web-channel event frames (`tool_call`, `tool_result`, `assistant_thinking`, `approval_request`/`approval_response`, `usage`) | not emitted | emitted |

Measured sizes for the rolling assets at `main` (Zig 0.16.0, `-Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl`):

- `momo-linux-x86_64`: 5,706,160 bytes
- `momo-linux-x86_64-ui-events`: 5,757,632 bytes

## Pull and run on a server

```bash
# Default build
curl -L -o /usr/local/bin/momo https://github.com/10xdev4u-alt/momo/releases/download/latest/momo-linux-x86_64 && chmod +x /usr/local/bin/momo && momo --version

# Flags-on build (Roam UI events + team of agents)
curl -L -o /usr/local/bin/momo https://github.com/10xdev4u-alt/momo/releases/download/latest/momo-linux-x86_64-ui-events && chmod +x /usr/local/bin/momo && momo --version
```

The assets are public, so no GitHub authentication is required. `momo --version` prints `nullclaw dev` for rolling builds.
