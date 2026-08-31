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
      -u FRIGATE_VERIFY_SSL
      FRIGATE_HOST= FRIGATE_PROXY=
      FRIGATE_HOST_FILE="$cfg/host"
      FRIGATE_PASSWORD_FILE="$cfg/password"
      FRIGATE_PROXY_FILE="$cfg/missing-proxy"
      FRIGATE_USER_FILE="$cfg/missing-user"
      FRIGATE_VERIFY_SSL_FILE="$cfg/missing-verify-ssl")

check() {
  local name="$1" got="$2" want="$3"
  if [[ "$got" == *"$want"* ]]; then
    pass=$((pass + 1))
  else
    failn=$((failn + 1))
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$name" "$want" "$got" >&2
  fi
}

check_exact() {
  local name="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    pass=$((pass + 1))
  else
    failn=$((failn + 1))
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$name" "$want" "$got" >&2
  fi
}

check_k() {
  local name="$1" want_k="$2"
  local args=""
  [[ -f "$cfg/curl.args" ]] && args="$(cat "$cfg/curl.args")"
  if [[ "$want_k" == 1 && "$args" == *"-k"* ]] \
      || [[ "$want_k" == 0 && "$args" != *"-k"* ]]; then
    pass=$((pass + 1))
  else
    failn=$((failn + 1))
    printf 'FAIL %s\n  want -k: %s\n  got:  %s\n' "$name" "$want_k" "$args" >&2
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

mkdir -p "$cfg/bin"
cat >"$cfg/bin/curl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >"$cfg/curl.args"
printf '000'
exit 0
EOF
chmod +x "$cfg/bin/curl"

run_list() {
  rm -f -- "$cfg/curl.args"
  local env_args=() cli_args=() seen_sep=0 a
  for a in "$@"; do
    if [[ "$seen_sep" -eq 1 ]]; then
      cli_args+=("$a")
    elif [[ "$a" == -- ]]; then
      seen_sep=1
    else
      env_args+=("$a")
    fi
  done
  PATH="$cfg/bin:$PATH" "${base[@]}" "${env_args[@]}" \
    "$BIN" "${cli_args[@]}" list >/dev/null 2>&1 || true
}

run_list FRIGATE_HOST=https://127.0.0.1:8971
check_k "https verifies by default" 0

run_list FRIGATE_HOST=https://127.0.0.1:8971 -- --no-verify-ssl
check_k "--no-verify-ssl adds -k" 1

run_list FRIGATE_HOST=https://127.0.0.1:8971 -- --verify-ssl false
check_k "--verify-ssl false adds -k" 1

printf 'false\n' >"$cfg/verify_ssl"
run_list FRIGATE_HOST=https://127.0.0.1:8971 \
  FRIGATE_VERIFY_SSL_FILE="$cfg/verify_ssl"
check_k "verify_ssl file false adds -k" 1

run_list FRIGATE_HOST=https://127.0.0.1:8971 FRIGATE_VERIFY_SSL=false
check_k "FRIGATE_VERIFY_SSL=false adds -k" 1

run_list FRIGATE_HOST=https://127.0.0.1:8971 \
  FRIGATE_VERIFY_SSL=true FRIGATE_VERIFY_SSL_FILE="$cfg/verify_ssl"
check_k "env overrides verify_ssl file" 0

run_list FRIGATE_HOST=https://127.0.0.1:8971 FRIGATE_VERIFY_SSL=false \
  -- --verify-ssl true
check_k "--verify-ssl true overrides env" 0

run_list FRIGATE_HOST=http://127.0.0.1:8971 -- --no-verify-ssl
check_k "http never gets -k" 0

cat >"$cfg/bin/omarchy-launch-browser" <<EOF
#!/bin/bash
printf '%s\n' "\$1" >"$cfg/open.url"
EOF
chmod +x "$cfg/bin/omarchy-launch-browser"

run_open() {
  rm -f -- "$cfg/open.url"
  PATH="$cfg/bin:$PATH" "${base[@]}" FRIGATE_HOST="$1" \
    "$BIN" open "" "${2:-}" >/dev/null 2>&1 || true
  cat "$cfg/open.url" 2>/dev/null || true
}

# These need exact matches: a doubled scheme still *contains* the wanted URL.
out="$(run_open "127.0.0.1:8971")"
check_exact "open builds http url from bare host" "$out" "http://127.0.0.1:8971/review"

out="$(run_open "https://127.0.0.1:8971")"
check_exact "open keeps https from schemed host" "$out" "https://127.0.0.1:8971/review"

out="$(run_open "127.0.0.1:8971" "http://https://127.0.0.1:8971/review")"
check_exact "open collapses http://https:// double scheme" "$out" \
  "https://127.0.0.1:8971/review"

out="$(run_open "127.0.0.1:8971" "http://http://127.0.0.1:8971/review")"
check_exact "open collapses http://http:// double scheme" "$out" \
  "http://127.0.0.1:8971/review"

python3 -m py_compile "$ROOT/bin/media-proxy.py"
pass=$((pass + 1))

python3 - "$ROOT/bin/media-proxy.py" <<'PY'
import importlib.util, socket, sys, time
spec = importlib.util.spec_from_file_location("media_proxy", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
a, b = socket.socketpair()
c, d = socket.socketpair()
start = time.monotonic()
mod.pipe(a, c, idle=0.2)
elapsed = time.monotonic() - start
a.close(); b.close(); c.close(); d.close()
if not (0.15 <= elapsed < 2.0):
    raise SystemExit(f"idle pipe took {elapsed:.3f}s")
PY
pass=$((pass + 1))

printf '%s passed, %s failed\n' "$pass" "$failn"
exit "$failn"
