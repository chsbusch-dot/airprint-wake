#!/usr/bin/env bash
# The wake backend on its own, against the fake LAN, with no docker and no CUPS: a stand-in
# socket backend sends the job file to the printer port, as CUPS's socket backend would. The
# docker test (test/e2e.sh) covers the same paths through a real cupsd. Uses 127.0.0.1:18087,
# :19100 and :19101.
set -euo pipefail
# shellcheck source=test/lib.sh
. "$(dirname "$0")/lib.sh"
cleanup() { kill "${FAKE:-}" 2>/dev/null || true; rm -rf "$out"; }
trap cleanup EXIT
start_fake

cat > "$out/socket" <<'SH'
#!/bin/bash
# Stand-in for CUPS's socket backend: argv[6] is the job file.
hp="${DEVICE_URI#socket://}"
exec 3>"/dev/tcp/${hp%:*}/${hp##*:}"
cat "$6" >&3
SH
chmod +x "$out/socket"
printf 'job %s\n' "$(date +%s)" > "$out/job.txt"
env_file="$out/wake.env"
mkenv() {  # mkenv <own plug>: the env file entrypoint.sh writes for a queue
  printf 'HUBITAT_HOST=127.0.0.1:%s\nHUBITAT_APP_ID=99\nHUBITAT_TOKEN=%s\nHUBITAT_DEVICE_ID=%s\nHUBITAT_PLUG_IDS=%s,%s\n' \
    "$HUB_PORT" "$TOKEN" "$1" "$L" "$B" > "$env_file"
  printf 'WAKE_TIMEOUT=30\nWAKE_POLL=1\nWAKE_SETTLE=0\n' >> "$env_file"
}
wake() {  # wake <port>: run the backend for a job to 127.0.0.1:<port>, set rc and log
  rc=0
  log="$(DEVICE_URI="wake://127.0.0.1:$1" WAKE_ENV_FILE="$env_file" WAKE_SOCKET_BACKEND="$out/socket" \
    bash "$stack/wake" 1 user title 1 "" "$out/job.txt" 2>&1)" || rc=$?
}
expect() {  # expect <exit> <text in the log> <what>
  if [ "$rc" != "$1" ] || [[ "$log" != *"$2"* ]]; then
    printf '%s\n' "$log" >&2; fail "$3: exit $rc, expected $1 and '$2'"
  fi
  echo "   $3: exit $rc"
}
job_is() { cmp -s "$out/job.txt" "$out/$1/job-$2.bin"; }

echo "== discovery and bad input"
rc=0; log="$(bash "$stack/wake" 2>&1)" || rc=$?
expect 0 'network wake' "no arguments lists the backend"
rc=0; log="$(PRINTER='../x' bash "$stack/wake" 1 u t 1 "" "$out/job.txt" 2>&1)" || rc=$?
expect 5 "needs the queue name" "a queue name that is not a plain name"
mkenv "$L"
rc=0; log="$(DEVICE_URI=socket://127.0.0.1:19100 WAKE_ENV_FILE="$env_file" bash "$stack/wake" 1 u t 1 "" "$out/job.txt" 2>&1)" || rc=$?
expect 5 "needs DEVICE_URI wake://" "a device URI that is not wake://"

echo "== printer off: switch its own plug, wait for the boot, send the job"
wake 19100
expect 0 "printer answered after" "laser off"
ons_is "$L" 1 || fail "laser on_calls is $(ons "$L"), expected 1"
ons_is "$B" 0 || fail "the laser job switched the label printer's plug"
job_is "$L" 1 || fail "the laser did not get the job bytes"

echo "== printer on: no Hubitat call"
lists=$(st list_calls)
wake 19100
expect 0 "printer is on" "laser on"
[ "$(st list_calls)" = "$lists" ] || fail "Hubitat was called although the printer was on"
job_is "$L" 2 || fail "the laser did not get job 2"

echo "== the instance exposes a foreign device: switch nothing, retry later (exit 6)"
ctl off >/dev/null; ctl "devices/$L,9999" >/dev/null
wake 19100
expect 6 "exposes device 9999, which is not a printer plug" "foreign device"
ons_is "$L" 1 || fail "a plug was switched although the instance exposes a foreign device"

echo "== the instance does not expose this queue's plug: exit 6"
ctl "devices/$B" >/dev/null
wake 19100
expect 6 "does not expose this printer's plug" "own plug missing"
ons_is "$L" 1 || fail "the laser's plug was switched although the instance does not expose it"
ons_is "$B" 0 || fail "the laser job switched the label printer's plug"

echo "== the label printer, through its own plug"
ctl "devices/$L,$B" >/dev/null
mkenv "$B"
wake 19101
expect 0 "printer answered after" "label printer off"
ons_is "$B" 1 || fail "label on_calls is $(ons "$B"), expected 1"
ons_is "$L" 1 || fail "the label job switched the laser's plug"
job_is "$B" 1 || fail "the label printer did not get the job bytes"

echo "== 'on' answers after curl's 10 s timeout: keep waiting, print"
ctl off >/dev/null; ctl slow_on/30 >/dev/null
mkenv "$L"
wake 19100
expect 0 "timed out, waiting for the printer anyway" "slow hub"
ctl slow_on/0 >/dev/null
job_is "$L" 3 || fail "the laser did not get job 3 after a slow 'on'"

echo "== the printer never answers: exit 6 after WAKE_TIMEOUT"
ctl off >/dev/null
mkenv "$L"; printf 'WAKE_TIMEOUT=2\n' >> "$env_file"
wake 19199
expect 6 "did not answer on 127.0.0.1:19199 within 2s" "dead printer"

echo "== no Hubitat settings: exit 6"
printf 'WAKE_TIMEOUT=2\n' > "$env_file"
wake 19100
expect 6 "no Hubitat settings" "empty env file"

[ "$(st bad_token)" = 0 ] || fail "the backend sent a wrong token"
[ "$(st rejected_on)" = 0 ] || fail "the backend asked to switch a device it must not"
echo "PASS"
