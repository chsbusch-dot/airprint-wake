#!/usr/bin/env bash
# airprint-wake-up.sh's checks, against the fake hub, with no docker: the config rules, the
# token sources and the Maker API proof. Shims stop the script right after the proof: sudo
# (the ufw step, which UFW_ALLOW_FROM in the example turns on) exits 97, so 97 means "every
# check passed". Uses 127.0.0.1:18087, :19100 and :19101.
set -euo pipefail
# shellcheck source=test/lib.sh
. "$(dirname "$0")/lib.sh"
cleanup() { kill "${FAKE:-}" 2>/dev/null || true; rm -rf "$out"; }
trap cleanup EXIT
start_fake

shim="$out/shim"; mkdir -p "$shim"
cat > "$shim/docker" <<'SH'
#!/bin/sh
[ "$1 $2" = "compose config" ] && exit 0
exit 99
SH
printf '#!/bin/sh\nexit 97\n' > "$shim/sudo"
printf '#!/bin/sh\nexit 1\n' > "$shim/systemctl"
chmod +x "$shim/docker" "$shim/sudo" "$shim/systemctl"
conf="$out/up.conf"
run_up() {  # run_up <env...>: run the script on $conf, set rc and log
  rc=0
  log="$(env -u HUBITAT_TOKEN "$@" PATH="$shim:$PATH" bash "$stack/airprint-wake-up.sh" "$conf" 2>&1)" || rc=$?
  [[ "$log" != *"$TOKEN"* ]] || fail "airprint-wake-up.sh printed the token"
}
up_check() {  # up_check <exposed ids|-> <QUEUES> <expected exit> <expected output> [<conf line>...]
  local dev=$1 q=$2 want=$3 msg=$4; shift 4
  ctl "devices/$dev" >/dev/null
  mkconf "$conf" "$q" yes AVAHI_IFACE= "$@"
  run_up HUBITAT_TOKEN="$TOKEN"
  if [ "$rc" != "$want" ] || [[ "$log" != *"$msg"* ]]; then
    printf '%s\n' "$log" >&2; fail "devices $dev, QUEUES='$q' $*: exit $rc, expected $want and '$msg'"
  fi
  echo "   devices $dev, QUEUES='$q'${1:+ $*}: exit $rc"
}

echo "== the Maker API proof"
up_check "$L" LASER 97 "exposes device $L: plug $L"
up_check "$L,$B" LASER 97 "exposes device $B: plug $B"
up_check "$L,$B" "LASER LABEL LABELRAW" 97 "exposes device $B: plug $B"
up_check "$L" "LASER LABEL LABELRAW" 3 "does not expose $B"
up_check "$L,9999" LASER 3 "exposes 9999, not a printer plug"
up_check "$B" LASER 3 "does not expose $L"
up_check - LASER 3 "does not expose $L"

echo "== the config rules (exit 1, nothing changed)"
up_check "$L" LASER 1 "AVAHI is not yes or no" AVAHI=maybe
up_check "$L,$B" "LASER LABEL" 1 "Q_LABEL_PLUG (9998) is not in HUBITAT_PLUG_IDS" Q_LABEL_PLUG=9998
up_check "$L" LASER 1 "unknown key 'PATH'" PATH=/tmp
up_check "$L" LASER 1 "unknown key 'HUBITAT_TOKEN'" HUBITAT_TOKEN="$TOKEN"
up_check "$L" "LASER LASER" 1 "listed twice"
up_check "$L,$B" "LASER LABEL" 1 "two queues are named" Q_LABEL_NAME="$LQ"
up_check "$L" LASER 1 "may not hold" "Q_LASER_INFO=Room #2"
up_check "$L" LASER 1 "is not option=value" "Q_LASER_OPTIONS=PageSize=Letter oops"
up_check "$L" LASER 1 "is not an interface on this host" AVAHI_IFACE=e2e0

echo "== the token sources"
ctl "devices/$L" >/dev/null
mkconf "$conf" LASER yes AVAHI_IFACE=
run_up
{ [ "$rc" = 1 ] && [[ "$log" == *"no Maker API token"* ]]; } || { printf '%s\n' "$log" >&2; fail "no token: exit $rc"; }
echo "   no token: exit 1"
mkconf "$conf" LASER yes AVAHI_IFACE= HUBITAT_TOKEN_ENV=AW_TEST_TOKEN
run_up AW_TEST_TOKEN="$TOKEN"
[ "$rc" = 97 ] || { printf '%s\n' "$log" >&2; fail "token from HUBITAT_TOKEN_ENV: exit $rc"; }
echo "   token from the variable HUBITAT_TOKEN_ENV names: exit 97"
printf '%s\n' "$TOKEN" > "$out/token"
mkconf "$conf" LASER yes AVAHI_IFACE= "HUBITAT_TOKEN_FILE=$out/token"
run_up
[ "$rc" = 97 ] || { printf '%s\n' "$log" >&2; fail "token from HUBITAT_TOKEN_FILE: exit $rc"; }
echo "   token from HUBITAT_TOKEN_FILE: exit 97"
mkconf "$conf" LASER yes AVAHI_IFACE=
run_up HUBITAT_TOKEN=e2e-0000-1111-2222-333344440000
[ "$rc" = 3 ] || { printf '%s\n' "$log" >&2; fail "wrong token: exit $rc, expected 3"; }
echo "   wrong token: exit 3"
[ "$(st bad_token)" = 1 ] || fail "the fake counted $(st bad_token) wrong tokens, expected 1"
echo "PASS"
