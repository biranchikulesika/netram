#!/usr/bin/env bash
# Installs the six-hourly prune for the Netram Docker store.
#
# Tightened scope (infra/systemd/netram-docker-prune.sh):
#   * dangling images (age-gated, plus a build-guarded same-day pass)
#   * build cache older than 24h
#   * stopped netram containers older than 24h (one-shot db-setup runs)
#
# Why this exists: every deploy retags netram-*:latest onto a freshly built
# image, orphaning the previous one. Those untagged images are never
# garbage-collected on their own, so the store grew to 507 images / 66GB and the
# next build died with "no space left on device".
#
# Safety:
#   * `docker image prune` (no --all) never removes an image that a container
#     references, so running containers are safe.
#   * The same-day dangling pass is skipped while a build is in flight (build
#     lock written by scripts/deploy-scoped.sh, plus a process/containerd
#     check); the 24h pass and the container sweep are age-gated, so an
#     in-flight build cannot have its layers pulled out from under it.
#   * Stale-container sweep: docker's `container prune` has no age filter, so
#     the script inspects FinishedAt and only removes netram-labeled, exited
#     containers older than 24h.
#   * The timer runs as the deploying user, so that user needs access to the
#     Docker daemon (member of the `docker` group).
#
# Requires lingering to be enabled, otherwise the user systemd manager (and this
# timer) stops when the user logs out:
#     sudo loginctl enable-linger "$(id -un)"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNIT_DIR="${REPO_ROOT}/infra/systemd"
USER_UNIT_DIR="${HOME}/.config/systemd/user"
SERVICE="netram-docker-prune.service"
TIMER="netram-docker-prune.timer"

if ! command -v docker >/dev/null 2>&1; then
  echo "docker not found on PATH." >&2
  exit 1
fi
if ! docker info >/dev/null 2>&1; then
  echo "cannot talk to the Docker daemon as $(id -un) - add the user to the 'docker' group." >&2
  exit 1
fi

mkdir -p "${USER_UNIT_DIR}"
install -m 0644 "${UNIT_DIR}/${SERVICE}" "${USER_UNIT_DIR}/${SERVICE}"
install -m 0644 "${UNIT_DIR}/${TIMER}" "${USER_UNIT_DIR}/${TIMER}"

systemctl --user daemon-reload
systemctl --user enable --now "${TIMER}"

if [[ "$(loginctl show-user "$(id -un)" -p Linger --value)" != "yes" ]]; then
  cat >&2 <<'EOF'

WARNING: lingering is not enabled for $(id -un), so this timer will stop
running when you log out. Re-run this script as root, or enable it once:

    sudo loginctl enable-linger $(id -un)

EOF
fi

echo "Installed ${TIMER}."
systemctl --user list-timers "${TIMER}" --no-pager
echo
echo "Run it once now with:  systemctl --user start ${SERVICE}"
echo "Check the log with:    journalctl --user -u ${SERVICE} -n 20 --no-pager"
