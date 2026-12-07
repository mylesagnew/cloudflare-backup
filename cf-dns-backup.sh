#!/usr/bin/env bash
#
# cf-dns-backup.sh: export every Cloudflare DNS zone to timestamped BIND files.
#
# https://github.com/mylesagnew/cloudflare-backup
#
# Needs bash 3.2+ (so it runs on stock macOS), curl and jq, plus a Cloudflare API
# token with Zone:Read and DNS:Read. Nothing here writes to Cloudflare.
#
# Security notes for reviewers:
#   * The token is handed to curl on stdin (curl --config -), never on the
#     command line, so other local users cannot read it from `ps`.
#   * .env is parsed for one key and never sourced, so it cannot run code.
#   * Zone IDs and names from the API are checked before they are put into a
#     URL or a file path, so nothing can be written outside the output folder.
#   * Exports are written with umask 077 (owner-only), to a temporary file first
#     and then renamed, so a failed run never leaves a half-written backup.

SCRIPT_VERSION="0.2.0"
CF_API="https://api.cloudflare.com/client/v4"

# Defaults. Relative paths resolve against the script's own folder, so cron
# behaves the same as an interactive run.
ENV_FILE=".env"
OUTPUT_DIR="domains"
KEEP_DAYS=""
QUIET=0
LIST_ONLY=0

# Exit codes (documented in the README).
EXIT_OK=0
EXIT_ERROR=1
EXIT_USAGE=2
EXIT_PARTIAL=3

# Run state.
ZONE_IDS=()
ZONE_NAMES=()
FAILED=0
RUN_TS=""
WORK_DIR=""
PARTIAL_FILE=""

###############################################################################
# Output
###############################################################################

_ts() { date '+%Y-%m-%d %H:%M:%S'; }
info() { if ((!QUIET)); then printf '[%s] %s\n' "$(_ts)" "$*"; fi; }
warn() { printf '[%s] WARNING: %s\n' "$(_ts)" "$*" >&2; }
err() { printf '[%s] ERROR: %s\n' "$(_ts)" "$*" >&2; }
die() {
    local code="$1"
    shift
    err "$*"
    exit "$code"
}

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Export every Cloudflare DNS zone the token can read to BIND files named
<zone>_<YYYYMMDD_HHMMSS>.txt.

Options:
  -o, --output DIR     Where to write the exports (default: $OUTPUT_DIR)
      --env-file FILE  Read CLOUDFLARE_API_TOKEN from this file (default: $ENV_FILE)
      --keep-days N    After a fully successful run, delete exports older than N days
      --list           List the zones the token can read, then exit (writes nothing)
  -q, --quiet          Print only warnings and errors (good for cron mail)
  -h, --help           Show this help
  -V, --version        Show the version

The token comes from the CLOUDFLARE_API_TOKEN environment variable if set,
otherwise from the env file. Relative paths are relative to the script's folder.

Exit codes: 0 all zones exported, 1 error (nothing or not everything could
start), 2 bad usage, 3 some zones failed (the others were written).
EOF
}

###############################################################################
# Arguments and configuration
###############################################################################

parse_args() {
    while (($#)); do
        case "$1" in
        -o | --output)
            [[ $# -ge 2 && -n "$2" ]] || die "$EXIT_USAGE" "$1 needs a folder"
            OUTPUT_DIR="$2"
            shift
            ;;
        --env-file)
            [[ $# -ge 2 && -n "$2" ]] || die "$EXIT_USAGE" "--env-file needs a file"
            ENV_FILE="$2"
            shift
            ;;
        --keep-days)
            [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]*$ ]] || die "$EXIT_USAGE" "--keep-days needs a whole number of days (1 or more)"
            KEEP_DAYS="$2"
            shift
            ;;
        --list) LIST_ONLY=1 ;;
        -q | --quiet) QUIET=1 ;;
        -h | --help)
            usage
            exit "$EXIT_OK"
            ;;
        -V | --version)
            printf '%s\n' "$SCRIPT_VERSION"
            exit "$EXIT_OK"
            ;;
        *) die "$EXIT_USAGE" "Unknown option: $1 (see --help)" ;;
        esac
        shift
    done
}

# Print the value of KEY from an env file without sourcing it. Accepts
# KEY=value, export KEY=value, and single or double quotes. The last match wins,
# as it would if the file were sourced.
env_file_value() {
    local file="$1" key="$2" line value="" re
    re="^[[:space:]]*(export[[:space:]]+)?${key}=(.*)$"
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ $re ]]; then
            value="${BASH_REMATCH[2]}"
        fi
    done <"$file"
    # Trim trailing spaces, then one pair of matching quotes.
    value="${value%"${value##*[![:space:]]}"}"
    if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
        value="${value:1:${#value}-2}"
    fi
    printf '%s' "$value"
}

# True if group or others can read the file. Uses find, which behaves the
# same on GNU and BSD, unlike stat.
readable_by_others() {
    [[ -n "$(find "$1" -maxdepth 0 \( -perm -g+r -o -perm -o+r \) 2>/dev/null)" ]]
}

load_token() {
    if [[ -n "${CLOUDFLARE_API_TOKEN:-}" ]]; then
        info "Using CLOUDFLARE_API_TOKEN from the environment"
    elif [[ -f "$ENV_FILE" ]]; then
        if readable_by_others "$ENV_FILE"; then
            warn "$ENV_FILE can be read by other users. Fix it with: chmod 600 $ENV_FILE"
        fi
        CLOUDFLARE_API_TOKEN="$(env_file_value "$ENV_FILE" CLOUDFLARE_API_TOKEN)"
        info "Using token from $ENV_FILE"
    else
        die "$EXIT_ERROR" "No token. Set CLOUDFLARE_API_TOKEN, or copy .env.example to $ENV_FILE and add your token."
    fi

    if [[ -z "$CLOUDFLARE_API_TOKEN" || "$CLOUDFLARE_API_TOKEN" == "your_api_token_here" ]]; then
        die "$EXIT_ERROR" "CLOUDFLARE_API_TOKEN is empty or still the placeholder."
    fi
    # Cloudflare tokens use only these characters. Checking also stops a
    # quote or newline from changing the curl config the token is written into.
    if [[ ! "$CLOUDFLARE_API_TOKEN" =~ ^[A-Za-z0-9_-]{20,}$ ]]; then
        die "$EXIT_ERROR" "CLOUDFLARE_API_TOKEN does not look like a Cloudflare API token (letters, digits, _ and -). Do not use the Global API Key."
    fi
}

check_deps() {
    local cmd
    for cmd in curl jq; do
        command -v "$cmd" >/dev/null 2>&1 || die "$EXIT_ERROR" "$cmd is required but not installed."
    done
}

###############################################################################
# Cloudflare API
###############################################################################

# GET a Cloudflare API path into a file and print the HTTP status code.
# Retries timeouts, 429 and 5xx. The token goes to curl on stdin, not in argv.
cf_get() {
    local path="$1" out="$2"
    printf 'header = "Authorization: Bearer %s"\n' "$CLOUDFLARE_API_TOKEN" |
        curl --config - \
            --proto '=https' --tlsv1.2 \
            --silent --show-error \
            --connect-timeout 15 --max-time 120 \
            --retry 3 --retry-delay 2 \
            --output "$out" --write-out '%{http_code}' \
            "${CF_API}${path}"
}

# The error text from a Cloudflare JSON error body, if there is one.
api_error() {
    jq -r '[.errors[]?.message] | join("; ")' "$1" 2>/dev/null || true
}

valid_zone_id() { [[ "$1" =~ ^[0-9a-f]{32}$ ]]; }

# Plain ASCII hostnames only. Internationalised names arrive as punycode
# (xn--...), so this rejects nothing real, and it blocks "/" and "..".
valid_zone_name() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$1" != *..* ]]
}

fetch_zones() {
    local page=1 total_pages=1 code body id name
    body="$WORK_DIR/zones.json"
    ZONE_IDS=()
    ZONE_NAMES=()

    while ((page <= total_pages)); do
        code="$(cf_get "/zones?page=${page}&per_page=50" "$body")" ||
            die "$EXIT_ERROR" "Could not reach the Cloudflare API (curl failed)."
        if [[ "$code" != "200" ]] || ! jq -e '.success == true' "$body" >/dev/null 2>&1; then
            die "$EXIT_ERROR" "Cloudflare rejected the zone list (HTTP $code): $(api_error "$body"). Check the token has Zone:Read."
        fi

        while IFS=$'\t' read -r id name; do
            [[ -n "$id" ]] || continue
            if valid_zone_id "$id" && valid_zone_name "$name"; then
                ZONE_IDS+=("$id")
                ZONE_NAMES+=("$name")
            else
                warn "Skipping a zone with an unexpected id or name: $(printf '%q' "$name")"
                FAILED=$((FAILED + 1))
            fi
        done < <(jq -r '.result[]? | [.id, .name] | @tsv' "$body")

        total_pages="$(jq -r '.result_info.total_pages // 1' "$body")"
        [[ "$total_pages" =~ ^[0-9]+$ ]] || total_pages=1
        page=$((page + 1))
    done
    info "Found ${#ZONE_NAMES[@]} zone(s)."
}

# Export one zone. Returns non-zero (and writes nothing) on any failure.
export_zone() {
    local id="$1" name="$2" code final first
    final="$OUTPUT_DIR/${name}_${RUN_TS}.txt"
    PARTIAL_FILE="$OUTPUT_DIR/.${name}_${RUN_TS}.txt.partial"

    if ! code="$(cf_get "/zones/${id}/dns_records/export" "$PARTIAL_FILE")"; then
        err "$name: could not reach the Cloudflare API (curl failed)."
        rm -f "$PARTIAL_FILE"
        return 1
    fi
    if [[ "$code" != "200" ]]; then
        err "$name: export failed (HTTP $code): $(api_error "$PARTIAL_FILE"). Check the token has DNS:Read."
        rm -f "$PARTIAL_FILE"
        return 1
    fi

    # Success returns a BIND zone file. Refuse anything that is plainly not
    # one (empty, JSON, HTML) rather than saving it as a "backup".
    first="$(grep -m 1 -v '^[[:space:]]*$' "$PARTIAL_FILE" 2>/dev/null)" || true
    if [[ -z "$first" || "$first" == "{"* || "$first" == "<"* ]]; then
        err "$name: the export was empty or not a zone file. Nothing saved."
        rm -f "$PARTIAL_FILE"
        return 1
    fi
    if ! grep -q 'SOA' "$PARTIAL_FILE"; then
        warn "$name: the export has no SOA record. Saved, but check it."
    fi

    mv -f "$PARTIAL_FILE" "$final"
    PARTIAL_FILE=""
    info "Exported $name -> $final"
}

# Delete exports older than KEEP_DAYS. Only files that match this script's
# naming pattern are touched, and only after a run where every zone succeeded,
# so a broken token never eats your last good backups.
prune_old() {
    local deleted
    deleted="$(find "$OUTPUT_DIR" -maxdepth 1 -type f \
        -name '*_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9].txt' \
        -mtime +"$KEEP_DAYS" -print -exec rm -f {} + | wc -l | tr -d ' ')"
    info "Deleted $deleted export(s) older than $KEEP_DAYS days."
}

###############################################################################
# Main
###############################################################################

cleanup() {
    if [[ -n "$PARTIAL_FILE" ]]; then rm -f "$PARTIAL_FILE"; fi
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then rm -rf "$WORK_DIR"; fi
}

main() {
    set -Eeuo pipefail
    # Exports map your whole DNS, internal hostnames included: owner-only.
    umask 077
    parse_args "$@"
    cd "$(dirname "$0")" || die "$EXIT_ERROR" "Cannot change to the script's folder."
    trap cleanup EXIT

    check_deps
    load_token
    WORK_DIR="$(mktemp -d)"

    info "Getting the zone list from Cloudflare"
    fetch_zones

    if ((LIST_ONLY)); then
        if ((${#ZONE_NAMES[@]})); then printf '%s\n' "${ZONE_NAMES[@]}"; fi
        exit "$EXIT_OK"
    fi

    mkdir -p "$OUTPUT_DIR" || die "$EXIT_ERROR" "Cannot create the output folder $OUTPUT_DIR."
    RUN_TS="$(date '+%Y%m%d_%H%M%S')"

    local i ok=0
    for ((i = 0; i < ${#ZONE_IDS[@]}; i++)); do
        if export_zone "${ZONE_IDS[$i]}" "${ZONE_NAMES[$i]}"; then
            ok=$((ok + 1))
        else
            FAILED=$((FAILED + 1))
        fi
    done

    if ((FAILED)); then
        err "Exported $ok zone(s); $FAILED failed. Older exports were kept."
        exit "$EXIT_PARTIAL"
    fi
    if [[ -n "$KEEP_DAYS" ]]; then prune_old; fi
    info "Done: exported $ok zone(s) to $OUTPUT_DIR/"
}

# Run main only when executed, so the tests can source this file.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
