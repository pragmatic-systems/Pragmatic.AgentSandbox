#!/usr/bin/env bash
# Dispatch on $AGENT (pi | gha), then launch the selected harness.
#
# Shared by both agents:
#   - SSL cert bundle env wiring (when a bundle is mounted)
#   - NuGet/npm cache pruning
#
# Pi mode ($AGENT=pi, default):
#   The pi_agent volume is mounted over /home/appuser/.pi/agent, which shadows
#   anything COPY'd there during the build. This entrypoint copies the baked-in
#   files (stored under /opt/pi-agent/) into the live directory, but treats them
#   differently:
#
#   - Repo-owned config (AGENTS.md, models.json, mcp.json, docker-mode-indicator.ts)
#     is synced from the image on every run when it differs, so config
#     updates after a rebuild are always picked up.
#   - User/Pi-owned files (settings.json) are created only on first run and
#     never overwritten, so Pi's own state (e.g. lastChangelogVersion) and any
#     user customization (theme, default model, extensions) survive restarts.
#
#   Sessions, auth, and other agent data are never touched.
#
# GHA mode ($AGENT=gha):
#   gitagent (the github agent) runs in the mounted project ($PWD), which is
#   both its working directory and its agent home. First run initialises the
#   agent folder (agent.yaml, SOUL.md, memory/) via `gitagent init`, which is
#   idempotent and adopts an existing git repository.

set -euo pipefail

# --- SSL certificate bundle ---
# If a PEM bundle is mounted at CERT_BUNDLE_PATH (--ssl-certs in the host script),
# point the standard CA env vars at it so Node, .NET, Python, Ruby, curl, and git
# all trust it. No bundle mounted => no-op (system CA store).
CERT_BUNDLE_PATH="${CERT_BUNDLE_PATH:-/opt/ssl/cert-bundle.pem}"
if [[ -f "$CERT_BUNDLE_PATH" ]]; then
  export SSL_CERT_FILE="$CERT_BUNDLE_PATH"
  export NODE_EXTRA_CA_CERTS="$CERT_BUNDLE_PATH"
  export CURL_CA_BUNDLE="$CERT_BUNDLE_PATH"
  export REQUESTS_CA_BUNDLE="$CERT_BUNDLE_PATH"
  export GIT_SSL_CAINFO="$CERT_BUNDLE_PATH"
  echo "[ssl] Using certificate bundle from $CERT_BUNDLE_PATH"
fi

# --- Cache age limits ---
# Prune NuGet/npm caches and stale pi sessions for material not accessed in N days.
# Override via NUGET_CACHE_MAX_AGE_DAYS, NPM_CACHE_MAX_AGE_DAYS, and PI_SESSION_MAX_AGE_DAYS.
# NuGet pruning is at package-folder granularity (never per-file): a partial
# version folder is unusable (NU5037) and NuGet won't self-heal one, so a
# folder is kept whole or removed whole.
NUGET_CACHE_MAX_AGE_DAYS="${NUGET_CACHE_MAX_AGE_DAYS:-30}"
NPM_CACHE_MAX_AGE_DAYS="${NPM_CACHE_MAX_AGE_DAYS:-30}"
PI_SESSION_MAX_AGE_DAYS="${PI_SESSION_MAX_AGE_DAYS:-30}"

# If we have nuget packages
if [[ -d "$HOME/.nuget/packages" ]]; then

  # Packages pruned count
  pruned=0

  # Iterate package version folders: packages/<id>/<version>
  while IFS= read -r dir; do
    [[ -d "$dir" ]] || continue

    # Remove the folder if no file in it was accessed within N days. Any recently-used file keeps the package whole.
    if [[ -z "$(find "$dir" -type f -atime -"$NUGET_CACHE_MAX_AGE_DAYS" 2>/dev/null)" ]]; then
      rm -rf -- "$dir"
      pruned=$((pruned + 1))
    fi

    # Done when no package folders left to enumerate.
  done < <(find "$HOME/.nuget/packages" -mindepth 2 -maxdepth 2 -type d 2>/dev/null)

  # Print prune count if > 0
  if [[ "$pruned" -gt 0 ]]; then
    echo "[cache] Pruned $pruned stale NuGet package folder(s) (unused ${NUGET_CACHE_MAX_AGE_DAYS}+ days)"
  fi

  # Remove now-empty package id parent dirs.
  find "$HOME/.nuget/packages" -mindepth 1 -maxdepth 1 -type d -empty -delete 2>/dev/null || true
fi

# If we have a NuGet HTTP response cache - Drop Stale
if [[ -d "$HOME/.nuget/http-cache" ]]; then
  count=$(find "$HOME/.nuget/http-cache" -type f -atime +"$NUGET_CACHE_MAX_AGE_DAYS" | wc -l)
  if [[ "$count" -gt 0 ]]; then
    echo "[cache] Pruning $count NuGet HTTP cache files unused for ${NUGET_CACHE_MAX_AGE_DAYS}+ days"
    find "$HOME/.nuget/http-cache" -type f -atime +"$NUGET_CACHE_MAX_AGE_DAYS" -delete
    find "$HOME/.nuget/http-cache" -type d -empty -delete 2>/dev/null || true
  fi
fi

# If we have an npm cache
if [[ -d "$HOME/.npm/_cacache" ]]; then

  # Count the files not accessed in N days
  count=$(find "$HOME/.npm/_cacache" -type f -atime +"$NPM_CACHE_MAX_AGE_DAYS" | wc -l)
  
  # If we find any, print count and delete npm cache
  if [[ "$count" -gt 0 ]]; then
    echo "[cache] Pruning $count npm cache files unused for ${NPM_CACHE_MAX_AGE_DAYS} days"
    find "$HOME/.npm/_cacache" -type f -atime +"$NPM_CACHE_MAX_AGE_DAYS" -delete
  fi
fi

# If we have pi sessions - Drop stale
if [[ -d "$HOME/.pi/agent/sessions" ]]; then
  count=$(find "$HOME/.pi/agent/sessions" -name "*.jsonl" -type f -atime +"$PI_SESSION_MAX_AGE_DAYS" | wc -l)
  if [[ "$count" -gt 0 ]]; then
    echo "[cache] Pruning $count stale pi session file(s) unused for ${PI_SESSION_MAX_AGE_DAYS}+ days"
    find "$HOME/.pi/agent/sessions" -name "*.jsonl" -type f -atime +"$PI_SESSION_MAX_AGE_DAYS" -delete
    find "$HOME/.pi/agent/sessions" -mindepth 1 -type d -empty -delete 2>/dev/null || true
  fi
fi

# --- Dispatch on the selected agent ---
AGENT="${AGENT:-pi}"
case "$AGENT" in
  pi)
    AGENT_DIR="$HOME/.pi/agent"
    SEED_DIR="/opt/pi-agent"

    # Ensure the target directory exists (volume may be freshly created)
    mkdir -p "$AGENT_DIR/extensions"

    # Copy only if the destination doesn't exist (for user/Pi-owned files).
    seed_if_missing() {
      local src="$1" dest="$2"
      if [[ -e "$src" ]] && [[ ! -e "$dest" ]]; then
        cp "$src" "$dest"
      fi
    }

    # Copy if the destination is missing or its content differs (for repo-owned files).
    seed_if_changed() {
      local src="$1" dest="$2"
      if [[ -e "$src" ]] && { [[ ! -e "$dest" ]] || ! cmp -s "$src" "$dest"; }; then
        cp "$src" "$dest"
      fi
    }

    # Repo-owned: always sync from the image so rebuilds take effect.
    seed_if_changed "$SEED_DIR/AGENTS.md" "$AGENT_DIR/AGENTS.md"
    seed_if_changed "$SEED_DIR/models.json" "$AGENT_DIR/models.json"
    seed_if_changed "$SEED_DIR/mcp.json" "$AGENT_DIR/mcp.json"
    seed_if_changed "$SEED_DIR/docker-mode-indicator.ts" "$AGENT_DIR/docker-mode-indicator.ts"

    # User/Pi-owned: seed on first run only, then leave untouched.
    seed_if_missing "$SEED_DIR/settings.json" "$AGENT_DIR/settings.json"

    exec pi
    ;;
  gha)
    WORKSPACE="$PWD"   # launcher already sets -w to the mounted project
    # LM Studio is the default model endpoint (OpenAI-compatible); overridable.
    export LMS_API_KEY="${LMS_API_KEY:-lm-studio}"
    export LMS_BASE_URL="${LMS_BASE_URL:-http://host.docker.internal:1234/v1}"

    if [[ ! -f "$WORKSPACE/agent.yaml" ]]; then
      echo "[gha] no agent.yaml in $WORKSPACE - initialising agent folder"
      gitagent init "$WORKSPACE" --name "$(basename "$WORKSPACE")" \
        --model "lms:${GITAGENT_MODEL:-qwen/qwen3.8-27b}"
    fi
    echo "[gha] running gitagent in $WORKSPACE"
    exec gitagent --dir "$WORKSPACE"
    ;;
  *)
    echo "entrypoint: unknown AGENT '$AGENT' (expected pi or gha)" >&2
    exit 2
    ;;
esac
