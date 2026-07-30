#!/usr/bin/env bash
# Entrypoint for the Claude Code sandbox.
#
# Starts a rootless Docker daemon *inside* the sandbox, waits for it, runs the
# smoke test in warn mode, then execs the container command. run.sh passes
# `bash -lc 'claude; exec bash'` as that command, so the interactive experience
# is unchanged — this just brings Docker up first.
set -u

log() { printf '[entrypoint] %s\n' "$*" >&2; }

# XDG_RUNTIME_DIR is baked via ENV; create it ourselves — there is no
# pam_systemd in a container to make /run/user/<uid> for us.
: "${XDG_RUNTIME_DIR:=/run/user/$(id -u)}"
mkdir -p "$XDG_RUNTIME_DIR" 2>/dev/null || true
chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null || true

DOCKER_LOG="$HOME/.local/share/docker-rootless.log"
mkdir -p "$(dirname "$DOCKER_LOG")"

if [ ! -e /dev/fuse ]; then
    # run.sh only passes --device /dev/fuse when the host has it, so a missing
    # /dev/fuse means rootless Docker cannot work here. Skip it entirely rather
    # than start a daemon that will never come up (that stall was the original
    # hang). uv/Python and the rest of the toolchain are unaffected.
    log "rootless Docker unavailable on this host (no /dev/fuse); skipping."
    log "uv/Python and the rest of the toolchain are unaffected."
elif ! command -v dockerd-rootless.sh >/dev/null 2>&1; then
    log "WARNING: dockerd-rootless.sh not found; Docker will be unavailable."
else
    log "starting rootless dockerd (log: $DOCKER_LOG)"
    # fuse-overlayfs keeps storage working without host overlay privileges.
    dockerd-rootless.sh --storage-driver fuse-overlayfs >"$DOCKER_LOG" 2>&1 &

    tries=0
    # Each probe is bounded by `timeout` so a wedged `docker info` can never
    # block the shell (an unbounded probe was the original hang). Give up after
    # ~20 tries and fall through to the shell regardless.
    until timeout 5 docker info >/dev/null 2>&1; do
        tries=$((tries + 1))
        if [ "$tries" -ge 20 ]; then
            log "WARNING: rootless dockerd did not become ready in time."
            log "         Docker commands may fail — see $DOCKER_LOG."
            log "         (Common cause: the host disallows unprivileged user"
            log "          namespaces. See the README 'Docker inside the"
            log "          sandbox' section for fallbacks.)"
            break
        fi
        sleep 1
    done
    [ "$tries" -lt 20 ] && log "rootless dockerd is up."
fi

# Non-blocking health summary (never aborts the shell).
if [ -x /usr/local/bin/smoke-test.sh ]; then
    /usr/local/bin/smoke-test.sh --warn || true
fi

exec "$@"
