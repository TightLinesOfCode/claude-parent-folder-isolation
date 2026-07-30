# isolated-claude-container — sandboxed Ubuntu for Claude Code

An Ubuntu Server (latest LTS) container whose **only** view of the host
filesystem is the parent folder of this repo. Run Claude Code
inside it and nothing it does can touch the host outside that folder.

## Quick start

```bash
cd isolated-claude-container
./build.sh   # build this project's image (pulls newest ubuntu:latest)
./run.sh     # drop into a bash shell inside the sandbox
```

Neither script takes arguments. The image is named for the **project** — the
parent folder of this repo — and tagged with the build date:

```
claude-sandbox-<slug>:YYYY-MM-DD
```

So if you clone this repo into several projects on one host, each builds its own
image and `docker images 'claude-sandbox-*'` reads as one row per project showing
when you last built it:

```
REPOSITORY                       TAG          SIZE
claude-sandbox-myproject         2026-07-25   1.2GB
claude-sandbox-clientwork-api    2026-07-22   1.2GB
```

**Only the newest build is kept.** After a successful build, this project's older
tags are deleted, so a project always has exactly one image and `run.sh` never has
to ask which to use. That also means previous builds are *gone* — if you need to
go back, you rebuild (and because `--pull` tracks `ubuntu:latest`, the result may
not be byte-identical). `run.sh` accepts an optional tag (`./run.sh 2026-07-22`)
for the odd case where you kept an older image by hand.

Because the image name has no path hash in it, two project folders sharing a
*basename* at different paths derive the same image name. Each image is stamped
with a `com.claude-sandbox.project` label recording the absolute path it was
built for; `build.sh` refuses to overwrite an image belonging to a different
project, and `run.sh` refuses to launch one. Rename one of the folders to
resolve it.

Inside the container:

```bash
claude         # first run will ask you to log in; login persists (see below)
```

The parent folder appears in the container under its own name — e.g. a
folder `myproject` mounts at `/myproject`, and that is the working directory you
land in. Files you (or Claude) create there are owned by your host user —
the image is built with your UID/GID.

## Portable state: `.claude-container/`

All Claude Code state — login credentials, settings, `.claude.json`,
memory, and conversation history — plus the container's bash history lives
in `<parent>/.claude-container/` (`run.sh` points `CLAUDE_CONFIG_DIR` and
`HISTFILE` there). That makes the parent folder fully self-contained:

- **Move it** anywhere (keep the same folder name) and rerun `./run.sh` —
  conversations, memory, and login come along.
- **Delete and rebuild** the container/image freely — nothing of value is
  stored in Docker.

Two warnings:

- `.claude-container/` holds credentials and full conversation history — never
  share it. `run.sh` drops a `.gitignore` (`*`) inside it so your project's git
  repo won't accidentally commit it, but treat the folder itself as a secret.
- **Renaming** the parent folder changes the in-container path
  (`/myproject` → `/NewName`), which is the key conversations and memory
  are filed under — old conversations would stop attaching. Moving without
  renaming is fully safe.

## Running multiple projects at once

Each *running* sandbox is named for its project: `run.sh` derives
`claude-sandbox-<slug>-<hash>` from the parent folder's name (`<slug>`) plus a
short hash of its absolute path (`<hash>`). The hash is present here — unlike in
the image name — because Docker forbids two running containers sharing a name, so
a collision has to be prevented outright rather than merely detected. So:

- **Different projects run concurrently** — launch `./run.sh` from any number of
  project folders; each gets its own container and its own nested-Docker image
  cache (`claude-docker-data-<slug>-<hash>`), with no name or storage collision.
- **The same project can't be launched twice** — a second `./run.sh` on a project
  whose sandbox is already running stops with a clear message (two sessions
  sharing one `.claude-container/` would corrupt it). Attach to the running one
  instead: `docker exec -it claude-sandbox-<slug>-<hash> bash`.
- **Disk tradeoff:** because each project has its own dind volume, base images
  (`alpine`, etc.) are cached per project rather than shared — isolation over
  deduplication. Reclaim space by removing a project's volume when it's stopped
  (see "Docker inside the sandbox").

The hash keys on the absolute path, so two projects that happen to share a folder
name stay distinct, and the same folder always maps back to the same container
and cache across restarts.

## Adding folders / mounts

Edit the `MOUNTS` array in `run.sh` — it is the single place mounts are
defined. One `-v` line per mount:

```bash
MOUNTS=(
    -v "${PARENT_DIR}:/${PARENT_NAME}"

    # your additions:
    -v /home/johnalmon/market-data:/market-data
    -v /home/johnalmon/refdata:/refdata:ro        # :ro = container can read but not write
)
```

Restart the container (`exit`, then `./run.sh`) for changes to take effect.
Every `-v host:container` line is a deliberate hole in the sandbox — prefer
`:ro` unless Claude needs to write there.

## What persists, what doesn't

| Thing | Where | Survives exit? |
|---|---|---|
| `/myproject` (the parent folder) | Host bind mount | Yes — it's your real folder |
| Claude Code login, settings, memory, conversations; bash history | `<parent>/.claude-container/` (inside the bind mount) | Yes — travels with the folder |
| Everything else (`apt install`s, `/tmp`, the rest of `/home/claude`, etc.) | Container layer | No — `--rm` discards it on exit |

Force a fresh Claude login / wipe all state (leaves the container, image, and
nested-Docker volume in place — for a full teardown see the next section):

```bash
rm -rf ../.claude-container
```

## Tearing down a sandbox — `dangerous-purge.sh`

To remove a sandbox and everything it created, run from the **host** (the script
refuses to run inside the container — it needs the host's Docker daemon):

```bash
./dangerous-purge.sh        # this project only; prints a plan, asks to confirm
./dangerous-purge.sh -y     # skip the confirmation prompt (for scripts)
```

For **this project** it removes, in order: the running/stopped container, this
project's image tag(s), its dangling `<none>` layers, its nested-Docker volume,
and the `<parent>/.claude-container` state dir — the last of which is login
credentials, memory, and full conversation history, and is **irreversible**. It
is scoped by the same label and names `build.sh` and `run.sh` derive, so it never
touches another project's image, an unlabelled image, or a dangling layer that
isn't this project's. Rebuild afterwards with `./build.sh`.

### Wiping every project on the host — `--global`

```bash
./dangerous-purge.sh --global
```

Widens the sweep to **every** project this repo built on the host:

- all `claude-sandbox-*` images (matched by the `com.claude-sandbox.project`
  label *or* the name prefix) and their containers, and
- all `claude-docker-data-*` volumes — which is where nested-Docker/DinD images
  live, so removing them clears every project's nested image cache (those images
  never appear in the host's own `docker images`).

It **never** touches a non-sandbox image — this is *not* `docker system prune -a`.
It still removes only the **current** project's `.claude-container` (other
projects' state dirs live at paths the host can't enumerate). Because it wipes
sandboxes other than the one you're standing in, `--global` **always** prompts and
requires typing `purge everything` — `-y` does *not* skip it.

## Toolchain & smoke tests

The image bakes in `git`, `gh`, `ripgrep`, `jq`, the **Claude Code** CLI, **uv**
(with a uv-managed CPython, default 3.12 — override via `PYTHON_VERSION`; see
`.env` below), **Node.js 20** (with `npm`), and a rootless **Docker Engine**
(client + `buildx` + `compose`). `python`/`python3` on `PATH` point at the
uv-managed interpreter.

### Build-time config (`.env`)

Build-time overrides (currently just `PYTHON_VERSION`) live in a `.env` file **in
this repo folder**, next to `build.sh` and `.env.example` — *not* in the parent
project folder. Create it by copying the template:

```bash
cd isolated-claude-container
cp .env.example .env      # then edit PYTHON_VERSION, etc.
./build.sh                # build.sh sources ./.env and passes the values as build args
```

`build.sh` `cd`s into this folder before sourcing `.env`, so its location is fixed
regardless of where you invoke the script from. `.env` is git-ignored (only
`.env.example` is committed) and is read solely by `build.sh` at build time —
`run.sh` does not use it.

Two layers of smoke test guard the build:

- **Build time:** the `Dockerfile`'s final `RUN` asserts every tool is present,
  so a broken image fails the build instead of failing silently later.
- **Runtime:** `smoke-test.sh` runs the live checks the build can't (daemon up,
  `docker run hello-world`, executing Python via uv). It runs automatically at
  container startup in warn-only mode (it never blocks your shell). Run it
  yourself any time for a strict pass/fail:

  ```bash
  ./smoke-test.sh          # strict — non-zero exit on any failure
  ./smoke-test.sh --warn   # report only
  ```

## Docker inside the sandbox

Claude can build and run containers from inside the sandbox via a **rootless**
Docker daemon that starts automatically (`entrypoint.sh`). It runs as user
`claude`, needs no `--privileged`, and — crucially — has **no host bind mounts**,
so containers you test can only ever see the sandbox, never the real host.

```bash
docker run --rm hello-world
docker build -t demo . && docker run --rm demo
```

- **Needs `/dev/fuse` on the host.** Rootless storage uses `fuse-overlayfs`, so
  `run.sh` passes `--device /dev/fuse` **only when the host exposes it**. On a
  host without it (e.g. Docker Desktop), nested Docker is **disabled gracefully**:
  `entrypoint.sh` skips the daemon rather than hanging, and uv/Python and the rest
  of the toolchain are unaffected. `smoke-test.sh` will report the Docker live
  checks as failures there — expected on such a host.
- **Image persistence:** built/pulled images live in a **per-project** named
  volume, `claude-docker-data-<slug>-<hash>` (the same slug/hash `run.sh` derives
  for the container name — see "Running multiple projects at once"), so they
  survive `./run.sh`'s `--rm`. Find this project's volume with
  `docker volume ls | grep claude-docker-data` and wipe it with
  `docker volume rm <that-name>` (while the sandbox is stopped).
- **If Docker won't start:** the daemon log is at
  `~/.local/share/docker-rootless.log`. The usual cause is a host kernel that
  disallows unprivileged user namespaces; on such a host you'd need to grant a
  few caps in `run.sh` or, as a last resort, `--privileged`.

## Updating

- **New Ubuntu / fresh image:** `./build.sh` — the `--pull` flag always fetches
  the current `ubuntu:latest` (tracks the newest LTS). The rebuild replaces this
  project's previous image; there is no fallback to an earlier build, so rebuild
  when you are ready to move forward.
- **Claude Code:** the in-container auto-updater is disabled
  (`DISABLE_AUTOUPDATER=1`) because updates would land in the ephemeral
  container layer and be thrown away on exit. Rerun `./build.sh` to bake the
  latest version — it takes effect on the next `./run.sh`.

## Migrating from the old named-volume setup

Earlier versions of these scripts persisted `/home/claude` in a Docker
named volume (`claude-home`). That volume is no longer mounted. Old
conversations were keyed to `/workspace/...` paths so they won't attach to
the new `/myproject/...` layout anyway — simplest is to log in once and
remove the volume:

```bash
docker volume rm claude-home
```

## Containment properties

- **Filesystem:** only the parent folder is bind-mounted. There is no way
  to reach `/home/johnalmon` or anything else on the host through the
  filesystem. This holds even for containers Claude builds and runs inside the
  sandbox — the nested rootless daemon has no host bind mounts (see below).
- **Privileges:** runs as non-root user `claude`, with no `--privileged` and no
  host Docker socket. To support rootless Docker-in-Docker the runtime is
  loosened in two specific ways: `--security-opt no-new-privileges` is **not**
  set (rootless needs the setuid `newuidmap`/`newgidmap` helpers) and seccomp is
  `unconfined` (so the nested unprivileged daemon can create user namespaces);
  `/dev/fuse` is exposed for `fuse-overlayfs` storage **when the host provides it**
  (nested Docker is disabled gracefully otherwise). Full capabilities are **not**
  granted and the host filesystem stays walled off.
- **Not covered:** the network is unrestricted — Claude needs it to reach the
  Anthropic API — so this sandbox does not prevent data leaving over the
  network. It confines filesystem and privilege escape, not exfiltration.
- Note: this folder lives inside the mount, so the container can see and
  edit these scripts at `/myproject/isolated-claude-container`. Changes only take
  effect when *you* rerun them from the host.
