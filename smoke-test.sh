#!/usr/bin/env bash
# Smoke test for the Claude Code sandbox toolchain.
#
#   ./smoke-test.sh          strict: exit non-zero if anything fails
#   ./smoke-test.sh --warn   report only: always exit 0 (used at startup)
#
# Build-time (Dockerfile) covers tool *presence*. This covers the live checks
# that need a running system: the rootless Docker daemon, an actual
# `docker run`, and executing Python via uv.
set -u

MODE="strict"
[ "${1:-}" = "--warn" ] && MODE="warn"

pass=0
fail=0

check() {
    # check "label" cmd [args...]
    local label="$1"; shift
    if "$@" >/dev/null 2>&1; then
        printf '  \033[32mPASS\033[0m  %s\n' "$label"
        pass=$((pass + 1))
    else
        printf '  \033[31mFAIL\033[0m  %s\n' "$label"
        fail=$((fail + 1))
    fi
}

echo "== toolchain presence =="
check "uv"             uv --version
check "python"         python --version
check "node"           node --version
check "npm"            npm --version
check "docker client"  docker --version
check "docker buildx"  docker buildx version
check "docker compose" docker compose version
check "git"            git --version
check "gh"             gh --version
check "ripgrep (rg)"   rg --version
check "jq"             jq --version
check "claude"         claude --version

echo "== live checks =="
check "docker daemon reachable" timeout 5 docker info
check "docker run hello-world"  timeout 30 docker run --rm hello-world
check "uv + python execution"   uv run --no-project python -c "import sys; print(sys.version)"

echo
echo "Summary: ${pass} passed, ${fail} failed."

if [ "$fail" -gt 0 ] && [ "$MODE" = "strict" ]; then
    exit 1
fi
exit 0
