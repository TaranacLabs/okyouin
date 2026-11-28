#!/usr/bin/env bash
# =============================================================================
# ha-join-common.sh — the JOINING machine's half of the join channel (B-092, stage HA-07).
# A library: sourced by ha-join.sh (a database node) and witness-join.sh (the witness), never
# run. The server half is cluster-broker.py; its docstring is the contract, and every constant
# below must match it bit for bit (tests/test_ha_join.sh checks both against the broker's own
# hkdf() and wrap_secret()).
#
# DEVIATION from taranac, which copies this code into both scripts so that a witness host
# needs no second file: an OkYouIn witness is set up from the same release bundle as a
# database node (it needs docker-compose.witness.yml, ha-etcd-ca.sh and ha-probe.sh from it
# anyway), so one copy is one place to get it right.
#
# What a caller sets before it sources this: JOIN_TAG (the prefix of every line). After:
# BROKER, TOKEN, PIN (from its arguments), then join_work_dir, broker_pin, broker_post …
# The token never reaches an argv: it goes to python through the environment, and to curl
# only as a derived value inside a 0600 config file.
# =============================================================================
# The variables below are read by the scripts that source this file.
# shellcheck disable=SC2034

JOIN_INFO_AUTH="okyouin-ha-join-auth-v1"
JOIN_INFO_WRAP="okyouin-ha-join-wrap-v1"
JOIN_AUTH_HEADER="X-OkYouIn-Join-Auth"
JOIN_TAG="${JOIN_TAG:-join}"

WORK=""            # private scratch dir (curl config, the fetched certificate, staged files)
BROKER=""; TOKEN=""; PIN=""
BROKER_READY=0     # 1 once the certificate is pinned and the broker may be spoken to
BROKER_SPKI=""     # base64 sha256 of the pinned certificate's public key, for curl
AUTH_B64=""        # the X-OkYouIn-Join-Auth value (HKDF of the token, never the token)
COMPLETE_SENT=0    # /join/complete is mandatory and sent exactly once
BROKER_RESP=""
CHANGED=0          # 1 from the first change on this host on (the broker keeps waiting before it)
STATE_NOTE="Nothing on this host was changed."
STEP_N=0; STEP=""

# ── Narration: every step says what it is about to do, before it does it ──────
step() { STEP_N=$((STEP_N + 1)); STEP="$*"; printf '%s: [%d] %s …\n' "${JOIN_TAG}" "${STEP_N}" "${STEP}"; }
ok()   { printf '%s:     ✓ %s\n' "${JOIN_TAG}" "$*"; }
note() { printf '%s:     · %s\n' "${JOIN_TAG}" "$*"; }
info() { printf '%s:     %s\n' "${JOIN_TAG}" "$*"; }   # images.sh speaks through info / ok
warn() { printf '%s: ⚠ %s\n' "${JOIN_TAG}" "$*" >&2; }
# fail <what, why, how> — the step it stopped at and the state of this host come with it.
fail() {
  [ -z "${STEP}" ] || printf '%s: FAILED at step [%d] %s\n' "${JOIN_TAG}" "${STEP_N}" "${STEP}" >&2
  printf '%s: ✗ %s\n' "${JOIN_TAG}" "$*" >&2
  [ -z "${STATE_NOTE}" ] || printf '%s: %s\n' "${JOIN_TAG}" "${STATE_NOTE}" >&2
  exit "${FAIL_RC:-1}"
}
# The first change on this host: from here a failure ends the broker too.
changing() { CHANGED=1; STATE_NOTE="$*"; }

join_bundle_version() { head -1 "${HERE}/VERSION" 2>/dev/null | tr -d '[:space:]' || true; }

join_work_dir() {
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/${JOIN_TAG}.XXXXXX")"
  chmod 700 "${WORK}"
}

# ── Arguments of the channel ───────────────────────────────────────────────────
join_check_channel_args() {  # <the broker command name for the cure>
  local admit="$1"
  [ -n "${BROKER}" ] || fail "missing --broker <host>:<port>. On a database node of the cluster run
    ${admit}
  it prints the whole command for this machine, address included."
  case "${BROKER}" in
    *:[0-9]*) ;;
    *) fail "--broker must be <host>:<port>, e.g. --broker 192.0.2.40:9443 (got '${BROKER}'). Copy the command the broker printed." ;;
  esac
  [ -n "${TOKEN}" ] || fail "missing --token <secret> — it is in the command the broker printed (${admit})."
  [ -n "${PIN}" ] || fail "missing --pin sha256:<fingerprint>. The broker prints it on its console; it is what makes this
  channel safe to carry the cluster's keys. Copy the whole printed command (${admit})."
  case "${PIN}" in
    sha256:*|SHA256:*) ;;
    *) fail "--pin must look like 'sha256:<64 hex characters>' (got '${PIN}'). Copy the whole command the broker printed." ;;
  esac
  printf '%s' "${PIN}" | sed -e 's/^sha256://I' -e 's/[: ]//g' | grep -qiE '^[0-9a-f]{64}$' \
    || fail "--pin does not hold a 64-character sha256 hex digest (got '${PIN}'). Copy the whole command the broker printed."
}

# Everything the channel needs on this host, checked before anything is contacted.
join_require_tools() {
  command -v docker >/dev/null 2>&1 || fail "docker is not installed on this host. Install Docker Engine with the compose plugin, then run the same command again."
  docker version >/dev/null 2>&1 || fail "cannot reach the Docker daemon (run as root, or as a member of the docker group), then run the same command again."
  docker compose version >/dev/null 2>&1 || fail "the docker compose plugin is not available on this host. Install it (docker-compose-plugin), then run the same command again."
  command -v openssl >/dev/null 2>&1 || fail "openssl is not installed on this host; the broker's certificate is pinned with it. Install it (apt-get / dnf install openssl), then run the same command again."
  command -v curl >/dev/null 2>&1 || fail "curl is not installed on this host. Install it (apt-get / dnf install curl), then run the same command again."
  command -v python3 >/dev/null 2>&1 || fail "python3 is not installed on this host. Install it (apt-get / dnf install python3), then run the same command again."
  curl --help all 2>/dev/null | grep -q -- '--pinnedpubkey' \
    || fail "this host's curl has no --pinnedpubkey, so the requests after the fingerprint check could not be bound
  to the certificate that was checked. Upgrade curl (7.39 or newer), then run the same command again."
  python3 -c 'from cryptography.hazmat.primitives.ciphers.aead import AESGCM' 2>/dev/null \
    || fail "python3-cryptography is not installed on this host, and the cluster's keys arrive wrapped (AES-256-GCM).
  Install it, then run the same command again:
    sudo apt-get install -y python3-cryptography     # Debian / Ubuntu
    sudo dnf install -y python3-cryptography         # RHEL / Fedora / Rocky"
}

# ── The clock: synchronised, or explicitly vouched for ─────────────────────────
# etcd leases, Patroni's leader key, TLS validity and every TOTP code assume the nodes'
# clocks agree. NTPSynchronized=no (or unknown: no timedatectl) is a refusal; a host whose
# time is kept by other means (a hypervisor) is vouched for by parameter.
join_check_clock() {  # <the operator's override flag was given: 1/"">
  local synced; synced="$(hc_clock_synced)"
  if [ "${synced}" = yes ]; then ok "the system clock is NTP-synchronised"; JOIN_CLOCK=ntp; return 0; fi
  if [ -n "$1" ]; then
    warn "the clock is not reported as NTP-synchronised (timedatectl: ${synced:-unknown}); going on because --accept-unsynced-clock was given"
    JOIN_CLOCK="unverified (--accept-unsynced-clock)"; return 0
  fi
  fail "this host's clock is not NTP-synchronised (timedatectl NTPSynchronized=${synced:-unknown}).
  Why: etcd leases, Patroni's leader lock, TLS certificates and one-time codes all assume the cluster's
  clocks agree; a drifting node fails over or refuses logins for no visible reason.
  How: enable time synchronisation and wait until it says yes, then run the same command again:
      sudo timedatectl set-ntp true      ·      timedatectl show -p NTPSynchronized
  If the time is kept by other means (e.g. the hypervisor) and you have checked it, add
      --accept-unsynced-clock"
}

# ── The broker protocol ───────────────────────────────────────────────────────
# RFC 5869 HKDF-SHA256, empty salt — cluster-broker.py hkdf(). stdlib only.
hkdf_b64() {  # <token> <info-label> → base64 of the 32-byte derived key
  HKDF_TOKEN="$1" HKDF_INFO="$2" python3 - <<'PY'
import base64, hashlib, hmac, os, sys

token = os.environ["HKDF_TOKEN"].encode()
info = os.environ["HKDF_INFO"].encode()
prk = hmac.new(b"\x00" * hashlib.sha256().digest_size, token, hashlib.sha256).digest()
out, block, counter = b"", b"", 1
while len(out) < 32:
    block = hmac.new(prk, block + info + bytes([counter]), hashlib.sha256).digest()
    out += block
    counter += 1
sys.stdout.write(base64.b64encode(out[:32]).decode())
PY
}

# AES-256-GCM under HKDF(token, "…wrap-v1") of base64(nonce || ciphertext || tag) —
# cluster-broker.py wrap_secret. RAW BYTES on stdout (redirect into a file: a $(…) capture
# would mangle a binary payload). The derivation is repeated, not called: a decryption key
# handed back through the shell would sit in another process's environment for no benefit.
unwrap_secret() {  # <token> <base64-blob>  → plaintext bytes on stdout
  UNWRAP_TOKEN="$1" UNWRAP_BLOB="$2" python3 - <<'PY'
import base64, hashlib, hmac, os, sys

try:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
except ImportError:
    sys.stderr.write("python3-cryptography is not installed on this host; install it (python3-cryptography) and run the same command again.\n")
    raise SystemExit(3)

token = os.environ["UNWRAP_TOKEN"].encode()
info = b"okyouin-ha-join-wrap-v1"
prk = hmac.new(b"\x00" * hashlib.sha256().digest_size, token, hashlib.sha256).digest()
out, block, counter = b"", b"", 1
while len(out) < 32:
    block = hmac.new(prk, block + info + bytes([counter]), hashlib.sha256).digest()
    out += block
    counter += 1
try:
    blob = base64.b64decode(os.environ["UNWRAP_BLOB"], validate=True)
    if len(blob) < 12 + 16:
        raise ValueError("blob shorter than nonce + tag")
    plain = AESGCM(out[:32]).decrypt(blob[:12], blob[12:], None)
except Exception:
    # GCM authenticates: this is a WRONG TOKEN or a tampered payload, not a damaged file.
    sys.stderr.write(
        "the wrapped secret did not decrypt or did not authenticate: the token on this machine is not the one the\n"
        "broker was started with. Copy the command the broker printed again, in full.\n"
    )
    raise SystemExit(4)
sys.stdout.buffer.write(plain)
PY
}

# Pinning: prove WHO answers before saying anything to it. The pin covers the certificate's
# DER, as the broker prints it; every later request is bound to the same public key with
# curl's pinnedpubkey (not to a CA or a host name: the operator may edit the address).
broker_pin() {  # <the broker command for the cure>
  local admit="$1" host="${BROKER%:*}" port="${BROKER##*:}" got want
  local -a sni=()
  case "${host}" in *[!0-9.]*) sni=(-servername "${host}") ;; esac   # SNI is DNS-only
  openssl s_client -connect "${host}:${port}" ${sni[0]+"${sni[@]}"} </dev/null 2>/dev/null \
    | openssl x509 -outform DER > "${WORK}/broker.der" 2>/dev/null || true
  [ -s "${WORK}/broker.der" ] || fail "could not read a TLS certificate from ${BROKER}.
  The broker is one-shot: it exits when its time runs out or a join ends. Start it again on the node that
  admits (${admit}) and use the command it prints; check that this machine reaches ${BROKER} (firewall: tcp/${port})."
  got="$(sha256sum "${WORK}/broker.der" | cut -d' ' -f1)"
  want="$(printf '%s' "${PIN}" | sed -e 's/^sha256://I' -e 's/[: ]//g' | tr 'A-Z' 'a-z')"
  if [ "${got}" != "${want}" ]; then
    fail "the certificate presented by ${BROKER} does NOT match --pin.
      expected (--pin) : sha256:${want}
      presented        : sha256:${got}
  Nothing was sent: this machine disclosed neither the token nor anything derived from it.
  Exactly two things cause this: the address is not the machine you think (check --broker against the
  printed command, port included), or something between here and there terminates TLS (a proxy, an
  inspecting firewall). Neither is safe to click through: this channel carries the cluster's keys.
  A broker started again prints a NEW pin: use the command on its console now."
  fi
  BROKER_SPKI="$(openssl x509 -inform DER -in "${WORK}/broker.der" -pubkey -noout \
                 | openssl pkey -pubin -outform DER 2>/dev/null \
                 | openssl dgst -sha256 -binary | base64 | tr -d '\n')"
  [ -n "${BROKER_SPKI}" ] || fail "could not extract the broker certificate's public key (openssl too old?)."
  AUTH_B64="$(hkdf_b64 "${TOKEN}" "${JOIN_INFO_AUTH}")"
  [ -n "${AUTH_B64}" ] || fail "could not derive the join authenticator (python3)."
  BROKER_READY=1
}

json_field() {  # <file> <key> → value on stdout, "" when absent
  JSON_FILE="$1" JSON_KEY="$2" python3 - <<'PY'
import json, os, sys

try:
    with open(os.environ["JSON_FILE"], encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    raise SystemExit(0)
value = data.get(os.environ["JSON_KEY"]) if isinstance(data, dict) else None
sys.stdout.write("" if value is None else str(value))
PY
}

# One POST. URL, auth header and body go through a 0600 curl CONFIG FILE, never argv. Sets
# BROKER_RESP to the response body file; a non-2xx is a failure carrying the broker's words.
broker_post() {  # <path> <json-body> [<the broker command for the cure>]
  local path="$1" body="$2" admit="${3:-the broker}" cfg="${WORK}/curl.cfg" req="${WORK}/req.json" rc=0 code
  BROKER_RESP="${WORK}/resp.json"
  ( umask 077; printf '%s' "${body}" > "${req}"; : > "${cfg}" )
  {
    printf 'url = "https://%s%s"\n' "${BROKER}" "${path}"
    printf 'request = "POST"\n'
    printf 'header = "Content-Type: application/json"\n'
    printf 'header = "%s: %s"\n' "${JOIN_AUTH_HEADER}" "${AUTH_B64}"
    printf 'data-binary = "@%s"\n' "${req}"
    printf 'output = "%s"\n' "${BROKER_RESP}"
    printf 'write-out = "%%{http_code}"\n'
    printf 'pinnedpubkey = "sha256//%s"\n' "${BROKER_SPKI}"
    printf 'insecure\n'            # the pin is the trust anchor, not a CA or a host name
    printf 'silent\nshow-error\n'
    printf 'max-time = 300\n'
  } >> "${cfg}"
  : > "${BROKER_RESP}"
  code="$(curl -K "${cfg}" 2>"${WORK}/curl.err")" || rc=$?
  if [ "${rc}" -ne 0 ]; then
    case "${rc}" in
      90|60|58|35|77) fail "the broker at ${BROKER} no longer presents the pinned certificate (curl exit ${rc}).
  A broker mints a NEW certificate every time it starts: use the --pin of the command on its console now.
  $(cat "${WORK}/curl.err" 2>/dev/null)" ;;
      *) fail "could not reach ${BROKER}${path} (curl exit ${rc}): $(cat "${WORK}/curl.err" 2>/dev/null)
  If the broker timed out, start it again (${admit}) and run the command it prints." ;;
    esac
  fi
  case "${code}" in
    2??) return 0 ;;
    401) fail "the broker rejected this machine's credentials (401): the token here is not the one it was started with.
  Copy the whole command it printed (the token is long and easy to truncate). To compare without guessing:
      ./${JOIN_TAG}.sh --token <secret> --print-auth      and the broker's console" ;;
    *)   fail "the broker answered ${code} for ${path}: $(json_field "${BROKER_RESP}" error || true)" ;;
  esac
}

# The broker's only truthful ending is this machine reporting one. Before the first change
# (CHANGED=0) a failure says changed=false, and the broker keeps waiting for the same command.
broker_complete() {  # <true|false> [detail]
  [ -n "${BROKER}" ] && [ "${BROKER_READY}" -eq 1 ] && [ "${COMPLETE_SENT}" -eq 0 ] || return 0
  COMPLETE_SENT=1
  local body
  body="$(OKV="$1" DET="${2:-}" CHG="${CHANGED}" VER="$(join_bundle_version)" python3 -c '
import json, os, sys
sys.stdout.write(json.dumps({"ok": os.environ["OKV"] == "true", "detail": os.environ["DET"],
                             "changed": os.environ["CHG"] == "1", "version": os.environ["VER"]}))
')"
  # Best effort: a broker that already gave up must not turn the outcome into a second error.
  broker_post /join/complete "${body}" >/dev/null 2>&1 || true
}

# ── etcd from a throwaway container (this host's etcd is not running yet) ────
JOIN_ETCDCTL_MOUNT=(); JOIN_ETCDCTL_TLS=()
join_etcdctl_tls() {  # <dir holding ca.crt>
  JOIN_ETCDCTL_MOUNT=(-v "$1:/tls:ro"); JOIN_ETCDCTL_TLS=(--cacert=/tls/ca.crt)
}
join_etcdctl() {  # <image> <endpoint> <etcdctl args…>
  local image="$1" ep="$2"; shift 2
  docker run --rm ${JOIN_ETCDCTL_MOUNT[@]+"${JOIN_ETCDCTL_MOUNT[@]}"} "${image}" etcdctl --endpoints="${ep}" \
    ${JOIN_ETCDCTL_TLS[@]+"${JOIN_ETCDCTL_TLS[@]}"} --dial-timeout=5s --command-timeout=10s "$@" </dev/null
}

# The member list the joining etcd must start with: what `member add` printed as
# ETCD_INITIAL_CLUSTER (the LIVE ring plus this member) — never the declared list, which may
# name members that are not in the ring (ha-convert.sh drops the unstarted ones).
# DEVIATION from taranac (which starts the joiner with the declared list: with a second
# declared node not joined yet, etcd refuses it as "member count is unequal").
join_ring_from_add() {  # <member add output>
  printf '%s\n' "$1" | sed -n 's/^ETCD_INITIAL_CLUSTER="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' | tail -1
}
# The same from `member list` (a re-run: this member was added before). Lines:
#   <id>, <started|unstarted>, <name>, <peer urls>, <client urls>, <learner>
join_ring_from_list() {  # <member list output> <this member's name> <this member's peer url>
  printf '%s\n' "$1" | awk -F', ' -v me="$2" -v mine="$3" '
    NF >= 4 { n = $3; p = $4; if (p == mine) n = me; if (n == "") next
              out = out (out == "" ? "" : ",") n "=" p }
    END { print out }'
}

# The address is this host's (2), or "cannot tell" (2 — never a refusal on its own).
join_address_is_local() {  # <address> → 0 local, 1 not local, 2 cannot tell
  local a="$1" have
  command -v ip >/dev/null 2>&1 || return 2
  have="$(ip -o -4 addr show 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4 }')"
  [ -n "${have}" ] || return 2
  case "${a}" in *[!0-9.]*) return 2 ;; esac   # a DNS name: cannot tell from the interfaces
  printf '%s\n' "${have}" | grep -qxF -- "${a}" && return 0
  return 1
}
