#!/bin/bash
# claude-docker.sh
#
# Start Claude Code in an isolated Docker container.
#
# USAGE
#   claude-docker.sh                     # open current directory
#   claude-docker.sh --cwd               # same (explicit)
#   claude-docker.sh my-project          # create/open ~/claude-research/YYYY/MM-DD-my-project
#   claude-docker.sh 2024/01-15-foo      # reconnect to existing dated folder
#   claude-docker.sh --list              # list all research session folders
#   claude-docker.sh --rebuild           # rebuild the Docker image
#   claude-docker.sh --shell [TAG|--cwd] # bash instead of Claude
#   claude-docker.sh --attach [PATTERN]  # shell into an already-running container
#   claude-docker.sh --agent codex TAG   # run OpenAI Codex instead of Claude
#   claude-docker.sh --agent codex-muse  # run Codex backed by Meta Muse Spark
#   claude-docker.sh --agent opencode    # open-source harness on a local LLM
#                                        # (also: pi, omp, qwen, goose, aider,
#                                        #  codex-local — see LOCAL_LLM_* below)
#   claude-docker.sh --login             # authenticate the chosen agent (persisted)
#   claude-docker.sh --skip-permissions my-project
#
# OPTIONS (may appear before the tag)
#   --cwd, --current-dir   Use the current working directory as /work
#   --rebuild              Rebuild the Docker image before starting
#   --no-cache             Use with --rebuild: ignore Docker layer cache
#   --skip-permissions     Pass --dangerously-skip-permissions to Claude
#   --continue             Pass --continue to Claude (resume last conversation)
#   --shell                Drop to bash inside the container
#   --attach               Exec a bash shell in a running claude-docker container
#   --agent AGENT          Which agent to launch: claude (default), codex,
#                          codex-muse, or a local-LLM harness: codex-local,
#                          opencode, pi, omp, qwen, goose, aider
#   --no-remote            Disable remote control (enabled by default)
#   --list                 List existing research session folders
#   --help                 Show this message
#
# ENVIRONMENT
#   CLAUDE_RESEARCH_BASE   Override base dir (default: ~/claude-research)
#   CLAUDE_EXTRA_MOUNTS    Extra volume mounts: "/host/a:/cont/a /host/b:/cont/b"
#   CLAUDE_GPU             Force GPU mode: "auto" (default), "all", "none", or device id
#   COLIMA_PROFILE         Colima profile to use on macOS (default: claude)
#   COLIMA_MEMORY          Colima VM memory in GB (default: auto — 16 if host
#                          has ≤24GB RAM, otherwise 32)
#   EXTRA_APT_PACKAGES     Extra apt packages baked into the image at build time
#   META_API_KEY           Meta Model API key for --agent codex-muse
#   CLAUDE_MACHINE_NAME    Name for this machine's data/claude.<name>.json
#                          (default: LocalHostName on macOS, else hostname -s)
#   LOCAL_LLM_URL          OpenAI-compatible base URL (ending in /v1) for the
#                          local-LLM agents (default:
#                          http://host.docker.internal:11434/v1 — the Mac host)
#   LOCAL_LLM_MODEL        Model id (default: first id from \$LOCAL_LLM_URL/models)
#   LOCAL_LLM_API_KEY      API key sent to the server (default: "local")
#   LOCAL_LLM_CONTEXT      Model context window in tokens (optional)
#   LOCAL_LLM_MAX_OUTPUT   Max output tokens for opencode (default: 65536)
#   CODEX_LOCAL_URL        Responses-API URL for codex-local (default: LOCAL_LLM_URL)
#
# LOCAL CONFIG
#   claude-docker.local.conf  (gitignored, sourced if present) — shell file that
#   may set any of the env vars above, e.g.:
#     CLAUDE_EXTRA_MOUNTS="$HOME/datasets:/data"
#     EXTRA_APT_PACKAGES="tmux ripgrep"

set -euo pipefail

# ── Configuration ─────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA_DIR="${SCRIPT_DIR}/data"
IMAGE_NAME="claude-code:latest"

# Local overrides (gitignored). May set any of: CLAUDE_RESEARCH_BASE,
# CLAUDE_EXTRA_MOUNTS, CLAUDE_GPU, COLIMA_PROFILE, EXTRA_APT_PACKAGES.
LOCAL_CONF="${SCRIPT_DIR}/claude-docker.local.conf"
if [[ -f "$LOCAL_CONF" ]]; then
    # shellcheck disable=SC1090
    source "$LOCAL_CONF"
fi

RESEARCH_BASE="${CLAUDE_RESEARCH_BASE:-${HOME}/claude-research}"

# Per-machine ~/.claude.json: it holds machine IDs and is rewritten constantly,
# so sharing one copy via Dropbox/sync produces conflicted copies. Login
# credentials live in claude-config/ and stay shared.
MACHINE_NAME="${CLAUDE_MACHINE_NAME:-$(scutil --get LocalHostName 2>/dev/null || hostname -s)}"
MACHINE_NAME="$(tr -c 'a-zA-Z0-9._-' '-' <<<"$MACHINE_NAME" | sed 's/-*$//')"
CLAUDE_JSON="${DATA_DIR}/claude.${MACHINE_NAME}.json"
COLIMA_PROFILE="${COLIMA_PROFILE:-claude}"
IS_MACOS=$([[ "$(uname -s)" == "Darwin" ]] && echo true || echo false)

# Open-source harnesses that talk to an OpenAI-compatible local LLM server.
LOCAL_AGENTS="codex-local opencode pi omp qwen goose aider"
ALL_AGENTS="claude codex codex-muse ${LOCAL_AGENTS}"
LOCAL_LLM_URL="${LOCAL_LLM_URL:-http://host.docker.internal:11434/v1}"
LOCAL_LLM_URL="${LOCAL_LLM_URL%/}"
LOCAL_LLM_API_KEY="${LOCAL_LLM_API_KEY:-local}"
LOCAL_LLM_CONTEXT="${LOCAL_LLM_CONTEXT:-}"          # context window (tokens), optional
LOCAL_LLM_MAX_OUTPUT="${LOCAL_LLM_MAX_OUTPUT:-65536}" # max output tokens (opencode)
# codex-local needs a Responses API; it may live elsewhere (e.g. a translating proxy).
CODEX_LOCAL_URL="${CODEX_LOCAL_URL:-$LOCAL_LLM_URL}"
CODEX_LOCAL_URL="${CODEX_LOCAL_URL%/}"
is_local_agent() { [[ " ${LOCAL_AGENTS} " == *" $1 "* ]]; }

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

log()    { echo -e "${GREEN}[claude-docker]${NC} $*"; }
warn()   { echo -e "${YELLOW}[claude-docker]${NC} $*"; }
error()  { echo -e "${RED}[claude-docker] ERROR:${NC} $*" >&2; }
header() { echo -e "\n${CYAN}${BOLD}━━━  $*  ━━━${NC}\n"; }

# ── Usage ─────────────────────────────────────────────────────────────────────
usage() {
cat <<EOF
Usage: $(basename "$0") [OPTIONS] [TAG|PATH]

  TAG         Short name like "my-project"
              → creates/opens ${RESEARCH_BASE}/YYYY/MM-DD-TAG

  (no arg)    Use current directory as /work (same as --cwd)

OPTIONS
  --cwd, --current-dir    Use current directory as /work
  --list                  List existing research session folders
  --rebuild               Rebuild the Docker image
  --no-cache              Use with --rebuild to skip cache
  --skip-permissions      Pass --dangerously-skip-permissions to Claude
  --continue              Resume the last Claude conversation in that dir
  --shell                 Drop to bash instead of launching Claude
  --attach [PATTERN]      Shell into a running container (picker if several)
  --agent AGENT           Agent to launch: claude (default), codex, codex-muse,
                          or a local-LLM harness (uses LOCAL_LLM_URL):
                          codex-local, opencode, pi, omp, qwen, goose, aider
  --login                 Log in the chosen agent (token saved in data/ dir)
  --no-remote             Disable remote control (enabled by default)
  --help                  Show this help

ENVIRONMENT
  CLAUDE_RESEARCH_BASE    Base dir for sessions (default: ~/claude-research)
  CLAUDE_EXTRA_MOUNTS     Extra mounts: "/host/path:/cont/path ..."
  COLIMA_PROFILE          Colima profile on macOS (default: claude)
  COLIMA_MEMORY           Colima VM memory in GB (default: auto by host RAM)
  EXTRA_APT_PACKAGES      Extra apt packages baked into the image
  META_API_KEY            Meta Model API key for --agent codex-muse
  LOCAL_LLM_URL           OpenAI-compatible URL for local-LLM agents
                          (default: http://host.docker.internal:11434/v1)
  LOCAL_LLM_MODEL         Model id (default: first one the server lists)
  LOCAL_LLM_API_KEY       API key for that server (default: "local")
  LOCAL_LLM_CONTEXT       Model context window in tokens (optional)
  LOCAL_LLM_MAX_OUTPUT    Max output tokens for opencode (default: 65536)
  CODEX_LOCAL_URL         Responses-API URL for codex-local (default: LOCAL_LLM_URL)

LOCAL CONFIG
  claude-docker.local.conf (gitignored) is sourced if present and may
  set any of the above variables.

EXAMPLES
  $(basename "$0") graph-coloring              # new or existing session today
  $(basename "$0")                             # session in current dir
  $(basename "$0") --cwd                       # same, explicit
  $(basename "$0") 2024/01-15-graph-coloring   # reconnect to old session
  $(basename "$0") --list                      # show all sessions
  $(basename "$0") --skip-permissions graph-coloring
  $(basename "$0") --shell --cwd               # debug shell in current dir
  $(basename "$0") --attach                    # shell into the running session
  $(basename "$0") --agent codex graph-coloring    # OpenAI Codex instead of Claude
  $(basename "$0") --agent codex-muse --cwd        # Codex backed by Muse Spark
  $(basename "$0") --agent opencode --cwd          # opencode on LOCAL_LLM_URL
  $(basename "$0") --agent aider graph-coloring    # aider on LOCAL_LLM_URL
EOF
}

# ── Colima (macOS) ────────────────────────────────────────────────────────────
ensure_colima() {
    if ! command -v colima &>/dev/null; then
        error "Colima not found. Install: brew install colima"
        exit 1
    fi

    # Check if our profile is already running
    if colima status "$COLIMA_PROFILE" &>/dev/null 2>&1; then
        log "Colima profile '$COLIMA_PROFILE' is running."
    else
        # Auto-size VM memory based on host RAM unless COLIMA_MEMORY is set.
        # 24GB laptop → 16GB VM; larger hosts → 32GB VM.
        local mem="${COLIMA_MEMORY:-}"
        if [[ -z "$mem" ]]; then
            local host_gb
            host_gb=$(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 ))
            if (( host_gb <= 24 )); then
                mem=16
            else
                mem=32
            fi
            log "Detected ${host_gb}GB host RAM; using ${mem}GB for Colima VM."
        fi
        log "Starting Colima profile '$COLIMA_PROFILE'..."
        colima start "$COLIMA_PROFILE" \
            --cpu 4 --memory "$mem" --disk 128 \
            --arch aarch64 \
            --vm-type vz --mount-type virtiofs
    fi

    # Ensure docker context points to this profile
    local ctx="colima-${COLIMA_PROFILE}"
    if ! docker context inspect "$ctx" &>/dev/null 2>&1; then
        error "Docker context '$ctx' not found after starting Colima."
        exit 1
    fi
    docker context use "$ctx" >/dev/null 2>&1
}

# ── Prereq checks ─────────────────────────────────────────────────────────────
check_prerequisites() {
    if ! command -v docker &>/dev/null; then
        error "Docker not found. Install: curl -fsSL https://get.docker.com | sh"
        exit 1
    fi

    if ! docker info &>/dev/null 2>&1; then
        if [[ "$IS_MACOS" == true ]]; then
            ensure_colima
        else
            error "Docker daemon not running, or no permission."
            echo "  Try: sudo usermod -aG docker \$USER  (then re-login)"
            exit 1
        fi
    fi

    # Verify docker is now working
    if ! docker info &>/dev/null 2>&1; then
        error "Docker still not reachable after setup."
        exit 1
    fi

    # Ensure local data directories exist for auth persistence
    mkdir -p "${DATA_DIR}/claude-config" \
             "${DATA_DIR}/codex-config" \
             "${DATA_DIR}/codex-muse-config"
    # claude.<machine>.json must be a file, not a directory — create if missing.
    # Seed from the old shared claude.json (minus its machine IDs) if present.
    if [[ ! -f "$CLAUDE_JSON" ]]; then
        if [[ -f "${DATA_DIR}/claude.json" ]] && command -v jq &>/dev/null; then
            jq 'del(.machineID, .remoteControlMachineId)' "${DATA_DIR}/claude.json" > "$CLAUDE_JSON"
            log "Created ${CLAUDE_JSON##*/} (seeded from claude.json)"
        else
            echo '{}' > "$CLAUDE_JSON"
        fi
    fi
}

# ── Image build ───────────────────────────────────────────────────────────────
image_exists() { docker image inspect "$IMAGE_NAME" &>/dev/null; }

build_image() {
    local extra=()
    [[ "$NO_CACHE" == true ]] && extra+=("--no-cache")
    [[ -n "${EXTRA_APT_PACKAGES:-}" ]] && \
        extra+=("--build-arg" "EXTRA_APT_PACKAGES=${EXTRA_APT_PACKAGES}")
    log "Building image: $IMAGE_NAME  (this takes a couple of minutes the first time)"
    docker build ${extra[@]+"${extra[@]}"} \
        --build-arg USER_UID="$(id -u)" \
        --build-arg USER_GID="$(id -g)" \
        -t "$IMAGE_NAME" \
        "$SCRIPT_DIR"
    log "Build complete."
}

# ── Session directory resolution ──────────────────────────────────────────────

# Given a tag, compute today's dated folder path (does not create it).
dated_path_for_tag() {
    local tag="$1"
    echo "${RESEARCH_BASE}/$(date +%Y)/$(date +%m-%d)-${tag}"
}

# Search for an existing session matching a partial path or tag substring.
# Prints the first match; returns 1 if none found.
find_existing_session() {
    local pattern="$1"
    # Direct absolute match
    if [[ -d "${RESEARCH_BASE}/${pattern}" ]]; then
        echo "${RESEARCH_BASE}/${pattern}"
        return 0
    fi
    # Substring search under base
    local found
    found="$(find "${RESEARCH_BASE}" -mindepth 2 -maxdepth 2 -type d 2>/dev/null \
             | sort | grep -F "$pattern" | head -1 || true)"
    if [[ -n "$found" ]]; then
        echo "$found"
        return 0
    fi
    return 1
}

# Resolve WORK_DIR from the positional argument.
resolve_work_dir() {
    local arg="${1:-}"

    # Empty, --cwd, or "." → current directory
    if [[ -z "$arg" || "$arg" == "--cwd" || "$arg" == "." ]]; then
        WORK_DIR="$(pwd)"
        return
    fi

    # Contains a slash → treat as partial path for reconnect
    if [[ "$arg" == */* ]]; then
        local found
        if found="$(find_existing_session "$arg")"; then
            WORK_DIR="$found"
            log "Reconnecting to: $WORK_DIR"
        else
            error "No session found matching: $arg"
            exit 1
        fi
        return
    fi

    # Plain tag: check today's dated folder first
    local dated
    dated="$(dated_path_for_tag "$arg")"

    if [[ -d "$dated" ]]; then
        WORK_DIR="$dated"
        log "Resuming today's session: $WORK_DIR"
        return
    fi

    # Check if a session with this tag exists on another date
    local found
    if found="$(find_existing_session "$arg")"; then
        warn "No session for today with tag '$arg'."
        echo -e "  Found existing: ${CYAN}${found}${NC}"
        read -rp "  Open that instead? [Y/n] " answer
        case "$(echo "$answer" | tr '[:upper:]' '[:lower:]')" in
            ""|y|yes)
                WORK_DIR="$found"
                log "Opening: $WORK_DIR"
                return
                ;;
        esac
        # User said no — fall through to create today's folder
    fi

    # Create today's dated folder
    mkdir -p "$dated"
    WORK_DIR="$dated"
    log "Created new session: $WORK_DIR"
}

# ── List sessions ─────────────────────────────────────────────────────────────
list_sessions() {
    header "Research sessions  —  ${RESEARCH_BASE}"
    if [[ ! -d "$RESEARCH_BASE" ]]; then
        warn "Base directory does not exist yet: $RESEARCH_BASE"
        return
    fi
    local count=0
    while IFS= read -r d; do
        printf "  %s\n" "${d#${RESEARCH_BASE}/}"
        (( count++ )) || true
    done < <(find "$RESEARCH_BASE" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | sort)
    echo ""
    [[ $count -eq 0 ]] && warn "No sessions found yet."
}

# ── Attach to a running container ────────────────────────────────────────────
attach_session() {
    local pattern="${1:-}"
    [[ "$pattern" == "--cwd" ]] && pattern=""

    # Union of name-based and image-based matches: the name filter survives
    # image rebuilds; the ancestor filter catches unnamed pre-naming containers.
    local containers
    containers="$( { docker ps --filter "name=claude-" --format '{{.Names}}\t{{.Status}}';
                     docker ps --filter "ancestor=${IMAGE_NAME}" --format '{{.Names}}\t{{.Status}}'; } \
                   | sort -u )"

    if [[ -n "$pattern" ]]; then
        containers="$(printf '%s\n' "$containers" | grep -F "$pattern" || true)"
    fi

    if [[ -z "$containers" ]]; then
        error "No running claude-docker containers${pattern:+ matching '$pattern'}."
        echo "  Start a fresh shell instead:  $(basename "$0") --shell --cwd"
        exit 1
    fi

    local names=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && names+=("${line%%$'\t'*}")
    done <<< "$containers"

    local target
    if [[ ${#names[@]} -eq 1 ]]; then
        target="${names[0]}"
    else
        header "Running claude-docker containers"
        local i=1
        while IFS= read -r line; do
            printf "  %d) %s\n" "$i" "$line"
            (( i++ )) || true
        done <<< "$containers"
        echo ""
        local choice
        read -rp "  Attach to which? [1-${#names[@]}] " choice
        if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#names[@]} )); then
            read -rp "  Invalid choice. Attach to which? [1-${#names[@]}] " choice
            if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#names[@]} )); then
                error "Invalid selection."
                exit 1
            fi
        fi
        target="${names[$((choice - 1))]}"
    fi

    log "Attaching to: ${target}  (exiting the shell leaves it running)"
    docker exec -it -w /work "$target" bash
}

# ── Login ─────────────────────────────────────────────────────────────────────
run_login() {
    header "Claude Code Login"
    log "Token will be saved in: ${DATA_DIR}/claude-config/"
    docker run --rm -it \
        --hostname "claude-docker" \
        --volume "${DATA_DIR}/claude-config:/home/claude/.claude" \
        --volume "${CLAUDE_JSON}:/home/claude/.claude.json" \
        "$IMAGE_NAME" claude login
    log "Login complete. Tokens persisted in volume."
}

run_codex_login() {
    header "OpenAI Codex Login"
    log "Token will be saved in: ${DATA_DIR}/codex-config/"
    # --device-auth: the container has no local browser, so use the device-code
    # flow (prints a URL + code to open on the host) instead of a localhost callback.
    docker run --rm -it \
        --hostname "claude-docker" \
        --volume "${DATA_DIR}/codex-config:/home/claude/.codex" \
        "$IMAGE_NAME" codex login --device-auth
    log "Login complete. Tokens persisted in volume."
}

# ── Check if logged in ───────────────────────────────────────────────────────
check_login() {
    case "$AGENT" in
        claude)
            if [[ ! -f "${DATA_DIR}/claude-config/.credentials.json" ]]; then
                warn "No Claude login found. Running login first..."
                run_login
            fi ;;
        codex)
            if [[ ! -f "${DATA_DIR}/codex-config/auth.json" ]]; then
                warn "No Codex login found. Running login first..."
                run_codex_login
            fi ;;
        codex-muse)
            if [[ -z "${META_API_KEY:-}" ]]; then
                error "codex-muse needs META_API_KEY (Meta Model API key)."
                echo "  Set it in ${LOCAL_CONF##*/} or the environment, then retry."
                echo "  Get a key: https://dev.meta.ai/"
                exit 1
            fi ;;
        *)
            is_local_agent "$AGENT" && resolve_local_model ;;
    esac
}

# ── Local LLM server (for the open-source harnesses) ─────────────────────────
# Query $LOCAL_LLM_URL/models from the host: fails early if the server is down,
# and picks the first served model when LOCAL_LLM_MODEL is unset.
# host.docker.internal only resolves inside the container, so probe localhost.
resolve_local_model() {
    local probe_url="${LOCAL_LLM_URL/host.docker.internal/localhost}"
    local models
    if ! models="$(curl -fsS -m 5 -H "Authorization: Bearer ${LOCAL_LLM_API_KEY}" \
            "${probe_url}/models" 2>/dev/null)"; then
        error "Local LLM server not reachable at ${LOCAL_LLM_URL}/models"
        echo "  Start it, or set LOCAL_LLM_URL in ${LOCAL_CONF##*/} or the environment."
        exit 1
    fi
    if [[ -z "${LOCAL_LLM_MODEL:-}" ]]; then
        LOCAL_LLM_MODEL="$(grep -o '"id" *: *"[^"]*"' <<<"$models" | head -1 \
            | sed 's/.*: *"\(.*\)"/\1/' || true)"
        if [[ -z "$LOCAL_LLM_MODEL" ]]; then
            error "No models listed at ${LOCAL_LLM_URL}/models; set LOCAL_LLM_MODEL."
            exit 1
        fi
    fi
}

# ── GPU detection ─────────────────────────────────────────────────────────
# Returns the --gpus flag value if an NVIDIA GPU is available, or empty string.
detect_gpu() {
    local gpu_setting="${CLAUDE_GPU:-auto}"

    case "$gpu_setting" in
        none)  echo ""; return ;;
        auto)  ;; # fall through to detection
        *)     echo "$gpu_setting"; return ;;  # "all" or specific device id
    esac

    # Auto-detect: check for nvidia-smi and the container runtime
    if command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null 2>&1; then
        if docker info 2>/dev/null | grep -qi nvidia; then
            echo "all"
            return
        else
            warn "NVIDIA GPU detected but nvidia-container-toolkit not configured for Docker."
            warn "Install it: https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/install-guide.html"
        fi
    fi
    echo ""
}

# ── SSH setup ─────────────────────────────────────────────────────────────────
setup_ssh() {
    local ssh_dir="${DATA_DIR}/ssh"
    mkdir -p "$ssh_dir"

    # Generate a container-specific key if none exists
    if [[ ! -f "$ssh_dir/id_ed25519" ]]; then
        log "Generating SSH key for container use..."
        ssh-keygen -t ed25519 -f "$ssh_dir/id_ed25519" -N "" -C "claude-docker" >/dev/null 2>&1
        echo ""
        warn "New SSH key generated. Add it to GitHub:"
        echo -e "  ${CYAN}$(cat "$ssh_dir/id_ed25519.pub")${NC}"
        echo ""
        echo "  → https://github.com/settings/ssh/new"
        echo ""
        read -rp "  Press Enter once added (or Ctrl-C to abort)... "
    fi

    # Copy known_hosts and filtered config from host
    [[ -f "${HOME}/.ssh/known_hosts" ]] && cp "${HOME}/.ssh/known_hosts" "$ssh_dir/known_hosts" 2>/dev/null || true
    if [[ -f "${HOME}/.ssh/config" ]]; then
        grep -iv 'UseKeychain\|AddKeysToAgent' "${HOME}/.ssh/config" > "$ssh_dir/config" 2>/dev/null || true
    fi

    chmod 700 "$ssh_dir"
    chmod 600 "$ssh_dir/id_ed25519" 2>/dev/null || true
}

# ── Run container ─────────────────────────────────────────────────────────────
run_container() {
    local work_dir="$1"

    # Name the container after the session dir so --attach can find it.
    # Slug: basename with non-alphanumerics collapsed to '-'; PID suffix
    # avoids collisions when two sessions use the same dir name.
    local slug
    slug="$(basename "$work_dir" | tr -c 'a-zA-Z0-9' '-')"
    slug="${slug%%-}"
    local container_name="claude-${slug}-$$"

    local docker_args=(
        "--rm"
        "--interactive"
        "--tty"
        "--name" "$container_name"
        "--hostname" "claude-docker"
        # The working directory for this session
        "--volume" "${work_dir}:/work"
        # Claude auth — bind-mount local data dir so login persists across sessions
        "--volume" "${DATA_DIR}/claude-config:/home/claude/.claude"
        "--volume" "${CLAUDE_JSON}:/home/claude/.claude.json"
        # Julia depot — persists installed packages across sessions
        "--volume" "claude-code-julia:/home/claude/.julia"
        "--workdir" "/work"
    )

    # Host git config
    [[ -f "${HOME}/.gitconfig" ]] && \
        docker_args+=("--volume" "${HOME}/.gitconfig:/home/claude/.gitconfig:ro")

    # SSH config for the container. In shell mode with no key yet, skip
    # entirely so --shell never blocks on the interactive key-setup prompt.
    if [[ "$DROP_TO_SHELL" == true && ! -f "${DATA_DIR}/ssh/id_ed25519" ]]; then
        log "SSH       : skipped (no key yet; run without --shell to set up)"
    else
        setup_ssh
        docker_args+=("--volume" "${DATA_DIR}/ssh:/home/claude/.ssh")
    fi

    # GPU passthrough
    local gpu
    gpu="$(detect_gpu)"
    if [[ -n "$gpu" ]]; then
        docker_args+=("--gpus" "$gpu")
        log "GPU       : --gpus $gpu"
    fi

    # Extra mounts from environment variable
    if [[ -n "${CLAUDE_EXTRA_MOUNTS:-}" ]]; then
        for mount in $CLAUDE_EXTRA_MOUNTS; do
            docker_args+=("--volume" "$mount")
        done
    fi

    # Agent-specific config volume mounted at ~/.codex. Each Codex flavor gets
    # its own dir so the OpenAI login and the Muse Spark provider config never
    # clobber each other.
    case "$AGENT" in
        codex)
            docker_args+=("--volume" "${DATA_DIR}/codex-config:/home/claude/.codex")
            ;;
        codex-muse)
            # Regenerate the Muse Spark provider config each run (managed file).
            mkdir -p "${DATA_DIR}/codex-muse-config"
            cat > "${DATA_DIR}/codex-muse-config/config.toml" <<'TOML'
# Managed by claude-docker.sh — regenerated on every codex-muse launch.
model = "muse-spark-1.2"
model_provider = "meta"

[model_providers.meta]
name = "Meta Muse Spark"
base_url = "https://api.meta.ai/v1"
env_key = "META_API_KEY"
wire_api = "responses"
TOML
            docker_args+=("--volume" "${DATA_DIR}/codex-muse-config:/home/claude/.codex")
            docker_args+=("--env" "META_API_KEY=${META_API_KEY:-}")
            ;;
    esac

    # Open-source harnesses on a local LLM: write their config, set local_cmd.
    local local_cmd=""
    is_local_agent "$AGENT" && setup_local_agent

    # Build the claude invocation (used only for the claude agent)
    local claude_cmd="claude"
    [[ "$SKIP_PERMISSIONS" == true ]] && claude_cmd+=" --dangerously-skip-permissions"
    [[ "$CONTINUE_SESSION" == true ]] && claude_cmd+=" --continue"
    [[ "$REMOTE_CONTROL" == true ]] && claude_cmd+=" --remote-control"

    # Build the codex invocation. --continue/--remote-control are Claude-only
    # and don't apply here; --skip-permissions maps to Codex's bypass flag.
    local codex_cmd="codex"
    [[ "$SKIP_PERMISSIONS" == true ]] && \
        codex_cmd+=" --dangerously-bypass-approvals-and-sandbox"

    # Inner command + banner label per agent
    local inner_cmd agent_label
    case "$AGENT" in
        codex)      inner_cmd="$codex_cmd"; agent_label="OpenAI Codex" ;;
        codex-muse) inner_cmd="$codex_cmd"; agent_label="OpenAI Codex + Muse Spark" ;;
        claude)     inner_cmd="$claude_cmd"; agent_label="Claude Code" ;;
        *)          inner_cmd="$local_cmd";  agent_label="${AGENT} + local LLM" ;;
    esac
    [[ "$DROP_TO_SHELL" == true ]] && inner_cmd="bash"

    header "$agent_label"
    log "Agent     : ${AGENT}"
    if is_local_agent "$AGENT"; then
        log "LLM       : ${LOCAL_LLM_MODEL} @ ${LOCAL_LLM_URL}"
    fi
    log "Session   : ${work_dir}"
    log "Mounted   : /work"
    log "Image     : ${IMAGE_NAME}"
    log "Container : ${container_name}"
    echo ""

    docker run "${docker_args[@]}" "$IMAGE_NAME" bash -c "$inner_cmd"
}

# ── Local-LLM harness setup ──────────────────────────────────────────────────
# Called from run_container (uses its docker_args). Each harness gets its own
# persistent dir under data/<agent>-config; the provider config inside it is
# regenerated on every launch from LOCAL_LLM_URL / LOCAL_LLM_MODEL, everything
# else (sessions, history, caches) is kept. Sets local_cmd.
setup_local_agent() {
    local url="$LOCAL_LLM_URL" model="${LOCAL_LLM_MODEL:-}" key="$LOCAL_LLM_API_KEY"
    local cfg="${DATA_DIR}/${AGENT}-config"
    local home="/home/claude"
    local yolo="$SKIP_PERMISSIONS"
    mkdir -p "$cfg"

    # host.docker.internal → the host (Colima and Linux both need this mapping)
    docker_args+=("--add-host" "host.docker.internal:host-gateway")
    docker_args+=("--env" "LOCAL_LLM_URL=${url}"
                  "--env" "LOCAL_LLM_MODEL=${model}"
                  "--env" "LOCAL_LLM_API_KEY=${key}")

    case "$AGENT" in
        codex-local)
            cat > "${cfg}/config.toml" <<TOML
# Managed by claude-docker.sh — regenerated on every codex-local launch.
model = "${model}"
model_provider = "local"
${LOCAL_LLM_CONTEXT:+model_context_window = ${LOCAL_LLM_CONTEXT}}

[model_providers.local]
name = "Local LLM"
base_url = "${CODEX_LOCAL_URL}"
env_key = "LOCAL_LLM_API_KEY"
wire_api = "responses"
TOML
            docker_args+=("--volume" "${cfg}:${home}/.codex")
            local_cmd="codex"
            [[ "$yolo" == true ]] && local_cmd+=" --dangerously-bypass-approvals-and-sandbox"
            [[ "$CONTINUE_SESSION" == true ]] && local_cmd+=" resume --last"
            ;;
        opencode)
            mkdir -p "${cfg}/config" "${cfg}/share" "${cfg}/cache"
            local perm='"ask"'
            [[ "$yolo" == true ]] && perm='"allow"'
            cat > "${cfg}/config/opencode.json" <<JSON
{
  "\$schema": "https://opencode.ai/config.json",
  "model": "local/${model}",
  "autoupdate": false,
  "permission": { "edit": ${perm}, "bash": ${perm}, "webfetch": ${perm} },
  "provider": {
    "local": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Local LLM",
      "options": { "baseURL": "${url}", "apiKey": "${key}" },
      "models": { "${model}": { "name": "${model}", "tool_call": true,
                     "limit": { "context": ${LOCAL_LLM_CONTEXT:-0}, "output": ${LOCAL_LLM_MAX_OUTPUT} } } }
    }
  }
}
JSON
            docker_args+=("--volume" "${cfg}/config:${home}/.config/opencode"
                          "--volume" "${cfg}/share:${home}/.local/share/opencode"
                          "--volume" "${cfg}/cache:${home}/.cache/opencode"
                          # opencode caps output at min(limit.output, this env) — default 32000
                          "--env" "OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX=${LOCAL_LLM_MAX_OUTPUT}")
            local_cmd="opencode"
            [[ "$CONTINUE_SESSION" == true ]] && local_cmd+=" --continue"
            ;;
        pi)
            mkdir -p "${cfg}/agent"
            cat > "${cfg}/agent/models.json" <<JSON
{
  "providers": {
    "local": {
      "baseUrl": "${url}",
      "api": "openai-completions",
      "apiKey": "${key}",
      "compat": { "supportsDeveloperRole": false },
      "models": [ { "id": "${model}" } ]
    }
  }
}
JSON
            docker_args+=("--volume" "${cfg}:${home}/.pi")
            local_cmd="pi --model 'local/${model}'"
            [[ "$CONTINUE_SESSION" == true ]] && local_cmd+=" --continue"
            ;;
        omp)
            mkdir -p "${cfg}/agent"
            cat > "${cfg}/agent/models.yml" <<YAML
# Managed by claude-docker.sh — regenerated on every omp launch.
providers:
  local:
    baseUrl: "${url}"
    api: openai-completions
    apiKey: "${key}"
    compat:
      supportsDeveloperRole: false
    models:
      - id: "${model}"
YAML
            docker_args+=("--volume" "${cfg}:${home}/.omp")
            local_cmd="omp --model 'local/${model}'"
            [[ "$CONTINUE_SESSION" == true ]] && local_cmd+=" --continue"
            ;;
        qwen)
            # Auth type must be preselected or qwen opens its login picker.
            [[ -f "${cfg}/settings.json" ]] || \
                echo '{ "security": { "auth": { "selectedType": "openai" } } }' \
                    > "${cfg}/settings.json"
            docker_args+=("--volume" "${cfg}:${home}/.qwen"
                          "--env" "OPENAI_BASE_URL=${url}"
                          "--env" "OPENAI_API_KEY=${key}"
                          "--env" "OPENAI_MODEL=${model}")
            local_cmd="qwen"
            [[ "$yolo" == true ]] && local_cmd+=" --yolo"
            [[ "$CONTINUE_SESSION" == true ]] && local_cmd+=" --continue"
            ;;
        goose)
            # goose's openai provider wants host and path separately.
            local host="${url%%/v1*}" path="${url#"${url%%/v1*}"}"
            path="${path#/}/chat/completions"
            mkdir -p "${cfg}/config" "${cfg}/share" "${cfg}/state"
            docker_args+=("--volume" "${cfg}/config:${home}/.config/goose"
                          "--volume" "${cfg}/share:${home}/.local/share/goose"
                          "--volume" "${cfg}/state:${home}/.local/state/goose"
                          "--env" "GOOSE_PROVIDER=openai"
                          "--env" "GOOSE_MODEL=${model}"
                          "--env" "OPENAI_HOST=${host}"
                          "--env" "OPENAI_BASE_PATH=${path}"
                          "--env" "OPENAI_API_KEY=${key}"
                          "--env" "GOOSE_DISABLE_KEYRING=1"
                          "--env" "GOOSE_TELEMETRY_ENABLED=false")
            if [[ "$yolo" == true ]]; then
                docker_args+=("--env" "GOOSE_MODE=auto")
            else
                docker_args+=("--env" "GOOSE_MODE=approve")
            fi
            local_cmd="goose session"
            [[ "$CONTINUE_SESSION" == true ]] && local_cmd+=" --resume"
            ;;
        aider)
            # aider keeps its history/cache in /work; only ~/.aider is global.
            docker_args+=("--volume" "${cfg}:${home}/.aider"
                          "--env" "OPENAI_API_BASE=${url}"
                          "--env" "OPENAI_API_KEY=${key}"
                          "--env" "AIDER_MODEL=openai/${model}"
                          "--env" "AIDER_SHOW_MODEL_WARNINGS=false"
                          "--env" "AIDER_CHECK_UPDATE=false"
                          "--env" "AIDER_ANALYTICS_DISABLE=true")
            local_cmd="aider"
            [[ "$yolo" == true ]] && local_cmd+=" --yes-always"
            [[ "$CONTINUE_SESSION" == true ]] && local_cmd+=" --restore-chat-history"
            ;;
    esac
    return 0  # don't let a trailing [[ ]] && … trip set -e
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
    REBUILD=false
    NO_CACHE=false
    SKIP_PERMISSIONS=true
    CONTINUE_SESSION=false
    DROP_TO_SHELL=false
    ATTACH=false
    DO_LOGIN=false
    REMOTE_CONTROL=true
    AGENT="claude"
    POSITIONAL=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|-h)           usage; exit 0 ;;
            --list)              list_sessions; exit 0 ;;
            --rebuild)           REBUILD=true; shift ;;
            --no-cache)          NO_CACHE=true; shift ;;
            --skip-permissions)  SKIP_PERMISSIONS=true; shift ;;
            --continue)          CONTINUE_SESSION=true; shift ;;
            --shell)             DROP_TO_SHELL=true; shift ;;
            --attach)            ATTACH=true; shift ;;
            --agent)
                [[ $# -ge 2 ]] || { error "--agent needs a value (${ALL_AGENTS// /, })"; exit 1; }
                AGENT="$2"; shift 2 ;;
            --login)             DO_LOGIN=true; shift ;;
            --no-remote)         REMOTE_CONTROL=false; shift ;;
            --cwd|--current-dir) POSITIONAL="--cwd"; shift ;;
            -*)
                error "Unknown option: $1"
                usage; exit 1 ;;
            *)
                if [[ -n "$POSITIONAL" ]]; then
                    error "Unexpected extra argument: $1  (tag already set to '$POSITIONAL')"
                    exit 1
                fi
                POSITIONAL="$1"; shift ;;
        esac
    done

    if [[ " ${ALL_AGENTS} " != *" ${AGENT} "* ]]; then
        error "Unknown agent: '$AGENT' (choose: ${ALL_AGENTS// /, })"
        exit 1
    fi

    check_prerequisites

    if [[ "$ATTACH" == true ]]; then
        attach_session "$POSITIONAL"
        exit 0
    fi

    if [[ "$REBUILD" == true ]] || ! image_exists; then
        build_image
    fi

    if [[ "$DO_LOGIN" == true ]]; then
        case "$AGENT" in
            claude)     run_login ;;
            codex)      run_codex_login ;;
            codex-muse) error "codex-muse authenticates with META_API_KEY — no login step needed."; exit 1 ;;
            *)          error "${AGENT} uses LOCAL_LLM_URL (${LOCAL_LLM_URL}) — no login step needed."; exit 1 ;;
        esac
        exit 0
    fi

    # A plain shell doesn't need Claude credentials.
    [[ "$DROP_TO_SHELL" == true ]] || check_login

    local WORK_DIR
    resolve_work_dir "${POSITIONAL}"

    run_container "$WORK_DIR"
}

main "$@"
