#!/usr/bin/env bash
# Offline checks for bin/frigate. No network, no Frigate.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/bin/frigate"
pass=0
failn=0
cfg="$(mktemp -d)"
trap 'rm -rf -- "$cfg"' EXIT
printf '127.0.0.1:8971\n' >"$cfg/host"
printf 'test-password-12\n' >"$cfg/password"
base=(env -u ALL_PROXY -u all_proxy -u SOCKS_PROXY -u socks_proxy
      FRIGATE_HOST= FRIGATE_PROXY=
      FRIGATE_HOST_FILE="$cfg/host"
      FRIGATE_PASSWORD_FILE="$cfg/password"
      FRIGATE_PROXY_FILE="$cfg/missing-proxy"
      FRIGATE_USER_FILE="$cfg/missing-user")

check() {
  local name="$1" got="$2" want="$3"
  if [[ "$got" == *"$want"* ]]; then
    pass=$((pass + 1))
  else
    failn=$((failn + 1))
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$name" "$want" "$got" >&2
  fi
}

out="$("${base[@]}" "$BIN" list --host "" 2>/dev/null || true)"
# --host "" then host file fills in; isolate by pointing host file at missing
out="$(env -u ALL_PROXY FRIGATE_HOST= FRIGATE_HOST_FILE="$cfg/missing" \
  FRIGATE_PASSWORD_FILE="$cfg/missing" FRIGATE_PROXY_FILE="$cfg/missing" \
  "$BIN" list 2>/dev/null || true)"
check "empty host is json" "$out" '"ok":false'
check "empty host names the host file" "$out" "no host"

out="$("${base[@]}" "$BIN" unknown-cmd 2>/dev/null || true)"
check "unknown command is json" "$out" '"ok":false'

out="$("${base[@]}" "$BIN" snapshot 'not a camera' 2>/dev/null || true)"
check "bad camera id is json" "$out" "not a camera id"

out="$("${base[@]}" "$BIN" capture garage name 'bad/event' 2>/dev/null || true)"
check "bad event id is json" "$out" "not an event id"

printf '%s passed, %s failed\n' "$pass" "$failn"
exit "$failn"
