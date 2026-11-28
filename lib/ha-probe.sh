#!/usr/bin/env bash
# =============================================================================
# ha-probe.sh — "can THIS host reach THAT port, the way the product will?" asked by
# DOING it, from the network the product's containers use (B-092). Port of taranac
# deploy/dist/ha-probe.sh (develop 522f14470). Sourced by ha-convert.sh (HA-06); the
# join scripts (HA-07) and diagnose --ha (HA-19) source it too. Never run on its own.
#
# WHY A CHECK IS AN ACTION HERE (taranac's field cases, 1.3.2)
#   · a replica's clone looped on `password authentication failed for user "replicator"`
#     AFTER its database had been discarded: nothing had ever logged in with .env's value;
#   · a host firewall admitting only the LAN dropped the Docker network's own traffic to
#     this host's LAN address (the "hairpin"): Patroni dials ETCD_HOSTS — this node's own
#     NODE_ADDRESS:2379 among them — and its own NODE_ADDRESS:8008 from that network, and
#     every check made from the host itself passed;
#   · a "can reach" that was a CIDR comparison: no packet ever left.
# So each function starts a throwaway container on `okyouin_default` (the network the api
# and the database are on) and performs the real operation: a psql login, a TCP connect,
# an HTTP GET, an etcd health call.
#
# THE CONTRACT
#   Every probe sets PROBE_CLASS (ok | refused | timeout | filtered | auth | hba | nologin
#   | other) and PROBE_DETAIL (the tool's own words, printed with every refusal) and
#   returns 0 only for ok. ha_probe_cure turns a class into one line of cure. What a
#   failure MEANS is the caller's call.
#
# The probe image is the standalone database image (POSTGRES_IMAGE, default
# <OKYOUIN_IMAGE_PREFIX>-postgres:16-alpine, the stock image under OkYouIn's name): on every
# node by construction (the release archive carries it). It
# has psql, busybox nc and wget. The etcd probe runs in the image okyouin-etcd runs.
# Passwords travel only in the environment (`-e PGPASSWORD`, the name on argv, never the
# value); a probe container lives ~5 s.
#
# DEVIATIONS from taranac: OkYouIn names (okyouin_default, okyouin-db, okyouin-etcd,
# ./okyouin); no image-verify.py step (OkYouIn ships no OVA preload; the release archive
# is checked against SHA256SUMS by images.sh); no API-DB-TIMEOUT signature (OkYouIn's api
# writes no such line). Cures name only commands this bundle has; ha_finish_join says
# `update --from <bundle>` where taranac says `update --version` (no online update).
# HA-19 brought the cures and the signature recipes to taranac's (diagnose --ha uses them).
# =============================================================================

HA_PROBE_IMAGE="${HA_PROBE_IMAGE:-${POSTGRES_IMAGE:-${OKYOUIN_IMAGE_PREFIX:-ghcr.io/taranaclabs/okyouin}-postgres:16-alpine}}"
HA_PROBE_TIMEOUT="${HA_PROBE_TIMEOUT:-5}"   # seconds — every probe, every protocol
HA_PROBE_NET=""                             # resolved once, by ha_probe_network
HA_PROBE_NET_WARNED=""
HA_PROBE_STACK_NET="${HA_PROBE_STACK_NET:-okyouin_default}"
HA_PROBE_LISTENER="okyouin-probe-listener"
PROBE_CLASS=""; PROBE_DETAIL=""

# The network the product's containers dial from: okyouin_default once the stack has run.
# Where it does not exist, Docker's default bridge is the nearest thing — and NOT the same:
# a firewall rule written for one subnet passes or drops the other. Said once, loudly.
ha_probe_network() {
  ha_probe_v4only
  [ -n "$HA_PROBE_NET" ] && return 0
  if docker network inspect "$HA_PROBE_STACK_NET" >/dev/null 2>&1; then
    HA_PROBE_NET="$HA_PROBE_STACK_NET"
  else
    HA_PROBE_NET=bridge
    if [ -z "$HA_PROBE_NET_WARNED" ]; then
      HA_PROBE_NET_WARNED=1
      printf '%s\n' \
        "ha-probe: ⚠ the Docker network '${HA_PROBE_STACK_NET}' does not exist on this host — probing" \
        "ha-probe:   from Docker's default bridge instead. That is NOT the network this node's" \
        "ha-probe:   api and database use: a firewall that treats the two subnets differently" \
        "ha-probe:   passes here and fails later. Start the stack (./okyouin up -d) for the real answer." >&2
    fi
  fi
}

# The addresses a Docker network hands out (its ip_range when it has one, else its
# subnet), IPv4 only and one: the source a host firewall sees for a container that dials
# this node's own address. Empty when the network does not exist.
ha_probe_docker_subnet() {  # [network]
  docker network inspect "${1:-$HA_PROBE_STACK_NET}" \
    -f '{{range .IPAM.Config}}{{if .IPRange}}{{.IPRange}}{{else}}{{.Subnet}}{{end}} {{end}}' 2>/dev/null \
    | awk '{ for (i = 1; i <= NF; i++) if (index($i, ":") == 0) { print $i; exit } }' || true
}

# Probe containers are kept off IPv6 where the kernel has it: on an IPv6-carrying network
# a probe would resolve AAAA first and take a path the api and Patroni do not take.
HA_PROBE_V4ONLY=()
ha_probe_v4only() {
  HA_PROBE_V4ONLY=()
  [ -e "${OKYOUIN_HOST_ROOT:-}/proc/net/if_inet6" ] && HA_PROBE_V4ONLY=(--sysctl net.ipv6.conf.all.disable_ipv6=1)
  return 0
}

# Text → class, case-insensitively, most specific first ("refused" wins over "timeout":
# etcdctl wraps a refusal inside "context deadline exceeded"). The phrases are quoted from
# captured runs (tests/fixtures/ha-probe/).
ha_probe_classify() {  # <text>
  local t; t="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$t" in
    *"password authentication failed"*)                 PROBE_CLASS=auth ;;
    *"pg_hba.conf"*)                                    PROBE_CLASS=hba ;;
    *"is not permitted to log in"*)                     PROBE_CLASS=nologin ;;
    *"connection refused"*)                             PROBE_CLASS=refused ;;
    *"no route to host"*|*"host is unreachable"*|*"network is unreachable"*|*"network unreachable"*)
                                                        PROBE_CLASS=filtered ;;
    *"timeout expired"*|*"timed out"*|*"deadline exceeded"*)
                                                        PROBE_CLASS=timeout ;;
    *)                                                  PROBE_CLASS=other ;;
  esac
}
# Docker could not attach the probe at all: the network has no free address left.
ha_probe_network_full() {  # <text> → 0 when docker's words say the network is full
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    *"no available ipv4 addresses"*|*"no available addresses"*|*"available, non-overlapping ipv4 address pool"*) return 0 ;;
  esac
  return 1
}

# ── psql: an ORDINARY login as replicator (password, LOGIN and REPLICATION in one) ──
# The password comes from HA_PROBE_PASSWORD (a shell variable the caller sets).
ha_probe_login() {  # <host> <port>
  local host="$1" port="$2" out rc=0
  ha_probe_network
  out="$(PGPASSWORD="${HA_PROBE_PASSWORD:-}" docker run --rm --network "$HA_PROBE_NET" ${HA_PROBE_V4ONLY[@]+"${HA_PROBE_V4ONLY[@]}"} \
           -e PGPASSWORD -e PGCONNECT_TIMEOUT="$HA_PROBE_TIMEOUT" "$HA_PROBE_IMAGE" \
           psql "host=${host} port=${port} user=replicator dbname=postgres" -tAqc \
           "SELECT rolreplication FROM pg_roles WHERE rolname = current_user" </dev/null 2>&1)" || rc=$?
  PROBE_DETAIL="$out"
  if [ "$rc" -eq 0 ]; then
    case "$(printf '%s' "$out" | tr -d '[:space:]')" in
      t) PROBE_CLASS=ok; return 0 ;;
      f) PROBE_CLASS=nologin
         PROBE_DETAIL="logged in as replicator, but the role lacks REPLICATION"
         return 1 ;;
    esac
  fi
  ha_probe_classify "$out"
  [ "$PROBE_CLASS" = ok ] && PROBE_CLASS=other   # never ok from text alone
  return 1
}

# ── TCP: busybox nc ──────────────────────────────────────────────────────────
# busybox nc exits 1 for EVERY failure and prints NOTHING for a refused connection, so its
# exit code says nothing and its silence says something. Success is the word "open" -v
# prints; the time is measured INSIDE the container.
ha_probe_tcp() {  # <host> <port>
  local host="$1" port="$2" out
  ha_probe_network
  # shellcheck disable=SC2016  # $0..$2 are the container shell's, on purpose
  out="$(docker run --rm --network "$HA_PROBE_NET" ${HA_PROBE_V4ONLY[@]+"${HA_PROBE_V4ONLY[@]}"} "$HA_PROBE_IMAGE" sh -c \
           's=$(date +%s); nc -v -w "$2" "$0" "$1" </dev/null 2>&1; echo "elapsed=$(( $(date +%s) - s ))"' \
           "$host" "$port" "$HA_PROBE_TIMEOUT" </dev/null 2>&1)" || true
  ha_probe_tcp_judge "$out"
}
ha_probe_tcp_judge() {  # <what the container printed> — split out so the fixtures can be judged
  local out="$1" body el
  el="$(printf '%s\n' "$out" | sed -n 's/^elapsed=\([0-9][0-9]*\)$/\1/p' | tail -1)"
  body="$(printf '%s\n' "$out" | grep -v '^elapsed=' || true)"
  PROBE_DETAIL="$body"
  case "$body" in *" open"*) PROBE_CLASS=ok; return 0 ;; esac
  ha_probe_classify "$body"
  if [ "$PROBE_CLASS" = other ] && [ -n "$el" ]; then
    if [ "$el" -ge "$HA_PROBE_TIMEOUT" ]; then
      PROBE_CLASS=timeout; PROBE_DETAIL="no answer within ${HA_PROBE_TIMEOUT}s"
    elif [ -z "$(printf '%s' "$body" | tr -d '[:space:]')" ]; then
      PROBE_CLASS=refused; PROBE_DETAIL="connection refused (immediately, after ${el}s)"
    fi
  fi
  return 1
}

# ── HTTP: busybox wget; the body goes to stdout on success ───────────────────
ha_probe_http() {  # <host> <port> <path>
  local host="$1" port="$2" path="$3" body rc=0 errf
  ha_probe_network
  errf="$(mktemp)"
  body="$(docker run --rm --network "$HA_PROBE_NET" ${HA_PROBE_V4ONLY[@]+"${HA_PROBE_V4ONLY[@]}"} "$HA_PROBE_IMAGE" \
            wget -qO- -T "$HA_PROBE_TIMEOUT" "http://${host}:${port}${path}" </dev/null 2>"$errf")" || rc=$?
  PROBE_DETAIL="$(cat "$errf")"; rm -f "$errf"
  if [ "$rc" -eq 0 ] && [ -n "$body" ]; then
    PROBE_CLASS=ok; printf '%s\n' "$body"; return 0
  fi
  ha_probe_classify "$PROBE_DETAIL"
  [ "$PROBE_CLASS" = ok ] && PROBE_CLASS=other
  return 1
}

# ── etcd: `etcdctl endpoint health` against ONE client URL ───────────────────
# In the image okyouin-etcd runs (the client Patroni's etcd speaks to); the CA, when
# given, mounted read-only.
ha_probe_etcd() {  # <url> [cafile]
  local url="$1" ca="${2:-}" image out rc=0
  local -a mount=() tls=()
  ha_probe_network
  image="$(docker inspect -f '{{.Config.Image}}' okyouin-etcd 2>/dev/null || true)"
  [ -n "$image" ] || image="${OKYOUIN_ETCD_IMAGE:-${OKYOUIN_IMAGE_PREFIX:-ghcr.io/taranaclabs/okyouin}-etcd:v3.5.17}"
  if [ -n "$ca" ]; then
    mount=(-v "$(cd "$(dirname "$ca")" && pwd)/$(basename "$ca"):/probe-ca.crt:ro")
    tls=(--cacert=/probe-ca.crt)
  fi
  out="$(docker run --rm --network "$HA_PROBE_NET" ${HA_PROBE_V4ONLY[@]+"${HA_PROBE_V4ONLY[@]}"} "${mount[@]+"${mount[@]}"}" "$image" \
           etcdctl endpoint health --dial-timeout="${HA_PROBE_TIMEOUT}s" \
           --command-timeout="${HA_PROBE_TIMEOUT}s" --endpoints="$url" \
           "${tls[@]+"${tls[@]}"}" </dev/null 2>&1)" || rc=$?
  PROBE_DETAIL="$out"
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'is healthy'; then
    PROBE_CLASS=ok; return 0
  fi
  ha_probe_classify "$out"
  [ "$PROBE_CLASS" = ok ] && PROBE_CLASS=other
  return 1
}

# ── A listener on this host's port, for the hairpin probe ────────────────────
# Before Patroni exists nothing answers on its 8008, so a throwaway container publishes the
# port the way the overlay will (`-p 8008:8008`) and accepts every connection. On the
# PROBE's network, where the overlay's container will sit: Docker DNATs a published port
# only for traffic NOT arriving on the container's own bridge, so the probe's packet goes
# through INPUT to the published port, exactly as Patroni's will (a listener on another
# bridge would pass whatever the firewall says).
# Returns 0 started · 2 the host port is already taken · 1 any other failure.
ha_probe_listen_start() {  # <host port>
  local port="$1" out rc=0
  ha_probe_network
  docker rm -f "$HA_PROBE_LISTENER" >/dev/null 2>&1 || true
  out="$(docker run -d --rm --name "$HA_PROBE_LISTENER" --network "$HA_PROBE_NET" ${HA_PROBE_V4ONLY[@]+"${HA_PROBE_V4ONLY[@]}"} \
           -p "${port}:${port}" "$HA_PROBE_IMAGE" \
           nc -lk -p "$port" -e true </dev/null 2>&1)" || rc=$?
  PROBE_DETAIL="$out"
  [ "$rc" -eq 0 ] && return 0
  case "$out" in *"already allocated"*|*"address already in use"*) return 2 ;; esac
  return 1
}
ha_probe_listen_stop() { docker rm -f "$HA_PROBE_LISTENER" >/dev/null 2>&1 || true; }

# ── The one host-firewall rule HA needs beyond the LAN ───────────────────────
# Two things dial this node's OWN LAN address from the Docker network: Patroni (and the
# api) → ETCD_HOSTS, own NODE_ADDRESS:2379 among them, and Patroni → its own api_url
# (NODE_ADDRESS:8008, during a switchover to this node). ONE rule cures both, so ONE line
# says it (taranac 1.3.3-rc3: the rule for 2379 alone left switchovers refused).
ha_probe_self_cure() {  # <this node's address> [docker subnet]
  local a="$1" s="${2:-}"
  [ -n "$s" ] || s="the ${HA_PROBE_STACK_NET} subnet (docker network inspect ${HA_PROBE_STACK_NET})"
  echo "the host firewall drops the Docker network's traffic to this node's own address: admit ${s} to ${a} on tcp/2379 and tcp/8008 — with ufw:  sudo ufw allow proto tcp from ${2:-<that subnet>} to ${a} port 2379,8008"
}

# ── This node's own 2379/8008 from its HA network plan, before anything changes ──
# The earliest form of the hairpin check: the seed's --prepare and a join right after the
# broker named the address. Stand-in listeners publish 2379 and 8008 as the overlay will,
# and a probe on the HA plan's addresses (EDGE_NET_PREFIX.48/28: the source a host firewall
# sees) dials <address>. On a stack network that has the plan already it probes from there,
# else from a throwaway network <probe net> on the plan, removed again. Nothing else is
# touched. HA_SELF_FINDINGS holds the refusal text (with the one firewall rule) or why it
# could not be checked. 0 both answer · 1 a finding · 2 not checked (no network on the plan).
HA_SELF_FINDINGS=""; HA_SELF_NET_MADE=""
ha_probe_self_hairpin() {  # <address> <edge prefix> <probe net>
  local addr="$1" prefix="$2" net="$3" use sp lrc subnet line rc=0 err
  local saved_stack="$HA_PROBE_STACK_NET"
  HA_SELF_FINDINGS=""; HA_SELF_NET_MADE=""
  if [ "$(ha_probe_docker_subnet "$HA_PROBE_STACK_NET")" = "${prefix}.48/28" ]; then
    use="$HA_PROBE_STACK_NET"
  else
    use="$net"
    docker network rm "$net" >/dev/null 2>&1 || true
    if ! err="$(docker network create --driver bridge --subnet "${prefix}.32/27" --ip-range "${prefix}.48/28"                   --gateway "${prefix}.33" "$net" 2>&1 >/dev/null)"; then
      HA_SELF_FINDINGS="a probe network on the HA plan ${prefix}.32/27 could not be created (Docker's words: $(printf '%s' "$err" | head -2 | tr '\n' ' '))"
      return 2
    fi
    HA_SELF_NET_MADE="$net"
  fi
  HA_PROBE_STACK_NET="$use"; HA_PROBE_NET=""
  ha_probe_network
  subnet="$(ha_probe_docker_subnet "$use")"; subnet="${subnet:-${prefix}.48/28}"
  for sp in 2379 8008; do
    lrc=0; ha_probe_listen_start "$sp" || lrc=$?
    if [ "$lrc" = 0 ] || [ "$lrc" = 2 ]; then
      # 2: the port is held already (an earlier run's etcd); what holds it answers the probe.
      if ! ha_probe_tcp "$addr" "$sp"; then
        HA_SELF_FINDINGS+="  ✗ ${addr}:${sp} from ${subnet} — ${PROBE_CLASS}"$'\n'
        while IFS= read -r line; do [ -n "$line" ] && HA_SELF_FINDINGS+="      | ${line}"$'\n'; done < <(printf '%s\n' "$PROBE_DETAIL" | head -2)
        rc=1
      fi
      [ "$lrc" = 0 ] && ha_probe_listen_stop
    else
      HA_SELF_FINDINGS+="  ✗ a stand-in listener on this host's port ${sp} could not be started: $(printf '%s' "$PROBE_DETAIL" | head -1)"$'\n'
      rc=1
    fi
  done
  [ -z "$HA_SELF_NET_MADE" ] || { docker network rm "$HA_SELF_NET_MADE" >/dev/null 2>&1 || true; HA_SELF_NET_MADE=""; }
  HA_PROBE_STACK_NET="$saved_stack"; HA_PROBE_NET=""
  if [ "$rc" = 1 ]; then
    HA_SELF_FINDINGS+="  cure: $(ha_probe_self_cure "$addr" "$subnet")"
    return 1
  fi
  return 0
}

# ── The cure, one class at a time ────────────────────────────────────────────
# <src> is the address the TARGET sees the probe arrive from: this node's address for a
# remote target, the Docker subnet for this host's own address. Lines carry no prefix.
# `auth` is one line here: the role cure follows from ha_probe_auth_cure, aimed at the
# machine that holds the role (the caller knows which one).
ha_probe_cure() {  # <host> <port> <src>
  local h="$1" p="$2" src="$3"
  case "$PROBE_CLASS" in
    refused)  echo "nothing listens on ${h}:${p}, or a firewall REJECTs: admit ${src} to tcp/${p} on ${h}" ;;
    timeout)  echo "${h}:${p} did not answer in ${HA_PROBE_TIMEOUT}s: a firewall DROPs ${src}, or there is no route — admit ${src} to tcp/${p} on ${h}" ;;
    filtered) echo "a firewall REJECTs ${src} with host-unreachable, or there is no route to ${h}: admit ${src} to tcp/${p} on ${h}" ;;
    auth)     echo "${h} refused replicator's password — the role's password is not POSTGRES_REPLICATION_PASSWORD:" ;;
    hba)      echo "${h}'s PG_ALLOW_CIDR does not cover ${src}. Widen it on that node and restart ONLY its database there" \
                   "(on the leader, hand leadership away first — restarting its database is a failover):"
              ha_probe_hba_widen "$h" "$src" ;;
    nologin)  echo "${h}'s replicator role cannot replicate — on the cluster's leader (it sets REPLICATION LOGIN and .env's password):"
              echo "  ./okyouin cluster replicator-role" ;;
    *)        if ha_probe_network_full "$PROBE_DETAIL"; then
                echo "the probe could not attach to ${HA_PROBE_NET:-${HA_PROBE_STACK_NET}} because that network has no free address —" \
                     "stop the containers of other projects attached to ${HA_PROBE_NET:-${HA_PROBE_STACK_NET}}, then retry"
              else
                echo "unrecognised answer from ${h}:${p} — read the tool's own words above"
              fi ;;
  esac
}

# PG_ALLOW_CIDR widened by <src> — with the value, never a placeholder (a typo in a
# sentence the operator completes is a database that admits nobody). On THIS node the
# value is read from .env here; on a peer it cannot be, so the line that prints it there
# comes first. A bare address becomes a /32; a subnet is taken as it is. `./okyouin up`
# also writes config/pg-allow-cidr, which the database reads at every start (HA-16).
ha_probe_hba_widen() {  # <host> <src>
  local h="$1" src="$2" add cur self=""
  case "$src" in
    */*|*" "*) add="$src" ;;
    *) add="${src}/32" ;;
  esac
  case "$h" in
    postgres|okyouin-db|127.0.0.1|localhost) self=1 ;;
    *) [ -n "${NODE_ADDRESS:-}" ] && [ "$h" = "${NODE_ADDRESS}" ] && self=1 ;;
  esac
  if [ -n "$self" ]; then
    cur=""
    declare -F getenv >/dev/null 2>&1 && cur="$(getenv PG_ALLOW_CIDR)"
    echo "  PG_ALLOW_CIDR=${cur:+${cur},}${add}   in .env on this node"
    echo "  ./okyouin up -d --no-deps postgres"
  else
    echo "  on ${h}:  grep '^PG_ALLOW_CIDR=' .env"
    echo "  append ,${add} to the line it prints (PG_ALLOW_CIDR=…,${add}) in that .env, then on ${h}:"
    echo "  ./okyouin up -d --no-deps postgres"
  fi
}

# The replicator password cure — ONE text, wherever it is printed: one command on the leader
# that creates the role when it is missing and sets its password from that node's .env (no
# password on any command line). <on> is only named when the caller knows the machine.
ha_probe_auth_cure() {  # [on — the machine meant; empty = this one]
  local on="${1:-}"
  echo "on the cluster's leader${on:+ (${on} when it leads; ./okyouin cluster status names it)}:"
  echo "  ./okyouin cluster replicator-role"
  echo "it creates the role replicator if it is missing and sets REPLICATION LOGIN and the password POSTGRES_REPLICATION_PASSWORD"
  echo "of that node's .env — the value every database node's .env must carry (./okyouin diagnose --ha compares them)."
}

# =============================================================================
# passive: what a container's log already says
# =============================================================================
# The lines that name a cause are a table; each row is a LITERAL match on ONE line mapped
# to ONE finding (no regex, no counting across lines, no inference; a row with two
# literals matches only a line that carries BOTH). The table's order is the precedence —
# a line is claimed by the first row it matches, and the first live row is the one a
# caller acts on.
#   ID|kind|literal[|literal2]      kind = the container: etcd | db
# Every literal is quoted from a captured line (taranac tests/fixtures/diagnose-ha/):
#   · ETCD-*  etcd 3.5.17's own words.
#   · NO-ROLE  the SERVER's DETAIL line under its "password authentication failed" when
#             the role is missing — which client asked is not on it.
#   · CLONE-AUTH  the CLIENT side (pg_basebackup in this node's Patroni) — two spaces after
#             FATAL:, and "failed: " which the server never prints. Above REPL-PASSWORD
#             because its line CONTAINS that row's literal.
#   · REPL-PASSWORD  the SERVER's own FATAL line (SCRAM: no "Password does not match").
#   · NOLOGIN / NO-REPLICATION  PostgreSQL 16's refusals of a role without LOGIN or
#             without REPLICATION.
#   No HBA row: Patroni writes `no pg_hba.conf entry … "127.0.0.1"` while it adopts a data
#   directory — noise exactly when a node is converted. Whether PG_ALLOW_CIDR covers a
#   peer is asked by DOING it (ha_probe_login's `hba` class). (taranac's OLD-HBA row is for
#   its old template; OkYouIn's has always admitted 127.0.0.1 and now uses the socket.)
#   · FORKED  PostgreSQL's own words when this node's position is past the point where the
#             leader's timeline began: it wrote while cut off (taranac 73081ca29).
#   · WAL-REMOVED  this node's WAL receiver, refused: it asked the leader for WAL the leader
#             has already recycled ("could not receive data from WAL stream: ERROR:  requested
#             WAL segment … has already been removed"). It can never catch up by streaming;
#             Patroni has it `starting` (or `running`) for good. Found on taranac's stand: a
#             former primary rewound after a write burst needed WAL from one checkpoint
#             distance before the fork, more than the new primary kept. The cure rebuilds that
#             member's copy (`cluster reinit`). Above WAL-REMOVED-PEER: its line contains that
#             row's literals too (taranac 3a0049250, 6e449630e).
#   · WAL-REMOVED-PEER  the same refusal on the LEADER's side, its walsender's ERROR (the line
#             does not say which replica — the STATEMENT line after it names the slot, which
#             diagnose-ha.sh maps to the member by Patroni's slot naming; unmapped, the cure
#             names candidates for their own diagnose, never a wipe).
#   No API-DB-TIMEOUT row (taranac): OkYouIn's api writes no such start-up line.
ha_sig_rows() {
  cat <<'ROWS'
ETCD-ID|etcd|cluster ID mismatch
ETCD-COUNT|etcd|member count is unequal
ETCD-PEERURL|etcd|error validating peerURLs
ETCD-PEM|etcd|failed to find any PEM data
ETCD-TLS|etcd|tls:
ETCD-INVALID|etcd|invalid value
NO-ROLE|db|Role "replicator" does not exist.
CLONE-AUTH|db|failed: FATAL:  password authentication failed for user "replicator"
REPL-PASSWORD|db|FATAL:  password authentication failed for user "replicator"
NOLOGIN|db|role "replicator" is not permitted to log in
NO-REPLICATION|db|permission denied to start WAL sender
FORKED|db|forked off current database system timeline
WAL-REMOVED|db|could not receive data from WAL stream|has already been removed
WAL-REMOVED-PEER|db|ERROR:  requested WAL segment|has already been removed
ROWS
}

# <logfile> <kind> → one line per row that matched, in TABLE order:
#   ID<TAB>count<TAB>first<TAB>last<TAB>sample
# first/last are the line's `docker logs --timestamps` prefix (RFC 3339, UTC) or "-"; the
# sample is the LAST matching line without that prefix, tabs flattened, cut at 2000
# characters. awk's index() is a fixed-string search; the literals are read as data.
ha_sig_scan() {
  local log="$1" kind="$2"
  [ -r "$log" ] || return 0
  ha_sig_rows | awk -F'|' -v kind="$kind" '
    NR == FNR { if ($2 == kind) { n++; id[n] = $1; a[n] = $3; b[n] = $4 } ; next }
    {
      for (i = 1; i <= n; i++) {
        if (index($0, a[i]) == 0) continue
        if (b[i] != "" && index($0, b[i]) == 0) continue
        ts = "-"; line = $0
        if ($0 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]*Z /) {
          sp = index($0, " "); ts = substr($0, 1, sp - 1); line = substr($0, sp + 1)
        }
        if (!(i in cnt)) first[i] = ts
        cnt[i]++; last[i] = ts
        gsub(/\t/, " ", line); sample[i] = substr(line, 1, 2000)
        break
      }
    }
    END { for (i = 1; i <= n; i++) if (i in cnt) printf "%s\t%d\t%s\t%s\t%s\n", id[i], cnt[i], first[i], last[i], sample[i] }
  ' - "$log"
}

# The witness's etcd, wiped and joined again — ONE text wherever it is printed. The volume
# holds nothing but this member's Raft state for a ring it no longer belongs to; the join
# (witness-join.sh) re-creates it.
# shellcheck disable=SC2120  # diagnose-ha.sh passes the address; ha_sig_cure does not
ha_sig_witness_wipe() {  # [witness address]
  echo "join the witness again from the leader — its join finds the witness's etcd state of the other ring and clears it itself:"
  echo "  ./okyouin cluster add-witness --address ${1:-<witness>}"
  echo "and paste the command it prints on the witness${1:+ (${1})}."
}
# A database node's etcd in the wrong ring: re-added from the leader. The join clears the
# stale etcd volume itself — no volume is removed by hand.
ha_sig_db_readd() {  # <address>
  echo "a database node is re-added from the leader (the join clears its stale etcd volume):"
  echo "  ./okyouin cluster add-node --address ${1:-<address>} --reinstall"
}

# A database node that streams but is not registered — the join's last steps. Registered =
# an active roster row AND a join token consumed for it, and the node's own api does both
# when it starts (cluster service ensure_self consumes the pending, unexpired token naming
# this node's name AND address). So the finish is starting that api — `up -d` when it has
# no row yet, `restart api` when the api already minted its row without a token — then the
# update from this release's bundle, which writes the version record a killed join never
# wrote (a node already on that release restarts nothing). An expired token is replaced:
# `cluster join-token` for the same name and address. A re-clone is the last resort.
# Read from the roster's own tables: the replica's copy answers once it streams.
# (taranac: `update --version V`; OkYouIn has no online update — `update --from <bundle>`.)
ha_finish_join() {  # <name> <address> <version> <on: "this node" | where it runs> <where add-node runs>
  local n="$1" a="$2" v="$3" on="$4" prim="$5" until="" row="" node_cmd upd
  # Interpolated into SQL below, so only the shapes a node name and an address have.
  if printf '%s' "$n" | grep -qE '^[A-Za-z0-9._-]+$' && printf '%s' "$a" | grep -qE '^[0-9A-Fa-f.:]+$'; then
    until="$(docker exec okyouin-db psql -U okyouin -d okyouin -tAc \
      "select coalesce(to_char(max(expires_at) at time zone 'UTC', 'YYYY-MM-DD HH24:MI') || ' UTC', 'none') from cluster_join_tokens where node_name = '${n}' and node_address = '${a}' and status = 'pending' and expires_at > now()" \
      2>/dev/null | tr -d '\r' | grep -E '^([0-9]{4}-[0-9]{2}-[0-9]{2} |none$)' | head -1 || true)"
    row="$(docker exec okyouin-db psql -U okyouin -d okyouin -tAc \
      "select exists (select 1 from cluster_nodes where name = '${n}' and status = 'active')" \
      2>/dev/null | tr -d '[:space:]' || true)"
  fi
  node_cmd="./okyouin up -d"
  [ "${row}" = t ] && node_cmd="./okyouin restart api"
  upd="./okyouin update --from okyouin-bundle-${v:-<version>}.tar.gz"
  if [ "${until}" = none ]; then
    echo "its join token is no longer pending (expired or revoked) — issue a new one for the same name and address, ${prim}:"
    echo "  ./okyouin cluster join-token --name ${n} --address ${a}"
    echo "then on ${on} (its api takes the new token when it starts):"
    echo "  ${node_cmd}"
    echo "  ${upd}"
    echo "only if that does not register it, re-clone it — ${prim}:"
    echo "  ./okyouin cluster add-node --address ${a} --reinstall"
    return 0
  fi
  echo "finish the join — on ${on}, before its join token expires (${until:-an hour after the add command was run, unless --ttl-minutes said otherwise}):"
  echo "  ${node_cmd}"
  echo "  ${upd}"
  echo "(the api registers it with that token when it starts; the update writes its version record and restarts nothing)"
  echo "once the token has expired — a new one for the same name and address, ${prim}, then the same two lines on ${on}:"
  echo "  ./okyouin cluster join-token --name ${n} --address ${a}"
}

# A forked node's re-clone, from the leader — the last resort of FORKED.
ha_sig_reclone() {  # <address>
  echo "if it still does not stream, re-clone it — on the leader:"
  echo "  ./okyouin cluster add-node --address ${1:-<this node>} --reinstall"
}

# <ID> [on — the machine to run it on; for FORKED: this node's address; for WAL-REMOVED(-PEER):
# the member to rebuild] → what the line means, then the cure.
ha_sig_cure() {
  local id="$1" on="${2:-}"
  case "$id" in
    ETCD-ID)
      echo "this etcd and a peer belong to DIFFERENT rings — one side kept an etcd volume from an earlier attempt."
      ha_sig_witness_wipe
      ha_sig_db_readd ;;
    ETCD-COUNT)
      echo "this member was given a ring that is not the live one (the declared list of the node add-node ran on had drifted)."
      echo "on that node:  ./okyouin cluster sync   then repeat the add" ;;
    ETCD-PEERURL)
      echo "the peer URL this member starts with is not the one the ring holds for its name (ETCD_INITIAL_CLUSTER vs the live member list)."
      echo "take it out of the ring and add it again — on a database node:"
      echo "  ./okyouin cluster remove-node --node <name>    (remove-witness for the witness), then add it again" ;;
    ETCD-PEM)
      echo "a certificate or key under config/etcd-tls is empty or not PEM."
      echo "on that member:  ./okyouin cluster renew-cert" ;;
    ETCD-TLS)
      echo "a TLS handshake between etcd members or clients failed — a certificate the other side does not trust, or http on one side and https on the other."
      echo "compare ETCD_CLIENT_SCHEME / ETCD_PEER_SCHEME and certs.txt across members, then on the member that fails:  ./okyouin cluster renew-cert" ;;
    ETCD-INVALID)
      echo "etcd refused a value of its configuration — the line names it."
      echo "correct that key in .env on this host, then:  ./okyouin up -d" ;;
    NO-ROLE)
      echo "a node asked this database for the replicator role, and the role does not exist here."
      ha_probe_auth_cure "$on" ;;
    REPL-PASSWORD)
      echo "a node logged in as replicator with a password this database's role does not have. The line does not say which node:"
      echo "compare POSTGRES_REPLICATION_PASSWORD in config.txt (the per-key block under cluster-fingerprint) across every database node's bundle,"
      echo "then give the role the .env value:"
      ha_probe_auth_cure "$on" ;;
    NOLOGIN|NO-REPLICATION)
      echo "the replicator role exists but may not log in or replicate (PostgreSQL 16 says \"permission denied to start WAL sender\" for a role without REPLICATION)."
      echo "on the cluster's leader (./okyouin cluster status names it):"
      echo "  ./okyouin cluster replicator-role" ;;
    CLONE-AUTH)
      echo "this node's clone (pg_basebackup) was refused by the leader: the leader's replicator password is not POSTGRES_REPLICATION_PASSWORD."
      ha_probe_auth_cure "${on:-the leader}" ;;
    FORKED)
      echo "this node's data went past the point where the leader's timeline began: it wrote while cut off, and another node"
      echo "was elected meanwhile. It replicates nothing until it is rewound (pg_rewind discards exactly what the leader never"
      echo "had). Patroni does that by itself once the database restarts — on this node:"
      echo "  ./okyouin restart postgres"
      ha_sig_reclone "$on" ;;
    WAL-REMOVED)
      echo "this node's database asks the leader for WAL the leader has already recycled, so it can never catch up by"
      echo "streaming — Patroni has it 'starting' (or running and replicating nothing) for good. A former primary meets"
      echo "this after a failover under heavy writes: its rewind replays from one checkpoint before the fork, and the new"
      echo "primary kept less WAL than that (HA.md §4, \"Keep enough WAL for a rewind\"). Its copy must be rebuilt from"
      echo "the leader — that wipes ${on:-this member}'s database directory and clones it again; the leader and the other"
      echo "members are untouched. On any database node:"
      echo "  ./okyouin cluster reinit ${on:-<this member>}" ;;
    WAL-REMOVED-PEER)
      # <on> = the member whose slot the leader's STATEMENT line names; without one, $3 lists
      # the replicas that could be it — named for their own diagnose, never for a wipe.
      echo "a replica asked this database for WAL it has already recycled: that replica can never catch up by streaming."
      if [ -n "${on}" ]; then
        echo "The leader's log names its slot: it is ${on}. Rebuild its copy from this leader — on any database node:"
        echo "  ./okyouin cluster reinit ${on}"
      else
        echo "Its slot maps to no member Patroni lists as not streaming, so which one is not known from here."
        echo "Run ./okyouin diagnose --ha on ${3:-each replica that is not streaming} first: the one whose bundle shows [WAL-REMOVED] is rebuilt with"
        echo "  ./okyouin cluster reinit <that member>"
      fi ;;
    *) echo "no cure is recorded for ${id}" ;;
  esac
}
