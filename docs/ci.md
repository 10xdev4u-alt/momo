# CI and prebuilt binaries

[`.github/workflows/build.yml`](../.github/workflows/build.yml) is a self-contained GitHub Actions workflow (no external reusable workflows) that runs on every push, pull request, and manual dispatch:

1. Checks out the repository and installs **Zig 0.16.0** exactly (downloaded from `ziglang.org`) — the version pinned in `build.zig.zon`.
2. Builds `zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl` (static musl, baseline x86_64, so it runs on any Linux host, not just the runner CPU) and prints the produced binary's size.
3. Runs the test suite (`zig build test --summary all`). If the default host target fails to link, the workflow retries the tests with `-Dtarget=x86_64-linux-musl`.
4. Uploads the binary as the `momo-linux-x86_64` workflow artifact.

On pushes to `main` (and manual dispatches on `main`), a second job publishes that binary to the rolling `latest` release tag:

```
https://github.com/10xdev4u-alt/momo/releases/download/latest/momo-linux-x86_64
```

## Pull and run on a server

```bash
curl -L -o /usr/local/bin/momo https://github.com/10xdev4u-alt/momo/releases/download/latest/momo-linux-x86_64 && chmod +x /usr/local/bin/momo && momo --help
```

The asset is public, so no GitHub authentication is required.
