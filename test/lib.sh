# shellcheck shell=bash
# Shared by the tests: the fake LAN (test/fake_lan.py), its counters, and a test config built
# from airprint-wake.conf.example and pointed at the fake. The plug ids and queue names are the
# example's, so the tests run the shipped example config.
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
stack="$(dirname "$here")"
out="$(mktemp -d)"
TOKEN=e2e-0000-1111-2222-333344445555
HUB_PORT=18087
example="$stack/airprint-wake.conf.example"
ex() { sed -n "s/^$1=//p" "$example" | tail -1; }
L="$(ex Q_LASER_PLUG)"; B="$(ex Q_LABEL_PLUG)"
LQ="$(ex Q_LASER_NAME)"; BQ="$(ex Q_LABEL_NAME)"; RQ="$(ex Q_LABELRAW_NAME)"
[[ "$L" =~ ^[0-9]+$ && "$B" =~ ^[0-9]+$ && "$L" != "$B" && "$(ex Q_LABELRAW_PLUG)" = "$B" ]] ||
  { echo "odd plug ids in airprint-wake.conf.example" >&2; exit 1; }
[ -n "$LQ" ] && [ -n "$BQ" ] && [ -n "$RQ" ] || { echo "odd queue names in the example" >&2; exit 1; }

fail() { echo "FAIL: $*" >&2; exit 1; }
wait_for() {  # wait_for <seconds> <description> <command...>
  local t=$1 what=$2; shift 2
  for _ in $(seq 1 "$t"); do "$@" && return 0; sleep 1; done
  fail "$what (after ${t}s)"
}
ctl() { curl -fsS "http://127.0.0.1:$HUB_PORT/_ctl/$1"; }
st() {  # st <counter> | st <plug> <counter>
  ctl state | python3 -c '
import json, sys
s = json.load(sys.stdin)
v = s[sys.argv[1]] if len(sys.argv) == 2 else s["plugs"][sys.argv[1]][sys.argv[2]]
print(",".join(v) if isinstance(v, list) else v)' "$@"
}
ctl_quiet() { ctl state >/dev/null 2>&1; }
ons() { st "$1" on_calls; }
ons_is() { [ "$(ons "$1")" = "$2" ]; }

# start_fake: the hub on HUB_PORT (app 99), the laser on 19100 (8 s boot), the label printer on
# 19101 (5 s boot). It exposes the laser's plug only until /_ctl/devices says otherwise.
start_fake() {
  python3 "$here/fake_lan.py" "$HUB_PORT" 99 "$TOKEN" "$out" "$L:19100:8" "$B:19101:5" &
  # shellcheck disable=SC2034  # read by the cleanup trap of the test that sources this
  FAKE=$!
  wait_for 10 "fake hub up" ctl_quiet
}

# mkconf <file> <QUEUES> <AVAHI> [<KEY=VALUE>...]: the example, pointed at the fake LAN, with
# short wake timings; extra lines win over everything before them.
mkconf() {
  local f=$1 q=$2 avahi=$3 id; shift 3
  { cat "$example"
    printf 'HUBITAT_HOST=127.0.0.1:%s\nHUBITAT_APP_ID=99\nQUEUES=%s\nAVAHI=%s\n' "$HUB_PORT" "$q" "$avahi"
    # Bonjour on an interface that does not exist: the records are written and avahi-daemon
    # runs, but nothing is published on the test host's LAN.
    printf 'AVAHI_IFACE=e2e0\n'
    for id in LASER LABEL LABELRAW; do
      printf 'Q_%s_HOST=127.0.0.1\nQ_%s_WAKE_TIMEOUT=60\nQ_%s_WAKE_POLL=1\nQ_%s_WAKE_SETTLE=1\n' "$id" "$id" "$id" "$id"
    done
    printf 'Q_LASER_PORT=19100\nQ_LABEL_PORT=19101\nQ_LABELRAW_PORT=19101\n'
    [ $# -eq 0 ] || printf '%s\n' "$@"
  } > "$f"
}
