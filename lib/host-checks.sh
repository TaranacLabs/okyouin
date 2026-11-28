#!/usr/bin/env bash
# =============================================================================
# host-checks.sh — what this host must offer before OkYouIn may run on it, asked by
# install.sh BEFORE it writes or starts anything. Sourced, never executed.
#
# Adapted from taranac deploy/dist/host-checks.sh. Kept: the Docker Engine version
# refusal (server version, never a guess), the Podman detection and the "how to update
# Docker on THIS host" cure, silence on success plus one summary line. Dropped: every
# IPv6 / accept_ra / dual-stack-network check — OkYouIn's stack network is IPv4 only.
# Added for OkYouIn: compose plugin version, free host ports, free disk under Docker's
# data root, RAM, clock synchronisation and the host time zone (named the way the api
# names it, backend/app/core/timezone.py get_host_timezone; a warning only).
#
# WHO CALLS WHAT
#   hc_require <ports…>   the refusals (0 = go; 1 = refused, reason and cure printed)
#                         and the warnings. Ports are "<port>/<tcp|udp>[@<bind addr>][=<VAR>]",
#                         VAR = the setting that holds the port (named in the refusal).
#                         HC_DRY_RUN=1: a refusal is printed as "would refuse" and
#                         counted in HC_REFUSALS, and hc_require returns 0.
#   hc_summary            one line: what was checked.
#
# OKYOUIN_HOST_ROOT (tests only) is put in front of the /proc and /etc paths read here.
# =============================================================================

HC_ROOT="${OKYOUIN_HOST_ROOT:-}"
HC_DOCKER_MIN="24.0"      # chosen floor, not lab-verified below 28.x (docs: handoff)
HC_COMPOSE_MIN="2.20.0"   # nested ${A:-${B}} defaults, `name:`, depends_on conditions
HC_DISK_MIN_MB=3072       # refuse below: the images (~1.5 GB) + room for the database
HC_DISK_WARN_MB=10240     # warn below: logs are capped per service (OKYOUIN_LOG_MAX_*)
HC_RAM_WARN_MB=2048       # warn below: api + postgres + radius + nginx + winbind

HC_REFUSALS=0
HC_SUM_DOCKER=""; HC_SUM_COMPOSE=""; HC_SUM_DISK=""; HC_SUM_RAM=""; HC_SUM_CLOCK=""; HC_SUM_TZ=""; HC_SUM_PORTS=""

_hc_say() { printf '%s\n' "$@" >&2; }

# A refusal: printed in full; in a dry run counted instead of stopping.
_hc_refuse() {
  HC_REFUSALS=$((HC_REFUSALS + 1))
  if [ "${HC_DRY_RUN:-0}" = "1" ]; then
    _hc_say "✗ (dry run: a real install would stop here)" "$@"
  else
    _hc_say "$@"
  fi
}

_hc_ver_ge() {  # <have> <want> → 0 when have >= want (dotted numbers)
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]
}

# ── Docker ───────────────────────────────────────────────────────────────────
hc_docker_version() {
  local v
  v="$(docker version --format '{{.Server.Version}}' 2>/dev/null | head -1 | tr -d '[:space:]')" || true
  case "${v}" in [0-9]*.[0-9]*) printf '%s' "${v%%[-+]*}" ;; esac
}

hc_compose_version() {
  local v
  v="$(docker compose version --short 2>/dev/null | head -1 | tr -d '[:space:]v')" || true
  case "${v}" in [0-9]*.[0-9]*) printf '%s' "${v%%[-+]*}" ;; esac
}

hc_docker_is_podman() {
  { docker version --format '{{.Server.Platform.Name}}' 2>/dev/null; docker --version 2>/dev/null; } \
    | grep -qi podman
}

_hc_pkg_installed() {
  if command -v dpkg-query >/dev/null 2>&1; then
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed' && return 0
  fi
  if command -v rpm >/dev/null 2>&1; then
    rpm -q "$1" >/dev/null 2>&1 && return 0
  fi
  return 1
}

# How THIS host's Docker is updated — the line that works here, not a menu (taranac).
hc_docker_update_cure() {
  if hc_docker_is_podman; then
    echo "     Podman answers the docker command here; OkYouIn needs Docker Engine ${HC_DOCKER_MIN} or newer."
    echo "     Fetch Docker's installer first, then remove podman-docker and run it:"
    echo "     curl -fsSL https://get.docker.com -o get-docker.sh"
    if command -v dnf >/dev/null 2>&1; then echo "     sudo dnf remove podman-docker"
    elif command -v apt-get >/dev/null 2>&1; then echo "     sudo apt-get remove podman-docker"; fi
    echo "     sudo sh get-docker.sh"
  elif command -v snap >/dev/null 2>&1 && snap list docker >/dev/null 2>&1; then
    echo "     sudo snap refresh docker"
  elif _hc_pkg_installed docker-ce && command -v apt-get >/dev/null 2>&1; then
    echo "     sudo apt-get update && sudo apt-get install --only-upgrade docker-ce docker-ce-cli containerd.io docker-compose-plugin"
  elif _hc_pkg_installed docker-ce && command -v dnf >/dev/null 2>&1; then
    echo "     sudo dnf upgrade docker-ce docker-ce-cli containerd.io docker-compose-plugin"
  elif _hc_pkg_installed docker-ce && command -v yum >/dev/null 2>&1; then
    echo "     sudo yum update docker-ce docker-ce-cli containerd.io docker-compose-plugin"
  elif _hc_pkg_installed docker.io || _hc_pkg_installed moby-engine || _hc_pkg_installed docker; then
    echo "     This is your distribution's Docker package, which lags behind. Replace it with"
    echo "     Docker's own (images, containers and volumes in /var/lib/docker stay):"
    echo "     curl -fsSL https://get.docker.com | sudo sh"
  else
    echo "     curl -fsSL https://get.docker.com | sudo sh"
  fi
  echo "     (Docker's own guide: https://docs.docker.com/engine/install/)"
}

# ── Ports ────────────────────────────────────────────────────────────────────
# Who listens on <port>/<proto> (any address, or the given one): the ss lines, or
# nothing. rc 2 = cannot tell (no ss).
hc_port_holders() {  # <port> <tcp|udp> [bind addr]
  local port="$1" proto="$2" addr="${3:-}" flag
  command -v ss >/dev/null 2>&1 || return 2
  case "${proto}" in udp) flag="-Hlun" ;; *) flag="-Hltn" ;; esac
  ss "${flag}" "sport = :${port}" 2>/dev/null | awk -v a="${addr}" '
    { host = $4; sub(/:[^:]*$/, "", host); gsub(/[][]/, "", host); sub(/%.*$/, "", host)
      if (a == "" || a == "0.0.0.0" || host == a || host == "*" || host == "0.0.0.0" || host == "::") print }'
}

# ── Disk, RAM, clock ─────────────────────────────────────────────────────────
hc_free_mb() {  # <path> → free MiB of the filesystem holding it, or nothing
  local p="$1"
  while [ -n "${p}" ] && [ ! -e "${p}" ]; do p="$(dirname "${p}")"; done
  df -Pm "${p:-/}" 2>/dev/null | awk 'NR==2 { print $4 }'
}

hc_ram_mb() {
  awk '/^MemTotal:/ { printf "%d", $2 / 1024 }' "${HC_ROOT}/proc/meminfo" 2>/dev/null
}

# yes | no | "" (cannot tell)
hc_clock_synced() {
  command -v timedatectl >/dev/null 2>&1 || return 0
  timedatectl show -p NTPSynchronized --value 2>/dev/null | head -1 | tr -d '[:space:]'
}

# The host zone's IANA name as the api will name it, or nothing: the /etc/localtime
# link into …/zoneinfo/<name> (the api reads the host's link through its /host mount),
# else /etc/timezone. The containers get /etc/localtime itself, so their clocks (nginx,
# FreeRADIUS, postgres logs) run in the real zone even when it has no name — the api
# then shows and evaluates times in UTC, and the two disagree.
hc_timezone() {
  local lt="${HC_ROOT}/etc/localtime" target name
  for target in "$(readlink "${lt}" 2>/dev/null)" "$(readlink -f "${lt}" 2>/dev/null)"; do
    case "${target}" in
      */zoneinfo/?*) name="${target#*/zoneinfo/}"
                     case "${name}" in *[!A-Za-z0-9/_+.-]*) ;; *) printf '%s' "${name}"; return 0 ;; esac ;;
    esac
  done
  name="$(head -1 "${HC_ROOT}/etc/timezone" 2>/dev/null | tr -d '[:space:]')"
  case "${name}" in ''|*[!A-Za-z0-9/_+.-]*) return 0 ;; esac
  printf '%s' "${name}"
}

# ── The entry point ──────────────────────────────────────────────────────────
hc_require() {  # <port/proto[@addr]>…
  local again="./install.sh" v c spec port proto addr var holders rc root free ram clock tz busy=""

  v="$(hc_docker_version)"; HC_SUM_DOCKER="${v:-unknown}"
  if [ -n "${v}" ] && hc_docker_is_podman; then
    _hc_refuse "✗ The docker command here is Podman ${v}, not Docker Engine." \
               "  OkYouIn needs Docker Engine ${HC_DOCKER_MIN} or newer with the compose plugin." \
               "  Nothing was changed. Install Docker Engine, then run  ${again}  again:" \
               "$(hc_docker_update_cure)"
    [ "${HC_DRY_RUN:-0}" = "1" ] || return 1
  elif [ -n "${v}" ] && ! _hc_ver_ge "${v}" "${HC_DOCKER_MIN}"; then
    _hc_refuse "✗ Docker ${v} is too old — OkYouIn needs Docker Engine ${HC_DOCKER_MIN} or newer." \
               "  Nothing was changed. Update Docker, then run  ${again}  again:" \
               "$(hc_docker_update_cure)"
    [ "${HC_DRY_RUN:-0}" = "1" ] || return 1
  elif [ -z "${v}" ]; then
    _hc_say "! Docker did not say its server version — the version check was not run."
  fi

  c="$(hc_compose_version)"; HC_SUM_COMPOSE="${c:-unknown}"
  if [ -n "${c}" ] && ! _hc_ver_ge "${c}" "${HC_COMPOSE_MIN}"; then
    _hc_refuse "✗ Docker Compose ${c} is too old — OkYouIn's compose file needs ${HC_COMPOSE_MIN} or newer." \
               "  Nothing was changed. Update the compose plugin (it comes with Docker), then run  ${again}  again:" \
               "$(hc_docker_update_cure)"
    [ "${HC_DRY_RUN:-0}" = "1" ] || return 1
  fi

  # Free disk where the images and the database volume will live: Docker's data root.
  root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null)"; root="${root:-/var/lib/docker}"
  free="$(hc_free_mb "${root}")"
  if [ -z "${free}" ]; then
    _hc_say "! Could not measure free disk under ${root} — not checked."
    HC_SUM_DISK="not checked"
  elif [ "${free}" -lt "${HC_DISK_MIN_MB}" ]; then
    HC_SUM_DISK="${free} MiB free ✗"
    _hc_refuse "✗ Only ${free} MiB free under ${root} (Docker's data root) — OkYouIn needs at least ${HC_DISK_MIN_MB} MiB" \
               "  for its images and database. Nothing was changed. Free some space (docker system df shows" \
               "  what Docker holds), then run  ${again}  again."
    [ "${HC_DRY_RUN:-0}" = "1" ] || return 1
  else
    HC_SUM_DISK="${free} MiB free under ${root}"
    [ "${free}" -lt "${HC_DISK_WARN_MB}" ] && \
      _hc_say "! ${free} MiB free under ${root}. Enough to start; plan for ${HC_DISK_WARN_MB} MiB or more — the" \
              "  database, the configuration backups and the container logs grow over time."
  fi

  ram="$(hc_ram_mb)"
  if [ -n "${ram}" ]; then
    HC_SUM_RAM="${ram} MiB RAM"
    [ "${ram}" -lt "${HC_RAM_WARN_MB}" ] && \
      _hc_say "! This host has ${ram} MiB of RAM; ${HC_RAM_WARN_MB} MiB or more is recommended for OkYouIn."
  else
    HC_SUM_RAM="RAM not checked"
  fi

  # One-time codes (TOTP) and token lifetimes depend on the clock. A hint, never a refusal.
  clock="$(hc_clock_synced)"
  case "${clock}" in
    yes) HC_SUM_CLOCK="clock synchronised" ;;
    no)  HC_SUM_CLOCK="clock NOT synchronised"
         _hc_say "! The system clock is not synchronised (timedatectl: NTPSynchronized=no). One-time codes" \
                 "  are time-based and fail when the clock drifts. Turn on time sync, e.g.:" \
                 "     sudo timedatectl set-ntp true      (or configure chrony / ntpd)" ;;
    *)   HC_SUM_CLOCK="clock sync not checked"
         _hc_say "! Could not tell whether the clock is synchronised (no timedatectl). Make sure NTP runs:" \
                 "  one-time codes are time-based." ;;
  esac

  # The zone every console time is shown and evaluated in. A hint, never a refusal.
  tz="$(hc_timezone)"
  if [ -n "${tz}" ]; then
    HC_SUM_TZ="time zone ${tz}"
  else
    HC_SUM_TZ="time zone NOT named (UTC)"
    _hc_say "! The host's time zone has no name (/etc/localtime is not a link into /usr/share/zoneinfo and" \
            "  there is no /etc/timezone). OkYouIn would show and evaluate times in UTC, while the" \
            "  containers' clocks (FreeRADIUS, nginx and database logs) run in the host's real zone." \
            "  Set the zone by name, then run the installer again, e.g.:" \
            "     sudo timedatectl set-timezone Europe/Berlin      (timedatectl list-timezones lists them)"
  fi

  # Host ports. Skipped while OkYouIn's own stack runs: then the holders are its containers.
  if [ -n "$(docker ps -q --filter label=com.docker.compose.project=okyouin 2>/dev/null)" ]; then
    HC_SUM_PORTS="ports not checked (the okyouin stack is running)"
  else
    for spec in "$@"; do
      var="${spec##*=}"; [ "${var}" = "${spec}" ] && var=""
      spec="${spec%%=*}"
      addr="${spec#*@}"; [ "${addr}" = "${spec}" ] && addr=""
      spec="${spec%@*}"; port="${spec%/*}"; proto="${spec#*/}"
      holders="$(hc_port_holders "${port}" "${proto}" "${addr}")"; rc=$?
      if [ "${rc}" -eq 2 ]; then
        HC_SUM_PORTS="ports not checked (no ss)"
        _hc_say "! ss is not installed — the host ports were not checked."
        break
      fi
      [ -n "${holders}" ] && busy="${busy} ${port}/${proto}${addr:+ on ${addr}}${var:+ (${var})}"
    done
    if [ -n "${busy}" ]; then
      HC_SUM_PORTS="ports busy:${busy}"
      _hc_refuse "✗ These host ports are already in use:${busy}" \
                 "  OkYouIn publishes them. Nothing was changed. Stop what holds them (sudo ss -lntup shows it)," \
                 "  or set the variable in brackets to a free port — in .env, or in the environment for a" \
                 "  first install (e.g. OKYOUIN_HTTPS_PORT=8443 ./install.sh) — then run  ${again}  again."
      [ "${HC_DRY_RUN:-0}" = "1" ] || return 1
    elif [ -z "${HC_SUM_PORTS}" ]; then
      HC_SUM_PORTS="ports free"
    fi
  fi
  return 0
}

hc_summary() {
  printf 'Host: Docker %s, Compose %s, %s, %s, %s, %s, %s\n' "${HC_SUM_DOCKER}" "${HC_SUM_COMPOSE}" \
    "${HC_SUM_DISK}" "${HC_SUM_RAM}" "${HC_SUM_CLOCK}" "${HC_SUM_TZ}" "${HC_SUM_PORTS}"
}
