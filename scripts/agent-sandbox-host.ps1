# Agent Sandbox Harness — PowerShell
# Run from any directory; mounts CWD as the agent's workspace.
#
# Usage:
#   agent-sandbox-host.ps1             # locked-down (no Docker), pi agent (default)
#   agent-sandbox-host.ps1 --pi        # same as default: run pi
#   agent-sandbox-host.ps1 --gha       # run gitagent (the github agent)
#   agent-sandbox-host.ps1 --docker    # with Docker-in-Docker support (host socket)
#   agent-sandbox-host.ps1 --rebuild   # force a fresh image build (--no-cache)
#
# Agent selection: the image ships both harnesses; the entrypoint dispatches on
# the AGENT env var (pi|gha) set here. --gha composes with --docker, --mcp-keychain,
# --ssl-certs, and --rebuild.
#
# MCP env vars (e.g. the GitHub PAT for the github MCP server) come from a keychain
# file, one "KEY VALUE" per line ('#' comments and blank lines are ignored):
#   agent-sandbox-host.ps1 --mcp-keychain path\to\mcp-keychain.txt
#
# Optional SSL cert bundle (PEM, e.g. corporate proxy CA) mounted read-only into
# the container; the entrypoint then points the standard CA env vars at it:
#   agent-sandbox-host.ps1 --ssl-certs path\to\cert-bundle.pem

# Script runs from /scripts folder inside the Pragmatic.AgentSandbox repo.
# Dockerfile/compose in parent directory.
$RepoRoot = (Resolve-Path (Split-Path -Parent $PSScriptRoot)).Path

# Parse arguments
$Agent = "pi"                       # default: pi, unchanged behaviour
$EnableDocker = $false
$ForceRebuild = $false
$McpKeychainPath = $null
$SslCertsPath = $null
if ($args -contains "--docker") {
    $EnableDocker = $true
}
if ($args -contains "--pi") {
    $Agent = "pi"
}
if ($args -contains "--gha") {
    $Agent = "gha"
}
if (($args -contains "--pi") -and ($args -contains "--gha")) {
    Write-Error "use either --pi or --gha, not both"
    exit 1
}
if ($args -contains "--rebuild") {
    $ForceRebuild = $true
}
for ($i = 0; $i -lt $args.Count; $i++) {
    switch ($args[$i]) {
        "--mcp-keychain" {
            if ($i + 1 -ge $args.Count) { Write-Error "--mcp-keychain requires a file path"; exit 1 }
            $McpKeychainPath = $args[$i + 1]
            $i++
        }
        "--ssl-certs" {
            if ($i + 1 -ge $args.Count) { Write-Error "--ssl-certs requires a file path"; exit 1 }
            $SslCertsPath = $args[$i + 1]
            $i++
        }
    }
}

if ($McpKeychainPath -and -not (Test-Path -LiteralPath $McpKeychainPath)) {
    Write-Error "--mcp-keychain: file not found: $McpKeychainPath"
    exit 1
}

if ($SslCertsPath -and -not (Test-Path -LiteralPath $SslCertsPath -PathType Leaf)) {
    Write-Error "--ssl-certs: file not found: $SslCertsPath"
    exit 1
}

if ($SslCertsPath) {
    # Normalize relative paths against CWD;
    $SslCertsPath = (Resolve-Path -LiteralPath $SslCertsPath).Path
}

# Select mode and image name (single Dockerfile, INSTALL_DOCKER build arg)
if ($EnableDocker) {
    $ImageName = "agent-sandbox-host-dind"
    $InstallDocker = "true"
    Write-Host "[pi-agent] Docker-in-Docker enabled (host socket)"
} else {
    $ImageName = "agent-sandbox-host"
    $InstallDocker = "false"
    Write-Host "[pi-agent] Locked-down mode (no Docker)"
}

# Announce the selected agent harness (single image; entrypoint dispatches on $AGENT)
if ($Agent -eq "pi") {
    Write-Host "[pi-agent] Agent: pi (default)"
} else {
    Write-Host "[pi-agent] Agent: gha (gitagent)"
}

# Rebuild only when --rebuild was passed or the image doesn't exist yet.
$ImageExists = docker image inspect --format '{{.Created}}' $ImageName 2>$null
if (-not $ImageExists -or $ForceRebuild) {
    Write-Host "[pi-agent] Building image"
    docker build --no-cache -f "$RepoRoot/Dockerfile" --build-arg "INSTALL_DOCKER=$InstallDocker" -t $ImageName "$RepoRoot"
}

# Run Pi
$LaunchDir = Split-Path $PWD -Leaf

# Build common arguments
# // prefix on container paths disables Docker Desktop's Windows path conversion
# (needed after Windows updates that changed WSL2 path handling)
$DockerArgs = @(
    "--rm",
    "-w", "//home/appuser/mount/${LaunchDir}",
    "-v", "${PWD}://home/appuser/mount/${LaunchDir}:rw",
    "-v", "pi_cache://home/appuser/.pi/cache:rw",
    "-v", "pi_agent://home/appuser/.pi/agent:rw",
    "-v", "npm_cache://home/appuser/.npm:rw",
    "-v", "nuget_cache://home/appuser/.nuget:rw",
    "-e", "AGENT=$Agent",
    "-v", "gitagent_data://home/appuser/.gitagent:rw",
    "-e", "HOME=/home/appuser",
    "-e", "NODE_ENV=development",
    "--memory=8g",
    "--cpus=4.0",
    "-it"
)

if (-not $EnableDocker) {
    # Apply security restrictions for locked-down mode
    $DockerArgs += "--cap-drop=ALL"
    $DockerArgs += "--security-opt=no-new-privileges:true"
} else {
    # Mount Docker socket for DinD support
    $DockerArgs += "-v"
    $DockerArgs += "//var/run/docker.sock://var/run/docker.sock:rw"
    $DockerArgs += "-e"
    $DockerArgs += "PI_DOCKER_MODE=true"
}

if ($McpKeychainPath) {
    # Keychain file: one "KEY VALUE" per line (mcp.json references e.g. ${GITHUB_TOKEN}).
    $McpEnv = @()
    foreach ($line in (Get-Content -LiteralPath $McpKeychainPath)) {
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith("#")) { continue }
        $parts = $trimmed -split '\s+', 2
        if ($parts.Count -lt 2) {
            Write-Warning "[pi-agent] Skipping keychain line without a value: $trimmed"
            continue
        }
        $McpEnv += "-e"
        $McpEnv += "$($parts[0])=$($parts[1].Trim())"
    }
    if ($McpEnv.Count) {
        $DockerArgs += $McpEnv
        Write-Host "[pi-agent] MCP keychain loaded from $McpKeychainPath ($([math]::Floor($McpEnv.Count / 2)) vars)"
    } else {
        Write-Host "[pi-agent] MCP keychain has no usable entries - MCP servers will be inactive"
    }
} else {
    Write-Host "[pi-agent] No MCP keychain (--mcp-keychain) - github MCP server will be inactive"
}

if ($SslCertsPath) {
    # Mount the PEM bundle read-only; entrypoint.sh wires the CA env vars when it's present.
    $DockerArgs += "-v"
    $DockerArgs += "${SslCertsPath}:/opt/ssl/cert-bundle.pem:ro"
    Write-Host "[pi-agent] SSL cert bundle mounted from $SslCertsPath"
} else {
    Write-Host "[pi-agent] No SSL cert bundle (--ssl-certs) - system CA store only"
}

$DockerArgs += $ImageName

docker run $DockerArgs
