# Shell Access & Attach Mode Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let the user get a bash prompt in a claude-docker container with zero friction — fresh container via `--shell`, running container via a new `--attach` flag — per the approved spec at `docs/superpowers/specs/2026-07-15-shell-attach-design.md`.

**Architecture:** All changes live in the single script `claude-docker.sh`. Three independent pieces: (1) `run_container` names containers `claude-<slug>-<pid>`, (2) the `--shell` path skips the Claude login check and skips SSH setup when no key exists yet, (3) a new `attach_session` function backs a `--attach [PATTERN]` flag that `docker exec`s into a running container.

**Tech Stack:** Bash (must stay compatible with macOS's bash 3.2 — no associative arrays, no `mapfile`), Docker CLI.

## Global Constraints

- Script runs under `set -euo pipefail`; any command that may legitimately return non-zero needs `|| true` or an `if` guard (existing style: `(( count++ )) || true`).
- Follow the script's existing conventions: 4-space indent, `log`/`warn`/`error`/`header` helpers, `local` variables, section banner comments (`# ── Name ──…`).
- There is no automated test suite. Every task verifies with `bash -n claude-docker.sh` (syntax) and, where available, `shellcheck claude-docker.sh`; behavioral checks are explicit manual commands with expected output.
- No changes to `Dockerfile`, `docker-compose.yml`, or the image (bash only, no zsh).
- The working tree already has unrelated uncommitted changes (COLIMA_MEMORY auto-sizing). Commit ONLY the hunks each task creates: stage with `git add -p claude-docker.sh` or, if the COLIMA change gets committed first by the user, plain `git add`. Never commit the COLIMA_MEMORY hunks as part of this plan.

---

### Task 1: Named containers

**Files:**
- Modify: `claude-docker.sh` — `run_container()` (around lines 374–390)

**Interfaces:**
- Consumes: nothing new.
- Produces: running containers named `claude-<slug>-<pid>` (e.g. `claude-my-project-12345`). Task 3's `--attach` discovery relies on the `claude-` name prefix.

- [ ] **Step 1: Add name computation and `--name` arg to `run_container`**

In `claude-docker.sh`, change the top of `run_container()` from:

```bash
run_container() {
    local work_dir="$1"

    local docker_args=(
        "--rm"
        "--interactive"
        "--tty"
        "--hostname" "claude-docker"
```

to:

```bash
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
```

(Note: `tr -c` also translates the trailing newline from `basename` into a `-`; the `${slug%%-}` strips it.)

Also add a line to the launch banner near the end of the function — after `log "Image     : ${IMAGE_NAME}"`, insert:

```bash
    log "Container : ${container_name}"
```

- [ ] **Step 2: Syntax check**

Run: `bash -n claude-docker.sh && shellcheck claude-docker.sh || true`
Expected: `bash -n` prints nothing (exit 0). If shellcheck is installed, no NEW warnings versus before the change.

- [ ] **Step 3: Verify the name logic in isolation**

Run:

```bash
work_dir="/tmp/07-15-my project!"; slug="$(basename "$work_dir" | tr -c 'a-zA-Z0-9' '-')"; slug="${slug%%-}"; echo "claude-${slug}-$$"
```

Expected output shape: `claude-07-15-my-project--<pid>` — only `[a-zA-Z0-9_.-]` characters after `claude-`, no trailing newline artifacts.

- [ ] **Step 4: Commit (only this hunk)**

```bash
git add -p claude-docker.sh   # stage ONLY the run_container naming hunks
git commit -m "Name session containers claude-<slug>-<pid>

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

---

### Task 2: Friction-free `--shell`

**Files:**
- Modify: `claude-docker.sh` — `main()` login call (around line 484) and the SSH block in `run_container()` (around lines 396–398)

**Interfaces:**
- Consumes: existing `DROP_TO_SHELL` global, `setup_ssh`, `check_login`, `DATA_DIR`.
- Produces: `--shell` reaches a bash prompt with no Claude-login and no SSH interactive prompts on a fresh machine.

- [ ] **Step 1: Skip the login check in shell mode**

In `main()`, change:

```bash
    check_login
```

to:

```bash
    # A plain shell doesn't need Claude credentials.
    [[ "$DROP_TO_SHELL" == true ]] || check_login
```

- [ ] **Step 2: Make SSH setup conditional in shell mode**

In `run_container()`, change:

```bash
    # SSH config for the container
    setup_ssh
    docker_args+=("--volume" "${DATA_DIR}/ssh:/home/claude/.ssh")
```

to:

```bash
    # SSH config for the container. In shell mode with no key yet, skip
    # entirely so --shell never blocks on the interactive key-setup prompt.
    if [[ "$DROP_TO_SHELL" == true && ! -f "${DATA_DIR}/ssh/id_ed25519" ]]; then
        log "SSH       : skipped (no key yet; run without --shell to set up)"
    else
        setup_ssh
        docker_args+=("--volume" "${DATA_DIR}/ssh:/home/claude/.ssh")
    fi
```

- [ ] **Step 3: Syntax check**

Run: `bash -n claude-docker.sh`
Expected: no output, exit 0.

- [ ] **Step 4: Manual fresh-machine simulation**

```bash
mv data data.bak 2>/dev/null || true
./claude-docker.sh --shell --cwd
```

Expected: NO "No Claude login found" message, NO SSH "Press Enter once added" prompt; a `SSH       : skipped …` log line; lands at a bash prompt inside the container with `/work` mounted (`ls /work` shows this repo). Type `exit`, then restore:

```bash
rm -rf data && mv data.bak data 2>/dev/null || true
```

(If the image isn't built yet this step also triggers a multi-minute build — that's expected and fine.)

- [ ] **Step 5: Commit (only these hunks)**

```bash
git add -p claude-docker.sh
git commit -m "Make --shell friction-free: skip login check and SSH prompt

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

---

### Task 3: `--attach [PATTERN]` flag

**Files:**
- Modify: `claude-docker.sh` — new `attach_session()` function (insert after `list_sessions`, around line 298), option parsing in `main()`, dispatch in `main()`, plus the header comment block (lines 6–26) and `usage()` (lines 72–113)

**Interfaces:**
- Consumes: container names `claude-*` from Task 1; `IMAGE_NAME`, `check_prerequisites`, `log`/`error`/`header` helpers.
- Produces: `attach_session PATTERN` — attaches to a running container via `docker exec -it -w /work <name> bash`; exits the script afterwards.

- [ ] **Step 1: Add the `attach_session` function**

Insert after the `list_sessions()` function (before the `# ── Login ──…` banner):

```bash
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
```

- [ ] **Step 2: Wire up option parsing and dispatch in `main()`**

Add the flag variable with its siblings at the top of `main()`:

```bash
    DROP_TO_SHELL=false
    ATTACH=false
```

Add the case arm (next to `--shell`):

```bash
            --attach)            ATTACH=true; shift ;;
```

Dispatch immediately after `check_prerequisites` and BEFORE the image-build block, since attach needs the docker context up but no image build, login, or session dir:

```bash
    check_prerequisites

    if [[ "$ATTACH" == true ]]; then
        attach_session "$POSITIONAL"
        exit 0
    fi

    if [[ "$REBUILD" == true ]] || ! image_exists; then
```

- [ ] **Step 3: Update the header comment and usage()**

In the header comment block (top of file), add below the `--shell` line:

```bash
#   claude-docker.sh --attach [PATTERN]  # shell into an already-running container
```

and in the OPTIONS list below `--shell`:

```bash
#   --attach               Exec a bash shell in a running claude-docker container
```

In `usage()`, add below the `--shell` line:

```
  --attach [PATTERN]      Shell into a running container (picker if several)
```

and to EXAMPLES:

```
  $(basename "$0") --attach                    # shell into the running session
```

- [ ] **Step 4: Syntax check**

Run: `bash -n claude-docker.sh && shellcheck claude-docker.sh || true`
Expected: `bash -n` silent, exit 0; no new shellcheck warnings.

- [ ] **Step 5: Manual behavioral checks**

Zero containers running:

```bash
./claude-docker.sh --attach
```

Expected: `ERROR: No running claude-docker containers.` plus the `--shell --cwd` hint, exit code 1.

One container: in a second terminal run `./claude-docker.sh --shell --cwd`, leave it open, then:

```bash
./claude-docker.sh --attach
```

Expected: immediate attach, prompt lands in `/work`, `hostname` prints `claude-docker`. `exit` returns without killing the first shell (verify the second terminal's shell still responds).

Pattern filter: `./claude-docker.sh --attach no-such-name` → error message including `matching 'no-such-name'`.

Two containers (optional if convenient): start a second `--shell` session from another directory; `--attach` should show a numbered picker listing both names with status, and entering `1` or `2` attaches; entering `x` twice aborts with `Invalid selection.`

- [ ] **Step 6: Commit (only these hunks)**

```bash
git add -p claude-docker.sh
git commit -m "Add --attach flag to shell into a running container

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```
