#!/usr/bin/env bash
#
# Scoped redeploy for the single-VPS Docker Compose stack.
#
# Deploys NEVER build automatically. By default this script only reconciles
# container state from the images that already exist; building requires the
# explicit --build flag. That keeps image churn (and the storage it consumes)
# under the operator's control.
#
# With --build it is scoped: `docker compose up -d --build` rebuilds EVERY
# buildable service, which on this 11 GB RAM box means long builds and orphaned
# intermediates even when only one service's inputs changed. This script rebuilds
# only the services whose build inputs changed since the last build:
#
#   * inputs = the service's Dockerfile + every `COPY <src>` source in it
#     (parsed at run time, so Dockerfile edits stay correct automatically)
#   * root-level COPY sources (pnpm-lock.yaml, package.json, ...) and changes
#     to docker-compose.yml or .env.vps are GLOBAL: they rebuild everything
#   * shared Dockerfiles fan out naturally: api, workers and db-setup all
#     build services/api/Dockerfile, so an api change recreates all three
#   * services that declare the same `image:` (api, workers, db-setup) are
#     built ONCE, then all of them are recreated from that one image
#
# The stack runs on Docker (`docker compose`), not Podman.
#
# Before any build starts the deploy checks free disk space and fails early if
# the container store is below NETRAM_MIN_FREE_DISK_GB (default 10). A build
# that dies on a full disk leaves partial layers behind, so refusing to start is
# cheaper than recovering afterwards.
#
# Fallbacks (deliberately conservative - they build EVERYTHING):
#   * no previous build marker, invalid marker, or not a git repo
#   * any build or recreate step fails (marker is only advanced on success)
# The build marker is advanced only by a run that actually built, so pending
# build inputs stay visible until someone runs --build.
#
# Usage:
#   scripts/deploy-scoped.sh              # reconcile containers, never build
#   scripts/deploy-scoped.sh --build      # build changed services, then recreate
#   scripts/deploy-scoped.sh --dry-run    # show the plan, change nothing
#   scripts/deploy-scoped.sh --build --dry-run
set -euo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

COMPOSE_FILE=docker-compose.yml
ENV_FILE=.env.vps
# Gitignored, so it never pollutes `git status`.
MARKER=.freebuff/deploy-ref
DRY_RUN=0
DO_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --build)   DO_BUILD=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "unknown argument: $arg (try --help)" >&2; exit 1 ;;
  esac
done

log() { printf '\n=== %s\n' "$*"; }

REPO_DIR="$PWD"
MIN_FREE_DISK_GB="${NETRAM_MIN_FREE_DISK_GB:-10}"

# Refuse to start a build that cannot fit. Checks the checkout and the Docker
# data root (the mount that actually fills up). Never prunes here: the prune
# timer / post-deploy prune own reclamation, and prune must never run mid-build.
require_disk_space() {
  [[ "$MIN_FREE_DISK_GB" =~ ^[0-9]+$ ]] || {
    echo "NETRAM_MIN_FREE_DISK_GB must be a whole number of GB (got '$MIN_FREE_DISK_GB')" >&2
    exit 1
  }
  local required_kb=$(( MIN_FREE_DISK_GB * 1024 * 1024 ))
  local -a targets=("$REPO_DIR")
  local store
  store="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
  [[ -n "$store" && -d "$store" ]] && targets+=("$store")

  local target available_kb available_gb
  for target in "${targets[@]}"; do
    available_kb="$(df -Pk -- "$target" | awk 'NR==2 {print $4}')"
    [[ "$available_kb" =~ ^[0-9]+$ ]] || continue
    if (( available_kb < required_kb )); then
      available_gb=$(( available_kb / 1024 / 1024 ))
      cat >&2 <<EOF
\n[deploy-scoped] REFUSING TO BUILD: only ${available_gb}GB free on ${target}
  (need at least ${MIN_FREE_DISK_GB}GB; override with NETRAM_MIN_FREE_DISK_GB).
  Reclaim space first:  docker image prune -f  &&  docker system df
  then check for leftover containers:  docker ps -a --filter status=exited
EOF
      exit 1
    fi
  done
}

# Shared build lock. Docker's build runs inside dockerd, so a `pgrep` on the
# client process is not a reliable signal; the prune timer checks this file
# instead and skips its same-day pass while a deploy is building.
BUILD_LOCK="${XDG_RUNTIME_DIR:-/tmp}/netram-build.lock"
# A failed or interrupted build must not leave the lock behind and stall the
# prune timer forever.
trap 'rm -f "$BUILD_LOCK"' EXIT INT TERM

# Reclaim the images the deploy just superseded. A build retags
# netram-*:latest onto the new image, leaving the previous one dangling;
# nothing else garbage-collects it. Only run this after the build has finished
# and containers were recreated - an in-flight build's untagged layers must
# never be pruned mid-build.
prune_dangling_images() {
  command -v docker >/dev/null 2>&1 || return 0
  if [[ -e "$BUILD_LOCK" ]] || pgrep -u "$(id -u)" -f 'docker (compose )?build' >/dev/null 2>&1; then
    log "another build is in flight - skipping image prune (the prune timer will reclaim it)"
    return 0
  fi
  log "pruning dangling images superseded by this deploy"
  docker image prune --force >/dev/null || true
}

command -v git >/dev/null || { echo "git not found" >&2; exit 1; }
command -v docker >/dev/null || { echo "docker not found" >&2; exit 1; }
if ! docker compose version >/dev/null 2>&1; then
  echo "docker compose (v2 plugin) not found" >&2
  exit 1
fi
[[ -f "$COMPOSE_FILE" ]] || { echo "$COMPOSE_FILE not found" >&2; exit 1; }
[[ -f "$ENV_FILE" ]] || { echo "$ENV_FILE not found (compose env file)" >&2; exit 1; }

compose() {
  docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" "$@"
}

# ---- last deploy reference -------------------------------------------------
if [[ -f "$MARKER" ]] && git rev-parse --verify --quiet "$(cat "$MARKER")" >/dev/null; then
  REF="$(cat "$MARKER")"
else
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "dry-run: no valid build marker - --build would build EVERYTHING once, then record HEAD"
    echo "dry-run: without --build the deploy only reconciles containers from existing images"
  elif [[ $DO_BUILD -eq 1 ]]; then
        log "no valid build marker - full build, then recording HEAD as the new marker"
    require_disk_space
    touch "$BUILD_LOCK"
    compose up -d --build
    rm -f "$BUILD_LOCK"
    prune_dangling_images
    mkdir -p "$(dirname "$MARKER")"
    git rev-parse HEAD > "$MARKER"
    log "deploy complete; marker set to $(git rev-parse --short HEAD)"
  else
    log "no valid build marker and no --build - using existing images, marker left unset"
    compose up -d --no-build
  fi
  exit 0
fi

# ---- changed files since the marker (commits + uncommitted + untracked) ----
changed="$( (git diff --name-only "$REF"; git ls-files --others --exclude-standard) | sort -u )"
if [[ -z "$changed" ]]; then
  log "no input changes since $(git rev-parse --short "$REF") - reconciling container state only"
  [[ $DRY_RUN -eq 1 ]] || compose up -d --no-build
  exit 0
fi

# ---- services -> build inputs ----------------------------------------------
# One python process parses compose + every Dockerfile; shell loops do matching.
map_json="$(python3 - "$COMPOSE_FILE" <<'PY'
import json, re, sys, yaml

compose = yaml.safe_load(open(sys.argv[1]))
services = {}
for name, cfg in (compose.get("services") or {}).items():
    build = cfg.get("build")
    if isinstance(build, str):
        build = {"context": build}
    if not build or "dockerfile" not in (build or {}):
        continue
    dockerfile = f"{build.get('context', '.')}/{build['dockerfile']}".lstrip("./")
    sources = []
    try:
        text = open(dockerfile).read()
    except OSError:
        text = ""
    for line in text.splitlines():
        line = line.strip()
        if not line.startswith("COPY") or "--from=" in line:
            continue
        parts = line.split()[1:]
        flags = [p for p in parts if p.startswith("--")]
        operands = [p for p in parts if not p.startswith("--")]
        # COPY <src>... <dest>: drop flags and the destination.
        for src in operands[:-1]:
            src = re.split("[<>*]", src)[0].rstrip("/")
            if src and "://" not in src:
                sources.append(src)
    services[name] = {
        "dockerfile": dockerfile,
        "sources": sorted(set(sources)),
        "image": cfg.get("image") or "",
    }
print(json.dumps(services))
PY
)"

# ---- classify changed files -------------------------------------------------
# docker-compose.yml / .env.vps are global on purpose. Other root-level files
# are global ONLY if some image COPYs them (pnpm-lock.yaml, package.json,
# ...); everything else (READMEs, tooling config) cannot change an image.
global_inputs='^(docker-compose.yml|\.env\.vps)$'
all_copy_sources="$(python3 -c 'import json,sys; m=json.load(sys.stdin); print("\n".join(sorted({s for v in m.values() for s in v["sources"]})))' <<<"$map_json")"
declare -a to_build=()
any_global=0
svc_names="$(python3 -c 'import json,sys; print(" ".join(json.load(sys.stdin)))' <<<"$map_json")"

for f in $changed; do
  if [[ "$f" =~ $global_inputs ]]; then
    any_global=1
    break
  fi
  if [[ "$f" != */* ]] && echo "$all_copy_sources" | grep -qxF "$f"; then
    any_global=1
    break
  fi
done

log "changes since $(git rev-parse --short "$REF") in $(echo "$changed" | wc -l) file(s)"

if [[ $any_global -eq 1 ]]; then
  log "global input changed - ALL buildable services are affected"
  to_build=($svc_names)
else
  for svc in $svc_names; do
    df="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["'"$svc"'"]["dockerfile"])' <<<"$map_json")"
    srcs="$(python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)["'"$svc"'"]["sources"]))' <<<"$map_json")"
    hits="$( { echo "$df"; echo "$srcs"; } | while read -r input; do
        [[ -z "$input" ]] && continue
        if echo "$changed" | grep -qx "$input" || echo "$changed" | grep -qx "$input/.*"; then
          echo "$input"
        fi
      done)"
    if [[ -n "$hits" ]]; then
      log "  $svc: changed -> $(echo "$hits" | tr '\n' ' ')"
      to_build+=("$svc")
    fi
  done
fi

if [[ ${#to_build[@]} -eq 0 ]]; then
  log "no buildable service inputs changed - reconciling container state only"
  [[ $DRY_RUN -eq 1 ]] || compose up -d --no-build
  exit 0
fi

# ---- builds are opt-in -----------------------------------------------------
# Default deploy never builds: it starts/reconciles containers from the images
# that already exist and leaves the build marker alone, so the pending build is
# still detected next run.
if [[ $DO_BUILD -eq 0 ]]; then
  log "build inputs changed for: ${to_build[*]}"
  log "no --build given - not building; containers are reconciled from existing images"
  log "run: scripts/deploy-scoped.sh --build   (to build and recreate them)"
  [[ $DRY_RUN -eq 1 ]] || compose up -d --no-build
  exit 0
fi

# ---- one build per image ---------------------------------------------------
# api, workers and db-setup declare the same image; building that Dockerfile
# once is enough. Every affected service is still recreated from the result.
image_of() {
  python3 -c 'import json,sys; cfg=json.load(sys.stdin).get(sys.argv[1]) or {}; print(cfg.get("image") or "")' "$1" <<<"$map_json"
}

declare -a build_targets=()
declare -A image_owner=()
for svc in "${to_build[@]}"; do
  img="$(image_of "$svc")"
  if [[ -n "$img" && -n "${image_owner[$img]:-}" ]]; then
    log "  $svc: shares image $img with ${image_owner[$img]} - not rebuilding"
    continue
  fi
  [[ -n "$img" ]] && image_owner[$img]="$svc"
  build_targets+=("$svc")
done

log "building: ${build_targets[*]}"
if [[ $DRY_RUN -eq 1 ]]; then
  echo "dry-run: would run: compose build ${build_targets[*]}"
  echo "dry-run: then:       compose up -d --no-build --no-deps --force-recreate ${to_build[*]}"
  exit 0
fi

# ---- build, wait for completion, THEN recreate (see docs/deployment.md) ----
require_disk_space
touch "$BUILD_LOCK"
compose build "${build_targets[@]}"
rm -f "$BUILD_LOCK"
compose up -d --no-build --no-deps --force-recreate "${to_build[@]}"
prune_dangling_images

mkdir -p "$(dirname "$MARKER")"
git rev-parse HEAD > "$MARKER"
log "deploy complete; marker advanced to $(git rev-parse --short HEAD)"
log "verify db-setup if it was recreated: docker logs netram-db-setup"
