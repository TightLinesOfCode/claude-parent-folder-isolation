#!/usr/bin/env bash
# Shared identity derivation for build.sh and run.sh. SOURCED, never executed.
#
# Both scripts must agree exactly on the image name, or run.sh goes looking for
# something build.sh never created. Keeping the derivation here — in one file
# both scripts source — is what stops them drifting apart.
#
# Everything is derived from the PARENT folder of this repo (the project), so a
# checkout cloned into a different project automatically gets its own image,
# container, and nested-Docker cache with no configuration.

# Resolve against THIS file's location, not $0: when sourced, $0 is the calling
# script, which may have been invoked from anywhere.
COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$COMMON_DIR"
PARENT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PARENT_NAME="$(basename "$PARENT_DIR")"

# SLUG — folder name sanitized to a valid Docker name ([a-z0-9-]); folder names
#        may carry spaces, capitals, or a leading dot, all of which Docker
#        rejects in image and container names.
SLUG="$(printf '%s' "$PARENT_NAME" | tr '[:upper:]' '[:lower:]' \
    | tr -c 'a-z0-9' '-' | sed 's/-\+/-/g; s/^-//; s/-$//')"
[ -z "$SLUG" ] && SLUG="project"

# HASH — first 8 chars of a hash of the ABSOLUTE path, so two projects sharing a
#        folder name at different paths stay distinct, while the same path always
#        maps to the same names (so its caches persist). These scripts run on the
#        host, which may be Linux (sha256sum) or macOS (shasum); cksum is the
#        last-resort fallback.
HASH="$(printf '%s' "$PARENT_DIR" | { sha256sum 2>/dev/null || shasum -a 256 2>/dev/null || cksum; } | cut -c1-8)"

# The image is named for the project alone — no hash — so `docker images` reads
# as a legible list of what you have been working on. Same-basename projects at
# different paths therefore COLLIDE on this name; that collision is caught by the
# project label below rather than avoided by an unreadable suffix.
IMAGE_NAME="claude-sandbox-${SLUG}"

# Container and dind volume DO carry the hash: Docker forbids two running
# containers sharing a name, so collisions there break immediately and must be
# prevented structurally rather than detected.
SANDBOX_NAME="claude-sandbox-${SLUG}-${HASH}"
DIND_VOLUME="claude-docker-data-${SLUG}-${HASH}"

# Every image built by build.sh is stamped with the absolute path of the project
# it was built for. That is what makes an image's owner knowable after the fact,
# so build.sh never deletes a same-named image belonging to a different project
# and run.sh never launches one.
PROJECT_LABEL="com.claude-sandbox.project"

# Absolute project path recorded in <image>, or empty if the image is missing or
# carries no such label (e.g. built before this labelling existed).
image_project_path() {
    local ref="$1" owner
    owner="$(docker image inspect --format "{{index .Config.Labels \"${PROJECT_LABEL}\"}}" "$ref" 2>/dev/null)" || return 1
    # Docker prints "<no value>" for a missing key under this format.
    [ "$owner" = "<no value>" ] && owner=""
    printf '%s' "$owner"
}

# Tags currently present locally for this project's image name, newest first.
# Tags are ISO dates, so a plain reverse sort is chronological.
project_image_tags() {
    docker images --format '{{.Tag}}' "$IMAGE_NAME" 2>/dev/null \
        | grep -v '^<none>$' | sort -ru
}
