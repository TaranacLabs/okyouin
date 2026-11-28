# shellcheck shell=bash
# shellcheck disable=SC2016,SC2329  # docker templates / sh -c scripts; functions called through the registry
# =============================================================================
# diagnose.d/20-radius.sh — the RADIUS section of ./okyouin diagnose (sourced by
# diagnose.sh; see its header for the section API).
#
# What taranac's collector reads of the RADIUS daemon from the outside, without the
# database: the generated configuration with every secret masked (its
# config/daemon-config.masked.txt), the ports the daemon ACTUALLY listens on inside
# the container (its step 2), and here the supervisor's status files (OkYouIn's
# .radius_status.json / .radius_check.json: which render serves, why one was refused).
# The daemon's log is in logs/, its version and clock in containers/.
#
# Later (B-056 RADIUS stage): the database facts through an in-container CLI — the
# applications as rendered, auth/accounting/dropped-packet journals of the window,
# supervisor incidents — and taranac's per-device capture (--device).
# =============================================================================

# The files of app.modules.radius.render.CONFIG_FILES (radius/scripts/run.sh RENDERED_FILES).
DIAG_RADIUS_FILES=(clients.conf radiusd.conf sites-enabled/aaa mods-enabled/python_aaa dictionary dictionary.custom)

sec_radius() {
  local ct f
  if ! ct="$(diag_running radius)"; then
    diag_finding radius "The radius container is not running: nothing answers RADIUS on this node."
    return 0
  fi
  for f in "${DIAG_RADIUS_FILES[@]}"; do
    diag_exec "${ct}" sh -c 'cat "/etc/raddb/$1" 2>/dev/null' sh "${f}" 2>/dev/null \
      | diag_put "config/$(printf '%s' "${f}" | tr '/' '_').masked"
  done
  if [ ! -f "${DIAG_SECTION_DIR}/config/clients.conf.masked" ]; then
    diag_finding radius "The radius container has no rendered clients.conf: it still runs the bootstrap configuration, which rejects every request (the api has not rendered one yet — see logs/ of the api and radius)."
  fi

  for f in .radius_status.json .radius_check.json; do
    diag_exec "${ct}" sh -c 'cat "/var/lib/okyouin-radius/$1" 2>/dev/null' sh "${f}" 2>/dev/null \
      | diag_put "status/${f#.}"
  done
  if grep -q '"ok": *false' "${DIAG_SECTION_DIR}/status/radius_status.json" 2>/dev/null; then
    diag_finding radius "radiusd refused the last configuration the api rendered; the previous one keeps serving. The reason is in radius/status/radius_status.json (error)."
  fi

  # Read from the running process, never from the documented defaults (taranac).
  diag_exec "${ct}" sh -c '(ss -lntup 2>/dev/null || netstat -lntup 2>/dev/null || cat /proc/net/udp /proc/net/udp6 2>/dev/null)' 2>&1 \
    | diag_put listening.txt
  return 0
}

diag_section radius "RADIUS: rendered configuration (secrets masked), supervisor status, listeners" sec_radius
diag_describe "radius/config/*"            "a file of the rendered FreeRADIUS configuration, every secret masked"
diag_describe "radius/status/radius_status.json" "the supervisor's verdict on the last render: which one serves, why one was refused"
diag_describe "radius/status/radius_check.json"  "the verdict of the last custom-dictionary check"
diag_describe "radius/listening.txt"       "the sockets radiusd listens on inside the container"
