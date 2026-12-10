<p>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="MIT License"></a>
</p>

# Agent Harness Sandbox

A secure Docker container running agent harnesses in a sandbox, with controlled filesystem access and LM Studio integration. The image ships **both** [Pi](https://pi.dev/) (default) and [gitagent](https://github.com/open-gitagent/gitagent) ("the github agent"); the launcher picks which one runs.

## Setup

Add the `scripts/` folder to your `%PATH%` (Windows):

### Windows (PowerShell)
```powershell
[Environment]::SetEnvironmentVariable("Path", "$env:Path;C:\path\to\Pragmatic.AgentSandbox\scripts", "User")
```

## Quick Start

Run `agent-sandbox-host.ps1` from any directory — it mounts your current working directory as the agent's workspace:

```pwsh
cd /path/to/your/project
agent-sandbox-host.ps1           # pi (default)
agent-sandbox-host.ps1 --gha     # gitagent
```

When you exit the agent (Ctrl+C), the container is automatically cleaned up.

### Modes

| Mode | Command | Agent | Docker CLI | Host Socket | Security Hardening |
|---|---|---|---|---|---|
| **Locked-down** (default) | `agent-sandbox-host.ps1` | pi | ❌ | ❌ | `--cap-drop=ALL`, `no-new-privileges` |
| **Docker** (opt-in) | `agent-sandbox-host.ps1 --docker` | pi | ✅ | ✅ | None (see Security) |

The agent is selectable in either mode: `--pi` (default, explicit) or `--gha` for gitagent.
Passing both is a hard error.

> **Tip:** In Pi mode, the current mode is shown in the Pi footer status bar (the indicator is a Pi TUI extension):
> - `🐳 Secure Sandbox (✅) locked down (✅)` — locked-down mode (default)
> - `🐳 Secure Sandbox (❗) docker in docker (❗)` — Docker mode (host socket mounted)
>
> In gitagent mode there is no TUI indicator; the host script's launch banner announces it instead (`[pi-agent] Locked-down mode (no Docker)` / `[pi-agent] Docker-in-Docker enabled (host socket)`).

```bash
# With Docker support (opt-in, host socket mount)
agent-sandbox-host.ps1 --docker
```

### Image build behaviour

The image is only built on demand, any existing image is reused. `--rebuild` forces a full fresh build with `--no-cache`, re-fetching the pinned tool versions (pi, gitagent, .NET SDKs, Node.js).

```bash
agent-sandbox-host.ps1 --rebuild
```

### MCP servers

MCP servers are registered in `mcp.json` (Pi mode — the entrypoint seeds it into the Pi agent directory on every run when it differs). Their secrets are injected as environment variables from a keychain file — one `KEY VALUE` pair per line, `#` comments and blank lines ignored:

```pwsh
agent-sandbox-host.ps1 --mcp-keychain path\to\mcp-keychain.txt
```

```
# mcp-keychain.txt
GITHUB_TOKEN ghp_your_pat_here
```

`mcp.json` references these with `${KEY}` (the `github` server uses `${GITHUB_TOKEN}` as a Bearer token). Without a keychain the server is registered but inactive.

### SSL certificate bundle

To trust additional CAs (e.g. a corporate proxy), pass a PEM bundle with `--ssl-certs` — it's mounted read-only into the container and the entrypoint points the standard CA env vars (`SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS`, `CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE`, `GIT_SSL_CAINFO`) at it, so Node, .NET, Python, Ruby, curl, and git all pick it up:

```pwsh
agent-sandbox-host.ps1 --ssl-certs path\to\cert-bundle.pem
```

Relative paths are resolved against your current working directory (the project you launch from), so `agent-sandbox-host.ps1 --ssl-certs certs\bundle.pem` works from any repo that keeps its bundle in a local `certs/` folder.

Without `--ssl-certs` the system CA store is used as-is.

### gitagent mode (`--gha`)

`--gha` runs [gitagent](https://github.com/open-gitagent/gitagent) ("the github agent") instead of pi, in the same locked-down container. Selection happens at the entrypoint via the `AGENT` env var (`pi` | `gha`), and `--gha` composes with `--docker`, `--ssl-certs`, and `--rebuild`.

- **Working directory = agent home.** gitagent's model is that the agent lives in the working repo, so the bind-mounted project directory is both the work target and the agent folder. On first run in a directory the entrypoint runs `gitagent init`, which adds `agent.yaml`, `SOUL.md`, `memory/`, and `.gitignore`; it's idempotent and adopts an existing git repository (it never creates a second `.git`).
- **Model wiring.** gitagent talks to LM Studio through its OpenAI-compatible endpoint: `LMS_BASE_URL` (default `http://host.docker.internal:1234/v1`) and `LMS_API_KEY` (default `lm-studio`). The default model is `qwen/qwen3.8-27b` — but a user-local choice: override with `GITAGENT_MODEL` at launch, or edit `agent.yaml` (`model.preferred: provider:model`) directly. `agent.yaml` lives on the host via the bind mount, so edits persist.
- **Persistence.** gitagent home state (`~/.gitagent`) is **ephemeral** — it lives in the container's writable layer and is discarded on exit (the container always runs `--rm`), so learned lessons and other state never accumulate globally across projects or runs. What persists is the agent folder on the host, via the bind mount.
- **Sandboxing.** gitagent starts its own Landlock+seccomp sandbox (`sandbox on` in the startup line), which enforces write confinement inside the already locked-down container.
- **Bumping the version.** The baked binary is pinned by `GITAGENT_VERSION` in the Dockerfile and hash-verified against the `GITAGENT_SHA256` build arg (update both when bumping). Then run `agent-sandbox-host.ps1 --rebuild` to rebuild the image.

## Prerequisites

- **Docker Desktop** running
- **LM Studio** running with the Local Server API enabled on port `1234`

## Runtime Environment

The container ships with:

| Tool | Version |
|---|---|
| .NET SDK | 10.0 (latest), 9.0, 8.0 |
| Node.js | 22 (Alpine) |
| Python 3 | Alpine (python3 + pip) |
| Ruby | Alpine (ruby-full + bundler + build-base) |
| GNU findutils | Alpine (`-atime` access-age cache/session pruning) |
| Docker CLI + compose | Alpine (Docker mode only) |
| pi | `1.5.0` (pinned in the Dockerfile) |
| gitagent | `v3.0.0` (`GITAGENT_VERSION` in the Dockerfile, static musl binary) |

The container has **outbound internet access** by default, so agents can install tools (e.g. `dotnet tool install`, `npm install`) and restore packages (`dotnet restore`, `npm ci`) at runtime.

## Architecture

### Locked-down mode
```
Host Machine
├── Your project directory
│   └── (mounted as /home/appuser/mount inside container)
└── Container: agent-sandbox-host
    ├── Runs the selected agent (pi by default, or gitagent) + Node.js 22 + .NET SDK 10.0
    ├── Connects to LM Studio via host.docker.internal:1234
    ├── Outbound internet access (package restore, tool install)
    ├── Non-root user, no capabilities, no privilege escalation
    └── Auto-cleaned on exit (--rm)
```

### Docker mode
```
Host Machine
├── Your project directory
│   └── (mounted as /home/appuser/mount inside container)
└── Container: agent-sandbox-host-dind
    ├── Runs the selected agent + Docker CLI
    ├── Connects to LM Studio via host.docker.internal:1234
    ├── Host Docker socket mounted (full Docker access)
    └── Auto-cleaned on exit (--rm)
```

## Security

| Control | Locked-down | Docker (`--docker`) | Details |
|---|---|---|---|
| Non-root user | ✅ | ✅ | Runs as `appuser` |
| No privileged mode | ✅ | ✅ | Default |
| No port exposure | ✅ | ✅ | No `ports:` block |
| Resource limits | ✅ | ✅ | 8GB/4 CPUs |
| `--cap-drop=ALL` | ✅ | ❌ | Requires full capabilities for Docker |
| `no-new-privileges` | ✅ | ❌ | Requires privilege escalation for Docker |
| Host Docker socket | ❌ | ✅ | Full access to host Docker daemon |

### Docker mode: trust trade-off

The `--docker` mode mounts the host Docker socket. **This gives the agent full control of the host Docker daemon.** A malicious or compromised agent can:

- Run `--privileged` containers
- Mount host filesystems (`-v /:/host`)
- Escape the container via `nsenter` or `--pid=host`
- Access any host resource the Docker daemon can reach

**There is no way to give an LLM Docker access without this risk.** Docker-in-Docker sidecars offer the same escape path — the agent controls any daemon it can talk to. The only difference is cosmetic sandboxing.

Only use `--docker` when you need Docker support and accept that the agent has full Docker access.

## Configuration

### Shared (both agents)

- **SSL certificate bundle** is optional: `--ssl-certs <path>` mounts a PEM bundle read-only at `/opt/ssl/cert-bundle.pem` and the entrypoint sets `SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS`, `CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE`, and `GIT_SSL_CAINFO` to it, so Node/.NET/Python/Ruby/curl/git trust it. Without it, the system CA store is used
- **npm cache** is persisted in a Docker volume (`npm_cache`)
- **NuGet cache** is persisted in a Docker volume (`nuget_cache`)

### Pi mode

- **LM Studio API URL and custom models/providers** are configured in `models.json` (baked into the image and synced into the Pi agent directory `~/.pi/agent` — backed by the `pi_agent` volume — on every run when it has changed)
- **MCP servers** are configured in `mcp.json` (baked into the image and synced into the Pi agent directory on every run when it has changed) — server secrets are injected as env vars from the `--mcp-keychain` file (one `KEY VALUE` per line); the `github` server references `${GITHUB_TOKEN}` (a GitHub PAT) in its Authorization header, and stays inactive without it
- **Global instructions** are configured in `AGENTS.md` (baked into the image and synced into `~/.pi/agent/AGENTS.md` on every run, so Pi loads it as its global context file)
- **Agent cache** is persisted in a Docker volume (`pi_cache`)
- **Agent data** (sessions, settings, auth) is persisted in a Docker volume (`pi_agent`) so sessions survive restarts (stale sessions are pruned by access age on startup — see Cache age limits)

### gitagent mode

- **Agent folder** (`agent.yaml`, `SOUL.md`, `memory/`) lives in the project directory on the host via the bind mount — edit it there and it persists

> **Note:** Caches live in Docker named volumes, not on the host filesystem. They persist across container runs but are not shared with the host's own package managers. Stale entries are auto-pruned on startup (see below).

### Cache age limits (configurable)

Caches and stale pi sessions prune files not accessed within N days on every container start.

| Variable | Default | Effect |
|---|---|---|
| `NUGET_CACHE_MAX_AGE_DAYS` | `30` | Delete NuGet package and HTTP-cache files unused for N days |
| `NPM_CACHE_MAX_AGE_DAYS` | `30` | Delete npm cache files unused for N days |
| `PI_SESSION_MAX_AGE_DAYS` | `30` | Delete pi session files (`~/.pi/agent/sessions`) unused for N days |

Pass via `-e` in the host scripts or override directly in `docker run`.

### Updating `models.json`

`models.json` (Pi mode) is baked into the image at build time, then synced into the Pi agent directory (`~/.pi/agent`, backed by the `pi_agent` volume) by the entrypoint if it differs from the live copy. Edit `models.json` in the repo, then run the host script with `--rebuild`: it rebuilds the image and seeds the new config automatically.

> **Note:** `models.json` is repo-owned, so edits made to it *inside the container* are overwritten on the next run. Customize it via the repo file instead. Other agent data (sessions, auth, `settings.json`) is preserved and never overwritten.

```bash
# After editing models.json in the repo:
agent-sandbox-host.ps1 --rebuild
```

### Updating `AGENTS.md` (global instructions)

In Pi mode, Pi loads `~/.pi/agent/AGENTS.md` as **global instructions**, in addition to any per-project `AGENTS.md`/`CLAUDE.md` in the workspace. To apply instructions to every project without embedding a copy in each one, edit `AGENTS.md` in the repo and re-run the host script with `--rebuild` to bake the change into the image; the entrypoint seeds it into `~/.pi/agent/AGENTS.md` on the next run when it differs.

In gitagent mode there is no separate global instructions file — per-project configuration lives in the project's agent folder (`agent.yaml`, `SOUL.md`), which persists on the host via the bind mount.

> **Note:** Like `models.json`, `AGENTS.md` is repo-owned: edits made to it *inside the container* are overwritten on the next run. Project-specific rules should still live in a project-level `AGENTS.md`, which layers on top of the global file.

```bash
# After editing AGENTS.md in the repo:
agent-sandbox-host.ps1 --rebuild
```

## Docker Support

By default, the container runs in **locked-down mode** — no Docker CLI is installed, no socket is mounted, and all Linux capabilities are dropped. To enable Docker support, pass `--docker`:

```bash
agent-sandbox-host.ps1 --docker
```

This mounts the host Docker socket, allowing the agent (pi or gitagent) to run Docker commands (`docker build`, `docker run`, `docker compose`) against the host Docker daemon.

> **Security note:** Mounting the Docker socket grants the container full control of the host Docker environment. The `--cap-drop=ALL` and `--security-opt=no-new-privileges` restrictions are disabled in this mode. Only use `--docker` when Docker support is actually needed.

## License

This project is licensed under the [MIT License](LICENSE).
