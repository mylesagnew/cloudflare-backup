#!/usr/bin/env bats
#
# Tests for cf-dns-backup.sh. No network: tests/helpers/curl stands in for
# curl and serves per-test fixtures from $FIX. Each test runs a copy of the
# script in its own folder, because the script works from its own directory.
#
# SC2034: tests set the script's globals, which shellcheck cannot see used.
# shellcheck disable=SC2034

REPO="${BATS_TEST_DIRNAME}/.."
TOKEN="AbCdEfGhIjKlMnOpQrStUvWxYz_0123456789-xy"
ID1="0123456789abcdef0123456789abcdef"
ID2="fedcba9876543210fedcba9876543210"
ID3="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

# zones_page PAGE TOTAL_PAGES "id name" ...: write a /zones response fixture.
zones_page() {
    local page="$1" total="$2" json="" pair
    shift 2
    for pair in "$@"; do
        json="${json:+$json,}{\"id\":\"${pair%% *}\",\"name\":\"${pair#* }\"}"
    done
    printf '{"success":true,"errors":[],"result":[%s],"result_info":{"page":%s,"total_pages":%s}}' \
        "$json" "$page" "$total" >"$FIX/zones-p$page"
}

setup() {
    WORK="$BATS_TEST_TMPDIR/work"
    FIX="$BATS_TEST_TMPDIR/fix"
    CALLS="$BATS_TEST_TMPDIR/calls"
    CONFIGS="$BATS_TEST_TMPDIR/configs"
    export FIX CALLS CONFIGS
    mkdir -p "$WORK" "$FIX"
    : >"$CALLS"
    : >"$CONFIGS"
    cp "$REPO/cf-dns-backup.sh" "$WORK/"
    SCRIPT="$WORK/cf-dns-backup.sh"
    export PATH="$REPO/tests/helpers:$PATH"
    unset CLOUDFLARE_API_TOKEN

    printf 'CLOUDFLARE_API_TOKEN=%s\n' "$TOKEN" >"$WORK/.env"
    chmod 600 "$WORK/.env"
    zones_page 1 1 "$ID1 example.com" "$ID2 example.org"
    cp "$REPO/tests/fixtures/zone.txt" "$FIX/export-$ID1"
    cp "$REPO/tests/fixtures/zone.txt" "$FIX/export-$ID2"
}

# Fails the test if the command succeeds (a bare "! cmd" would not).
refute() { if "$@"; then return 1; fi; }

exports() { find "$WORK/domains" -type f -name '*.txt' 2>/dev/null | sort; }

# --- Command line -----------------------------------------------------------

@test "--help and --version" {
    run bash "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--keep-days"* ]]
    run bash "$SCRIPT" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

@test "bad usage exits 2" {
    run bash "$SCRIPT" --bogus
    [ "$status" -eq 2 ]
    run bash "$SCRIPT" --keep-days 0
    [ "$status" -eq 2 ]
    run bash "$SCRIPT" --keep-days abc
    [ "$status" -eq 2 ]
    run bash "$SCRIPT" --output
    [ "$status" -eq 2 ]
}

# --- Happy path -------------------------------------------------------------

@test "exports every zone and exits 0" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(exports | wc -l | tr -d ' ')" -eq 2 ]
    [[ "$(exports)" == *"/example.com_"*".txt"* ]]
    [[ "$output" == *"Done: exported 2 zone(s)"* ]]
}

@test "all files in one run share one timestamp" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    ts="$(exports | sed -E 's/.*_([0-9]{8}_[0-9]{6})\.txt$/\1/' | sort -u | wc -l | tr -d ' ')"
    [ "$ts" -eq 1 ]
}

@test "follows pagination" {
    zones_page 1 2 "$ID1 example.com"
    zones_page 2 2 "$ID2 example.org"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(exports | wc -l | tr -d ' ')" -eq 2 ]
    grep -q 'page=2' "$CALLS"
}

@test "exports are owner-only" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -z "$(find "$WORK/domains" -type f \( -perm -g+r -o -perm -o+r \))" ]
}

@test "an account with no zones exits 0 and writes nothing" {
    zones_page 1 1
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -z "$(exports)" ]
}

@test "--list prints zones and writes nothing" {
    run bash "$SCRIPT" --list --quiet
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'example.com\nexample.org')" ]
    [ ! -d "$WORK/domains" ]
}

@test "--output writes to another folder" {
    run bash "$SCRIPT" --output "$BATS_TEST_TMPDIR/elsewhere"
    [ "$status" -eq 0 ]
    [ "$(find "$BATS_TEST_TMPDIR/elsewhere" -name '*.txt' | wc -l | tr -d ' ')" -eq 2 ]
}

@test "--quiet prints nothing on success" {
    run bash "$SCRIPT" --quiet
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# --- Token handling ---------------------------------------------------------

@test "the token is passed on stdin, never in curl's arguments" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    run grep -c "$TOKEN" "$CALLS"
    [ "$output" = "0" ]
    grep -q "header = \"Authorization: Bearer $TOKEN\"" "$CONFIGS"
}

@test "the environment variable wins over .env" {
    export CLOUDFLARE_API_TOKEN="EnvToken_abcdefghijklmnopqrstu"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"from the environment"* ]]
    grep -q "Bearer EnvToken_abcdefghijklmnopqrstu" "$CONFIGS"
}

@test ".env is parsed, never executed" {
    printf 'touch "%s/pwned"\nexport CLOUDFLARE_API_TOKEN="%s"\n' "$BATS_TEST_TMPDIR" "$TOKEN" >"$WORK/.env"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/pwned" ]
}

@test ".env values may be quoted, exported, or have CRLF endings" {
    printf "export CLOUDFLARE_API_TOKEN='%s'\r\n" "$TOKEN" >"$WORK/.env"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "Bearer $TOKEN\"" "$CONFIGS"
}

@test "a world-readable .env gets a warning" {
    chmod 644 "$WORK/.env"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"chmod 600"* ]]
}

@test "missing, placeholder and malformed tokens are refused" {
    rm "$WORK/.env"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"No token"* ]]
    echo 'CLOUDFLARE_API_TOKEN=your_api_token_here' >"$WORK/.env"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    # A quote would break out of curl's config line: rejected before use.
    printf 'CLOUDFLARE_API_TOKEN=abcdefghijklmnopqrstuvwxyz"\n' >"$WORK/.env"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
}

# --- Failures ---------------------------------------------------------------

@test "a rejected token exits 1 with Cloudflare's message" {
    printf '{"success":false,"errors":[{"code":1000,"message":"Invalid API Token"}]}' >"$FIX/zones-p1"
    echo 403 >"$FIX/zones-p1.code"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid API Token"* ]]
    [ -z "$(exports)" ]
}

@test "a network failure exits 1" {
    touch "$FIX/curl-fail"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"curl failed"* ]]
}

@test "one failed zone exits 3, keeps the others, leaves no partial file" {
    printf '{"success":false,"errors":[{"message":"Authentication error"}]}' >"$FIX/export-$ID2"
    echo 403 >"$FIX/export-$ID2.code"
    run bash "$SCRIPT"
    [ "$status" -eq 3 ]
    [[ "$output" == *"example.org: export failed (HTTP 403): Authentication error"* ]]
    [ "$(exports | wc -l | tr -d ' ')" -eq 1 ]
    [ -z "$(find "$WORK/domains" -name '*.partial')" ]
}

@test "an HTML or empty body is not saved as a backup" {
    echo '<html>captive portal</html>' >"$FIX/export-$ID1"
    : >"$FIX/export-$ID2"
    run bash "$SCRIPT"
    [ "$status" -eq 3 ]
    [ -z "$(exports)" ]
}

@test "zone names that could escape the folder are skipped" {
    zones_page 1 1 "$ID1 ../../escape" "$ID2 example.org" "not-an-id example.net"
    run bash "$SCRIPT"
    [ "$status" -eq 3 ]
    [ "$(exports | wc -l | tr -d ' ')" -eq 1 ]
    [ -z "$(find "$BATS_TEST_TMPDIR" -maxdepth 1 -name 'escape*')" ]
    run grep -c 'escape\|not-an-id' "$CALLS"
    [ "$output" = "0" ]
}

# --- Retention --------------------------------------------------------------

make_old() {
    mkdir -p "$WORK/domains"
    touch "$WORK/domains/old.example_20200101_000000.txt" "$WORK/domains/notes.txt"
    touch -t 202001010000 "$WORK/domains/old.example_20200101_000000.txt" "$WORK/domains/notes.txt"
}

@test "--keep-days deletes only old exports that match the naming pattern" {
    make_old
    run bash "$SCRIPT" --keep-days 30
    [ "$status" -eq 0 ]
    [ ! -e "$WORK/domains/old.example_20200101_000000.txt" ]
    [ -e "$WORK/domains/notes.txt" ]
    [[ "$output" == *"Deleted 1 export(s)"* ]]
}

@test "--keep-days deletes nothing after a failed run" {
    make_old
    echo 500 >"$FIX/export-$ID2.code"
    run bash "$SCRIPT" --keep-days 30
    [ "$status" -eq 3 ]
    [ -e "$WORK/domains/old.example_20200101_000000.txt" ]
}

# --- Units ------------------------------------------------------------------

@test "zone id and name validation" {
    # shellcheck source=/dev/null
    source "$SCRIPT"
    valid_zone_id "$ID3"
    refute valid_zone_id "ABCDEF0123456789abcdef0123456789"
    valid_zone_name "xn--bcher-kva.example"
    valid_zone_name "a.b-c.example"
    refute valid_zone_name "../x"
    refute valid_zone_name "a..b"
    refute valid_zone_name "-lead.example"
    refute valid_zone_name "a/b"
    refute valid_zone_name ""
}
