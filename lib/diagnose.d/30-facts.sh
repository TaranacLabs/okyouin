# shellcheck shell=bash
# shellcheck disable=SC2329,SC2153  # functions called through the registry; SINCE/DIAG_TMP come from diagnose.sh
# =============================================================================
# diagnose.d/30-facts.sh — the database facts of ./okyouin diagnose (sourced by
# diagnose.sh; see its header for the section API).
#
# What the database says per protocol, read by the api itself:
#   python -m app.scripts.diag all --since <window> --format text [--app] [--device] [--user]
# (backend/app/scripts/diag: read only, an allow-list of columns, stored secrets only as
# set / length / keyed fingerprint, filtered by the api before it prints). ONE `all` call,
# split here by subject: every call costs ~6 s of start-up, `all` about the same as one
# subject (measured on the dev stack, 2026-11-25). `user --user NAME` is a second call
# when --user is given. Each subject's `<subject> finding …` lines become findings.
# Written with diag_put_facts: the host's name-based patterns would mask the report's own
# facts (secret={set,length,fp}, objectClass=…); the value filter and final check apply.
# The api not running, an error, a timeout: a finding, never the end of the run.
# The protocol mode (--protocol, diagnose-capture.sh): ONE call of that protocol's subject
# for exactly the capture window (--since START --until END), instead of `all`.
# =============================================================================

DIAG_FACT_SUBJECTS=(radius ldap kerberos oidc saml mfa agents)
DIAG_FACT_MAX_FINDINGS=15      # per subject in summary.txt; the rest stay in facts/<subject>.txt
DIAG_FACT_MAX_DAYS=31          # the api's longest window

# <subject> <api container> <out file> <args…> — the api's report of <subject> into <out file>
# (DIAG_TMP: the caller puts it into the archive, through diag_put_facts). 1 = no report.
facts_call() {
  local subject="$1" ct="$2" out="$3" rc why; shift 3
  DIAG_TIMEOUT="${DIAG_DB_TIMEOUT}" diag_t docker exec "${ct}" python -m app.scripts.diag "${subject}" "$@" \
    > "${out}" 2> "${out}.err"
  rc=$?
  [ "${rc}" -eq 0 ] && return 0
  case "${rc}" in
    124) why="it did not finish within ${DIAG_DB_TIMEOUT} s (OKYOUIN_DIAG_DB_TIMEOUT)" ;;
    2)   why="it refused an option: $(grep -m1 -E 'ERROR|error' "${out}.err" | diag_scrub | cut -c1-200)" ;;
    *)   why="exit ${rc}: $(grep -m1 -E 'ERROR|Error|error|No module' "${out}.err" | diag_scrub | cut -c1-200)" ;;
  esac
  diag_finding facts "The api's database report '${subject}' failed (${why}); facts/ lacks it, see facts/errors.txt."
  diag_scrub < "${out}.err" | cut -c1-2000 >&2   # → facts/errors.txt (the section's stderr)
  rm -f "${out}"
  return 1
}

# <subject> <report file> — its `<subject> finding code=… text=… …` lines → findings.
facts_findings() {
  local subject="$1" file="$2" n=0 total text
  total="$(grep -c "^${subject} finding " "${file}" 2>/dev/null)" || total=0
  while IFS= read -r text; do
    n=$((n + 1))
    [ "${n}" -le "${DIAG_FACT_MAX_FINDINGS}" ] || break
    diag_finding "${subject}" "${text} (facts/${subject}.txt)"
  done < <(grep "^${subject} finding " "${file}" | sed -E \
      -e 's/^[a-z]+ finding (code=([^ ]*) )?//' \
      -e 's/^text="(([^"\\]|\\.)*)".*/\1/' -e 's/^text=([^ ]*).*/\1/' \
      -e 's/\\"/"/g; s/\\\\/\\/g' | cut -c1-400)
  [ "${total}" -le "${DIAG_FACT_MAX_FINDINGS}" ] \
    || diag_finding "${subject}" "… and $((total - DIAG_FACT_MAX_FINDINGS)) more finding(s) in facts/${subject}.txt."
}

sec_facts() {
  local ct raw s since args=() call=all subjects=("${DIAG_FACT_SUBJECTS[@]}")
  if ! ct="$(diag_running api)"; then
    diag_finding facts "The api container is not running: no database facts (radius, ldap, kerberos, oidc, saml, mfa, agents) in this archive. Start the stack (./okyouin up) and run diagnose again."
    return 0
  fi
  since="${SINCE}"
  if [ -n "${PROTOCOL:-}" ]; then
    call="${CAPTURE_SUBJECT[${PROTOCOL}]}"; subjects=("${call}")
    args=(--since "${CAPTURE_STARTED}" --until "${CAPTURE_ENDED}" --format text)
  else
    if [ "${SINCE_MIN}" -gt $((DIAG_FACT_MAX_DAYS * 1440)) ]; then
      since="${DIAG_FACT_MAX_DAYS}d"
      diag_finding facts "The database facts cover the last ${DIAG_FACT_MAX_DAYS} days only (the api's longest window), not --since ${SINCE}."
    fi
    args=(--since "${since}" --format text)
  fi
  [ -z "${DIAG_APP}" ]    || args+=(--app "${DIAG_APP}")
  # ldap's --device is the directory server, not a client of OkYouIn: it narrows nothing there.
  [ -z "${DIAG_DEVICE}" ] || [ "${PROTOCOL:-}" = ldap ] || args+=(--device "${DIAG_DEVICE}")
  [ -z "${DIAG_USER}" ]   || args+=(--user "${DIAG_USER}")

  raw="${DIAG_TMP}/facts.all"
  if facts_call "${call}" "${ct}" "${raw}" "${args[@]}"; then
    grep -E "^${call} (header|summary) " "${raw}" | diag_put_facts run.txt
    for s in "${subjects[@]}"; do
      grep "^${s} " "${raw}" | grep -vE "^${s} (header|summary) " | diag_put_facts "${s}.txt"
      facts_findings "${s}" "${raw}"
    done
    # Anything else (a subject a newer api adds): kept, not lost.
    grep -vE "^(all|$(IFS='|'; echo "${subjects[*]}")) " "${raw}" | diag_put_facts other.txt
    if ! grep -qE "^${call} summary .*errors=\[\]" "${raw}"; then
      diag_finding facts "A part of the api's database report failed: the errors are in the last line of facts/run.txt (the other parts are complete)."
    fi
    if grep -qE "^${call} header .*unlearnable_secrets=[1-9]" "${raw}"; then
      diag_finding secrets "Some stored secrets do not decrypt with this node's master key, so the api cannot filter them (facts/run.txt, unlearnable_secrets)."
    fi
    rm -f "${raw}"
  fi

  if [ -n "${DIAG_USER}" ]; then
    args=(--user "${DIAG_USER}" --since "${since}" --format text)
    [ -z "${PROTOCOL:-}" ] || args=(--user "${DIAG_USER}" --since "${CAPTURE_STARTED}" --until "${CAPTURE_ENDED}" --format text)
    [ -z "${DIAG_DEVICE}" ] || [ "${PROTOCOL:-}" = ldap ] || args+=(--device "${DIAG_DEVICE}")
    raw="${DIAG_TMP}/facts.user"
    if facts_call user "${ct}" "${raw}" "${args[@]}"; then
      diag_put_facts user.txt < "${raw}"
      facts_findings user "${raw}"
      rm -f "${raw}"
    fi
  fi
  return 0
}

diag_section facts "database facts per protocol (radius ldap kerberos oidc saml mfa agents; --user/--app/--device), read by the api" sec_facts
diag_describe "facts/run.txt"   "the api's report: header (window, selectors, database role) and summary (counts, errors)"
diag_describe "facts/user.txt"  "one account (--user): state, groups, MFA, sessions, and the timeline of its sign-ins"
diag_describe "facts/other.txt" "report lines of a subject this collector does not know"
diag_describe "facts/radius-as-*.txt" "--protocol radius behind NAT: the facts of the window for the address the daemon sees the device as"
diag_describe "facts/*.txt"     "what the database says about one protocol: configuration, journals of the window, findings"
