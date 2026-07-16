# Shell access & attach mode for claude-docker.sh

Date: 2026-07-15
Status: Approved

## Goal

Make it easy to get a bash prompt inside a claude-docker container to explore
directories — both in a fresh container (`--shell`, friction-free) and in an
already-running one (new `--attach` flag).

## Changes

### 1. Named containers

`run_container` passes `--name claude-<slug>-<pid>` to `docker run`, where
`<slug>` is the basename of the work dir with non-alphanumeric characters
replaced by `-`, and `<pid>` is the launching script's PID (collision
avoidance when two sessions share a dir name).

### 2. New `--attach [PATTERN]` flag

Handled like `--list`: performs its action and exits without launching a new
container.

- Runs `check_prerequisites` (Docker/Colima up, context set) but skips image
  build, `check_login`, and `setup_ssh`.
- Discovers running containers as the union of
  `docker ps --filter name=claude-` and
  `docker ps --filter ancestor=claude-code:latest`
  (name filter survives image rebuilds; ancestor filter catches unnamed
  containers started before this change).
- Optional positional `PATTERN` narrows matches by substring on the container
  name.
- 0 matches: error message, hint to use `--shell` for a fresh container.
- 1 match: attach immediately.
- 2+ matches: numbered picker via `read`; invalid input re-prompts once, then
  aborts.
- Attach command: `docker exec -it -w /work <container> bash`. Exiting the
  shell leaves the container running.

### 3. Friction-free `--shell`

When `DROP_TO_SHELL=true`:

- Skip `check_login` — Claude auth is not needed for a bash prompt.
- SSH: if `data/ssh/id_ed25519` exists, run `setup_ssh` and mount as usual;
  otherwise skip SSH setup entirely (no key generation, no interactive
  "add to GitHub" prompt) and log that SSH was skipped.
- Everything else unchanged: same mounts, GPU passthrough, image build if
  missing — `--shell` sees the same `/work` view Claude gets.

## Non-goals

- No zsh; the image keeps bash only and the Dockerfile is untouched.
- No changes to how Claude itself is launched.

## Error handling

All new code paths run under the existing `set -euo pipefail`. `--attach`
with no running Docker daemon fails through `check_prerequisites` as today.

## Testing (manual)

- `--shell --cwd` on a simulated fresh machine (move `data/` aside): must
  reach a bash prompt with no login or SSH prompts.
- `--attach` with 0, 1, and 2 running containers: error+hint, direct attach,
  and picker respectively.
- `--attach PATTERN` narrows to the expected container.
- Normal `claude-docker.sh TAG` still works and containers show named as
  `claude-<slug>-<pid>` in `docker ps`.
