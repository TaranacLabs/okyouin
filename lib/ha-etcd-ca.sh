#!/usr/bin/env bash
# =============================================================================
# ha-etcd-ca.sh — the etcd client-TLS certificate authority of an OkYouIn HA cluster.
#
# Port of taranac deploy/dist/ha-etcd-ca.sh (develop 522f14470; B-092 stage HA-02).
#
# Client TLS (Patroni <-> etcd, port 2379) is ONE-WAY (server-only): every etcd member
# presents a CA-signed server certificate; clients (Patroni, etcdctl, the healthcheck,
# the postgres-ha entrypoint's DCS probe) VERIFY it against the shared CA and present NO
# client certificate. That needs exactly one shared secret provisioned out of band
# BEFORE etcd starts: the etcd CA. This tool is that CA. The peer channel (2380) uses
# etcd's own auto-TLS (encryption, no CA) and needs nothing from here.
#
# It is part of the cluster secret set: the seed (ha-convert.sh, HA-06) generates the CA
# and its own leaf; a joining node's leaf is signed by a member that holds the CA, and
# the join hands every member, the witness too, the CA (HA-07). The CA key (ca.key) is
# the highest-value secret here: keep it like secrets/master_key.
#
# Two ways to get a node its leaf:
#   * issue    the seed makes the key AND the certificate (ha-convert.sh --prepare
#              pre-issues the leaves of the declared members this way).
#   * make-csr + sign-csr   the JOINING node makes its own key and a request, the seed
#              signs it. The private key never travels; a signed certificate is not a
#              secret. This is what the join channel (HA-07) uses.
#
# Layout (relative to the installation directory):
#   config/etcd-ca/{ca.crt,ca.key}                           the CA (every member)
#   config/etcd-tls/{ca.crt,etcd-server.crt,etcd-server.key} this node's deployed set,
#                                                            mounted read-only into etcd
#                                                            and postgres (docker-compose.ha.yml)
#
# Usage:
#   ha-etcd-ca.sh init-ca  <ca-dir>
#       Create ca.key + ca.crt in <ca-dir> if absent (idempotent: never replaces a usable
#       CA). 10-year CA, RSA-4096, a name of its own (okyouin-etcd-ca-<date>-<hex>), made
#       from this tool's own settings (never the host's openssl.cnf) and checked with
#       `openssl verify`. A CA that OpenSSL itself rejects is moved aside to
#       <ca-dir>.unusable-<UTC time> and a new one made.
#
#   ha-etcd-ca.sh issue    <ca-dir> <out-dir> <cn> <san-csv>
#       Issue an etcd server leaf signed by the CA in <ca-dir> into <out-dir>:
#       etcd-server.crt + etcd-server.key (+ a copy of ca.crt). <san-csv> lists the DNS
#       names and/or IPv4 addresses the certificate must cover: ALWAYS the node's
#       NODE_ADDRESS, plus 127.0.0.1 and localhost for the in-container healthcheck.
#       825-day leaf. Made and checked (`openssl verify -x509_strict`) beside <out-dir>;
#       a refusal leaves a pair already there untouched.
#
#   ha-etcd-ca.sh make-csr <out-dir> <cn>
#       RUNS ON THE JOINING NODE (no CA there). Generates <out-dir>/etcd-server.key
#       (RSA-2048, mode 0600, it stays here) and <out-dir>/etcd-server.csr, and prints the
#       CSR path on stdout (status goes to stderr, so a caller can capture it with $(...)).
#       Re-running reuses an existing key: a new key would silently invalidate a leaf
#       that has already been signed for it. Takes NO SAN list ON PURPOSE: the addresses a
#       certificate may carry are the signer's decision, not the requester's.
#
#   ha-etcd-ca.sh sign-csr <ca-dir> <csr-file> <out-file> <san-csv>
#       RUNS ON THE SEED. Signs <csr-file> with the CA in <ca-dir> into <out-file>.
#       825-day leaf, the same extensions and the same strict check as `issue`. The SANs
#       come from <san-csv>, the signer's argument, and NEVER from the request.
#
# Port of taranac's T8 fix as well (develop 6695334c7, 6d00590e8, 75bb79029): on OpenSSL 1.1
# hosts (RHEL 8, Ubuntu 20.04, Debian 11) `req -x509 -addext` ADDED to the system config's
# extensions and the CA carried basicConstraints and the key identifiers twice, which every
# verifier refuses; and a leaf without an authority key identifier is refused by Python
# >= 3.13 (our api) with X509_STRICT.
#
# Requires: openssl. Safe to re-run. Never touches a container.
# =============================================================================
set -euo pipefail

CA_DAYS=3650
LEAF_DAYS=825

die() { echo "ha-etcd-ca: $*" >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || die "openssl is not installed; it is needed to make the cluster's etcd certificates.
  Install it (Debian/Ubuntu: sudo apt-get install openssl · RHEL/Fedora: sudo dnf install openssl) and run this again."

# Run openssl, quiet on success, its stderr shown on failure: a real error (most often
# "permission denied" writing into a config/etcd-tls that Docker created root-owned for
# an earlier read-only mount) must not vanish into a bare exit 1.
run_openssl() {
  local errf rc=0
  errf="$(mktemp)"
  openssl "$@" 2>"$errf" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "ha-etcd-ca: openssl failed (exit $rc): openssl $*" >&2
    sed 's/^/ha-etcd-ca:   /' "$errf" >&2
    rm -f "$errf"
    exit "$rc"
  fi
  rm -f "$errf"
}

# The deployed set's directory must be traversable by other users: a later reader of
# ca.crt that is not the operator (taranac: the api's ring reconcile, uid 999, through a
# read-only mount) would otherwise find a world-readable ca.crt behind a 0700 directory
# created under a strict umask. Only the directory is widened: etcd-server.key stays 0600.
_traversable_dir() {  # <dir>
  chmod a+rx "$1" 2>/dev/null || true
}

# A leaf's serial: 128 random bits, never -CAcreateserial. Every member signs with the
# shared CA, so there is no single counter to keep (and no ca.srl to lose).
random_serial() { printf '0x%s' "$(openssl rand -hex 16)"; }

# SAN classification shared by issue and sign-csr: IPv4 -> IP SAN, anything else -> DNS
# SAN. IPv6 literals are not detected (NODE_ADDRESS is IPv4 or a host name, as the
# postgres-ha entrypoint requires). Appends to <cnf>; prints the number of SANs written.
# DEVIATION from taranac, which keeps two copies of this loop on purpose; the test
# test_ha_etcd_ca.sh asserts that both paths still emit identical extensions.
_write_sans() {  # <cnf> <san-csv>
  local cnf="$1" sans="$2" tok dn=0 ip=0
  local IFS=,
  for tok in $sans; do
    tok="$(printf '%s' "$tok" | tr -d '[:space:]')"
    [ -n "$tok" ] || continue
    if printf '%s' "$tok" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
      ip=$((ip+1)); echo "IP.$ip=$tok" >> "$cnf"
    else
      dn=$((dn+1)); echo "DNS.$dn=$tok" >> "$cnf"
    fi
  done
  echo $((ip+dn))
}

# The leaf's extensions (both paths). The CA MUST carry basicConstraints=CA:TRUE and
# keyUsage=keyCertSign, or Python's ssl (urllib3, Patroni's etcd client) rejects it with
# "CA cert does not include key usage extension" (taranac, proven in its DCS spike).
# With "ids", the certificate's own key identifiers too, which a request cannot carry (an
# AKI needs the issuer). Stated, not left to the default: OpenSSL 1.1 writes none, and
# Python's ssl (Patroni's etcd client, the api) refuses a leaf without an AKI since 3.13
# ("Missing Authority Key Identifier"). The caller writes the [san] section after it.
_leaf_ext() {  # [ids]
  echo "basicConstraints=CA:FALSE"
  echo "keyUsage=critical,digitalSignature,keyEncipherment"
  echo "extendedKeyUsage=serverAuth"       # one-way TLS: etcd is the server; no clientAuth
  if [ "${1:-}" = ids ]; then
    echo "subjectKeyIdentifier=hash"
    echo "authorityKeyIdentifier=keyid"
  fi
  echo "subjectAltName=@san"
}

# Does OpenSSL on this host accept <cert> under the trust anchor <ca-file>? Its own words
# land in VERIFY_OUT either way. Success is the exit code AND the "<cert>: OK" line: the
# check stands in for every client of the cluster, so it does not lean on one sign alone.
VERIFY_OUT=""
_verifies() {  # <ca-file> <cert> [flags…]
  local ca="$1" crt="$2" rc=0
  shift 2
  VERIFY_OUT="$(openssl verify "$@" -CAfile "$ca" "$crt" 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && printf '%s\n' "$VERIFY_OUT" | grep -qF "$crt: OK"
}

# A CA a client can use, judged by OpenSSL as a trust anchor of itself. -no_check_time: a
# CA past its end is still a whole CA, and replacing one is the operator's decision
# (install.md §13 "expired etcd CA"), never moved aside behind their back.
# → 0 usable; 1 OpenSSL checked it and refused it ("error <n> at <depth> depth lookup"),
# the one verdict a CA is moved aside on; 2 the check itself did not run (an option this
# openssl does not know, a file it cannot read): no verdict, nothing may be done to it.
_ca_usable() {  # <ca-dir>
  _verifies "$1/ca.crt" "$1/ca.crt" -no_check_time && return 0
  printf '%s\n' "$VERIFY_OUT" | grep -qE '^error [0-9]+ at [0-9]+ depth lookup' && return 1
  return 2
}

# Not one OpenSSL refused, one it could not ask: its words, and the CA left alone.
_unchecked_die() {  # <what> <ca-dir> <what is left as it is>
  printf '%s\n' "$VERIFY_OUT" | sed 's/^/ha-etcd-ca:   /' >&2
  die "$1: could not check the CA in $2 — 'openssl verify' did not run ($(openssl version 2>/dev/null), above). $3 Check the openssl on this host, then run it again."
}

# A CA past its end signs nothing that verifies, and neither init-ca (which leaves an
# expired CA as it is) nor rotate-ca (which needs members that still verify each other)
# replaces it. Said before anything is signed. A ca.crt openssl cannot read is left to the
# signing step to report.
_ca_current_or_die() {  # <what> <ca-dir>
  openssl x509 -in "$2/ca.crt" -noout -checkend 0 >/dev/null 2>&1 && return 0
  openssl x509 -in "$2/ca.crt" -noout >/dev/null 2>&1 || return 0
  die "$1: the CA in $2 has expired ($(openssl x509 -in "$2/ca.crt" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')) — nothing it signs verifies, so nothing was signed. 'init-ca' leaves an expired CA as it is and './okyouin cluster rotate-ca' cannot replace one: put a new CA in place on every member by hand, as INSTALL.md §13 describes under \"expired etcd CA\"."
}

# Every leaf this tool signs is checked the way the strictest client checks it (Python
# 3.13+, our api and Patroni's etcd client, verifies with X509_STRICT), and a leaf that does
# not pass is not left behind. With the extensions stated here that fails only when the CA
# itself is unusable. Checked in a directory of its own beside the output (_staging), so a
# refusal leaves whatever pair the output already held exactly as it was.
_leaf_or_die() {  # <what> <ca-dir> <leaf file>
  _verifies "$2/ca.crt" "$3" -x509_strict && return 0
  printf '%s\n' "$VERIFY_OUT" | sed 's/^/ha-etcd-ca:   /' >&2
  die "$1: the certificate just signed does not verify strictly against $2/ca.crt (above) — not written, and nothing already there was touched. The CA in $2 is not one a strict client accepts. One made on an OpenSSL 1.1 host by an earlier release is replaced by 'ha-etcd-ca.sh init-ca $2'; the CA of a cluster that runs is replaced on every member with './okyouin cluster rotate-ca'."
}

# A private directory beside the output, on its filesystem (moving what was made into place
# is a rename), removed on every way out, a die included (EXIT trap: a die never returns).
# It may hold a fresh private key, hence 0700 (mktemp's own).
STAGE=""
_staging() {  # <dir it goes beside, which exists> → STAGE
  STAGE="$(mktemp -d "${1%/}/.ha-etcd-ca.XXXXXX")" || die "cannot create a working directory in $1 — check the path and permissions."
  # shellcheck disable=SC2064  # expand now: the path is fixed
  trap "rm -rf '$STAGE'" EXIT
}

init_ca() {  # <ca-dir>
  local cadir="$1" cnf aside f urc
  [ -n "$cadir" ] || die "init-ca: usage: init-ca <ca-dir>"
  mkdir -p "$cadir" || die "init-ca: cannot create $cadir — check the path and permissions."
  # next.crt/next.key exist only while a CA rotation (HA-18) is under way. A cluster is
  # being made here, so these are debris of an earlier cluster on this machine; left in
  # place they would look like a rotation cut short to the next one.
  if [ -e "$cadir/next.crt" ] || [ -e "$cadir/next.key" ]; then
    rm -f "$cadir/next.crt" "$cadir/next.key"
    echo "ha-etcd-ca: removed next.crt/next.key from $cadir — left by a CA rotation of an earlier cluster."
  fi
  if [ -s "$cadir/ca.crt" ] && [ -s "$cadir/ca.key" ]; then
    urc=0; _ca_usable "$cadir" || urc=$?
    case "$urc" in
      0) echo "ha-etcd-ca: CA already present in $cadir — leaving it as-is."
         return 0 ;;
      1) ;;
      *) _unchecked_die init-ca "$cadir" "The CA was left as it is." ;;
    esac
    # A CA OpenSSL rejects as its own anchor signs nothing any client accepts (the one an
    # earlier release made on an OpenSSL 1.1 host carries every extension twice). Moved
    # aside, never deleted: a tool does not destroy a key, and the operator may want to look.
    aside="${cadir%/}.unusable-$(date -u +%Y%m%dT%H%M%SZ)"
    ( umask 077; mkdir -p "$aside" ) || die "init-ca: cannot create $aside to move the unusable CA aside — check the path and permissions."
    chmod "$(stat -c '%a' "$cadir")" "$aside" 2>/dev/null || true
    for f in ca.crt ca.key ca.srl; do
      if [ -e "$cadir/$f" ]; then mv -f "$cadir/$f" "$aside/$f" || die "init-ca: cannot move $cadir/$f to $aside."; fi
    done
    echo "ha-etcd-ca: the CA in $cadir is one OpenSSL rejects ($(printf '%s\n' "$VERIFY_OUT" | grep -m1 -iE 'error|invalid' | sed 's/^ *//')) — it can sign nothing a client accepts; moved it to $aside and made a new one."
  fi
  umask 077
  # The CA's whole configuration is this file, never the host's openssl.cnf. OpenSSL 1.1
  # ADDS -addext to the x509_extensions of the system config instead of replacing them,
  # and its v3_ca already states basicConstraints and the key identifiers: the CA came out
  # with each of them twice, and every client rejects such a certificate. With its own
  # -config the CA is the same on 1.1 and 3.x. authorityKeyIdentifier is stated so it is
  # there on both (3.x adds one by itself, 1.1 does not).
  # The name is its own, as rotate-ca gives its CAs: a member's certificate from before the
  # key identifiers were stated may carry no AKI, so OpenSSL picks its issuer by NAME, and
  # two CAs named alike in one trust bundle (a rotation) would have it try the wrong one.
  cnf="$(mktemp)"
  # shellcheck disable=SC2064  # expand now: the name must be removed on return
  trap "rm -f '$cnf'; trap - RETURN" RETURN
  {
    echo "[req]"; echo "distinguished_name=dn"; echo "x509_extensions=v3_ca"; echo "prompt=no"
    echo "[dn]"; echo "CN=okyouin-etcd-ca-$(date -u +%Y%m%d)-$(openssl rand -hex 2)"
    echo "[v3_ca]"
    echo "basicConstraints=critical,CA:TRUE"
    echo "keyUsage=critical,keyCertSign,cRLSign"
    echo "subjectKeyIdentifier=hash"
    echo "authorityKeyIdentifier=keyid:always"
  } > "$cnf"
  run_openssl genrsa -out "$cadir/ca.key" 4096
  run_openssl req -x509 -new -nodes -config "$cnf" -key "$cadir/ca.key" -sha256 -days "$CA_DAYS" \
    -out "$cadir/ca.crt"
  # DEVIATION from taranac: ca.key stays 0600, the operator's alone. taranac gives it to
  # the api's group (999) so its backup archive can carry the CA; OkYouIn's backup seals
  # the CA under the master key instead (seal-etcd-ca).
  chmod 600 "$cadir/ca.key"; chmod 644 "$cadir/ca.crt"
  # Its own output checked by the host's own OpenSSL. An OpenSSL that still gets it wrong
  # leaves nothing behind.
  urc=0; _ca_usable "$cadir" || urc=$?
  if [ "$urc" -ne 0 ]; then
    rm -f "$cadir/ca.crt" "$cadir/ca.key"
    [ "$urc" -eq 1 ] || _unchecked_die init-ca "$cadir" "The CA it had just made was removed: an unchecked CA is not left behind."
    printf '%s\n' "$VERIFY_OUT" | sed 's/^/ha-etcd-ca:   /' >&2
    die "init-ca: the CA OpenSSL on this host just made does not verify as its own anchor (above) — removed it. Run init-ca on a host with another OpenSSL, and report this OpenSSL version: $(openssl version 2>/dev/null)."
  fi
  echo "ha-etcd-ca: generated a new etcd CA in $cadir (ca.crt + ca.key). Every node receives a copy when it joins, so the cluster can still admit nodes after any single machine is lost."
}

issue() {  # <ca-dir> <out-dir> <cn> <san-csv>
  local cadir="$1" outdir="$2" cn="$3" sans="$4" cnf n
  [ -n "$cadir" ] && [ -n "$outdir" ] && [ -n "$cn" ] && [ -n "$sans" ] \
    || die "issue: usage: issue <ca-dir> <out-dir> <cn> <san-csv>"
  [ -s "$cadir/ca.crt" ] && [ -s "$cadir/ca.key" ] || die "issue: no CA in $cadir — run 'ha-etcd-ca.sh init-ca $cadir' first."
  _ca_current_or_die issue "$cadir"
  mkdir -p "$outdir" || die "issue: cannot create $outdir — check the path and permissions."
  _traversable_dir "$outdir"
  cnf="$(mktemp)"
  # shellcheck disable=SC2064  # expand now: the names must be removed on return
  trap "rm -f '$cnf' '$cnf.csr'; trap - RETURN" RETURN
  {
    echo "[req]"; echo "distinguished_name=dn"; echo "req_extensions=v3"; echo "prompt=no"
    echo "[dn]"; echo "CN=$cn"
    echo "[v3]"
    _leaf_ext
    echo "[v3_cert]"   # the certificate's own section: the request's plus the key identifiers
    _leaf_ext ids
    echo "[san]"
  } > "$cnf"
  n="$(_write_sans "$cnf" "$sans")"
  [ "$n" -gt 0 ] || die "issue: <san-csv> '$sans' yielded no usable names. Pass the node's address, e.g. '10.0.0.2,127.0.0.1,localhost'."
  umask 077
  # Made and checked in a directory of its own; the key and the certificate move into
  # <out-dir> together, and only once the certificate verifies: a refusal or a failed
  # openssl leaves the pair already there untouched, never a new key beside an old leaf.
  _staging "$outdir"
  run_openssl genrsa -out "$STAGE/etcd-server.key" 2048
  run_openssl req -new -key "$STAGE/etcd-server.key" -config "$cnf" -out "$cnf.csr"
  run_openssl x509 -req -in "$cnf.csr" -CA "$cadir/ca.crt" -CAkey "$cadir/ca.key" \
    -set_serial "$(random_serial)" -days "$LEAF_DAYS" -sha256 -extensions v3_cert -extfile "$cnf" \
    -out "$STAGE/etcd-server.crt"
  _leaf_or_die issue "$cadir" "$STAGE/etcd-server.crt"
  chmod 600 "$STAGE/etcd-server.key"; chmod 644 "$STAGE/etcd-server.crt"
  mv -f "$STAGE/etcd-server.key" "$outdir/etcd-server.key"
  mv -f "$STAGE/etcd-server.crt" "$outdir/etcd-server.crt"
  cp -f "$cadir/ca.crt" "$outdir/ca.crt"
  chmod 644 "$outdir/ca.crt"
  echo "ha-etcd-ca: issued etcd server leaf for CN=$cn (SAN=$sans) → $outdir/{etcd-server.crt,etcd-server.key,ca.crt}"
}

# ── CSR flow: the key on the node, the CA on the seed ──────────────────────────────
# make-csr writes NO subjectAltName into the request. Not because openssl would honour
# one (it does not, see sign_csr), but because a SAN here would tell every future reader
# that the requester has a say in its own identity. It has none.
make_csr() {  # <out-dir> <cn>
  local outdir="$1" cn="$2" cnf
  [ -n "$outdir" ] && [ -n "$cn" ] \
    || die "make-csr: usage: make-csr <out-dir> <cn>"
  mkdir -p "$outdir" || die "make-csr: cannot create $outdir — check the path and permissions."
  _traversable_dir "$outdir"
  cnf="$(mktemp)"
  # shellcheck disable=SC2064
  trap "rm -f '$cnf'; trap - RETURN" RETURN
  {
    echo "[req]"; echo "distinguished_name=dn"; echo "prompt=no"
    echo "[dn]"; echo "CN=$cn"
  } > "$cnf"
  umask 077
  # Reuse an existing key: a new one would leave the node holding a key that does not
  # match the certificate the seed already signed for it, a failure that shows only as
  # an etcd TLS handshake error hours later.
  if [ -s "$outdir/etcd-server.key" ]; then
    echo "ha-etcd-ca: reusing the existing private key in $outdir (a new one would orphan any leaf already signed for it)." >&2
  else
    run_openssl genrsa -out "$outdir/etcd-server.key" 2048
  fi
  run_openssl req -new -key "$outdir/etcd-server.key" -config "$cnf" -out "$outdir/etcd-server.csr"
  chmod 600 "$outdir/etcd-server.key"; chmod 644 "$outdir/etcd-server.csr"
  # stdout = the path (machine), stderr = the story (human).
  echo "ha-etcd-ca: CN=$cn — private key stays in $outdir/etcd-server.key (never copy it anywhere); send only the CSR." >&2
  echo "$outdir/etcd-server.csr"
}

sign_csr() {  # <ca-dir> <csr-file> <out-file> <san-csv>
  local cadir="$1" csr="$2" out="$3" sans="$4" cnf n subj alg bits min outdir
  [ -n "$cadir" ] && [ -n "$csr" ] && [ -n "$out" ] && [ -n "$sans" ] \
    || die "sign-csr: usage: sign-csr <ca-dir> <csr-file> <out-file> <san-csv>"
  [ -s "$cadir/ca.crt" ] && [ -s "$cadir/ca.key" ] || die "sign-csr: no CA in $cadir — run 'ha-etcd-ca.sh init-ca $cadir' first."
  [ -s "$csr" ] || die "sign-csr: '$csr' is missing or empty — the joining node produces it with 'ha-etcd-ca.sh make-csr'."
  _ca_current_or_die sign-csr "$cadir"

  # A CSR is UNTRUSTED INPUT: it arrives over the network from a machine that is not yet
  # a member. `req -verify` checks the request's self-signature, i.e. that the sender
  # holds the private key of the public key it asks us to certify.
  openssl req -in "$csr" -noout -verify >/dev/null 2>&1 \
    || die "sign-csr: '$csr' is not a valid PKCS#10 request, or its self-signature does not verify. Have the node regenerate it with 'ha-etcd-ca.sh make-csr'."

  # Refuse a weak key: the requester chooses its key strength, so this is the only place
  # it can be policed; a CA-blessed 512-bit key would be trusted by every member.
  alg="$(openssl req -in "$csr" -noout -text | sed -n 's/.*Public Key Algorithm: *//p' | head -1)"
  bits="$(openssl req -in "$csr" -noout -text | sed -n 's/.*Public-Key: *(\([0-9]*\) bit).*/\1/p' | head -1)"
  case "$alg" in
    rsaEncryption|dsaEncryption) min=2048 ;;
    id-ecPublicKey)              min=256 ;;
    *) die "sign-csr: unsupported public key algorithm '${alg:-unknown}' in '$csr'. Regenerate the request with 'ha-etcd-ca.sh make-csr' (RSA-2048)." ;;
  esac
  [ -n "$bits" ] && [ "$bits" -ge "$min" ] 2>/dev/null \
    || die "sign-csr: refusing to sign a ${bits:-?}-bit $alg key (minimum $min): a weak key would be trusted by every member. Regenerate the request with 'ha-etcd-ca.sh make-csr'."

  # The subject is read for the LOG LINE ONLY: whatever the requester typed, no authority.
  subj="$(openssl req -in "$csr" -noout -subject 2>/dev/null | sed 's/^subject= *//')"

  outdir="$(dirname "$out")"
  mkdir -p "$outdir" || die "sign-csr: cannot create $outdir — check the path and permissions."

  # ══ THE LOAD-BEARING RULE ═══════════════════════════════════════════════════════
  # The SANs are written HERE, from the <san-csv> the SIGNER passed, never read from the
  # CSR. Client TLS is one-way: a member's identity IS the set of addresses in its
  # certificate. Honouring a requester's subjectAltName would let a joining node mint a
  # certificate for any address, an existing member's included, and impersonate it to
  # every Patroni/etcdctl client (they check only "signed by our CA, address matches").
  # The seed knows the right address: it issued the join token FOR that address.
  # openssl's default is on our side (`x509 -req` copies no extensions), but a default
  # is not a control: the -extfile below is, and -copy_extensions none locks the default
  # where the installed openssl accepts the flag.
  # ════════════════════════════════════════════════════════════════════════════════
  cnf="$(mktemp)"
  # shellcheck disable=SC2064
  trap "rm -f '$cnf'; trap - RETURN" RETURN
  { echo "[v3]"; _leaf_ext ids; echo "[san]"; } > "$cnf"   # key identifiers: see _leaf_ext
  n="$(_write_sans "$cnf" "$sans")"
  [ "$n" -gt 0 ] || die "sign-csr: <san-csv> '$sans' yielded no usable names. Pass the node's address, e.g. '10.0.0.2,127.0.0.1,localhost'."

  # -copy_extensions exists from OpenSSL 3.0; on 1.1.1 the behaviour is the same (no
  # copying) but the flag is refused, so probe instead of assuming.
  local nocopy=()
  if openssl x509 -help 2>&1 | grep -q -- '-copy_extensions'; then nocopy=(-copy_extensions none); fi

  # Signed and checked beside <out-file>, moved over it only once it verifies: a refusal
  # leaves a certificate already at <out-file> as it was.
  _staging "$outdir"
  run_openssl x509 -req -in "$csr" -CA "$cadir/ca.crt" -CAkey "$cadir/ca.key" \
    -set_serial "$(random_serial)" -days "$LEAF_DAYS" -sha256 -extensions v3 -extfile "$cnf" \
    ${nocopy[@]+"${nocopy[@]}"} \
    -out "$STAGE/leaf.crt"
  _leaf_or_die sign-csr "$cadir" "$STAGE/leaf.crt"
  chmod 644 "$STAGE/leaf.crt"
  mv -f "$STAGE/leaf.crt" "$out"
  echo "ha-etcd-ca: signed CSR [$subj] → $out (SAN=$sans, chosen by this signer; any SAN in the request was ignored)."
}

cmd="${1:-}"; shift || true
case "$cmd" in
  init-ca)  init_ca "${1:-}" ;;
  issue)    issue "${1:-}" "${2:-}" "${3:-}" "${4:-}" ;;
  make-csr) make_csr "${1:-}" "${2:-}" ;;
  sign-csr) sign_csr "${1:-}" "${2:-}" "${3:-}" "${4:-}" ;;
  ""|-h|--help|help)
    # The header block above IS the help text (up to the closing ===== line).
    awk 'NR > 2 && /^# =====/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"
    ;;
  *) die "unknown command '$cmd' (expected: init-ca | issue | make-csr | sign-csr). See: ha-etcd-ca.sh --help" ;;
esac
