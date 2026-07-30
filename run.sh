#!/usr/bin/env bash
# Start the sandbox. The ONLY host path mounted is this script's parent
# directory, which appears in the container under its own name
# (e.g. /<parent-name>). All Claude Code state (login, settings, memory,
# conversations) plus bash history lives in <parent>/.claude-container, so
# the whole folder is portable: move it, delete/rebuild the container, and
# everything is picked up again. Add extra mounts to the MOUNTS array below.
set -euo pipefail

# Guard: run.sh is the HOST launcher — it does `docker run` to start the
# sandbox. If it's executed from *inside* the already-running sandbox it just
# tries to nest a second container, which fails confusingly (no reachable
# docker daemon; DinD is off unless the host exposes /dev/fuse). Detect that
# case and point the user at the host instead of letting `docker run` error out.
# /.dockerenv exists in every Docker container, so it reliably marks "inside".
if [ -f /.dockerenv ]; then
    cat >&2 <<'EOF'
error: run.sh is being executed INSIDE the sandbox container.

  This script is the host-side launcher — its only job is to `docker run` and
  start the sandbox. You're already inside the container it creates, so there
  is nothing to launch from here.

  Run ./run.sh on your real host (the machine where you use `docker`), not from
  a shell inside the sandbox.
EOF
    exit 1
fi

# Image name, container name, dind volume, and the project label all come from
# common.sh so build.sh and this script cannot disagree about what to look for.
. "$(dirname "$0")/common.sh"
STATE_DIR="/${PARENT_NAME}/.claude-container"

# Which image to launch. build.sh keeps exactly one image per project, so there
# is normally nothing to choose: discover this project's tag and use it. A tag
# may still be passed explicitly to run an older image you kept by hand.
if [ "$#" -gt 1 ]; then
    echo "error: expected at most one argument (an image tag), got $#." >&2
    echo "       usage: ./run.sh [tag]" >&2
    exit 1
fi

if [ "$#" -eq 1 ]; then
    IMAGE_TAG="$1"
else
    TAGS="$(project_image_tags)"
    COUNT="$(printf '%s' "$TAGS" | grep -c . || true)"
    if [ "$COUNT" -eq 0 ]; then
        cat >&2 <<EOF
error: no image built for this project yet.

  Expected an image named ${IMAGE_NAME} (derived from the project folder
  ${PARENT_DIR}). Build one:

      ./build.sh

  It takes no arguments — the tag is today's date.
EOF
        exit 1
    fi
    # More than one means a prune was skipped (image in use at the time) or a tag
    # was made by hand. Newest wins, but say so rather than choosing silently.
    IMAGE_TAG="$(printf '%s\n' "$TAGS" | head -n1)"
    if [ "$COUNT" -gt 1 ]; then
        echo "note: ${COUNT} images exist for this project; using the newest (${IMAGE_TAG})." >&2
        echo "      others: $(printf '%s\n' "$TAGS" | tail -n +2 | tr '\n' ' ')" >&2
    fi
fi
IMAGE="${IMAGE_NAME}:${IMAGE_TAG}"

# The image can vanish (docker rmi, pruned cache, checkout copied to another
# machine). Catch it here rather than letting `docker run` try to pull a
# nonexistent public image and fail with a confusing registry error.
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "error: image ${IMAGE} is not present locally." >&2
    echo "       Build it with: ./build.sh" >&2
    exit 1
fi

# Ownership guard. Image names carry no path hash, so two projects whose folders
# share a basename resolve to the same name. build.sh refuses to overwrite
# another project's image; this is the matching check at launch, so you never
# silently run a toolchain built for a different project.
IMAGE_OWNER="$(image_project_path "$IMAGE")"
if [ -n "$IMAGE_OWNER" ] && [ "$IMAGE_OWNER" != "$PARENT_DIR" ]; then
    cat >&2 <<EOF
error: ${IMAGE} was built for a different project.

  image belongs to: ${IMAGE_OWNER}
  this project is:  ${PARENT_DIR}

  Both folders are named '${PARENT_NAME}', so they derive the same image name.
  Rename one of them and rebuild with ./build.sh
EOF
    exit 1
fi

# Refuse to launch a second sandbox for the SAME project: two sessions sharing
# one .claude-container state dir would race and corrupt it. (Different projects
# get different names above and run concurrently just fine.)
if docker ps -q -f "name=^${SANDBOX_NAME}$" | grep -q .; then
    echo "error: a sandbox for this project is already running (${SANDBOX_NAME})." >&2
    echo "       Attach from another terminal with: docker exec -it ${SANDBOX_NAME} bash" >&2
    exit 1
fi

# Pre-create the state dir on the host so it's owned by you and bash can
# write history into it on first exit.
mkdir -p "${PARENT_DIR}/.claude-container"

# Self-protect the state dir: it holds login credentials and full conversation
# history, and it lives in the PROJECT root — a different git repo than this one,
# whose .gitignore can't cover it. Drop a `.gitignore` of `*` so the folder
# ignores its own contents regardless of the surrounding repo, closing the
# accidental-commit footgun. Created only if absent, so user edits are kept.
if [ ! -e "${PARENT_DIR}/.claude-container/.gitignore" ]; then
    printf '*\n' > "${PARENT_DIR}/.claude-container/.gitignore"
fi

MOUNTS=(
    # The one host bind mount: parent folder -> /<its-name>
    -v "${PARENT_DIR}:/${PARENT_NAME}"

    # Add additional mounts here, one per line, e.g.:
    # -v /home/johnalmon/somedir:/somedir
    # -v /home/johnalmon/refdata:/refdata:ro     # :ro = read-only
)

# Rootless Docker-in-Docker flags (see README "Docker inside the sandbox"):
#   * no-new-privileges is intentionally REMOVED — rootless setup relies on the
#     setuid newuidmap/newgidmap helpers, which no-new-privileges would break.
#   * seccomp=unconfined lets the nested *unprivileged* daemon create user
#     namespaces. --device /dev/fuse (needed for fuse-overlayfs storage) is
#     added ONLY when the host actually exposes it; on hosts without it (e.g.
#     Docker Desktop) the flag would abort `docker run`, so we skip it and the
#     entrypoint disables nested Docker gracefully instead of hanging.
#   * --privileged is deliberately NOT used: the host filesystem stays contained
#     (only the parent-folder bind mount above is ever visible).
# The nested Docker data dir is a named volume so built/pulled images survive
# --rm. It is Docker-managed storage, not a host bind mount, so it does not
# widen the sandbox's view of the host.
DIND_OPTS=( --security-opt seccomp=unconfined )
if [ -e /dev/fuse ]; then
    DIND_OPTS+=( --device /dev/fuse )
else
    echo "note: host has no /dev/fuse — nested Docker will be disabled in the sandbox." >&2
fi

exec docker run -it --rm \
    --init \
    --name "$SANDBOX_NAME" \
    --hostname "$SANDBOX_NAME" \
    "${DIND_OPTS[@]}" \
    -e CLAUDE_CONFIG_DIR="${STATE_DIR}" \
    -e GH_CONFIG_DIR="${STATE_DIR}/gh" \
    -e HISTFILE="${STATE_DIR}/.bash_history" \
    -e DISABLE_AUTOUPDATER=1 \
    -v "${DIND_VOLUME}:/home/claude/.local/share/docker" \
    "${MOUNTS[@]}" \
    -w "/${PARENT_NAME}" \
    "$IMAGE" \
    bash -lc 'claude; exec bash'
