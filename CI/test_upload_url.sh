#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
dsym_dir=$(mktemp -d)
trap 'rm -rf "$dsym_dir"' EXIT
mkdir -p "$dsym_dir/App.dSYM/Contents/Resources/DWARF"
touch "$dsym_dir/App.dSYM/Contents/Resources/DWARF/App"

check() {
    output=$(CONFIGURATION=Release Scripts/upload_symbols.sh --dry-run --dsym-dir "$dsym_dir" --url "$1")
    if ! printf '%s\n' "$output" | grep -Fxq "traceway: would upload App -> $2/api/symbols/upload"; then
        printf 'Unexpected dry-run destination for %s\n%s\n' "$1" "$output" >&2
        exit 1
    fi
}

check 'http://api' 'http://api'
check 'api?x=123' 'https://api'
check 'http://api/report' 'http://api/report'
check 'http://api/api/report/' 'http://api'
check 'localhost:8090/proxy/api/' 'http://localhost:8090/proxy'
check 'http://api/api/symbols/upload/' 'http://api'
check 'http://api/symbols/upload' 'http://api/symbols/upload'
check 'api/api/symbols/upload' 'https://api'
check 'HTTP://api' 'http://api'

# The upload itself, with a curl that stands in for a server that accepts
# the connection and never answers: it notes its arguments, prints no status
# and ends as curl does at a timeout (28). The build phase must not wait for
# such a server without a limit, must not fail the build, and must not wait
# again for every other dSYM.
mkdir -p "$dsym_dir/Lib.dSYM/Contents/Resources/DWARF"
touch "$dsym_dir/Lib.dSYM/Contents/Resources/DWARF/Lib"
fake=$(mktemp -d)
trap 'rm -rf "$dsym_dir" "$fake"' EXIT
cat > "$fake/curl" <<'CURL'
#!/bin/sh
printf '%s\n' "$*" >> "$(dirname "$0")/calls"
printf '000'
exit 28
CURL
chmod +x "$fake/curl"
status=0
output=$(PATH="$fake:$PATH" CONFIGURATION=Release Scripts/upload_symbols.sh \
    --token t --dsym-dir "$dsym_dir" --url 'http://localhost:9' 2>&1) || status=$?
fail() {
    printf '%s\n%s\n' "$1" "$output" >&2
    [ ! -f "$fake/calls" ] || cat "$fake/calls" >&2
    exit 1
}
[ "$status" = 0 ] || fail "A server that does not answer failed the build (exit $status)"
[ -f "$fake/calls" ] || fail 'curl was not called'
for option in '--connect-timeout 15 ' '--max-time 600 ' '--speed-time 60 ' '--speed-limit 1 ' '--retry-max-time 120 '; do
    grep -Fq -- "$option" "$fake/calls" || fail "curl is called without $option"
done
printf '%s\n' "$output" | grep -q '^warning: traceway: upload of .* failed: .* did not answer' \
    || fail 'No warning for the upload that got no answer'
[ "$(wc -l < "$fake/calls" | tr -d ' ')" = 1 ] || fail 'The other dSYM was tried after the server did not answer'
printf '%s\n' "$output" | grep -q '^warning: traceway: 1 more dSYM binary(ies) not uploaded' \
    || fail 'No warning for the dSYM that was not tried'

# Paths containing commas and semicolons must be quoted for curl -F so curl
# does not treat ',' or ';' as form parameter separators.
special_dir="$dsym_dir/dir,with;special/App.dSYM/Contents/Resources/DWARF"
mkdir -p "$special_dir"
touch "$special_dir/App"
special_fake=$(mktemp -d)
trap 'rm -rf "$dsym_dir" "$fake" "$special_fake"' EXIT
cat > "$special_fake/curl" <<'CURL'
#!/bin/sh
printf '%s\n' "$@" >> "$(dirname "$0")/args"
printf '200'
CURL
chmod +x "$special_fake/curl"
output=$(PATH="$special_fake:$PATH" CONFIGURATION=Release Scripts/upload_symbols.sh \
    --token t --dsym-dir "$dsym_dir/dir,with;special" --url 'http://localhost:9' 2>&1)
grep -Fxq "files=@\"$special_dir/App\"" "$special_fake/args" \
    || fail "curl -F did not quote path with comma/semicolon: $(cat "$special_fake/args")"
