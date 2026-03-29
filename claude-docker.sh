#!/bin/bash
# claude-docker.sh
#
# Start Claude Code in an isolated Docker container.
#
# USAGE
#   claude-docker.sh                     # open current directory
#   claude-docker.sh --cwd               # same (explicit)
#   claude-docker.sh my-project          # create/open ~/Dropbox/research/YYYY/MM-DD-my-project
#   claude-docker.sh 2024/01-15-foo      # reconnect to existing dated folder
#   claude-docker.sh --list              # list all research session folders
#   claude-docker.sh --rebuild           # rebuild the Docker image
#   claude-docker.sh --shell [TAG|--cwd] # bash instead of Claude
#   claude-docker.sh --login             # authenticate Claude (persisted in volume)
#   claude-docker.sh --skip-permissions my-project
#
# OPTIONS (may appear before the tag)
#   --cwd, --current-dir   Use the current working directory as /work
#   --rebuild              Rebuild the Docker image before starting
#   --no-cache             Use with --rebuild: ignore Docker layer cache
#   --skip-permissions     Pass --dangerously-skip-permissions to Claude
#   --continue             Pass --continue to Claude (resume last conversation)
#   --shell                Drop to bash inside the container
#   --no-remote            Disable remote control (enabled by default)
#   --list                 List existing research session folders
#   --help                 Show this message
#
# ENVIRONMENT
#   CLAUDE_RESEARCH_BASE   Override base dir (default: ~/Dropbox/research)
#   CLAUDE_EXTRA_MOUNTS    Extra volume mounts: "/host/a:/cont/a /host/b:/cont/b"

set -euo pipefail

# ── Configuration ─────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA_DIR="${SCRIPT_DIR}/data"
IMAGE_NAME="claude-code:latest"
RESEARCH_BASE="${CLAUDE_RESEARCH_BASE:-${HOME}/Dropbox/research}"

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
  --login                 Run 'claude login' (token saved in data/ dir)
  --no-remote             Disable remote control (enabled by default)
  --help                  Show this help

ENVIRONMENT
  CLAUDE_RESEARCH_BASE    Base dir for sessions (default: ~/Dropbox/research)
  CLAUDE_EXTRA_MOUNTS     Extra mounts: "/host/path:/cont/path ..."

EXAMPLES
  $(basename "$0") graph-coloring              # new or existing session today
  $(basename "$0")                             # session in current dir
  $(basename "$0") --cwd                       # same, explicit
  $(basename "$0") 2024/01-15-graph-coloring   # reconnect to old session
  $(basename "$0") --list                      # show all sessions
  $(basename "$0") --skip-permissions graph-coloring
  $(basename "$0") --shell --cwd               # debug shell in current dir
EOF
}

# ── Prereq checks ─────────────────────────────────────────────────────────────
check_prerequisites() {
    if ! command -v docker &>/dev/null; then
        error "Docker not found. Install: curl -fsSL https://get.docker.com | sh"
        exit 1
    fi
    if ! docker info &>/dev/null 2>&1; then
        error "Docker daemon not running, or no permission."
        echo "  Try: sudo usermod -aG docker \$USER  (then re-login)"
        exit 1
    fi
    # Ensure local data directory exists for auth persistence
    mkdir -p "${DATA_DIR}/claude-config"
    # claude.json must be a file, not a directory — create if missing
    [[ -f "${DATA_DIR}/claude.json" ]] || echo '{}' > "${DATA_DIR}/claude.json"
}

# ── Image build ───────────────────────────────────────────────────────────────
image_exists() { docker image inspect "$IMAGE_NAME" &>/dev/null; }

build_image() {
    local extra=()
    [[ "$NO_CACHE" == true ]] && extra+=("--no-cache")
    log "Building image: $IMAGE_NAME  (this takes a couple of minutes the first time)"
    docker build "${extra[@]}" \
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

    # Empty or --cwd → current directory
    if [[ -z "$arg" || "$arg" == "--cwd" ]]; then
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
        case "${answer,,}" in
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

# ── Check if logged in ───────────────────────────────────────────────────────
check_login() {
    # Check if local data dir has credentials; prompt to login if not
    if [[ ! -f "${DATA_DIR}/claude-config/.credentials.json" ]]; then
        warn "No Claude login found. Running login first..."
        run_login
    fi
}

# ── Run container ─────────────────────────────────────────────────────────────
run_container() {
    local work_dir="$1"

    local docker_args=(
        "--rm"
        "--interactive"
        "--tty"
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

    # SSH keys (for git over SSH)
    [[ -d "${HOME}/.ssh" ]] && \
        docker_args+=("--volume" "${HOME}/.ssh:/home/claude/.ssh:ro")

    # Extra mounts from environment variable
    if [[ -n "${CLAUDE_EXTRA_MOUNTS:-}" ]]; then
        for mount in $CLAUDE_EXTRA_MOUNTS; do
            docker_args+=("--volume" "$mount")
        done
    fi

    # Build the claude invocation
    local claude_cmd="claude"
    [[ "$SKIP_PERMISSIONS" == true ]] && claude_cmd+=" --dangerously-skip-permissions"
    [[ "$CONTINUE_SESSION" == true ]] && claude_cmd+=" --continue"
    [[ "$REMOTE_CONTROL" == true ]] && claude_cmd+=" --remote-control"

    # Inner command
    local inner_cmd
    if [[ "$DROP_TO_SHELL" == true ]]; then
        inner_cmd="bash"
    else
        inner_cmd="$claude_cmd"
    fi

    header "Claude Code"
    log "Session   : ${work_dir}"
    log "Mounted   : /work"
    log "Image     : ${IMAGE_NAME}"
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
    DO_LOGIN=false
    REMOTE_CONTROL=true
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

    check_prerequisites

    if [[ "$REBUILD" == true ]] || ! image_exists; then
        build_image
    fi

    if [[ "$DO_LOGIN" == true ]]; then
        run_login
        exit 0
    fi

    check_login

    local WORK_DIR
    resolve_work_dir "${POSITIONAL}"

    run_container "$WORK_DIR"
}

main "$@"
