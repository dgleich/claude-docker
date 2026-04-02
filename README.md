# Claude Code — Docker Environment

Run Claude Code in an isolated Docker container.
Sessions are organized as dated folders under a configurable base directory
(default: `~/claude-research/`). Uses Claude login tokens (no API key required).

## Prerequisites

```bash
# Install Docker
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker $USER   # allow docker without sudo
# Log out and back in

# Verify
docker run --rm hello-world
```

## Setup

```bash
# Put the files somewhere permanent
mkdir -p ~/.claude-docker
cp -r /path/to/downloaded/files/* ~/.claude-docker/
chmod +x ~/.claude-docker/claude-docker.sh

# Add to PATH
echo 'export PATH="$HOME/.claude-docker:$PATH"' >> ~/.bashrc
source ~/.bashrc
```

## Usage

```bash
# New session today with tag "graph-algorithms"
# Creates ~/claude-research/2025/03-24-graph-algorithms/
claude-docker.sh graph-algorithms

# Open current directory
claude-docker.sh
claude-docker.sh --cwd          # same, explicit

# Reconnect to an old session (partial path match)
claude-docker.sh 2024/01-15-graph-algorithms
claude-docker.sh graph-algorithms   # finds existing if not today's, prompts

# List all sessions
claude-docker.sh --list

# Log in to Claude (persisted in data/ directory)
claude-docker.sh --login

# Skip permission prompts (safe inside Docker)
claude-docker.sh --skip-permissions graph-algorithms

# Resume last Claude conversation in that directory
claude-docker.sh --continue graph-algorithms

# Drop to a shell for debugging
claude-docker.sh --shell --cwd
claude-docker.sh --shell graph-algorithms

# Rebuild the image (e.g. after updating Dockerfile)
claude-docker.sh --rebuild
claude-docker.sh --rebuild --no-cache
```

## Session directory layout

```
~/claude-research/
├── 2025/
│   ├── 03-24-graph-algorithms/   ← your project files live here
│   ├── 03-20-matrix-bench/
│   └── 02-10-hpc-experiments/
└── 2024/
    └── 11-05-old-project/
```

Each session folder is just a regular directory — commit it, sync it with
your cloud storage, back it up however you like. The container has no state
beyond what's in that folder (plus the Julia depot volume for installed packages).

## Authentication

Claude login tokens are stored in `data/claude-config/` next to the script.
You log in once; the credentials persist across container runs.

```bash
# First time: log in
claude-docker.sh --login

# Credentials are saved in data/claude-config/.credentials.json
# The script auto-detects missing credentials and prompts you to log in.
```

## What's in the image

| Tool      | Notes                                      |
|-----------|--------------------------------------------|
| Node 20   | Base image (Debian slim)                   |
| Claude Code | Native binary (latest via installer)     |
| Julia     | Latest stable via juliaup                  |
| uv        | Fast Python package/version manager        |
| Python 3  | System Python                              |
| Git       | Host `.gitconfig` and `~/.ssh` mounted     |

## Extra volume mounts

For ad-hoc extra mounts (e.g., a shared data directory):

```bash
export CLAUDE_EXTRA_MOUNTS="/data/graphs:/data/graphs /home/me/libs:/libs:ro"
claude-docker.sh my-project
```

Override the session base directory:

```bash
export CLAUDE_RESEARCH_BASE="~/Dropbox/research"
claude-docker.sh my-project
```

Add these exports to `~/.bashrc` to make them permanent.

## Persistence across sessions

| What | How |
|------|-----|
| Your code/notes | In the dated folder on the host |
| Julia packages | `claude-code-julia` Docker volume |
| Claude auth tokens | `data/claude-config/` (next to script) |
| Everything else | Ephemeral — gone when container exits |

## Updating Claude Code

```bash
claude-docker.sh --rebuild
```
