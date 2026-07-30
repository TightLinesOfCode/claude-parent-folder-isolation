#!/usr/bin/env bash
# DANGEROUS: tear down EVERYTHING this project's sandbox created and leave no trace.
#
#   ./dangerous-purge.sh          prints exactly what it will remove, asks for confirmation
#   ./dangerous-purge.sh -y       skip the prompt (for scripts) — same as --yes
#   ./dangerous-purge.sh --global wipe EVERY project's sandbox artifacts on this host
#
# Removes, for THIS project only (all names derived from common.sh, so this can
# never disagree with build.sh/run.sh about what belongs to this project):
#   1. the running/stopped container   claude-sandbox-<slug>-<hash>
#   2. this project's image tags        claude-sandbox-<slug>:<date> (label-owned only)
#   3. this project's dangling layers   (orphaned <none> images, label-scoped)
#   4. the nested-Docker volume         claude-docker-data-<slug>-<hash>
#   5. the state dir                    <parent>/.claude-container  (login, memory,
#      FULL conversation history — irreversible; this is the "dangerous" part)
#
# It never touches another project's image, an unlabeled image, or any dangling
# layer that doesn't carry this project's label. To rebuild afterwards: ./build.sh
#
# --global widens the sweep to EVERY project this repo built on this host: all
# claude-sandbox-* images/containers and all claude-docker-data-* volumes (which is
# where nested-Docker/DinD images live — they never appear in host `docker images`).
# It still only removes THIS project's state dir (other projects' .claude-container
# dirs live at arbitrary paths and can't be found from the host), never touches a
# non-sandbox image, and always prompts — `purge everything`, even under -y.
set -euo pipefail

# This is the HOST-side teardown — it talks to the host Docker daemon. Inside the
# sandbox there is no host daemon to talk to (and DinD, if any, is a different
# world), so running it there would do nothing useful or hit confusing errors.
# /.dockerenv exists in every Docker container, so it reliably marks "inside".
if [ -f /.dockerenv ]; then
    cat >&2 <<'EOF'
error: dangerous-purge.sh is being executed INSIDE the sandbox container.

  This script is the host-side teardown — it removes the container, image, volume,
  and state dir using the HOST's docker. You're inside the sandbox it would delete;
  there is no host daemon reachable from here.

  Run ./dangerous-purge.sh on your real host (the machine where you use `docker`).
EOF
    exit 1
fi

# Image name, container name, dind volume, the project label, and the tag/owner
# helpers all come from common.sh so this script cannot disagree with build.sh
# and run.sh about what to look for.
cd "$(dirname "$0")"
. ./common.sh
STATE_DIR="${PARENT_DIR}/.claude-container"

# --- args --------------------------------------------------------------------
# Two independent flags that may appear together in any order, so a loop rather
# than a single-arg case. --global widens the scope; -y skips the (per-project)
# prompt but is deliberately ignored by --global's stronger confirmation.
ASSUME_YES=0
GLOBAL=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        -y|--yes)    ASSUME_YES=1 ;;
        -g|--global) GLOBAL=1 ;;
        *)
            echo "error: unknown argument '${1}'." >&2
            echo "       usage: ./dangerous-purge.sh [-y|--yes] [--global]" >&2
            exit 1
            ;;
    esac
    shift
done

# --- global sweep ------------------------------------------------------------
# Every artifact this repo created on the host, across ALL projects — not just the
# one you're standing in. Matched by the same naming scheme build.sh/run.sh use:
# images by the project label OR the claude-sandbox- name prefix, containers by
# that prefix, volumes by the claude-docker-data- prefix. A non-sandbox image is
# never in scope. Indexed arrays and `sort -u` only (no `declare -A`), so this
# still runs on the macOS system bash (3.2) that common.sh already accommodates.
if [ "$GLOBAL" -eq 1 ]; then
    # Images: union of label-owned and name-prefixed refs, deduped. The label is
    # the reliable signal (the Dockerfile stamps it on every build); the prefix
    # catches anything a missing label would otherwise hide. Drop dangling
    # <none>:<none> — those are swept by the label-scoped prune below.
    IMAGE_REFS=()
    while IFS= read -r ref; do
        [ -z "$ref" ] && continue
        [ "$ref" = "<none>:<none>" ] && continue
        IMAGE_REFS+=("$ref")
    done < <(
        { docker images --filter "label=${PROJECT_LABEL}" \
              --format '{{.Repository}}:{{.Tag}}' 2>/dev/null
          docker images --filter "reference=claude-sandbox-*" \
              --format '{{.Repository}}:{{.Tag}}' 2>/dev/null
        } | sort -u
    )

    # Containers (running or stopped) whose name starts with the sandbox prefix.
    CONTAINERS=()
    while IFS= read -r name; do
        [ -n "$name" ] && CONTAINERS+=("$name")
    done < <(docker ps -a --filter "name=^claude-sandbox-" \
                 --format '{{.Names}}' 2>/dev/null || true)

    # Nested-Docker/DinD volumes for every project. Removing these is what wipes
    # the nested images — they never appear in the host's `docker images`.
    VOLUMES=()
    while IFS= read -r vol; do
        [ -n "$vol" ] && VOLUMES+=("$vol")
    done < <(docker volume ls -q -f "name=^claude-docker-data-" 2>/dev/null || true)

    # State dir: only THIS project's is reachable — other projects' .claude-container
    # dirs live at arbitrary parent paths the host can't enumerate.
    STATE_PRESENT=0
    [ -d "$STATE_DIR" ] && STATE_PRESENT=1

    if [ "${#IMAGE_REFS[@]}" -eq 0 ] && [ "${#CONTAINERS[@]}" -eq 0 ] \
        && [ "${#VOLUMES[@]}" -eq 0 ] && [ "$STATE_PRESENT" -eq 0 ]; then
        echo "Nothing to purge host-wide."
        exit 0
    fi

    echo "About to PERMANENTLY remove EVERY project's sandbox artifacts on this host:"
    echo
    for name in "${CONTAINERS[@]}"; do
        echo "  container  ${name}"
    done
    for ref in "${IMAGE_REFS[@]}"; do
        echo "  image      ${ref}"
    done
    echo "  dangling   claude-sandbox orphaned <none> layers (label-scoped, all projects)"
    for vol in "${VOLUMES[@]}"; do
        echo "  volume     ${vol}  (nested-Docker/DinD images live here)"
    done
    if [ "$STATE_PRESENT" -eq 1 ]; then
        echo "  state dir  ${STATE_DIR}"
        echo "             ^ THIS project's login credentials, memory, and FULL"
        echo "               conversation history. This CANNOT be recovered."
        echo "             (other projects' state dirs can't be found from the host)"
    fi
    echo

    # Stronger confirmation than the per-project path, and -y does NOT skip it:
    # this wipes sandboxes belonging to projects other than the current one.
    printf "Type 'purge everything' to proceed: "
    read -r reply
    if [ "$reply" != "purge everything" ]; then
        echo "Aborted — nothing was removed."
        exit 1
    fi

    # --- execute (best-effort; a missing/pinned item never aborts the rest) ---
    # A running container pins BOTH its image and its dind volume, so containers
    # go first, exactly as the per-project path does.
    echo
    for name in "${CONTAINERS[@]}"; do
        if docker rm -f "$name" >/dev/null 2>&1; then
            echo "  removed container ${name}"
        else
            echo "  note: could not remove container ${name} (already gone?)" >&2
        fi
    done

    for ref in "${IMAGE_REFS[@]}"; do
        if docker rmi "$ref" >/dev/null 2>&1; then
            echo "  removed image ${ref}"
        else
            echo "  note: could not remove image ${ref} (in use / already gone?)" >&2
        fi
    done

    # Every project's orphaned <none> layers. Label-scoped but value-agnostic, so
    # it sweeps all projects' dangling sandbox layers yet never a non-sandbox image.
    PRUNED="$(docker image prune -f --filter "label=${PROJECT_LABEL}" 2>/dev/null || true)"
    RECLAIMED="$(printf '%s' "$PRUNED" | grep -i 'reclaimed' || true)"
    if [ -n "$RECLAIMED" ]; then
        echo "  pruned dangling layers — ${RECLAIMED#*Total }"
    else
        echo "  no dangling layers to prune"
    fi

    for vol in "${VOLUMES[@]}"; do
        if docker volume rm "$vol" >/dev/null 2>&1; then
            echo "  removed volume ${vol}"
        else
            echo "  note: could not remove volume ${vol} (in use / already gone?)" >&2
        fi
    done

    if [ "$STATE_PRESENT" -eq 1 ]; then
        if rm -rf "$STATE_DIR"; then
            echo "  removed state dir ${STATE_DIR}"
        else
            echo "  note: could not remove ${STATE_DIR}" >&2
        fi
    fi

    echo
    echo "Global purge complete. Rebuild any project with ./build.sh from its folder."
    exit 0
fi

# --- discover what actually exists -------------------------------------------
# Container: -a so a stopped (not just running) container is found too.
CONTAINER_ID="$(docker ps -aq -f "name=^${SANDBOX_NAME}$" 2>/dev/null || true)"

# Image tags for this project, split by ownership. An image name carries no path
# hash, so a same-basename project at another path shares IMAGE_NAME; the label
# is the only safe way to tell them apart (same rule build.sh uses).
OWNED_TAGS=()
SKIPPED_TAGS=()   # "<tag> (reason)" for the summary
while IFS= read -r tag; do
    [ -z "$tag" ] && continue
    owner="$(image_project_path "${IMAGE_NAME}:${tag}")" || owner=""
    if [ "$owner" = "$PARENT_DIR" ]; then
        OWNED_TAGS+=("$tag")
    elif [ -z "$owner" ]; then
        SKIPPED_TAGS+=("${tag} (no project label — provenance unknown)")
    else
        SKIPPED_TAGS+=("${tag} (belongs to ${owner})")
    fi
done < <(project_image_tags)

# Volume and state dir.
VOLUME_ID="$(docker volume ls -q -f "name=^${DIND_VOLUME}$" 2>/dev/null || true)"
STATE_PRESENT=0
[ -d "$STATE_DIR" ] && STATE_PRESENT=1

# Anything to do at all?
if [ -z "$CONTAINER_ID" ] && [ "${#OWNED_TAGS[@]}" -eq 0 ] \
    && [ -z "$VOLUME_ID" ] && [ "$STATE_PRESENT" -eq 0 ]; then
    echo "Nothing to purge for this project (${PARENT_DIR})."
    if [ "${#SKIPPED_TAGS[@]}" -gt 0 ]; then
        echo "Left in place (not this project's to delete):"
        for s in "${SKIPPED_TAGS[@]}"; do echo "  - ${IMAGE_NAME}:${s}"; done
    fi
    exit 0
fi

# --- show the plan -----------------------------------------------------------
echo "About to PERMANENTLY remove the following for project:"
echo "  ${PARENT_DIR}"
echo
if [ -n "$CONTAINER_ID" ]; then
    echo "  container  ${SANDBOX_NAME}"
fi
for tag in "${OWNED_TAGS[@]}"; do
    echo "  image      ${IMAGE_NAME}:${tag}"
done
echo "  dangling   ${IMAGE_NAME} orphaned <none> layers (label-scoped to this project)"
if [ -n "$VOLUME_ID" ]; then
    echo "  volume     ${DIND_VOLUME}"
fi
if [ "$STATE_PRESENT" -eq 1 ]; then
    echo "  state dir  ${STATE_DIR}"
    echo "             ^ login credentials, memory, and FULL conversation history."
    echo "               This CANNOT be recovered."
fi
if [ "${#SKIPPED_TAGS[@]}" -gt 0 ]; then
    echo
    echo "  Leaving in place (not this project's to delete):"
    for s in "${SKIPPED_TAGS[@]}"; do echo "    - ${IMAGE_NAME}:${s}"; done
fi
echo

# --- confirm -----------------------------------------------------------------
if [ "$ASSUME_YES" -ne 1 ]; then
    printf "Type 'yes' to proceed: "
    read -r reply
    if [ "$reply" != "yes" ]; then
        echo "Aborted — nothing was removed."
        exit 1
    fi
fi

# --- execute (best-effort; a missing/pinned item never aborts the rest) ------
# Order matters: a running container pins BOTH its image and the dind volume, so
# it must go first.
echo

if [ -n "$CONTAINER_ID" ]; then
    if docker rm -f "$SANDBOX_NAME" >/dev/null 2>&1; then
        echo "  removed container ${SANDBOX_NAME}"
    else
        echo "  note: could not remove container ${SANDBOX_NAME} (already gone?)" >&2
    fi
fi

for tag in "${OWNED_TAGS[@]}"; do
    if docker rmi "${IMAGE_NAME}:${tag}" >/dev/null 2>&1; then
        echo "  removed image ${IMAGE_NAME}:${tag}"
    else
        echo "  note: could not remove image ${IMAGE_NAME}:${tag} (in use / already gone?)" >&2
    fi
done

# Sweep this project's orphaned <none> layers (left by earlier same-day rebuilds).
# Label-scoped: NEVER a bare `docker image prune`, which would hit every project's
# dangling images on the host. The label lives in the image config, so it persists
# on dangling images — which is what makes this both effective and safe.
PRUNED="$(docker image prune -f \
    --filter "label=${PROJECT_LABEL}=${PARENT_DIR}" 2>/dev/null || true)"
RECLAIMED="$(printf '%s' "$PRUNED" | grep -i 'reclaimed' || true)"
if [ -n "$RECLAIMED" ]; then
    echo "  pruned dangling layers — ${RECLAIMED#*Total }"
else
    echo "  no dangling layers to prune for this project"
fi

if [ -n "$VOLUME_ID" ]; then
    if docker volume rm "$DIND_VOLUME" >/dev/null 2>&1; then
        echo "  removed volume ${DIND_VOLUME}"
    else
        echo "  note: could not remove volume ${DIND_VOLUME} (in use / already gone?)" >&2
    fi
fi

if [ "$STATE_PRESENT" -eq 1 ]; then
    if rm -rf "$STATE_DIR"; then
        echo "  removed state dir ${STATE_DIR}"
    else
        echo "  note: could not remove ${STATE_DIR}" >&2
    fi
fi

echo
echo "Purge complete. Rebuild with ./build.sh when you want the sandbox back."
