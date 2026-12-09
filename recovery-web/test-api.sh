#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Flipper FZCO
#
# Checks a running recovery web server through its API, from another machine:
#   ./test-api.sh http://DEVICE PASSWORD
# Runs only what changes nothing on the device: Disks, dmesg (cancelled) and a
# shell that echoes. Uploads a 1 MiB file of random bytes to /run, and refuses
# to write it anywhere.
#
# ok only prints, so `check && ok || fail` is an if-then-else here.
# shellcheck disable=SC2015
set -u -o pipefail

URL=${1:?usage: test-api.sh URL PASSWORD}
PASS=${2:?usage: test-api.sh URL PASSWORD}
API=$URL/api
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
FAILED=0

ok() { printf 'ok    %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILED=$((FAILED + 1)); }

# status METHOD PATH [curl args...]: the status code; the body goes to $TMP/body.
status() {
	local m=$1 p=$2
	shift 2
	curl -s -o "$TMP/body" -w '%{http_code}' -X "$m" "$@" "$API/$p"
}

# expect CODE NAME METHOD PATH [curl args...]
expect() {
	local want=$1 name=$2 got
	shift 2
	got=$(status "$@")
	if [ "$got" = "$want" ]; then ok "$name"; else fail "$name: $got, not $want: $(head -c 200 "$TMP/body")"; fi
}

# body_has TEXT NAME: the last body contains TEXT.
body_has() {
	if grep -qF -- "$1" "$TMP/body"; then ok "$2"; else fail "$2: $(head -c 200 "$TMP/body")"; fi
}

B=()
J=(-H 'Content-Type: application/json')

# Public.
expect 200 "openapi.json" GET openapi.json
jq -e '.openapi and (.paths | length > 50)' "$TMP/body" >/dev/null && ok "openapi.json is a spec" || fail "openapi.json is a spec"
expect 200 "docs page" GET docs
body_has swagger "docs page is Swagger UI"
got=$(curl -s -o "$TMP/body" -w '%{http_code}' "$URL/")
[ "$got" = 200 ] && grep -q '<html' "$TMP/body" && ok "index page" || fail "index page: $got"
got=$(curl -s -o /dev/null -w '%{http_code}' "$URL/app.js")
[ "$got" = 200 ] && ok "static file" || fail "static file: $got"
got=$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "$URL/../../etc/passwd")
[ "$got" = 404 ] && ok "no path out of www" || fail "no path out of www: $got"
got=$(curl -s -o /dev/null -w '%{http_code}' "$URL/vendor/swagger-ui/LICENSE")
[ "$got" = 404 ] && ok "no file of an unknown type" || fail "no file of an unknown type: $got"

# Logging in.
expect 401 "no session" GET overview
expect 401 "session check without login" GET session
expect 401 "wrong password" POST login "${J[@]}" -d '{"password":"not-it"}'
expect 200 "JSON login" POST login "${J[@]}" -d "$(jq -n --arg p "$PASS" '{password: $p}')"
TOKEN=$(jq -r .token "$TMP/body")
[ ${#TOKEN} = 64 ] && ok "bearer token" || fail "bearer token: $TOKEN"
B=(-H "Authorization: Bearer $TOKEN")
expect 200 "session check" GET session "${B[@]}"

# Reading.
expect 200 "overview" GET overview "${B[@]}"
jq -e '.model and (.memory.total > 0) and (.addresses | length > 0)' "$TMP/body" >/dev/null &&
	ok "overview fields" || fail "overview fields: $(head -c 200 "$TMP/body")"
expect 200 "actions" GET actions "${B[@]}"
jq -e '(.actions | length > 40) and (.actions[0] | has("script") | not)' "$TMP/body" >/dev/null &&
	ok "actions keep their scripts private" || fail "actions keep their scripts private"
expect 200 "profile list" GET choices/profile "${B[@]}"
PROFILE=$(jq -r '.[0].value' "$TMP/body")
[[ $PROFILE == @* ]] && ok "a profile: $PROFILE" || fail "a profile: $PROFILE"
expect 404 "unknown list" GET choices/nope "${B[@]}"
expect 200 "data query" GET data/metadata "${B[@]}"
expect 400 "data: not a choice" GET 'data/installer?channel=bogus' "${B[@]}"
body_has "channel is not one of the choices" "data: says which"
expect 400 "data: unknown parameter" GET 'data/installer?channel=release&x=1' "${B[@]}"
body_has "no parameter x" "data: says which parameter"
expect 400 "data: not a listed entry" GET 'data/boot-entry?entry=nope.conf' "${B[@]}"
expect 404 "unknown data" GET data/nope "${B[@]}"

# Running.
expect 202 "action with a bearer token, no X-Recovery" POST actions/disks "${B[@]}" "${J[@]}" -d '{}'
JOB=$(jq -r .id "$TMP/body")
curl -s --max-time 60 "${B[@]}" "$API/jobs/$JOB/output" >"$TMP/out"
[ -s "$TMP/out" ] && ok "job output streams to its end" || fail "job output streams to its end"
expect 200 "job" GET "jobs/$JOB" "${B[@]}"
jq -e '.state == "ok" and .code == 0 and .action == "disks"' "$TMP/body" >/dev/null &&
	ok "job ended ok" || fail "job ended ok: $(cat "$TMP/body")"
expect 200 "job list" GET jobs "${B[@]}"
jq -e --arg j "$JOB" '.[0].id == $j' "$TMP/body" >/dev/null && ok "job list newest first" || fail "job list newest first"
off=$(curl -s --max-time 10 "${B[@]}" "$API/jobs/$JOB/output?from=5" | wc -c)
[ "$off" -eq $(($(wc -c <"$TMP/out") - 5)) ] && ok "output from an offset" || fail "output from an offset: $off"
expect 202 "action with params" POST actions/check-profile "${B[@]}" "${J[@]}" -d "{\"profile\":\"$PROFILE\"}"
CJOB=$(jq -r .id "$TMP/body")
expect 202 "a job to cancel" POST actions/dmesg "${B[@]}" "${J[@]}" -d ''
DJOB=$(jq -r .id "$TMP/body")
expect 200 "cancel" POST "jobs/$DJOB/cancel" "${B[@]}"
jq -e '.state == "cancelled" or .state == "ok"' "$TMP/body" >/dev/null && ok "cancelled" || fail "cancelled: $(cat "$TMP/body")"
curl -s --max-time 120 "${B[@]}" "$API/jobs/$CJOB/output" >/dev/null
expect 404 "cancel an unknown job" POST jobs/99999/cancel "${B[@]}"
expect 404 "unknown job" GET jobs/99999 "${B[@]}"

# Refusals.
expect 404 "unknown action" POST actions/nope "${B[@]}" "${J[@]}" -d '{}'
expect 404 "a download is not an action" POST actions/support-bundle "${B[@]}" "${J[@]}" -d '{}'
expect 400 "unknown parameter" POST actions/disks "${B[@]}" "${J[@]}" -d '{"x":"1"}'
body_has "no parameter x" "unknown parameter: says which"
expect 400 "missing parameter" POST actions/check-profile "${B[@]}" "${J[@]}" -d '{}'
body_has "profile is empty" "missing parameter: says which"
expect 400 "not a string" POST actions/check-profile "${B[@]}" "${J[@]}" -d '{"profile":1}'
body_has "profile must be a string" "not a string: says which"
expect 400 "not a profile name" POST actions/check-profile "${B[@]}" "${J[@]}" -d '{"profile":"-rf"}'
body_has "profile is not a profile name" "not a profile name: says why"
expect 400 "not a JSON object" POST actions/disks "${B[@]}" "${J[@]}" -d '[]'
expect 400 "not JSON" POST actions/disks "${B[@]}" "${J[@]}" -d '{"a":'
expect 400 "a line in a value" POST actions/wifi-join "${B[@]}" "${J[@]}" -d '{"ssid":"a\nb","password":"x"}'
expect 400 "text starting with -" POST actions/wifi-join "${B[@]}" "${J[@]}" -d '{"ssid":"-a","password":"x"}'
expect 400 "a choice not on the list" POST actions/installer-run "${B[@]}" "${J[@]}" -d '{"channel":"x"}'
expect 400 "a boot entry with a bad line" POST actions/entry-save "${B[@]}" "${J[@]}" -d '{"entry":"x.conf","text":"Bad Line"}'
big=$(head -c 70000 /dev/zero | tr '\0' a)
expect 400 "a body too large" POST actions/disks "${B[@]}" "${J[@]}" -d "{\"x\":\"$big\"}"
expect 404 "the old jobs call" POST jobs "${B[@]}" -d 'action=disks'
expect 400 "a download with an unknown parameter" GET 'download/send-snapshot?x=1' "${B[@]}"
expect 404 "unknown download" GET download/nope "${B[@]}"

# The page's cookie.
got=$(curl -s -o "$TMP/body" -D "$TMP/head" -w '%{http_code}' --data-urlencode "password=$PASS" "$API/login")
COOKIE=$(sed -n 's/^Set-Cookie: \(recovery_session=[0-9a-f]*\);.*/\1/ip' "$TMP/head" | tr -d '\r')
[ "$got" = 200 ] && [ -n "$COOKIE" ] && grep -qi 'HttpOnly' "$TMP/head" && ok "form login sets the cookie" ||
	fail "form login sets the cookie: $got"
C=(-H "Cookie: $COOKIE")
expect 200 "cookie GET" GET session "${C[@]}"
expect 403 "cookie POST without X-Recovery" POST actions/disks "${C[@]}" "${J[@]}" -d '{}'
expect 202 "cookie POST with X-Recovery" POST actions/disks "${C[@]}" "${J[@]}" -H 'X-Recovery: 1' -d '{}'

# A file for a manual update.
head -c 1048576 /dev/urandom >"$TMP/up.bin"
SUM=$(sha256sum "$TMP/up.bin" | cut -d' ' -f1)
expect 200 "upload" POST 'upload?name=..%2F..%2Fetc%2Fpasswd' "${B[@]}" --data-binary "@$TMP/up.bin"
jq -e --arg s "$SUM" '.sha256 == $s and .bytes == 1048576 and .name == "passwd"' "$TMP/body" >/dev/null &&
	ok "upload hash, size and a safe name" || fail "upload hash, size and a safe name: $(cat "$TMP/body")"
UP=$(jq -r .id "$TMP/body")
expect 200 "the file there" GET upload "${B[@]}"
jq -e --arg u "$UP" '.id == $u' "$TMP/body" >/dev/null && ok "the file there is the last" || fail "the file there is the last"
expect 400 "a file not uploaded" POST actions/manual-update "${B[@]}" "${J[@]}" -d '{"part":"boot-menu","file":"0000000000000000"}'
body_has "file is not the file uploaded last" "a file not uploaded: says which"
expect 411 "an empty upload" POST upload "${B[@]}" -d ''
expect 413 "an upload too large" POST upload "${B[@]}" -H 'Content-Length: 314572800' -d ''

# The console.
expect 200 "console" POST console "${B[@]}" -d 'rows=24&cols=80'
CON=$(jq -r .id "$TMP/body")
expect 200 "console input" POST "console/$CON/input" "${B[@]}" --data-binary $'echo hi-$((6*7))\n'
expect 200 "console resize" POST "console/$CON/resize" "${B[@]}" -d 'rows=30&cols=100'
expect 400 "console resize without a size" POST "console/$CON/resize" "${B[@]}" -d 'rows=x'
curl -s --max-time 3 "${B[@]}" "$API/console/$CON/output?from=0" >"$TMP/con"
grep -q 'hi-42' "$TMP/con" && ok "console runs a shell" || fail "console runs a shell"
expect 200 "console alive" GET "console/$CON" "${B[@]}"
jq -e '.alive == true' "$TMP/body" >/dev/null && ok "console is alive" || fail "console is alive"
expect 200 "console close" POST "console/$CON/close" "${B[@]}"
sleep 1
expect 200 "console after close" GET "console/$CON" "${B[@]}"
jq -e '.alive == false' "$TMP/body" >/dev/null && ok "console is closed" || fail "console is closed"
expect 404 "unknown console" POST console/nope/input "${B[@]}" -d x

# Logging out.
expect 200 "logout" POST logout "${B[@]}"
expect 401 "the token is gone" GET overview "${B[@]}"

echo
if [ "$FAILED" = 0 ]; then echo "all passed"; else echo "$FAILED failed"; exit 1; fi
