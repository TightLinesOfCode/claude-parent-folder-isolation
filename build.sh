#!/usr/bin/env bash
# Build the sandbox image for THIS project. --pull grabs the newest ubuntu:latest
# each time.
#
# Usage: ./build.sh
#
# There is no version argument. The image is named for the parent folder (the
# project) and tagged with today's date:
#
#     claude-sandbox-<slug>:YYYY-MM-DD
#
# so `docker images 'claude-sandbox-*'` reads as one row per project showing when
# you last built it. Only the newest build is kept: after a successful build, this
# project's older tags are removed, so a project always has exactly one image.
set -euo pipefail

cd "$(dirname "$0")"
. ./common.sh

TAG_FILE_LEGACY=".image-tag"
TAG="$(date +%Y-%m-%d)"
IMAGE="${IMAGE_NAME}:${TAG}"

if [ "$#" -gt 0 ]; then
    cat >&2 <<EOF
error: build.sh takes no arguments (got: $*).

  The image name comes from the project folder and the tag is today's date, so
  there is nothing to name:

      ./build.sh        ->  ${IMAGE}

  Only the newest build is kept — building again tomorrow replaces today's.
EOF
    exit 1
fi

# Collision guard, BEFORE building so it fails in a second rather than after a
# multi-minute build. Two projects whose folders share a basename map to the same
# IMAGE_NAME; without this check, building in one would delete the other's image
# during the prune below. The label records which project each image belongs to.
for existing in $(project_image_tags); do
    owner="$(image_project_path "${IMAGE_NAME}:${existing}")" || continue
    if [ -n "$owner" ] && [ "$owner" != "$PARENT_DIR" ]; then
        cat >&2 <<EOF
error: the image name ${IMAGE_NAME} is already used by a different project.

  ${IMAGE_NAME}:${existing} was built for:
      ${owner}
  but this project is:
      ${PARENT_DIR}

  Both folders are named '${PARENT_NAME}', so they derive the same image name.
  Building here would delete that project's image, so this build stopped instead.

  Fix by renaming one of the two project folders, then rebuild. (The running
  container names are already distinct — only the image name collides.)
EOF
        exit 1
    fi
done

# Optional overrides from a local .env (e.g. PYTHON_VERSION). See .env.example.
if [ -f .env ]; then
    set -a; . ./.env; set +a
fi

docker build \
    --pull \
    --build-arg UID="$(id -u)" \
    --build-arg GID="$(id -g)" \
    --build-arg PYTHON_VERSION="${PYTHON_VERSION:-3.12}" \
    --build-arg PROJECT_PATH="$PARENT_DIR" \
    -t "$IMAGE" \
    .

# Keep only the newest build. Runs after a successful build so a failed one never
# removes the working image you still have. Removal is best-effort: a running
# sandbox pins its image and `docker rmi` will refuse — that is fine, the stale
# tag simply survives until the sandbox exits.
for old in $(project_image_tags); do
    [ "$old" = "$TAG" ] && continue
    owner="$(image_project_path "${IMAGE_NAME}:${old}")" || continue
    if [ -z "$owner" ]; then
        # No label: provenance unknown (predates labelling, or built by hand).
        # Never delete what we cannot prove is ours.
        echo "note: leaving ${IMAGE_NAME}:${old} in place — it carries no project label." >&2
        continue
    fi
    if [ "$owner" = "$PARENT_DIR" ]; then
        docker rmi "${IMAGE_NAME}:${old}" >/dev/null 2>&1 \
            && echo "removed previous build ${IMAGE_NAME}:${old}" \
            || echo "note: could not remove ${IMAGE_NAME}:${old} (in use?) — left in place." >&2
    fi
done

# .image-tag is obsolete: run.sh now discovers this project's image directly.
# Clean it up so a stale file can't mislead anyone reading the checkout.
[ -f "$TAG_FILE_LEGACY" ] && rm -f "$TAG_FILE_LEGACY"

echo
echo "Built ${IMAGE} — start it with ./run.sh"
