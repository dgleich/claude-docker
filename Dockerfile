# Claude Code Isolated Docker Environment
# Base: Debian slim (NOT Alpine — Claude Code has musl/glibc issues on Alpine)
# Node 22: required by the @openai/codex CLI (Node ≥ 22).
FROM node:22-slim

ARG USERNAME=claude
ARG USER_UID=1000
ARG USER_GID=1000

# ── System packages ───────────────────────────────────────────────────────────
RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    curl \
    wget \
    ca-certificates \
    bash \
    sudo \
    python3 \
    build-essential \
    procps \
    less \
    vim \
    jq \
    openssh-client \
    && rm -rf /var/lib/apt/lists/*

# ── GitHub CLI (needs its own apt source) ────────────────────────────────────
RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
         -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
         > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/*

# ── Extra packages (user-provided via claude-docker.local.conf) ──────────────
ARG EXTRA_APT_PACKAGES=""
RUN if [ -n "$EXTRA_APT_PACKAGES" ]; then \
        apt-get update \
        && apt-get install -y --no-install-recommends $EXTRA_APT_PACKAGES \
        && rm -rf /var/lib/apt/lists/*; \
    fi

# ── Non-root user ─────────────────────────────────────────────────────────────
RUN userdel -r node 2>/dev/null; \
    groupadd --force --gid $USER_GID $USERNAME \
    && useradd --uid $USER_UID --gid $USER_GID -m $USERNAME \
    && echo "$USERNAME ALL=(root) NOPASSWD:ALL" > /etc/sudoers.d/$USERNAME \
    && chmod 0440 /etc/sudoers.d/$USERNAME

# ── uv (installed as root so it's on PATH for all users) ─────────────────────
RUN curl -LsSf https://astral.sh/uv/install.sh | UV_INSTALL_DIR=/usr/local/bin sh

# ── OpenAI Codex CLI (installed as root → on PATH for all users) ─────────────
# Pin with: --build-arg CODEX_VERSION=<version>
ARG CODEX_VERSION=latest
RUN npm install -g "@openai/codex@${CODEX_VERSION}"

# ── Directories ───────────────────────────────────────────────────────────────
RUN mkdir -p /work && chown $USERNAME:$USERNAME /work

USER $USERNAME
WORKDIR /work

# ── Claude Code (native binary) ──────────────────────────────────────────────
RUN curl -fsSL https://claude.ai/install.sh | bash
ENV PATH="/home/$USERNAME/.local/bin:${PATH}"

# ── Juliaup + latest Julia ────────────────────────────────────────────────────
RUN curl -fsSL https://install.julialang.org | sh -s -- -y
ENV PATH="/home/$USERNAME/.juliaup/bin:${PATH}"

# ── Global Claude instructions ───────────────────────────────────────────────
COPY --chown=$USERNAME:$USERNAME CLAUDE.md /home/$USERNAME/CLAUDE.md

CMD ["claude"]
