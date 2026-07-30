# Sandboxed Ubuntu Server image for running Claude Code against the mounted
# parent folder only (run.sh mounts it at /<parent-name> and sets the workdir).
# Build with ./build.sh (passes your host UID/GID so mounted files stay yours).
#
# Toolchain baked in: git, gh, ripgrep, jq + friends, the Claude Code CLI,
# uv (+ a uv-managed CPython), Node 20 (+ npm), and a rootless Docker Engine so Claude can build
# and test containers *inside* the sandbox without a host Docker socket.

FROM ubuntu:latest

ARG UID=1000
ARG GID=1000
ARG PYTHON_VERSION=3.12

ENV DEBIAN_FRONTEND=noninteractive

# Base CLI tooling + rootless-Docker prerequisites (uidmap/fuse-overlayfs/
# slirp4netns/iproute2/iptables/dbus-user-session/xz-utils).
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        ripgrep \
        jq \
        less \
        nano \
        unzip \
        procps \
        screen \
        ncdu \
        uidmap \
        fuse-overlayfs \
        slirp4netns \
        iproute2 \
        iptables \
        dbus-user-session \
        xz-utils \
    && rm -rf /var/lib/apt/lists/*

# Add the GitHub CLI and Docker apt repositories, then install gh + Docker
# Engine (with the rootless extras, buildx and compose plugins). Docker's repo
# can lag a brand-new Ubuntu release, so fall back to the newest known-good
# codename if the detected one isn't published yet.
RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
         -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
         > /etc/apt/sources.list.d/github-cli.list \
    && curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
         -o /etc/apt/keyrings/docker.asc \
    && chmod go+r /etc/apt/keyrings/docker.asc \
    && CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME}")" \
    && if ! curl -fsSL "https://download.docker.com/linux/ubuntu/dists/${CODENAME}/Release" >/dev/null 2>&1; then \
           echo "Docker repo has no '${CODENAME}' yet; falling back to 'noble'." >&2; \
           CODENAME=noble; \
       fi \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${CODENAME} stable" \
         > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        gh \
        docker-ce \
        docker-ce-cli \
        containerd.io \
        docker-ce-rootless-extras \
        docker-buildx-plugin \
        docker-compose-plugin \
    && rm -rf /var/lib/apt/lists/*

# Node 20 LTS via NodeSource (includes npm), for JS-based tooling.
RUN curl -fsSL https://deb.nodesource.com/setup_20.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/*

# C++ toolchain (disabled by default). Uncomment this block to build/run C++
# programs inside the container, then rebuild with ./build.sh.
#   build-essential  gcc, g++, make, and libc headers
#   cmake            de-facto standard build-system generator
#   gdb              debugger
#   clang            alternative compiler + tooling (clang-format, etc.)
#   pkg-config       resolves compile/link flags for installed libraries
#   valgrind         memory-error / leak checker
# RUN apt-get update && apt-get install -y --no-install-recommends \
#         build-essential \
#         cmake \
#         gdb \
#         clang \
#         pkg-config \
#         valgrind \
#     && rm -rf /var/lib/apt/lists/*

# ubuntu:latest ships a default "ubuntu" user at UID 1000; remove it so the
# claude user can own the host UID/GID and volume writes map back to you.
RUN userdel -r ubuntu 2>/dev/null || true \
    && groupadd -g "${GID}" claude 2>/dev/null || true \
    && useradd -m -u "${UID}" -g "${GID}" -s /bin/bash claude

# Subordinate UID/GID ranges so rootless Docker can remap namespaces.
RUN echo "claude:100000:65536" > /etc/subuid \
    && echo "claude:100000:65536" > /etc/subgid

# Rootless Docker runtime location (UID-specific, matches the built user).
ENV XDG_RUNTIME_DIR=/run/user/${UID}
ENV DOCKER_HOST=unix:///run/user/${UID}/docker.sock

# Scripts baked into the image: entrypoint starts rootless dockerd, smoke-test
# verifies the live toolchain. (.dockerignore keeps *.sh out except these two.)
COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh
COPY --chmod=0755 smoke-test.sh /usr/local/bin/smoke-test.sh

USER claude
WORKDIR /home/claude

# Official Claude Code native installer (installs to ~/.local/bin).
RUN curl -fsSL https://claude.ai/install.sh | bash

ENV PATH="/home/claude/.local/bin:${PATH}"

# uv + a uv-managed CPython. Symlink it onto PATH so bare `python`/`python3`
# resolve (version-agnostic: uv reports the install path).
RUN curl -LsSf https://astral.sh/uv/install.sh | sh \
    && uv python install "${PYTHON_VERSION}" \
    && ln -sf "$(uv python find "${PYTHON_VERSION}")" /home/claude/.local/bin/python \
    && ln -sf "$(uv python find "${PYTHON_VERSION}")" /home/claude/.local/bin/python3

# Build-time smoke test: fail the build if any baked tool is missing. Daemon /
# functional checks (docker run, etc.) are runtime-only — no daemon at build.
RUN set -e; \
    uv --version; \
    uv run --no-project python --version; \
    python --version; \
    node --version; \
    npm --version; \
    docker --version; \
    docker buildx version; \
    docker compose version; \
    gh --version; \
    git --version; \
    rg --version; \
    jq --version; \
    claude --version

# Stamp the image with the absolute path of the project it was built for. Image
# names are derived from the project FOLDER NAME alone, so two projects with the
# same basename at different paths collide on one name; this label is how
# build.sh and run.sh tell those apart (refusing to delete or launch another
# project's image) without an unreadable hash in the name.
#
# Declared LAST on purpose: a changed ARG invalidates every layer below it, so
# keeping it at the end means all the expensive apt/uv/node layers stay cached
# and are shared across every project's image on this host.
ARG PROJECT_PATH=unknown
LABEL com.claude-sandbox.project=$PROJECT_PATH

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["/bin/bash"]
