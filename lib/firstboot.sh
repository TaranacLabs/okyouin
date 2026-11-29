#!/usr/bin/env bash
# =============================================================================
# OkYouIn appliance — first-boot setup wizard  (port of taranac's deploy/ova/firstboot.sh)
#
# Runs once on the console (tty1) the first time the appliance boots. It configures
# the operating system to the point where OkYouIn can be installed:
#
#   1. Hostname
#   2. Network — DHCP or static (address / prefix / gateway / DNS) → netplan
#   3. Timezone, and the time servers (NTP) — a closed network has no public pool
#   4. A new password for the 'okyouin' OS/SSH user
#
# Then it asks what to do, and there are exactly two answers:
#   • Install OkYouIn — runs the bundled install.sh non-interactively (offline, from
#                       the images preloaded into this disk) and ends on a screen that
#                       STAYS: the admin URL, the admin username and the generated
#                       password, read back from the .env install.sh wrote.
#   • Shell           — exit to the shell and continue over SSH: a node of an HA
#                       cluster or its witness is set up from the bundle's HA guide
#                       (an Oky-Gate from gate/oky-gate-install.sh),
#                       where paste and SCP work. One screen, nothing configured here.
#
# When it finishes it marks itself done and disables the systemd unit, so it
# never nags again. Re-run any time with:  sudo okyouin-setup
#
# Preview without touching anything:  sudo okyouin-setup --dry-run
#   Walks every screen exactly as the real run, but applies NOTHING (no netplan,
#   hostname, timezone, time servers, password or install) and does NOT mark itself
#   done or disable the service — safe to run on the golden image while building it.
#
# Styling: a brand-coloured whiptail (NEWT_COLORS: OkYouIn amber on navy/black) when a
# capable terminal is present; a plain-text prompt fallback otherwise.
# =============================================================================
set -uo pipefail   # NOT -e: whiptail returns non-zero on Cancel/Esc — we handle
                   # every exit status explicitly instead of dying on it.

# ── Paths & config ───────────────────────────────────────────────────
# The release bundle this wizard ships in (lib/ of it, so `okyouin update` refreshes the
# wizard with the release): the install root is the dirname of lib/.
BUNDLE_DIR="${OKYOUIN_BUNDLE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
INSTALL_USER="${OKYOUIN_USER:-okyouin}"            # OS user that owns docker/install
STATE_DIR="/var/lib/okyouin"
DONE_MARKER="${STATE_DIR}/.firstboot-done"
NETPLAN_FILE="/etc/netplan/99-okyouin.yaml"
NETPLAN_FALLBACK="/etc/netplan/00-okyouin-default.yaml"   # shipped DHCP-on-en* default
DRY_RUN=0                                          # --dry-run: preview, apply nothing
CONFIGURED_IP=""                                   # static IP entered in step_network
A_ADMIN_USER="admin"                               # the first administrator (asked)

# ── Brand palette (navy #14213D + amber #F2A900 → the nearest ANSI colours) ───
# newt only speaks the 16 base colours: amber is yellow (bright) / brown (dim), navy is
# blue. Yellow borders, titles and buttons on a black window over a blue ground — the
# appliance's own look, and deliberately not taranac's green.
export NEWT_COLORS='
root=white,blue
window=white,black
shadow=,black
border=yellow,black
title=yellow,black
roottext=yellow,blue
textbox=white,black
button=black,brown
compactbutton=yellow,black
actbutton=black,yellow
listbox=white,black
actlistbox=black,yellow
sellistbox=yellow,black
actsellistbox=black,yellow
entry=white,black
disentry=gray,black
checkbox=yellow,black
actcheckbox=black,yellow
label=white,black
emptyscale=,black
fullscale=,yellow
helpline=yellow,blue
'

TITLE="OkYouIn Appliance Setup"

c_amber=$'\033[38;5;214m'; c_bold=$'\033[1m'; c_dim=$'\033[2m'
c_yellow=$'\033[33m'; c_red=$'\033[31m'; c_reset=$'\033[0m'

# ── whiptail availability / fallback ─────────────────────────────────
HAVE_TUI=0
if command -v whiptail >/dev/null 2>&1 && [ -t 0 ] && [ -t 1 ] \
   && [ "${TERM:-dumb}" != "dumb" ]; then
    HAVE_TUI=1
fi

banner() {
    printf '%s\n' "${c_amber}${c_bold}"
    cat <<'ART'
    ██████╗ ██╗  ██╗██╗   ██╗ ██████╗ ██╗   ██╗██╗███╗   ██╗
   ██╔═══██╗██║ ██╔╝╚██╗ ██╔╝██╔═══██╗██║   ██║██║████╗  ██║
   ██║   ██║█████╔╝  ╚████╔╝ ██║   ██║██║   ██║██║██╔██╗ ██║
   ██║   ██║██╔═██╗   ╚██╔╝  ██║   ██║██║   ██║██║██║╚██╗██║
   ╚██████╔╝██║  ██╗   ██║   ╚██████╔╝╚██████╔╝██║██║ ╚████║
    ╚═════╝ ╚═╝  ╚═╝   ╚═╝    ╚═════╝  ╚═════╝ ╚═╝╚═╝  ╚═══╝
ART
    printf '%s' "${c_reset}"
    printf '   %sAuthentication and MFA server — first-boot setup%s\n\n' "${c_dim}" "${c_reset}"
}

# ── Console noise control ────────────────────────────────────────────
# The wizard owns tty1, but it is NOT the only writer: systemd prints unit status and
# the kernel prints driver/bridge chatter (docker creating veth pairs during install)
# straight to the same console — painting over the dialogs and, worst case, over the
# generated admin password (seen on taranac's appliance). Mute both for the duration
# and restore on exit.
silence_console() {
    kill -s RTMIN+21 1 2>/dev/null || true   # systemd: stop status messages on console
    dmesg -n 1        2>/dev/null || true    # kernel: emergencies only
    setterm --msg off 2>/dev/null >/dev/tty1 || true
}
restore_console() {
    kill -s RTMIN+20 1 2>/dev/null || true   # systemd: status messages back on
    dmesg -n 4        2>/dev/null || true
    setterm --msg on  2>/dev/null >/dev/tty1 || true
}

info() { printf '%s\n' "${c_bold}==>${c_reset} $*"; }
ok()   { printf '%s\n' "${c_amber}✓${c_reset} $*"; }
warn() { printf '%s\n' "${c_yellow}!${c_reset} $*"; }
die()  { printf '%s\n' "${c_red}✗ $*${c_reset}" >&2; exit 1; }

# ── Small TUI helpers (whiptail with a plain-read fallback) ───────────
# Each returns the captured value on stdout; a non-zero return means the user
# cancelled — callers decide what a cancel means at that step.
ask_input() {  # $1 prompt  $2 default  [$3 box height, default 11] → value on stdout
    local prompt="$1" default="${2:-}" height="${3:-11}" val
    if [ "$HAVE_TUI" = 1 ]; then
        val=$(whiptail --title "$TITLE" --cancel-button "Skip" \
              --inputbox "$prompt" "$height" 70 "$default" \
              3>&1 1>&2 2>&3) || return 1
    else
        read -rp "$(printf '%b' "$prompt") [${default}]: " val || return 1
        val="${val:-$default}"
    fi
    printf '%s' "$val"
}

ask_password() {  # $1 prompt  [$2 non-empty = required: no Skip button] → value on stdout
    local prompt="$1" required="${2:-}" val
    local btn=(--cancel-button "Skip")
    [ -n "$required" ] && btn=(--nocancel)
    if [ "$HAVE_TUI" = 1 ]; then
        val=$(whiptail --title "$TITLE" "${btn[@]}" \
              --passwordbox "$prompt" 11 70 \
              3>&1 1>&2 2>&3) || return 1
    else
        read -rsp "$(printf '%b' "$prompt"): " val || return 1; echo >&2
    fi
    printf '%s' "$val"
}

msgbox() {  # $1 text
    if [ "$HAVE_TUI" = 1 ]; then
        whiptail --title "$TITLE" --msgbox "$1" 14 72
    else
        printf '\n%b\n\n' "$1"
    fi
}

yesno() {  # $1 text  → 0 = yes
    if [ "$HAVE_TUI" = 1 ]; then
        whiptail --title "$TITLE" --yesno "$1" 12 72
    else
        local a; read -rp "$(printf '%b' "$1") [y/N]: " a; [[ "$a" =~ ^[Yy] ]]
    fi
}

# The terminal's row count (whiptail cannot draw a taller box); 24 when it is unknown.
term_rows() {
    local r c
    read -r r c < <(stty size </dev/tty 2>/dev/null) || true
    [[ "${r:-}" =~ ^[0-9]+$ ]] && [ "$r" -gt 0 ] && { printf '%s' "$r"; return 0; }
    printf '24'
}

# Rows the text takes in a box $2 columns of text wide. fold -s wraps at spaces as newt does
# (and counts bytes, so a multibyte character can only over-count: an empty row at the bottom).
text_rows() {  # $1 text  $2 text width → rows on stdout
    printf '%s\n' "$1" | fold -s -w "$2" | wc -l | tr -d ' '
}

# A long text that must be read whole (previews, the completion, hand-off and failure screens).
# whiptail --scrolltext gives the focus to the TEXT: Enter is swallowed there and only Tab,
# Enter closes the box (reproduced with whiptail 0.52.25 in a pty). A plain
# --msgbox keeps the focus on <Ok>, so Enter closes it, but it silently CUTS text taller than
# the box (it shows height-6 rows). So the box is sized to the text and plain whenever the
# terminal has the rows (a hypervisor console has ~50); only a shorter terminal scrolls, and
# then the text's first line says how to close it.
TEXTBOX_CHROME=6   # rows of a 74-column --msgbox that are not text (border, gap, <Ok>)
textbox_tui() {  # $1 text
    local need rows
    need=$(( $(text_rows "$1" 70) + TEXTBOX_CHROME ))
    rows="$(term_rows)"
    if [ "$need" -le "$rows" ]; then
        whiptail --title "$TITLE" --msgbox "$1" "$need" 74
    else
        whiptail --title "$TITLE" --scrolltext --msgbox \
            "(Arrow keys / PgDn scroll. To close: Tab, then Enter.)

$1" "$rows" 74
    fi
}

scrollbox() {  # $1 text
    if [ "$HAVE_TUI" = 1 ]; then
        textbox_tui "$1"
    else
        printf '\n%s\n\n' "$1"
    fi
}

# ── Validators ───────────────────────────────────────────────────────
valid_ipv4() {
    local ip="$1" o IFS=.
    [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    for o in $ip; do (( o >= 0 && o <= 255 )) || return 1; done
    return 0
}
valid_prefix() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 32 )); }
ipv4_int() { local IFS=. a b c d; read -r a b c d <<<"$1"; printf '%s' $(( (a << 24) | (b << 16) | (c << 8) | d )); }
# The network of <address>/<prefix>, as a.b.c.d/prefix (for the operator's eyes).
ipv4_net() {
    local n mask=$(( (0xFFFFFFFF << (32 - $2)) & 0xFFFFFFFF ))
    n=$(( $(ipv4_int "$1") & mask ))
    printf '%d.%d.%d.%d/%s' $(( n >> 24 & 255 )) $(( n >> 16 & 255 )) $(( n >> 8 & 255 )) $(( n & 255 )) "$2"
}
# Why <gateway> cannot be the default route of <address>/<prefix> (empty = it can). An empty
# gateway is no default route at all, which is allowed (an isolated segment).
gateway_problem() {  # <address> <prefix> <gateway>
    local addr="$1" prefix="$2" gw="$3" mask
    [ -z "$gw" ] && return 0
    if ! valid_ipv4 "$gw"; then
        printf "'%s' is not a valid IPv4 address. Enter the router's address, or leave it empty for no default route." "$gw"
    elif [ "$gw" = "$addr" ]; then
        printf "%s is this appliance's own address, not a router. Enter the router's address in %s, or leave it empty for no default route." "$gw" "$(ipv4_net "$addr" "$prefix")"
    else
        mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
        (( ($(ipv4_int "$gw") & mask) == ($(ipv4_int "$addr") & mask) )) && return 0
        printf "%s is outside this appliance's subnet %s (the address and prefix entered before), so it cannot be reached. Enter a router address inside %s, or leave it empty for no default route." "$gw" "$(ipv4_net "$addr" "$prefix")" "$(ipv4_net "$addr" "$prefix")"
    fi
}
valid_hostname() { [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; }
# The rule install.sh applies (and the api, users.service._USERNAME_RE), asked here so the
# install does not stop on it.
valid_admin_user() { [[ "$1" =~ ^[a-z0-9][a-z0-9._@-]{0,149}$ ]]; }

# ── Detect the primary NIC ───────────────────────────────────────────
detect_iface() {
    local i
    i=$(ip -o -4 route show to default 2>/dev/null | awk '{print $5; exit}')
    [ -z "$i" ] && i=$(ip -o link show 2>/dev/null \
                       | awk -F': ' '$2!="lo"{print $2; exit}')
    printf '%s' "$i"
}

# Current primary IPv4 (first global address) — the admin URL's default host.
primary_ip() { hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | head -1; }

# A value install.sh wrote into .env.
env_value() { grep -E "^$1=" "${BUNDLE_DIR}/.env" 2>/dev/null | tail -1 | cut -d= -f2-; }

# =====================================================================
# Step 1 — hostname
# =====================================================================
step_hostname() {
    local current new
    current="$(hostname)"
    new=$(ask_input "This appliance's hostname.\nThe current value is filled in below — press Enter to keep it, or type a new one:" "$current") || return 0
    { [ -z "$new" ] || [ "$new" = "$current" ]; } && return 0
    if ! valid_hostname "$new"; then
        msgbox "Invalid hostname: '${new}'. Keeping '${current}'."
        return 0
    fi
    if [ "$DRY_RUN" = 1 ]; then warn "[dry-run] would set hostname to ${new}"; return 0; fi
    hostnamectl set-hostname "$new" && ok "Hostname set to ${new}"
}

# =====================================================================
# Step 2 — network (DHCP or static) → netplan
# =====================================================================
step_network() {
    local iface addr prefix gw dns d bad choice
    iface="$(detect_iface)"
    [ -z "$iface" ] && { msgbox "No network interface found — skipping network configuration."; return 0; }
    # In dry-run, write the generated netplan to a throwaway path and never apply it.
    [ "$DRY_RUN" = 1 ] && NETPLAN_FILE="$(mktemp "${TMPDIR:-/tmp}/okyouin-netplan-preview.XXXXXX")"

    if [ "$HAVE_TUI" = 1 ]; then
        choice=$(whiptail --title "$TITLE" --cancel-button "Skip" --notags --menu \
            "Network interface: ${iface}\n\nHow should it get its address?" 14 70 2 \
            "dhcp"   "Automatic (DHCP)" \
            "static" "Static IP address" 3>&1 1>&2 2>&3) || return 0
    else
        read -rp "Network for ${iface} — [dhcp]/static: " choice
        choice="${choice:-dhcp}"
    fi

    if [ "$choice" = "static" ]; then
        while :; do
            addr=$(ask_input "IPv4 address (e.g. 192.0.2.20):" "") || return 0
            valid_ipv4 "$addr" && break
            msgbox "'${addr}' is not a valid IPv4 address."
        done
        CONFIGURED_IP="$addr"   # the admin URL's host

        while :; do
            prefix=$(ask_input "Subnet prefix length (e.g. 24):" "24") || return 0
            valid_prefix "$prefix" && break
            msgbox "'${prefix}' is not a valid prefix (1-32)."
        done
        while :; do
            gw=$(ask_input "Default gateway — a router inside $(ipv4_net "$addr" "$prefix"); empty = no default route:" "") || return 0
            bad="$(gateway_problem "$addr" "$prefix" "$gw")"
            [ -z "$bad" ] && break           # empty (no default route) or a router in the subnet
            msgbox "$bad"
        done
        while :; do
            dns=$(ask_input "DNS servers (space/comma separated; 'none' for none):" "1.1.1.1 8.8.8.8") || return 0
            [ "$dns" = none ] && dns=""
            bad=""
            for d in $(printf '%s' "$dns" | tr ',' ' '); do valid_ipv4 "$d" || bad="${bad} ${d}"; done
            [ -z "$bad" ] && break
            msgbox "Not an IPv4 address:${bad}"
        done
        write_netplan_static "$iface" "$addr" "$prefix" "$gw" "$dns"
    else
        write_netplan_dhcp "$iface"
    fi

    if [ "$DRY_RUN" = 1 ]; then
        # Tall + scrollable so the full config is never clipped below the box edge.
        scrollbox "[dry-run] netplan NOT applied, and the shipped DHCP fallback ($(basename "$NETPLAN_FALLBACK")) was NOT retired. Generated config for ${iface}:

$(cat "$NETPLAN_FILE")"
        rm -f "$NETPLAN_FILE"
        return 0
    fi
    disable_netplan_fallback
    info "Applying network configuration..."
    if netplan apply 2>/tmp/netplan.err; then
        ok "Network applied on ${iface}"
    else
        # Said in a box, not a line the next dialog paints over; and the DHCP fallback comes
        # back, or the next boot has no valid network configuration at all.
        mv "$NETPLAN_FILE" "${NETPLAN_FILE}.rejected" 2>/dev/null
        [ -f "${NETPLAN_FALLBACK}.disabled" ] && mv "${NETPLAN_FALLBACK}.disabled" "$NETPLAN_FALLBACK"
        msgbox "The network configuration was NOT applied:\n\n$(head -c 400 /tmp/netplan.err 2>/dev/null)\n\nThe DHCP default is back. Re-run later: sudo okyouin-setup"
    fi
}

# Retire the shipped DHCP fallback once the operator has configured the network.
#
# This is NOT cosmetic. netplan merges by DEVICE ID, not by physical interface: the
# fallback declares the id 'all-ethernets' (match en*) while our file declares the id
# 'ens33', so they are two independent definitions and the 00/99 filename priority
# does NOT make ours win. Both get rendered, and systemd-networkd applies the FIRST
# matching .network in lexicographic order — '10-netplan-all-ethernets' sorts before
# '10-netplan-ens33', so DHCP silently overrode the operator's static address (taranac).
# Renaming the file out of the *.yaml glob leaves exactly one authoritative config.
disable_netplan_fallback() {
    [ -f "$NETPLAN_FALLBACK" ] || return 0
    mv "$NETPLAN_FALLBACK" "${NETPLAN_FALLBACK}.disabled" \
        && ok "Retired the DHCP fallback ($(basename "$NETPLAN_FALLBACK"))"
}

write_netplan_dhcp() {
    local iface="$1"
    cat > "$NETPLAN_FILE" <<EOF
# Generated by the OkYouIn setup wizard (firstboot.sh) — DHCP.
network:
  version: 2
  renderer: networkd
  ethernets:
    ${iface}:
      dhcp4: true
      dhcp6: false
EOF
    chmod 600 "$NETPLAN_FILE"
}

write_netplan_static() {
    local iface="$1" addr="$2" prefix="$3" gw="$4" dns="$5"
    local dns_list gw_block="" ns_block=""
    # xargs -r: an empty answer is no DNS at all, not one empty "- " entry (netplan refuses
    # that, and the whole static address with it — seen on ESXi).
    dns_list=$(printf '%s' "$dns" | tr ',' ' ' | xargs -r -n1 2>/dev/null \
               | sed 's/^/          - /' )
    if [ -n "$dns_list" ]; then
        ns_block="      nameservers:
        addresses:
${dns_list}"
    fi
    if [ -n "$gw" ]; then
        gw_block=$(cat <<EOF
      routes:
        - to: default
          via: ${gw}
EOF
)
    fi
    cat > "$NETPLAN_FILE" <<EOF
# Generated by the OkYouIn setup wizard (firstboot.sh) — static.
network:
  version: 2
  renderer: networkd
  ethernets:
    ${iface}:
      dhcp4: false
      dhcp6: false
      addresses:
        - ${addr}/${prefix}
${gw_block}
${ns_block}
EOF
    chmod 600 "$NETPLAN_FILE"
}

# =====================================================================
# Step 3 — timezone
# =====================================================================
# The full tzdata list, picked region → city (the same shape as the Debian/Ubuntu
# installer). Deliberately NOT a curated shortlist of "blessed" cities: every zone is
# equal here. OkYouIn's daily jobs run at HH:MM in the host's zone and its journals show
# times in it, so this answer matters (and an HA cluster wants the same zone everywhere).
list_timezones() { timedatectl list-timezones --no-pager 2>/dev/null; }

step_timezone() {
    local current tz region city
    current="$(timedatectl show -p Timezone --value 2>/dev/null || echo UTC)"
    [ -n "$current" ] || current="UTC"

    if [ "$HAVE_TUI" = 1 ] && [ -n "$(list_timezones | head -1)" ]; then
        local regions=() r
        # 'Etc' holds the POSIX offset pseudo-zones (Etc/GMT+5 …) — technical noise
        # for an operator, and UTC is already offered on its own above.
        while IFS= read -r r; do regions+=("$r" ""); done < <(
            list_timezones | grep '/' | cut -d/ -f1 | sort -u | grep -vx 'Etc')

        region=$(whiptail --title "$TITLE" --cancel-button "Skip" --menu \
            "Current timezone: ${current}\n\nSelect a region:" 20 60 10 \
            "UTC" "no offset" "${regions[@]}" 3>&1 1>&2 2>&3) || return 0

        if [ "$region" = "UTC" ]; then
            tz="UTC"
        else
            local cities=() c
            while IFS= read -r c; do cities+=("$c" ""); done < <(
                list_timezones | grep "^${region}/" | sed "s|^${region}/||" | sort)
            city=$(whiptail --title "$TITLE" --cancel-button "Back" --menu \
                "Region: ${region}\n\nSelect a city:" 20 60 12 \
                "${cities[@]}" 3>&1 1>&2 2>&3) || return 0
            tz="${region}/${city}"
        fi
    else
        tz=$(ask_input "Timezone (e.g. Europe/Lisbon):" "$current") || return 0
    fi
    [ -z "$tz" ] && return 0
    if [ "$DRY_RUN" = 1 ]; then warn "[dry-run] would set timezone to ${tz}"; return 0; fi
    if timedatectl set-timezone "$tz" 2>/dev/null; then
        ok "Timezone set to ${tz}"
    else
        msgbox "Unknown timezone '${tz}' — keeping ${current}."
    fi
}

# =====================================================================
# Step 3b — time servers (NTP)
# =====================================================================
# Out of the box chrony asks Ubuntu's public pool, and an appliance in a closed
# segment never reaches it: the clock free-runs and drifts, and on this product a
# wrong clock is not cosmetic — TOTP codes stop matching, TLS validity checks misfire,
# and the HA join refuses an unsynchronised clock. The operator's own servers go into
# a drop-in under /etc/chrony/sources.d, so the packaged chrony.conf (a conffile) is
# never edited.
#
# And Ubuntu's own pools are retired the moment the operator names servers — renamed
# past the *.sources glob, the way the wizard retires the netplan fallback. Keeping
# them "as a fallback" does not work on 26.04: they are NTS pools, and chrony would
# not select an unauthenticated server while authenticated ones are configured.
# Measured on taranac's 1.3.3 ISO in a closed segment: the operator's server answered
# every poll, sat in state W, and a clock 32 minutes off stayed off; with the pools
# retired chrony selected the server and stepped the clock within one burst. To bring
# the pools back, rename the .disabled file to its original name and
# `chronyc reload sources`.
NTP_SOURCES="/etc/chrony/sources.d/okyouin.sources"
NTP_POOLS="/etc/chrony/sources.d/ubuntu-ntp-pools.sources"

valid_ntp_host() { valid_ipv4 "$1" || [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]{0,251}[a-zA-Z0-9])?$ ]]; }

step_ntp() {
    command -v chronyc >/dev/null 2>&1 || [ "$DRY_RUN" = 1 ] || return 0
    local current keep servers s bad=""
    current="$(awk '$1 == "server" { printf "%s ", $2 }' "$NTP_SOURCES" 2>/dev/null)"
    if [ -n "${current}" ]; then keep="Leave empty to keep the current servers: ${current% }"
    else keep="Leave empty to keep the default (Ubuntu's public time servers)."; fi
    servers=$(ask_input "Time servers (NTP), separated by spaces — names or addresses.\n\nIn a closed network enter your own: the default public pool is unreachable there, and MFA codes and logs depend on an accurate clock.\n\n${keep}" "${current% }" 15) || return 0
    [ -z "$servers" ] && return 0
    for s in $servers; do valid_ntp_host "$s" || bad="${bad} ${s}"; done
    if [ -n "$bad" ]; then
        msgbox "Not a host name or IPv4 address:${bad}\n\nTime servers left unchanged."
        return 0
    fi
    if [ "$DRY_RUN" = 1 ]; then warn "[dry-run] would use time servers: ${servers} (and retire $(basename "$NTP_POOLS"))"; return 0; fi
    mkdir -p "$(dirname "$NTP_SOURCES")"
    { echo "# Written by the OkYouIn setup wizard (sudo okyouin-setup to change)."
      for s in $servers; do echo "server ${s} iburst"; done; } > "$NTP_SOURCES"
    [ -f "$NTP_POOLS" ] && mv "$NTP_POOLS" "${NTP_POOLS}.disabled"
    # A restart, not `reload sources`: the clock may be far off, and makestep only
    # steps on chronyd's first updates — a fresh start makes these the first.
    if systemctl restart chrony 2>/dev/null; then
        ok "Time servers: ${servers}"
    else
        warn "Time servers written to ${NTP_SOURCES}, but chrony did not restart."
    fi
}

# =====================================================================
# Step 4 — password for the OS user
# =====================================================================
step_password() {
    local p1 p2 required="" prompt
    # On the FIRST boot this box still carries the password baked into the published
    # image — everyone who downloaded the appliance knows it, so choosing a new one is
    # not optional. On a later re-run the operator already owns the machine, so the step
    # goes back to being skippable. (A dry-run previews, so it never forces.)
    [ -f "$DONE_MARKER" ] || required="yes"
    [ "$DRY_RUN" = 1 ] && required=""

    prompt="New password for the '${INSTALL_USER}' user (SSH login). At least 8 characters:"
    [ -n "$required" ] && prompt="Set a password for the '${INSTALL_USER}' user (SSH login).\nThis appliance ships with a publicly known default — it must be changed. At least 8 characters:"

    while :; do
        p1=$(ask_password "$prompt" "$required") || return 0
        if [ -z "$p1" ]; then
            if [ -n "$required" ]; then
                msgbox "A new password is required — the one this image shipped with is public."
                continue
            fi
            yesno "Leave the '${INSTALL_USER}' password unchanged?" && return 0
            continue
        fi
        if [ "${#p1}" -lt 8 ]; then
            msgbox "Password must be at least 8 characters."
            continue
        fi
        p2=$(ask_password "Repeat the new password:" "$required") || return 0
        if [ "$p1" != "$p2" ]; then
            msgbox "Passwords do not match — try again."
            continue
        fi
        break
    done
    if [ "$DRY_RUN" = 1 ]; then
        warn "[dry-run] would update the password for ${INSTALL_USER}"
        unset p1 p2; return 0
    fi
    # chpasswd also clears the expiry the golden image's hygiene set (chage -d 0).
    if printf '%s:%s' "$INSTALL_USER" "$p1" | chpasswd; then
        ok "Password updated for ${INSTALL_USER}"
    else
        msgbox "Failed to set the password for ${INSTALL_USER}."
    fi
    unset p1 p2
}

# =====================================================================
# Step 5 — install now, or exit to the shell
# =====================================================================
step_finish() {
    local choice
    # whiptail prints the TAG next to the item, so the tag is the first word the
    # operator reads: it answers the question the screen asks (taranac). No
    # "(recommended)": a witness or a joining node is not the lesser choice.
    if [ "$HAVE_TUI" = 1 ]; then
        choice=$(whiptail --title "$TITLE" --nocancel --menu \
            "The operating system is configured.\n\nWhat now?" 16 76 2 \
            "OkYouIn" "Install OkYouIn now, from this disk (offline)" \
            "Shell"   "Exit to the shell — over SSH (HA node, witness, Oky-Gate)" \
            3>&1 1>&2 2>&3) || choice="Shell"
    else
        read -rp "What now — [OkYouIn] install / Shell: " choice
        choice="${choice:-OkYouIn}"
    fi
    case "$choice" in
        [Oo]k[Yy]ou[Ii]n|okyouin|install) choice="install" ;;
        *)                                choice="shell" ;;
    esac

    if [ "$DRY_RUN" = 1 ]; then
        if [ "$choice" = "install" ]; then
            gather_details   # preview the detail screen; applies nothing
            scrollbox "[dry-run] Would now run, as ${INSTALL_USER}, in ${BUNDLE_DIR}:

  OKYOUIN_CHGRP_IMAGE=$(api_image) SKIP_PULL=1 INITIAL_ADMIN_USERNAME=${A_ADMIN_USER} ./install.sh

(offline, from the images preloaded on this disk; .env and secrets/master_key
get the api's group through a one-off container of that image BEFORE the first
start), then as root ./install.sh --no-start (the documented repair, if needed).

Nothing was installed. On a real run the stack would come up and a final
screen would show https://$(admin_host)$(admin_port_suffix) with the admin username, the
generated password and the reset-password hint."
        else
            # Show the REAL hand-off screen: it only prints, so a preview that skipped
            # it would hide the one screen that operator actually reads.
            show_shell_handoff
            printf '   %s[dry-run] Nothing was applied, the service is still armed, and no%s\n' "${c_dim}" "${c_reset}"
            printf '   %sdone-marker was written.%s\n\n' "${c_dim}" "${c_reset}"
        fi
        return 0
    fi

    mark_done   # OS is configured either way; do not nag on the next boot

    if [ "$choice" = "install" ]; then
        run_install
    else
        show_shell_handoff
    fi
}

# The admin URL's host and port: the static address just entered, else this machine's IP;
# the port install.sh wrote (OKYOUIN_HTTPS_PORT), shown only when it is not 443.
admin_host() { printf '%s' "${CONFIGURED_IP:-$(primary_ip)}"; }
admin_port_suffix() {
    local p; p="$(env_value OKYOUIN_HTTPS_PORT)"
    [ -n "$p" ] && [ "$p" != 443 ] && printf ':%s' "$p"
    return 0
}

# The shell screen hands over to SSH ON PURPOSE and asks nothing here: joining an HA
# cluster needs a pasted token and the cluster's address, and a witness needs files over
# SCP — miserable on a hypervisor console, trivial over SSH (taranac's module hand-off).
# Every line stays within 66 characters for /opt/okyouin: the 74-column box shows 70, and
# a longer line wraps to column 0 ("witness" and "(witness-join.sh)" once did).
show_shell_handoff() {
    local ip
    ip="$(admin_host)"

    local msg="Exit to the shell — configure over SSH

OkYouIn is NOT installed on this appliance yet. Continue over SSH:

  ssh ${INSTALL_USER}@${ip:-<this appliance>}

  · single server, later:  sudo okyouin-setup  (choose OkYouIn)
                           or  ./okyouin install  in ${BUNDLE_DIR}
  · HA cluster node:       install OkYouIn first (as above), then
                           join it as ${BUNDLE_DIR}/HA.md describes
  · HA witness:            do NOT install OkYouIn; follow the
                           witness join in ${BUNDLE_DIR}/HA.md
                           (witness-join.sh)
  · Oky-Gate (DMZ):        do NOT install OkYouIn; run the command
                           the core shows (Settings > Oky-Gate):
                           ./okyouin gate install <join code>
                           in ${BUNDLE_DIR}
                           (gate/oky-gate-install.sh)

Every image is already on this disk: ./okyouin install uses
them (nothing is downloaded); where the guide gives --images to
another tool, SKIP_PULL=1 does the same here; the gate
installer finds them by itself."

    # The same protections as the completion screen: it is the ONLY thing that tells
    # this operator where to go next, and printing is not showing. On taranac it only
    # printed, and the unit's stop + getty buried it within a second.
    silence_console
    # Drain keys typed during the menu, or a stray Enter dismisses the box unread.
    read -rsn 10000 -t 0.1 _ 2>/dev/null || true

    if [ "$HAVE_TUI" = 1 ]; then
        textbox_tui "$msg"
        clear   # drop the leftover dialog art; the login prompt lands on a clean console
    fi
    # Reprint as plain text (a serial console, a --dry-run); on tty1 the getty that follows
    # clears it (TTYVTDisallocate, kept on purpose). The pointers are in the bundle's HA.md.
    banner
    printf '%s\n\n' "$msg"
}

# The one answer install.sh would otherwise ask for, so it runs non-interactively. Sets
# A_ADMIN_USER. The admin URL is this appliance's address (install.sh has no question
# about it: the console's certificate is a temporary self-signed one until an operator
# installs theirs in Settings > General).
gather_details() {
    local u
    while :; do
        u=$(ask_input "Initial admin username (lowercase letters, digits and . _ @ -):" "${A_ADMIN_USER}") || u="${A_ADMIN_USER}"
        u="$(printf '%s' "${u:-admin}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
        valid_admin_user "$u" && break
        msgbox "'${u}' is not a valid username: lowercase letters, digits and . _ @ -, starting with a letter or digit."
    done
    A_ADMIN_USER="$u"
}

# Final screen: the real generated credentials, read back from the .env install.sh
# wrote (INITIAL_ADMIN_USERNAME / INITIAL_ADMIN_PASSWORD — the same values its own summary
# prints) + the CLI password-reset hint. Shown after install.sh finishes.
#
# The password is printed in full, deliberately (taranac): it is generated, it belongs to a
# box the operator is sitting in front of, and the account must change it at the first
# login. The file is named as a fallback for the operator who walks away first.
show_completion() {
    local env="${BUNDLE_DIR}/.env" user pass
    user="$(env_value INITIAL_ADMIN_USERNAME)"; [ -n "$user" ] || user="${A_ADMIN_USER}"
    pass="$(env_value INITIAL_ADMIN_PASSWORD)"

    local url msg
    url="https://$(admin_host)$(admin_port_suffix)"
    msg="OkYouIn is installed and starting up (the first start migrates
the database: give it a minute).

  Console:   ${url}
  Username:  ${user}
  Password:  ${pass:-<see ${env}>}

Write the password down now. OkYouIn asks you to change it at the
first login; it is also stored in ${env}
as INITIAL_ADMIN_PASSWORD (delete that line afterwards).
This screen is cleared when you close it; to see the login again:
  sudo grep '^INITIAL_ADMIN_' ${env}

Copy ${BUNDLE_DIR}/secrets/master_key off this appliance:
every secret and every backup is encrypted with it.

Forgot the admin password later? Over SSH or on this console:
  cd ${BUNDLE_DIR}
  ./okyouin reset-password ${user}"

    # Re-assert the console mute right before the one screen that must survive: the
    # install's noisiest minute is its last one.
    silence_console
    # Drain anything typed while the stack was installing — a buffered Enter would
    # dismiss this dialog before it is read (seen on taranac's appliances).
    read -rsn 10000 -t 0.1 _ 2>/dev/null || true

    if [ "$HAVE_TUI" = 1 ]; then
        textbox_tui "$msg"
        clear   # drop the leftover dialog art; the login prompt lands on a clean console
    fi
    # Reprint as plain text (a serial console, a --dry-run). On tty1 the getty that follows
    # clears the screen (TTYVTDisallocate — kept on purpose: no session output stays on the
    # console), which is why the text above says how to print the login again.
    printf '\n%s\n\n' "$msg"
}

# The bundle must be WRITABLE BY THE INSTALL USER: install.sh runs as that user and writes
# .env and secrets/ into it. It arrives in the golden image by rsync/scp as root, and -a
# keeps the SOURCE's numeric owner — a uid this appliance may not have (seen in the field:
# no .env written, not one container started, under a wizard that announced success).
# Repair it rather than refuse — only on a FIRST install (no .env yet).
ensure_bundle_writable() {
    local uid owner
    uid=$(id -u "$INSTALL_USER" 2>/dev/null) || return 0
    owner=$(stat -c '%u' "$BUNDLE_DIR" 2>/dev/null) || return 0
    [ "$owner" = "$uid" ] && return 0
    [ -f "${BUNDLE_DIR}/.env" ] && return 0
    warn "${BUNDLE_DIR} is not owned by ${INSTALL_USER} (uid ${owner}) — the installer could not write to it."
    if chown -R "${INSTALL_USER}:${INSTALL_USER}" "$BUNDLE_DIR" 2>/dev/null; then
        ok "Bundle ownership repaired (${INSTALL_USER})"
    else
        die "could not give ${INSTALL_USER} ownership of ${BUNDLE_DIR} — install cannot proceed."
    fi
}

# The release's api image, preloaded on this disk (install.sh's default prefix + the bundle's
# VERSION). Empty without a VERSION: install.sh then simply skips the container step.
api_image() {
    local v
    v="$(head -1 "${BUNDLE_DIR}/VERSION" 2>/dev/null | tr -d '[:space:]')"
    if [ -n "$v" ]; then printf '%s' "${OKYOUIN_IMAGE_PREFIX:-ghcr.io/taranaclabs/okyouin}-api:${v}"; fi
}

# Install failed. Say so on the screen that would otherwise have claimed success.
show_install_failed() {  # $1 exit status  $2 one-line reason
    local msg="The OkYouIn installer did NOT finish (exit ${1}).

${2}

The installer's own output is on this console, above this box — its
last lines name the cause, what is wrong and how to fix it.

When it is fixed, run the install again (it continues an unfinished one):
  sudo okyouin-setup

Or by hand, as ${INSTALL_USER}:
  cd ${BUNDLE_DIR} && ./okyouin install"

    silence_console
    read -rsn 10000 -t 0.1 _ 2>/dev/null || true
    if [ "$HAVE_TUI" = 1 ]; then
        textbox_tui "$msg"
        clear
    fi
    printf '\n%s\n\n' "$msg"
}

run_install() {
    clear
    banner
    if [ ! -x "${BUNDLE_DIR}/install.sh" ]; then
        die "install.sh not found in ${BUNDLE_DIR} — cannot install. Exit to a shell and check the bundle."
    fi
    ensure_bundle_writable
    gather_details
    info "Launching the OkYouIn installer (offline, using the preloaded images)."
    printf '   Console administrator: %s%s%s\n\n' "${c_bold}" "$A_ADMIN_USER" "${c_reset}"
    # install.sh runs as the docker-group user (not root): it owns .env and secrets/ and
    # runs ./okyouin afterwards. Only its documented parameters: SKIP_PULL=1 (every image is
    # on this disk; a missing one is a refusal naming it, never a download) and the
    # pre-seeded admin username. stdin is /dev/null, so it can stop on no prompt — not even
    # sudo's. OKYOUIN_CHGRP_IMAGE names the preloaded api image (as ha-join.sh does): install.sh
    # gives .env and secrets/master_key the files group / mode 640 through a one-off root container
    # of it BEFORE the stack's first start, so the first (scheduled) backup already carries
    # .env (an ISO install once lacked it and "Backup without the host's .env" fired on a new appliance).
    # The files group itself (OkYouIn's own host group, not the raw gid 999 =
    # systemd-journal) needs root to create: THIS wizard creates it first, install.sh finds it.
    if [ -f "${BUNDLE_DIR}/lib/env-secrets.sh" ]; then
        # shellcheck source=SCRIPTDIR/env-secrets.sh
        ( . "${BUNDLE_DIR}/lib/env-secrets.sh"; resolve_files_group ) || true
    fi
    local rc=0
    su - "$INSTALL_USER" -c "cd '${BUNDLE_DIR}' && OKYOUIN_CHGRP_IMAGE='$(api_image)' SKIP_PULL=1 INITIAL_ADMIN_USERNAME='${A_ADMIN_USER}' ./install.sh" \
        </dev/null || rc=$?

    # Judge the install by its exit status AND by its one indispensable artefact (taranac).
    if [ "$rc" -ne 0 ]; then
        show_install_failed "$rc" "The installer stopped with an error."
        return 1
    fi
    if [ ! -f "${BUNDLE_DIR}/.env" ]; then
        show_install_failed 0 "It reported success but wrote no ${BUNDLE_DIR}/.env,
so there are no credentials and no configuration to start from."
        return 1
    fi

    # Should the one-off container not have done it (image missing, docker refused), .env
    # and secrets/master_key are left 600 / 644 with a hint. THIS wizard is root: its
    # documented repair is a re-run as root (./install.sh --no-start checks the
    # configuration, starts nothing, regenerates nothing, and sets the files group / mode 640;
    # silent when they are already right).
    if ( cd "${BUNDLE_DIR}" && ./install.sh --no-start </dev/null >/tmp/okyouin-install-rerun.log 2>&1 ); then
        ok "secrets/master_key: group of the api container, mode 640"
    else
        warn "the root re-run of install.sh --no-start did not finish (see /tmp/okyouin-install-rerun.log);"
        warn "the stack runs; the master key stays mode 644 inside secrets/ (mode 700)."
    fi

    show_completion
}

mark_done() {
    mkdir -p "$STATE_DIR"
    : > "$DONE_MARKER"
    systemctl disable okyouin-firstboot.service >/dev/null 2>&1 || true
}

# =====================================================================
# Main
# =====================================================================
main() {
    for arg in "$@"; do
        case "$arg" in
            --dry-run) DRY_RUN=1 ;;
            -h|--help) sed -n '3,31p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
            *)         die "unknown argument: ${arg} (supported: --dry-run)" ;;
        esac
    done
    if [ "$DRY_RUN" = 1 ]; then TITLE="${TITLE}  [DRY-RUN]"; fi

    # A dry run applies nothing, so it needs no root (and walks the screens anywhere).
    if [ "$(id -u)" -ne 0 ] && [ "$DRY_RUN" != 1 ]; then
        die "firstboot must run as root (it configures the OS). Try: sudo okyouin-setup"
    fi

    trap restore_console EXIT
    silence_console

    clear 2>/dev/null || true
    banner
    if [ "$DRY_RUN" = 1 ]; then
        warn "DRY-RUN — every screen is shown, but nothing is applied and the service stays armed."
    fi
    if [ "$HAVE_TUI" = 1 ]; then
        whiptail --title "$TITLE" --msgbox \
"Welcome to OkYouIn.\n\nThis short wizard configures the appliance's operating \
system — hostname, network, timezone, time servers and the login password — and can then \
install OkYouIn from the images already on this appliance.\n\nUse Tab / arrows to \
move, Enter to select. On any step, 'Skip' keeps the current value." 16 72 || true
    else
        info "OkYouIn first-boot setup (plain-text mode)."
    fi

    step_hostname
    step_network
    step_timezone
    step_ntp
    step_password
    step_finish
}

# Sourced (tests/test_ova.sh reads single screens), main does not run.
[ "${BASH_SOURCE[0]}" = "$0" ] && main "$@"
