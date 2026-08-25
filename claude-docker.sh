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
#   --agent AGENT          Which agent to launch: claude (default), codex, codex-muse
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
COLIMA_PROFILE="${COLIMA_PROFILE:-claude}"
IS_MACOS=$([[ "$(uname -s)" == "Darwin" ]] && echo true || echo false)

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
  --agent AGENT           Agent to launch: claude (default), codex, codex-muse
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
    # claude.json must be a file, not a directory — create if missing
    [[ -f "${DATA_DIR}/claude.json" ]] || echo '{}' > "${DATA_DIR}/claude.json"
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
        --volume "${DATA_DIR}/claude.json:/home/claude/.claude.json" \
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
    esac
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
        "--volume" "${DATA_DIR}/claude.json:/home/claude/.claude.json"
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
        *)          inner_cmd="$claude_cmd"; agent_label="Claude Code" ;;
    esac
    [[ "$DROP_TO_SHELL" == true ]] && inner_cmd="bash"

    header "$agent_label"
    log "Agent     : ${AGENT}"
    log "Session   : ${work_dir}"
    log "Mounted   : /work"
    log "Image     : ${IMAGE_NAME}"
    log "Container : ${container_name}"
    echo ""

    docker run "${docker_args[@]}" "$IMAGE_NAME" bash -c "$inner_cmd"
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
                [[ $# -ge 2 ]] || { error "--agent needs a value (claude, codex, codex-muse)"; exit 1; }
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

    case "$AGENT" in
        claude|codex|codex-muse) ;;
        *) error "Unknown agent: '$AGENT' (choose claude, codex, or codex-muse)"; exit 1 ;;
    esac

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
