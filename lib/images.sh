#!/usr/bin/env bash
# shellcheck disable=SC2034  # IMG_* globals are read by the scripts that source this file
# ============================================================================
# images.sh — getting a release's images onto this host, and proving they are here
# BEFORE anything starts. Sourced by install.sh and okyouin-update.sh; never run.
#
# Two ways in, one check:
#   · from a registry: `docker compose pull` (the default), with a what/why/how
#     message when the registry cannot be reached instead of Docker's bare error;
#   · from the release's image archive, offline: `--images okyouin-images-<ver>.tar.zst`
#     (made by deploy/build-release.sh next to the bundle tarball): its checksum is
#     compared with the SHA256SUMS beside it, then it is loaded (`zstd -dc | docker load`,
#     a .tar / .tar.gz directly with `docker load -i`);
#   · then every image the compose file names must be present by that exact reference
#     (`docker image inspect`). The stack is started with `up --pull never`, so a missing
#     image is a refusal naming it, never a silent pull attempt.
#
# Port of taranac's offline image path: the payload archive is `docker save … | zstd`
# (deploy/iso/build-iso.sh), loaded with `zstd -dc … | docker load` and followed by the
# "every image this bundle asks for is present, by the reference it uses" check
# (deploy/ova/build-golden-image.sh). taranac runs that from its appliance; here the
# installer and the updater take the archive as a parameter.
#
# Callers define info / ok / warn. Every function prints its own refusal (what, why,
# how) to stderr and returns 1; the caller decides whether that stops the run.
# ============================================================================

IMG_ARCHIVE_NAME_HINT="okyouin-images-<version>.tar.zst"
IMG_LOADED=()     # references the last img_load_archive loaded ("Loaded image: …")

_img_say() { printf '%s\n' "$@" >&2; }

# The references of <refs…> that are not on this host, one per line.
img_missing() {
    local r
    for r in "$@"; do
        [ -n "${r}" ] || continue
        docker image inspect "${r}" >/dev/null 2>&1 || printf '%s\n' "${r}"
    done
}

# The registry a reference is pulled from (Docker's rule: a first path part with a dot,
# a colon or "localhost" is a host, anything else is Docker Hub).
img_registry() {  # <ref>
    local first="${1%%/*}"
    case "$1" in
        */*) case "${first}" in *.*|*:*|localhost) printf '%s' "${first}"; return 0 ;; esac ;;
    esac
    printf 'docker.io'
}

# The distinct registries of <refs…>, comma-separated.
img_registries() {
    local r out=""
    for r in "$@"; do
        [ -n "${r}" ] || continue
        case ",${out}," in *",$(img_registry "${r}"),"*) ;; *) out="${out:+${out}, }$(img_registry "${r}")" ;; esac
    done
    printf '%s' "${out}"
}

# An archive path as given (relative = where the operator stood: <caller pwd>).
img_abs_path() {  # <path> <caller pwd>
    case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "${2:-${PWD}}" "$1" ;; esac
}

# Is <file> a readable image archive, and does it match the SHA256SUMS beside it?
# IMG_VERIFY_NOTE says what was checked. 1 = refused (printed).
IMG_VERIFY_NOTE=""
img_check_archive() {  # <file>
    local f="$1" sums want have base
    IMG_VERIFY_NOTE=""
    if [ ! -f "${f}" ] || [ ! -r "${f}" ]; then
        _img_say "✗ --images ${f}: no such readable file. Nothing was changed." \
                 "  The release's image archive (${IMG_ARCHIVE_NAME_HINT}) ships next to the bundle" \
                 "  (okyouin-bundle-<version>.tar.gz) with their SHA256SUMS. Copy it to this host and give its path."
        return 1
    fi
    case "${f}" in
        *.tar.zst|*.tar.zstd|*.tzst|*.tar|*.tar.gz|*.tgz) ;;
        *) _img_say "✗ --images ${f}: not an image archive by its name (.tar.zst, .tar.gz or .tar). Nothing was changed." \
                    "  Give the release's ${IMG_ARCHIVE_NAME_HINT}, or an archive written by  docker save."
           return 1 ;;
    esac
    case "${f}" in
        *.zst|*.zstd|*.tzst)
            if ! command -v zstd >/dev/null 2>&1; then
                _img_say "✗ ${f} is zstd-compressed and this host has no zstd command. Nothing was changed." \
                         "  Install it (Debian/Ubuntu: sudo apt-get install zstd · RHEL/Fedora: sudo dnf install zstd)," \
                         "  or decompress it on another machine (zstd -d ${f##*/}) and give the .tar instead."
                return 1
            fi ;;
    esac
    base="${f##*/}"
    sums="$(dirname "${f}")/SHA256SUMS"
    want=""
    [ -f "${sums}" ] && want="$(awk -v n="${base}" '$2 == n || $2 == "*" n { print $1; exit }' "${sums}")"
    if [ -z "${want}" ]; then
        IMG_VERIFY_NOTE="not checksum-verified (no SHA256SUMS line for ${base} beside it)"
        return 0
    fi
    command -v sha256sum >/dev/null 2>&1 || { IMG_VERIFY_NOTE="not checksum-verified (no sha256sum here)"; return 0; }
    have="$(sha256sum "${f}" | cut -d' ' -f1)"
    if [ "${have}" != "${want}" ]; then
        _img_say "✗ ${base} does not match its checksum in ${sums}. Nothing was changed." \
                 "  The copy is damaged or incomplete (sha256 ${have}, SHA256SUMS says ${want})." \
                 "  Copy it again from the release (both files together) and re-run."
        return 1
    fi
    IMG_VERIFY_NOTE="checksum verified (SHA256SUMS)"
    return 0
}

# The image references an archive holds, read from its manifest.json (no load).
img_archive_refs() {  # <file>
    local f="$1"
    {
        case "${f}" in
            *.zst|*.zstd|*.tzst) zstd -dc -- "${f}" 2>/dev/null | tar -xOf - manifest.json 2>/dev/null ;;
            *.gz|*.tgz)          tar -xzOf "${f}" manifest.json 2>/dev/null ;;
            *)                   tar -xOf "${f}" manifest.json 2>/dev/null ;;
        esac
    } | grep -oE '"RepoTags":\[[^]]*\]' | grep -oE '"[^"]+"' | tr -d '"' | grep -v '^RepoTags$' | sort -u
    return 0
}

# Before a load: the references of <refs…> that are neither on this host nor in <file>'s
# manifest — an archive of another release is refused without a minute of loading (N3).
# 0 = nothing lacking · 1 = lacking (IMG_LACKING; IMG_LOADED = what the archive holds, for
# img_refuse_missing) · 2 = the manifest could not be read (the load and the check after it decide).
IMG_LACKING=()
img_archive_lacks() {  # <file> <refs…>
    local f="$1" r held_txt; shift
    local -a held=()
    IMG_LACKING=()
    mapfile -t held < <(img_archive_refs "${f}")
    [ ${#held[@]} -gt 0 ] || return 2
    held_txt="$(printf '%s\n' "${held[@]}")"
    for r in "$@"; do
        [ -n "${r}" ] || continue
        grep -qxF -- "${r}" <<<"${held_txt}" && continue
        docker image inspect "${r}" >/dev/null 2>&1 && continue
        IMG_LACKING+=("${r}")
    done
    [ ${#IMG_LACKING[@]} -gt 0 ] || return 0
    IMG_LOADED=("${held[@]}")
    return 1
}

# Load <file> into Docker. IMG_LOADED = the references it loaded. 1 = refused (printed).
img_load_archive() {  # <file>
    local f="$1" out rc=0
    IMG_LOADED=()
    info "Loading the images from ${f##*/} (a few minutes for a full release; the running stack is not touched) ..."
    case "${f}" in
        *.zst|*.zstd|*.tzst) out="$(set -o pipefail; zstd -dc -- "${f}" | docker load 2>&1)" || rc=$? ;;
        *)                   out="$(docker load -i "${f}" 2>&1)" || rc=$? ;;
    esac
    if [ "${rc}" -ne 0 ]; then
        printf '%s\n' "${out}" | tail -5 | sed 's/^/     /' >&2
        _img_say "✗ docker load of ${f##*/} failed (above). Nothing was started." \
                 "  Usually: not enough free disk under Docker's data root (docker system df), or a damaged copy" \
                 "  (compare it with the release's SHA256SUMS). Fix that and run the same command again."
        return 1
    fi
    mapfile -t IMG_LOADED < <(printf '%s\n' "${out}" | sed -n 's/^Loaded image: //p')
    ok "Loaded ${#IMG_LOADED[@]} image(s) from ${f##*/}."
    return 0
}

# The witness's own archive (build-release.sh: okyouin-witness-images-<ver>.tar.zst) holds only
# what a witness runs: etcd and its agent. A witness given the release's full archive takes that
# one instead when it lies beside it (M2-17: the full archive filled a witness's disk).
img_witness_archive() {  # <file> → the archive a witness loads
    local f="$1" base w
    base="${f##*/}"
    case "${base}" in
        okyouin-images-*) w="$(dirname "${f}")/okyouin-witness-images-${base#okyouin-images-}"
                          [ -f "${w}" ] && { printf '%s' "${w}"; return 0; } ;;
    esac
    printf '%s' "${f}"
}

# The same for an Oky-Gate (build-release.sh: okyouin-gate-images-<ver>.tar.zst = the gate agent and
# the web image): given the full archive, the gate's own one beside it is taken when there is one.
img_gate_archive() {  # <file> → the archive a gate loads
    local f="$1" base g
    base="${f##*/}"
    case "${base}" in
        okyouin-images-*) g="$(dirname "${f}")/okyouin-gate-images-${base#okyouin-images-}"
                          [ -f "${g}" ] && { printf '%s' "${g}"; return 0; } ;;
    esac
    printf '%s' "${f}"
}

# Room under Docker's data root for what <file> brings: its unpacked size less the layers already
# on this host, plus <headroom MiB>. Port of taranac's check_disk_for_pull (taranac-update.sh:
# Docker's root and, with the containerd image store, containerd's; the smaller free space wins);
# taranac estimates a pull, this measures the archive. 1 = refused (printed). Not measurable
# (no python3, no answer from docker info or df) = said, not refused (taranac).
_IMG_SIZE_PY='import hashlib, sys, tarfile, zlib
have = set(sys.argv[1].split())
n = 0
t = tarfile.open(fileobj=sys.stdin.buffer, mode="r|")
for m in t:
    if not m.isfile():
        continue
    f = t.extractfile(m)
    head = f.read(2)
    if head != b"\x1f\x8b":
        # an uncompressed layer (docker save of the classic store) is named by its diff ID
        if not (m.name.startswith("blobs/sha256/") and m.name[13:] in have):
            n += m.size
        continue
    # a gzip layer (containerd image store): its diff ID is the digest of the unpacked
    # stream, and the store keeps the blob AND the unpacked files
    d, h, u, chunk = zlib.decompressobj(31), hashlib.sha256(), 0, head
    while chunk:
        out = d.decompress(chunk); h.update(out); u += len(out)
        chunk = f.read(1 << 20)
    if h.hexdigest() not in have:
        n += m.size + u
print(n // 1024)'
img_check_space() {  # <file> <headroom MiB>
    local f="$1" head_kb=$(( $2 * 1024 )) need_kb="" have root p free min_free=""
    local -a paths=()
    if command -v python3 >/dev/null 2>&1; then
        have="$(docker image ls -q 2>/dev/null | sort -u | xargs -r docker image inspect --format '{{range .RootFS.Layers}}{{println .}}{{end}}' 2>/dev/null \
                | sed -n 's/^sha256://p' | sort -u | paste -sd' ' - || true)"
        need_kb="$( { case "${f}" in
                          *.zst|*.zstd|*.tzst) zstd -dc -- "${f}" ;;
                          *.gz|*.tgz)          gzip -dc -- "${f}" ;;
                          *)                   cat -- "${f}" ;;
                      esac; } 2>/dev/null | python3 -I -c "${_IMG_SIZE_PY}" "${have}" 2>/dev/null || true)"
    fi
    root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
    [ -n "${root}" ] && [ -d "${root}" ] && paths+=("${root}")
    case "$(docker info --format '{{.Driver}} {{json .DriverStatus}}' 2>/dev/null || true)" in
        *io.containerd.snapshotter*) [ -d /var/lib/containerd ] && paths+=(/var/lib/containerd) ;;
    esac
    for p in ${paths[@]+"${paths[@]}"}; do
        free="$(df -Pk "${p}" 2>/dev/null | awk 'NR==2 { print $4 }')" || free=""
        case "${free}" in ''|*[!0-9]*) continue ;; esac
        if [ -z "${min_free}" ] || [ "${free}" -lt "${min_free}" ]; then min_free="${free}"; fi
    done
    case "${need_kb}" in ''|*[!0-9]*) min_free="" ;; esac
    if [ -z "${min_free}" ]; then
        info "Could not measure the free disk for Docker's images — not checked."
        return 0
    fi
    if [ "${min_free}" -lt $(( need_kb + head_kb )) ]; then
        _img_say "✗ Not enough free disk to load ${f##*/}: about $(( (need_kb + head_kb) / 1024 )) MiB needed ($(( need_kb / 1024 )) MiB of images" \
                 "  not on this host yet + $(( head_kb / 1024 )) MiB to spare), $(( min_free / 1024 )) MiB free under ${paths[*]}. Nothing was loaded." \
                 "  Free space there (images of releases this host no longer runs: docker image ls, docker image rm <image>;" \
                 "  image archives already loaded), then run the same command again."
        return 1
    fi
    info "Disk: about $(( need_kb / 1024 )) MiB to load, $(( min_free / 1024 )) MiB free."
    return 0
}

# What a witness is told when the archive it was given is not the witness's own.
img_witness_hint() {  # <file>
    case "${1##*/}" in
        okyouin-witness-images-*) ;;
        *) printf ' A witness needs only %s (etcd and its agent), not the full archive.' "${IMG_ARCHIVE_NAME_HINT}" ;;
    esac
}

# The refusal for images that are not here, worded for how this run gets its images.
img_refuse_missing() {  # <how: archive|skip-pull|pull> <archive or ""> <again command> <missing refs…>
    local how="$1" archive="$2" again="$3"; shift 3
    local held
    _img_say "✗ These images are not on this host:"
    printf '      %s\n' "$@" >&2
    case "${how}" in
        archive)
            held="$(printf '%s\n' "${IMG_LOADED[@]}" | sed '/^$/d' | paste -sd' ' -)"
            _img_say "  ${archive##*/} did not bring them (it holds: ${held:-nothing})." \
                     "  Why: it is the archive of another release or image prefix than this install asks for" \
                     "  (OKYOUIN_VERSION / OKYOUIN_IMAGE_PREFIX, from .env or a first install's environment)." \
                     "  How: give the archive of that release and run again:  ${again} --images /path/to/${IMG_ARCHIVE_NAME_HINT}"
            ;;
        skip-pull)
            _img_say "  Why: SKIP_PULL=1 pulls nothing, and the stack is never started with an image missing." \
                     "  How: give the release's image archive, which ships next to the bundle:" \
                     "         ${again} --images /path/to/${IMG_ARCHIVE_NAME_HINT}" \
                     "       or load them yourself (docker load -i <file>), or drop SKIP_PULL=1 to pull them."
            ;;
    esac
    return 1
}

# The refusal after a failed pull: Docker's own error is above it.
img_refuse_pull_failed() {  # <again command> <missing refs…>
    local again="$1"; shift
    _img_say "✗ The images could not be downloaded from $(img_registries "$@") (Docker's error above). Nothing was started."
    _img_say "  Not on this host:"
    printf '      %s\n' "$@" >&2
    _img_say "  Why: this host cannot reach that registry, the registry refuses it, or the release's images" \
             "  are not published there (a private mirror, or a version never published)." \
             "  How, one of:" \
             "    · install from the release's image archive (it ships next to the bundle), no registry needed:" \
             "         ${again} --images /path/to/${IMG_ARCHIVE_NAME_HINT}" \
             "    · pull from a mirror that holds them:  OKYOUIN_IMAGE_PREFIX=<mirror>/okyouin (first install)," \
             "      or that line in .env" \
             "    · behind an HTTP proxy, Docker's daemon needs it (not this shell):" \
             "         https://docs.docker.com/engine/daemon/proxy/"
    return 1
}
