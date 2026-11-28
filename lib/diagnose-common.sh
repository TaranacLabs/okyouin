# shellcheck shell=bash
# =============================================================================
# diagnose-common.sh — the secret filter and the small helpers shared by the collectors
# (sourced, never executed): diagnose.sh (./okyouin diagnose) and diagnose-gate.sh
# (oky-gate-install.sh diagnose). Moved here unchanged from diagnose.sh; its header
# (SECRETS) explains the rules.
#
# The caller sets: DIAG_TMP (a mode-700 scratch directory), DIAG_FINDINGS (the findings
# file), DIAG_SECTION_DIR (where diag_put writes), WORK (the archive's directory),
# DIAG_TIMEOUT, DIAG_MINLEN. Then: write_filters; fill the secret list (diag_learn, one
# value per line, then diag_expand_secrets); diag_put …; diag_final_check before packing.
# =============================================================================

diag_t() {  # <cmd…> — bounded in time, so one hung container cannot hang the collector
  if command -v timeout >/dev/null 2>&1; then timeout "${DIAG_TIMEOUT}" "$@"; else "$@"; fi
}

# A key whose value is a secret: by its name (a path to a secret is not one).
is_secret_key() {
  local k; k="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
  case "${k}" in *_FILE|*_DIR|*_PATH|*CERTFILE|*_PORT|*_USERNAME|*_USER) return 1 ;; esac
  case "${k}" in
    *PASSWORD*|*PASSWD*|*PASSPHRASE*|*SECRET*|*TOKEN*|*PRIVATE*|*CREDENTIAL*|*LICENSE*|*APIKEY*|*API_KEY*|*_KEY|*_KEY_*|KEY|*_PSK|*_PW) return 0 ;;
  esac
  return 1
}

diag_finding() {  # <tag> <text…> — one finding for summary.txt (prose; folded at print)
  local tag="$1"; shift
  printf '%s\t%s\n' "${tag}" "$*" >> "${DIAG_FINDINGS}"
}

write_filters() {
  # (a) + (b): known values and PEM private keys. awk, byte-wise (LC_ALL=C), literal
  # matching (index()), longest value first so a value inside a longer one cannot
  # leave the longer one's rest behind.
  cat > "${DIAG_TMP}/scrub.awk" <<'AWK'
function lrep(line, s, rep,   out, p) {
  out = ""
  while ((p = index(line, s)) > 0) { out = out substr(line, 1, p - 1) rep; line = substr(line, p + length(s)) }
  return out line
}
BEGIN {
  n = 0
  while ((getline s < SECRETS) > 0) if (length(s) > 0) { n++; sec[n] = s }
  close(SECRETS)
  for (i = 2; i <= n; i++) { v = sec[i]; j = i - 1
    while (j > 0 && length(sec[j]) < length(v)) { sec[j + 1] = sec[j]; j-- }
    sec[j + 1] = v }
  inkey = 0
}
{
  line = $0
  if (inkey) {
    if (line ~ /-----END [A-Z0-9 ]*PRIVATE KEY-----/) { inkey = 0; sub(/^.*-----END [A-Z0-9 ]*PRIVATE KEY-----/, "", line) }
    else next
  }
  # Inline (a JSON-escaped PEM inside one log line) and the start of a block.
  while (line ~ /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/) {
    p = match(line, /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/)
    head = substr(line, 1, p - 1); rest = substr(line, p + RLENGTH)
    if (match(rest, /-----END [A-Z0-9 ]*PRIVATE KEY-----/)) line = head "<PRIVATE KEY REMOVED>" substr(rest, RSTART + RLENGTH)
    else { line = head "<PRIVATE KEY REMOVED>"; inkey = 1; break }
  }
  for (i = 1; i <= n; i++) if (index(line, sec[i])) line = lrep(line, sec[i], "<MASKED>")
  print line
}
AWK
  # The variants a value takes in a log: JSON-escaped and URL-encoded (one per line).
  cat > "${DIAG_TMP}/expand.awk" <<'AWK'
BEGIN { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i }
function jesc(s,   o, i, c) { o = ""
  for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); if (c == "\\" || c == "\"") o = o "\\" c; else o = o c }
  return o }
function uenc(s,   o, i, c) { o = ""
  for (i = 1; i <= length(s); i++) { c = substr(s, i, 1)
    if (c ~ /[A-Za-z0-9._~-]/) o = o c; else o = o sprintf("%%%02X", ord[c]) }
  return o }
length($0) >= MINLEN { print; print jesc($0); u = uenc($0); print u; gsub(/%20/, "+", u); print u }
AWK
  # (c) patterns. GNU sed -E; I = case-insensitive. Order matters: URLs first.
  cat > "${DIAG_TMP}/scrub.sed" <<'SED'
s/\$argon2(id|i|d)\$[^"'[:space:]]+/<HASH>/g
s/\$(2[abxy]|[156]|pbkdf2(-sha[0-9]+)?|scrypt|sha(256|512)-crypt)\$[^"'[:space:]]+/<HASH>/g
s#([A-Za-z][A-Za-z0-9+.-]*://[^/:@[:space:]"']*):[^@/[:space:]"']*@#\1:<MASKED>@#g
s#(/webpush/manifest/)[^/?"'[:space:]]+#\1<MASKED>#g
s/([?&](token|secret|t|i|k|key|code|state|nonce|password|passwd|pass|pwd|otp|id_token|id_token_hint|access_token|refresh_token|client_secret|client_assertion|samlrequest|samlresponse|relaystate|signature|ticket|wait_token|session|sid|auth|apikey|api_key|license_key|code_verifier|assertion|request|jwt)=)[^&#"'[:space:]]*/\1<MASKED>/Ig
s#([?&][A-Za-z0-9_.-]+=)[A-Za-z0-9_~.%+/=-]{24,}#\1<MASKED>#g
s/((^|[^A-Za-z0-9_-])(set-cookie|cookie|authorization|proxy-authorization|www-authenticate|x-okyouin-radius-token)\\?["']?[[:space:]]*[:=][[:space:]]*)(\\?"([^"\\]|\\[^"])*\\?"|[^"]*)/\1<MASKED>/Ig
s#/[A-Za-z0-9_:%=-]{40,}#/<MASKED>#g
s/("(auth|p256dh)"[[:space:]]*:[[:space:]]*)"[^"]*"/\1"<MASKED>"/g
s#\b(Bearer|Basic|Negotiate|NTLM|Kerberos)[[:space:]]+[A-Za-z0-9+/=._~-]{8,}#\1 <MASKED>#g
s/((__Host-|__Secure-)?okyouin_[A-Za-z0-9_]*=)[^;[:space:]"'&,]+/\1<MASKED>/g
s/(((MS-CHAP2?|MS-MPPE|CHAP|MS-CHAP)-[A-Za-z0-9-]+|Tunnel-Password|EAP-Message|Message-Authenticator|State|Proxy-State|Class)[[:space:]]*(:=|\+=|==|=|:)[[:space:]]*)("([^"\\]|\\.)*"|[^[:space:],]+)/\1<MASKED>/g
s/(\\?["']?[A-Za-z0-9_.-]*(password|passwd|passphrase|pass|pwd|secret|token|api[_-]?key|apikey|private[_-]?key|privkey|credential|license[_-]?key|bind[_-]?pw|psk|seed|totp|hmac)[A-Za-z0-9_.-]*\\?["']?[[:space:]]*(=>|:=|[:=])[[:space:]]*)(\\"([^"\\]|\\[^"])*\\"|"([^"\\]|\\.)*"|'[^']*'|[^"'[:space:],;&)}]+)/\1<MASKED>/Ig
s/(PASSWORD[[:space:]]+)'[^']*'/\1'<MASKED>'/Ig
s/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*/<JWT>/g
s/gAAAAA[A-Za-z0-9_=-]{20,}/<FERNET>/g
s#otpauth://[^"'[:space:]]*#otpauth://<MASKED>#g
SED
  # The api's report (diag_put_facts): every rule but the two that read `name=value` by the
  # NAME — the report's own keys (secret={set,length,fp}, unlearnable_secrets=0, an LDAP
  # filter's objectClass=…) are facts, and it holds no secret value (allow-list + the
  # api's filter). The value filter and every value-shaped pattern still apply.
  LC_ALL=C grep -vF -e 'Tunnel-Password|EAP-Message' -e '(password|passwd|passphrase|pass|pwd|secret|token' \
    "${DIAG_TMP}/scrub.sed" > "${DIAG_TMP}/scrub-facts.sed"
}

# Adds the secret values (stdin, one per line) to the filter's list.
diag_learn() { cat >> "${DIAG_TMP}/secrets.raw"; }
# Every password inside a URL (scheme://user:password@host) of stdin, one per line.
url_passwords() { sed -nE 's#.*[A-Za-z][A-Za-z0-9+.-]*://[^/:@[:space:]"]*:([^@/[:space:]"]+)@.*#\1#p'; }
# Unescapes a FreeRADIUS double-quoted value (render.escape_freeradius: \\ and \").
unescape_fr() { LC_ALL=C awk '{ o=""; s=$0; while ((p = index(s, "\\")) > 0) { o = o substr(s, 1, p-1) substr(s, p+1, 1); s = substr(s, p+2) } print o s }'; }

diag_scrub() {  # stdin → stdout, every rule above
  LC_ALL=C awk -v SECRETS="${DIAG_TMP}/secrets" -f "${DIAG_TMP}/scrub.awk" \
    | LC_ALL=C sed -E -f "${DIAG_TMP}/scrub.sed"
}

# stdin → <the running section's dir>/<relpath>, scrubbed. An empty result is not kept.
diag_put() {
  local dest="${DIAG_SECTION_DIR}/$1"
  mkdir -p "$(dirname "${dest}")"
  diag_scrub > "${dest}"
  [ -s "${dest}" ] || rm -f "${dest}"
}

# stdin → its newest whole lines, at most <bytes> in all; "trimmed" into <flag> when lines
# were dropped. Memory is bounded by <bytes>.
cap_lines() {  # <bytes> <flag file>
  LC_ALL=C awk -v cap="$1" -v flag="$2" '
    BEGIN { h = 1 }
    { l[++n] = $0; b += length($0) + 1
      while (b > cap && h <= n) { b -= length(l[h]) + 1; delete l[h]; h++; cut = 1 } }
    END { for (i = h; i <= n; i++) print l[i]; if (cut) print "trimmed" > flag }'
}

# The final check: a file in which a known secret or a private key survived is dropped.
# Fixed-string search for every value of the list; nothing to search for = no hit.
diag_final_check() {
  local f
  DROPPED=()
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    rm -f "${f}"; DROPPED+=("${f#"${WORK}/"}")
  done < <( { [ -s "${DIAG_TMP}/secrets" ] && LC_ALL=C grep -rlF -f "${DIAG_TMP}/secrets" "${WORK}" 2>/dev/null
             LC_ALL=C grep -rlE -- '-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----' "${WORK}" 2>/dev/null; } | sort -u || true)
  for f in ${DROPPED[@]+"${DROPPED[@]}"}; do
    diag_finding secrets "${f} was LEFT OUT: a secret value survived the filter in it. Please tell support which file (the rest is complete)."
  done
}

# The learned values (secrets.raw) → the expanded list (≥ DIAG_MINLEN, JSON-escaped and
# URL-encoded variants), shared by the filter and the final check.
diag_expand_secrets() {
  [ -f "${DIAG_TMP}/secrets.raw" ] || : > "${DIAG_TMP}/secrets.raw"
  LC_ALL=C awk -v MINLEN="${DIAG_MINLEN}" -f "${DIAG_TMP}/expand.awk" "${DIAG_TMP}/secrets.raw" \
    | LC_ALL=C sort -u > "${DIAG_TMP}/secrets"
  rm -f "${DIAG_TMP}/secrets.raw"
}

# Run through sudo, the archive would be root:root 0600 and the operator who called sudo
# could not fetch it with scp as himself. Hand the archive (mode stays 0600) and the
# output directory — only when this run created it — to the user who called sudo
# (SUDO_UID/SUDO_GID, else SUDO_USER). A real root login (no SUDO_*) or sudo from
# root keeps root. Prints the new owner's name for the caller to say so; nothing otherwise.
diag_hand_to_sudo_user() {  # <archive> [<output dir created by this run>]
  local archive="$1" dir="${2:-}" uid="${SUDO_UID:-}" gid="${SUDO_GID:-}" name
  [ "$(id -u)" = 0 ] || return 0
  if [ -z "${uid}" ] && [ -n "${SUDO_USER:-}" ]; then
    uid="$(id -u -- "${SUDO_USER}" 2>/dev/null)" || uid=""
    gid="$(id -g -- "${SUDO_USER}" 2>/dev/null)" || gid=""
  fi
  [[ "${uid}" =~ ^[0-9]+$ ]] && [ "${uid}" != 0 ] || return 0
  [[ "${gid}" =~ ^[0-9]+$ ]] || gid="$(id -g -- "${uid}" 2>/dev/null)" || return 0
  [[ "${gid}" =~ ^[0-9]+$ ]] || return 0
  [ -f "${archive}" ] || return 0
  chown "${uid}:${gid}" "${archive}" 2>/dev/null || return 0
  chmod 600 "${archive}" 2>/dev/null || true
  [ -z "${dir}" ] || [ ! -d "${dir}" ] || chown "${uid}:${gid}" "${dir}" 2>/dev/null || true
  name="${SUDO_USER:-}"
  [ -n "${name}" ] || name="$(id -un -- "${uid}" 2>/dev/null)" || name=""
  echo "${name:-uid ${uid}}"
}
