# CLAUDE.md — operating brief for this container

This repo (`isolated-claude-container`) is **only the build for a sandboxed Ubuntu
container** in which Claude Code is meant to run. It is not an application. See
`README.md` for full build/run/containment details; this file is the short version
of what matters while working *inside* the sandbox.

## What you're looking at

- The running sandbox bind-mounts the repo's **parent folder** and lands you in
  `/<parent-name>` (that folder is your working directory, e.g. `/astronomy-filter`).
- This repo lives one level down at `/<parent-name>/isolated-claude-container`.

## Session state is NOT in this repo — never commit it

- Claude Code state (login, settings, `.claude.json`, memory, conversation history)
  and bash history live in `<parent>/.claude-container/` — `run.sh` points
  `CLAUDE_CONFIG_DIR` and `HISTFILE` there.
- That folder holds credentials and full transcripts. Treat it as a secret; it is
  auto-`.gitignore`d (`*`) and must never be added to any git repo.

## Editing the scripts takes effect only on the host

- `run.sh`, `entrypoint.sh`, `build.sh`, `common.sh`, and `smoke-test.sh` are mounted
  live, so you can edit them from inside the container — but changes are **inert until
  the user reruns them from the host** (`./build.sh` to rebuild the image, `./run.sh`
  to relaunch). Nothing you change here affects the current running session.

## Verifying the sandbox

- `./smoke-test.sh` — strict pass/fail (non-zero exit on any failure).
- `./smoke-test.sh --warn` — report only; this runs automatically at startup.

## Known-outstanding

- Rootless **Docker-in-Docker** has only been fully exercised on hosts that expose
  `/dev/fuse`. On hosts without it, DinD is gracefully disabled and the live
  daemon checks are skipped. If verifying on a `/dev/fuse` host, `./smoke-test.sh`
  (strict) is the one-shot signal.
