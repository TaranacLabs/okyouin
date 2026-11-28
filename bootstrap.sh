#!/usr/bin/env bash
# =============================================================================
# OkYouIn prerequisites bootstrap — installs Docker Engine + the compose plugin and
# grants the invoking user access to the Docker socket. Port of taranac's bootstrap.sh.
#
# Run ONCE on a fresh host, with root, from the unpacked bundle (or a clone of the
# public repository, which is the same files):
#     sudo bash bootstrap.sh
#
# Idempotent: skips anything already present. A Docker that is already here must be
# Docker Engine 24.0+ with compose 2.20+ (lib/host-checks.sh, the floor install.sh
# checks too); an older one or Podman is refused with the line that updates it on this
# host, before anything is changed. After it adds you to the `docker` group you must
# start a new login shell (log out/in, or `newgrp docker`) for the membership to take
# effect — then run ./install.sh as your normal user.
# =============================================================================
set -euo pipefail

c_bold=$'\033[1m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'; c_red=$'\033[31m'; c_reset=$'\033[0m'
info() { printf '%s\n' "${c_bold}==>${c_reset} $*"; }
ok()   { printf '%s\n' "${c_green}✓${c_reset} $*"; }
warn() { printf '%s\n' "${c_yellow}!${c_reset} $*"; }
die()  { printf '%s\n' "${c_red}✗ $*${c_reset}" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run as root:  sudo bash bootstrap.sh"

# The non-root user to grant Docker access to (the one who ran sudo).
TARGET_USER="${SUDO_USER:-root}"

# The Docker / compose floor and the "how to update Docker on THIS host" cure live in
# lib/host-checks.sh (install.sh asks the same). Without it Docker is still installed,
# only the version check is not made.
HC_LOADED=""
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=lib/host-checks.sh
if [ -f "${LIB}/host-checks.sh" ]; then
    . "${LIB}/host-checks.sh"
    HC_LOADED=1
fi

# ── Docker Engine + compose plugin ───────────────────────────────────
if command -v docker >/dev/null 2>&1; then
    ok "Docker already installed: $(docker --version)"
else
    command -v curl >/dev/null 2>&1 || die "curl is required but missing. Install it (apt-get install -y curl) and run  sudo bash bootstrap.sh  again."
    info "Installing Docker Engine via get.docker.com ..."
    curl -fsSL https://get.docker.com | sh
    command -v docker >/dev/null 2>&1 || die "get.docker.com finished, but there is still no docker command. Its output above says why; Docker's own guide: https://docs.docker.com/engine/install/"
    ok "Docker installed: $(docker --version)"
fi

if docker compose version >/dev/null 2>&1; then
    ok "Compose plugin present: $(docker compose version | head -1)"
else
    die "Docker is installed but the compose plugin is missing. Install 'docker-compose-plugin' for your distro and re-run."
fi

# ── Ensure the engine is enabled + running ───────────────────────────
if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now docker >/dev/null 2>&1 || warn "Could not enable/start docker via systemd — start it manually if needed."
fi

# ── What the stack needs from Docker (host-checks.sh) ────────────────
# A Docker installed just now by get.docker.com is the current release and passes; one
# that was already here may not, and is refused with the way to update it.
if [ -n "${HC_LOADED}" ]; then
    _v="$(hc_docker_version)"
    _c="$(hc_compose_version)"
    # Not hc_docker_is_podman: its `grep -q` may exit before the second command has
    # written, and under pipefail that SIGPIPE reads as "not Podman". grep without -q
    # reads everything.
    _podman=""
    { docker version --format '{{.Server.Platform.Name}}' 2>/dev/null; docker --version 2>/dev/null; } \
        | grep -i podman >/dev/null && _podman=1
    if [ -n "${_v}" ] && [ -n "${_podman}" ]; then
        printf '%s\n' "${c_red}✗ The docker command here is Podman ${_v}, not Docker Engine.${c_reset}" \
            "  OkYouIn needs Docker Engine ${HC_DOCKER_MIN} or newer with the compose plugin." \
            "  Nothing else was changed. Install Docker Engine, then run  sudo bash bootstrap.sh  again:" >&2
        hc_docker_update_cure >&2
        exit 1
    fi
    if [ -n "${_v}" ] && ! _hc_ver_ge "${_v}" "${HC_DOCKER_MIN}"; then
        printf '%s\n' "${c_red}✗ Docker ${_v} is too old — OkYouIn needs Docker Engine ${HC_DOCKER_MIN} or newer.${c_reset}" \
            "  Nothing else was changed. Update Docker, then run  sudo bash bootstrap.sh  again:" >&2
        hc_docker_update_cure >&2
        exit 1
    fi
    if [ -n "${_c}" ] && ! _hc_ver_ge "${_c}" "${HC_COMPOSE_MIN}"; then
        printf '%s\n' "${c_red}✗ Docker Compose ${_c} is too old — OkYouIn's compose file needs ${HC_COMPOSE_MIN} or newer.${c_reset}" \
            "  Nothing else was changed. Update the compose plugin (it comes with Docker), then run  sudo bash bootstrap.sh  again:" >&2
        hc_docker_update_cure >&2
        exit 1
    fi
    if [ -n "${_v}" ]; then
        ok "Docker ${_v}, compose ${_c:-(version not reported)}."
    else
        warn "Docker did not say its server version (is the daemon running?) — the version check was not run; ./install.sh checks it again."
    fi
fi

# ── Grant the user Docker socket access ──────────────────────────────
# Track whether we just added the user this run — if so, THIS shell (and any shell the
# user already has open) cannot use Docker until they start a new login session. That is
# the single most-missed step, so we shout about it in a box at the very end.
NEEDS_RELOGIN=0
if [ "${TARGET_USER}" != "root" ]; then
    if id -nG "${TARGET_USER}" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
        ok "User '${TARGET_USER}' already in the docker group."
    else
        usermod -aG docker "${TARGET_USER}"
        ok "Added '${TARGET_USER}' to the docker group."
        NEEDS_RELOGIN=1
    fi
fi

# ── openssl (needed by install.sh for secret generation) ─────────────
if command -v openssl >/dev/null 2>&1; then
    ok "openssl present."
else
    warn "openssl missing — install it (apt-get install -y openssl) before ./okyouin install."
fi

echo
ok "Prerequisites ready."
echo

if [ "${NEEDS_RELOGIN}" -eq 1 ]; then
    printf '%s\n' "${c_yellow}${c_bold}╔══════════════════════════════════════════════════════════════════╗${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}║  ⚠  ONE MORE STEP — YOU ARE NOT DONE YET                          ║${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}╠══════════════════════════════════════════════════════════════════╣${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}║  You were just added to the 'docker' group, but THIS terminal     ║${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}║  cannot use Docker until you start a NEW login session.           ║${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}║                                                                  ║${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}║  Do ONE of these, THEN run  ./okyouin install :                   ║${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}║     • log out and log back in, or                                ║${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}║     • run:   newgrp docker                                        ║${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}║                                                                  ║${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}║  If you skip this, the install will stop and remind you again.   ║${c_reset}"
    printf '%s\n' "${c_yellow}${c_bold}╚══════════════════════════════════════════════════════════════════╝${c_reset}"
else
    ok "Next:  cd into the bundle and run ./okyouin install"
fi
