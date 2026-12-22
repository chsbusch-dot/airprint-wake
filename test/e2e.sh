#!/usr/bin/env bash
# End-to-end test of the image on a Linux docker host (host networking; uses 127.0.0.1:631,
# :18087, :19100 and :19101, so not on a host that already runs CUPS). Builds the image, starts
# test/fake_lan.py (one Maker API instance shared by the laser's and the label printer's plug,
# with the plug ids and queue names of airprint-wake.conf.example) and walks a rollout:
#   (a) QUEUES=LASER, the instance exposes the laser's plug only
#     1. printer off: the job is accepted at once, the plug is switched on, the job prints after
#        boot as PJL-wrapped PostScript; no label queue is declared
#     2. printer on: the next job prints without calling Hubitat
#     3. the instance exposes a device outside HUBITAT_PLUG_IDS: no plug is switched, the job
#        stays queued; fixed, the retry prints it
#     4. the token never shows in the process list while the backend runs (checked in 1 and 7)
#     5. the Maker API "on" call times out but the plug comes on: keep waiting, print without a
#        retry
#   (b) the label printer's plug joins the instance
#     6. the instance does not expose the laser's own plug: refused, the job stays queued; with
#        both plugs exposed the retry prints and only the laser's plug was switched
#   (c) QUEUES=LASER LABEL LABELRAW, Bonjour on (on an interface that does not exist)
#     one static AirPrint record each for the laser and the label queue, none for the raw
#     queue, each with its queue's rp= and UUID from printers.conf; media-ready (what iPhones
#     preselect) is 4x6 alone on the label queue and includes Letter but no A4 on the laser
#     7. the raw queue: accepted at once, only the label printer's plug switched on, the bytes
#        arrive unchanged; then a laser job switches only the laser's plug
#     9. the label queue: a PDF arrives at the printer as ZPL for a 4x6 label at 300 dpi
#    10. LABEL dropped from QUEUES: its queue and record are gone, the rest stays
# test/up_check.sh and test/backend.sh cover the up script and the backend without docker.
set -euo pipefail
# shellcheck source=test/lib.sh
. "$(dirname "$0")/lib.sh"
C=airprint-wake-test
conf="$out/test.conf"
dc() {
  HUBITAT_TOKEN=$TOKEN AIRPRINT_WAKE_CONF="$conf" \
    docker compose -p airprint-wake-test -f "$stack/compose.yaml" -f "$here/e2e-overlay.yaml" "$@"
}
fail() { echo "FAIL: $*" >&2; docker logs --tail 40 "$C" >&2 || true; exit 1; }
healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$C" 2>/dev/null)" = healthy ]; }
# Captured first, then matched: `lpstat | grep -q` can fail on SIGPIPE under pipefail.
refused() { local s; s="$(docker exec "$C" lpstat -l -p "$1")"; [[ "$s" == *"$2"* ]]; }
queued() { local s; s="$(docker exec "$C" lpstat -o "$1")"; [[ "$s" == *"$1-"* ]]; }
declared() { docker exec "$C" lpstat -p "$1" >/dev/null 2>&1; }
# wake is a #!/bin/bash script, so the kernel replaces CUPS's argv[0] (the device URI) with
# "/bin/bash /usr/lib/cups/backend/wake": match the script path, not wake://.
ps_args=""
wake_in_ps() { ps_args="$(docker exec "$C" ps -eo args)"; [[ "$ps_args" == */usr/lib/cups/backend/wake* ]]; }
no_token_in_ps() {
  # Positive control: the backend that holds the token is running while we look.
  wait_for 10 "wake backend in the process list, so the token check would see nothing" wake_in_ps
  [[ "$ps_args" != *"$TOKEN"* ]] || fail "token visible in the process list"
}
cleanup() { dc down -v >/dev/null 2>&1 || true; kill "${FAKE:-}" 2>/dev/null || true; rm -rf "$out"; }
trap cleanup EXIT

start_fake
mkconf "$conf" LASER no
dc build -q
dc up -d
wait_for 90 "container healthy" healthy

# A one-page PDF, so the job runs the real PDF -> PostScript filter chain to the laser's PPD.
python3 - "$out/page.pdf" <<'PY'
import sys
objs = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        None, b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
s = b"BT /F1 24 Tf 72 700 Td (airprint-wake e2e) Tj ET"
objs[3] = b"<< /Length %d >>\nstream\n" % len(s) + s + b"\nendstream"
pdf, offs = b"%PDF-1.4\n", []
for i, o in enumerate(objs, 1):
    offs.append(len(pdf)); pdf += b"%d 0 obj\n" % i + o + b"\nendobj\n"
x = len(pdf)
pdf += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1) + b"".join(b"%010d 00000 n \n" % o for o in offs)
pdf += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, x)
open(sys.argv[1], "wb").write(pdf)
PY
# Label-printer-like bytes (STX ... ETX). A raw queue runs no filter, so they must arrive exactly.
printf '\x02\x1bA\x1bH0100\x1bV0100\x1bL0202\x1bXMe2e\x1bQ1\x1bZ\x03' > "$out/label.bin"
fixtures() { docker cp "$out/page.pdf" "$C:/tmp/page.pdf"; docker cp "$out/label.bin" "$C:/tmp/label.bin"; }
fixtures

echo "== (a) QUEUES=LASER, the Maker API instance exposes $(st devices) (the laser's plug $L only)"
echo "== 1. printer off: accept now, wake, print after boot; no label queue"
declared "$LQ" || fail "no $LQ queue"
if declared "$BQ"; then fail "$BQ queue declared although QUEUES=LASER"; fi
if declared "$RQ"; then fail "$RQ queue declared although QUEUES=LASER"; fi
t0=$(date +%s)
docker exec "$C" lp -d "$LQ" /tmp/page.pdf
[ $(( $(date +%s) - t0 )) -le 3 ] || fail "lp did not return at once"
wait_for 20 "laser plug switched on" ons_is "$L" 1
# 4. while the backend waits for the boot, its argv must not carry the token
no_token_in_ps
echo "   token not in the process list while waking"
wait_for 90 "job 1 delivered" test -s "$out/$L/job-1.bin"
# HP's PPD wraps the PostScript in PJL (UEL + @PJL JOB ... ENTER LANGUAGE=POSTSCRIPT).
hdr="$(head -c 4096 "$out/$L/job-1.bin" | tr -d '\000')"
[[ "$hdr" == *@PJL* ]] || fail "job 1 has no PJL header (wrong PPD?)"
[[ "$hdr" == *%!PS* ]] || fail "job 1 is not PostScript"
[ "$(ons "$B")" = 0 ] || fail "the laser job switched the label printer's plug"
echo "   printed $(wc -c < "$out/$L/job-1.bin") bytes of PostScript after $(( $(date +%s) - t0 ))s, on_calls=$(ons "$L")"

echo "== 2. printer on: print without Hubitat"
lists_before=$(st list_calls)
docker exec "$C" lp -d "$LQ" /tmp/page.pdf
wait_for 30 "job 2 delivered" test -s "$out/$L/job-2.bin"
[ "$(st list_calls)" = "$lists_before" ] || fail "Hubitat was called although the printer was on"
[ "$(ons "$L")" = 1 ] || fail "on_calls is $(ons "$L"), expected 1"
echo "   printed, Hubitat untouched"

echo "== 3. Maker API widened to a device outside HUBITAT_PLUG_IDS: refuse, keep the job, print on retry"
ctl off >/dev/null; ctl "devices/$L,9999" >/dev/null
docker exec "$C" lp -d "$LQ" /tmp/page.pdf
wait_for 30 "the backend refused" refused "$LQ" 'not a printer plug'
queued "$LQ" || fail "the job left the queue after a refused wake"
[ "$(ons "$L")" = 1 ] || fail "a plug was switched although the instance exposes a foreign device"
[ "$(st rejected_on)" = 0 ] || fail "the backend asked to switch a device it must not"
echo "   refused and queued: $(docker exec "$C" lpstat -l -p "$LQ" | sed -n 2p | sed 's/^[[:space:]]*//')"
ctl "devices/$L" >/dev/null
wait_for 150 "job 3 delivered on retry" test -s "$out/$L/job-3.bin"
if queued "$LQ"; then fail "job 3 still queued after printing"; fi
[ "$(st bad_token)" = 0 ] || fail "the backend sent a wrong token"
echo "   retry printed it; on_calls=$(ons "$L")"

echo "== 5. Maker API 'on' answers after curl's 10 s timeout: keep waiting, no retry needed"
# The fake switches the plug at once but holds its reply for 120 s, past curl's 10 s, so the
# backend never sees an answer to "on" during this case.
ctl off >/dev/null; ctl slow_on/120 >/dev/null
ons_before=$(ons "$L")
t0=$(date +%s)
docker exec "$C" lp -d "$LQ" /tmp/page.pdf
# JobRetryInterval is 60 s, so a job printed within 45 s was printed by the first attempt.
wait_for 45 "job 4 delivered by the first attempt" test -s "$out/$L/job-4.bin"
[ "$(ons "$L")" = $((ons_before + 1)) ] || fail "on_calls is $(ons "$L"), expected $((ons_before + 1))"
ctl slow_on/0 >/dev/null
echo "   printed $(( $(date +%s) - t0 ))s after submit, through the timeout"

echo "== (b) the label printer's plug $B joins the instance, QUEUES still LASER"
echo "== 6. own plug not exposed: refuse, keep the job; both plugs exposed: the laser prints, its plug only"
ctl off >/dev/null; ctl "devices/$B" >/dev/null
ons_before=$(ons "$L")
docker exec "$C" lp -d "$LQ" /tmp/page.pdf
wait_for 30 "the backend refused" refused "$LQ" 'does not expose'
queued "$LQ" || fail "the job left the queue after a refused wake"
[ "$(ons "$L")" = "$ons_before" ] || fail "the laser's plug was switched although the instance does not expose it"
[ "$(ons "$B")" = 0 ] || fail "the laser job switched the label printer's plug"
echo "   refused and queued: $(docker exec "$C" lpstat -l -p "$LQ" | sed -n 2p | sed 's/^[[:space:]]*//')"
ctl "devices/$L,$B" >/dev/null
wait_for 150 "job 5 delivered on retry" test -s "$out/$L/job-5.bin"
[ "$(ons "$L")" = $((ons_before + 1)) ] || fail "on_calls is $(ons "$L"), expected $((ons_before + 1))"
[ "$(ons "$B")" = 0 ] || fail "the laser job switched the label printer's plug"
[ "$(st rejected_on)" = 0 ] || fail "the backend asked to switch a device it must not"
echo "   with $(st devices) exposed the laser printed; laser on_calls=$(ons "$L"), label on_calls=0"

echo "== (c) QUEUES=LASER LABEL LABELRAW, Bonjour on"
mkconf "$conf" "LASER LABEL LABELRAW" yes
dc up -d
wait_for 90 "container healthy with three queues" healthy
fixtures
for q in "$LQ" "$BQ" "$RQ"; do declared "$q" || fail "no $q queue"; done
services_are() { [ "$(docker exec "$C" ls /etc/avahi/services)" = "$(printf '%s.service\n' "$@" | sort)" ]; }
conf_uuid() {  # conf_uuid <queue>: print the UUID cupsd saved for it, fail while there is none
  local u
  u="$(docker exec "$C" sed -n "/^<\(Default\)\?Printer $1>/,/^<\/\(Default\)\?Printer>/s/^UUID urn:uuid://p" /etc/cups/printers.conf 2>/dev/null)"
  [ -n "$u" ] && echo "$u"
}
has_uuid() { conf_uuid "$1" >/dev/null; }
records() {  # records <queue>...: exactly these static AirPrint records, each for its own queue
  local q uuid
  docker exec "$C" avahi-daemon --check || fail "avahi-daemon is not running"
  # The entrypoint writes the records after the queues, and cupsd saves a new queue's UUID to
  # printers.conf only after its 30 s write delay, so both are waited for.
  wait_for 30 "avahi services are exactly: $*" services_are "$@"
  for q in "$@"; do
    wait_for 45 "printers.conf holds the UUID of $q" has_uuid "$q"
    uuid="$(conf_uuid "$q")"
    docker exec "$C" cat "/etc/avahi/services/$q.service" | python3 -c '
import sys, xml.etree.ElementTree as ET
q, uuid = sys.argv[1:3]
s = ET.fromstring(sys.stdin.read()).find("service")
txt = dict(t.text.split("=", 1) for t in s.findall("txt-record"))
got = (s.findtext("type"), s.findtext("subtype"), s.findtext("port"), txt.get("rp"), txt.get("UUID"))
want = ("_ipp._tcp", "_universal._sub._ipp._tcp", "631", "printers/" + q, uuid)
if not uuid or got != want:
    sys.exit("record for %s: %r, expected %r" % (q, got, want))
print("   %s: _ipp._tcp + _universal, rp=%s, UUID from printers.conf, ty=%s, %d TXT keys" % (q, txt["rp"], txt["ty"], len(txt)))
' "$q" "$uuid" || fail "the AirPrint record for $q is wrong"
  done
}
records "$LQ" "$BQ"
# The laser's record carries the queue's description as its name (AIRPRINT_NAME defaults to INFO).
l_info="$(docker exec "$C" ipptool -tv "ipp://localhost/printers/$LQ" get-printer-attributes.test | sed -n 's/^ *printer-info ([^)]*) = //p')"
l_name="$(docker exec "$C" sed -n 's:^ *<name>\(.*\)</name>$:\1:p' "/etc/avahi/services/$LQ.service")"
{ [ -n "$l_info" ] && [ "$l_name" = "$l_info" ]; } || fail "$LQ AirPrint name '$l_name' is not its description '$l_info'"
echo "   $LQ advertised as '$l_name'"
media_ready() {  # media_ready <queue>: the sizes cupsd reports as loaded, which iPhones preselect
  docker exec "$C" ipptool -tv "ipp://localhost/printers/$1" get-printer-attributes.test | sed -n 's/^ *media-ready ([^)]*) = //p'
}
[ "$(media_ready "$BQ")" = na_index-4x6_4x6in ] || fail "$BQ media-ready is '$(media_ready "$BQ")', not 4x6 only (READY_PAPER_SIZES)"
l_ready="$(media_ready "$LQ")"
case ",$l_ready," in *,na_letter_8.5x11in,*) ;; *) fail "$LQ media-ready '$l_ready' has no Letter";; esac
case "$l_ready" in *iso_a4*) fail "$LQ media-ready '$l_ready' still offers A4";; esac
echo "   media-ready: $BQ na_index-4x6_4x6in, $LQ $l_ready"
default="$(docker exec "$C" lpstat -d)"
[[ "$default" == *": $LQ" ]] || fail "the default queue is not the first in QUEUES: $default"
echo "   default queue $LQ (first in QUEUES)"

echo "== 7. raw queue: the label printer's own plug, bytes unchanged; then the laser, its own plug"
ctl off >/dev/null
l_ons=$(ons "$L")
t0=$(date +%s)
docker exec "$C" lp -d "$RQ" -o raw /tmp/label.bin
[ $(( $(date +%s) - t0 )) -le 3 ] || fail "lp to $RQ did not return at once"
wait_for 20 "label plug switched on" ons_is "$B" 1
no_token_in_ps
wait_for 60 "raw label delivered" test -s "$out/$B/job-1.bin"
cmp -s "$out/label.bin" "$out/$B/job-1.bin" || fail "the label bytes changed on the way (not raw?)"
[ "$(ons "$L")" = "$l_ons" ] || fail "the raw label job switched the laser's plug"
echo "   label printed byte for byte $(( $(date +%s) - t0 ))s after submit, label on_calls=$(ons "$B"), laser plug untouched"
docker exec "$C" lp -d "$LQ" /tmp/page.pdf
wait_for 90 "job 6 delivered" test -s "$out/$L/job-6.bin"
[ "$(ons "$L")" = $((l_ons + 1)) ] || fail "laser on_calls is $(ons "$L"), expected $((l_ons + 1))"
[ "$(ons "$B")" = 1 ] || fail "the laser job switched the label printer's plug"
[ "$(st rejected_on)" = 0 ] || fail "the backend asked to switch a device it must not"
[ "$(st bad_token)" = 0 ] || fail "the backend sent a wrong token"
echo "   laser printed, laser on_calls=$(ons "$L"), label on_calls=$(ons "$B")"

echo "== 9. label queue, CUPS's Zebra driver: a PDF arrives as ZPL for a 4x6 label at 300 dpi"
ctl off >/dev/null
l_ons=$(ons "$L"); b_ons=$(ons "$B")
docker exec "$C" lp -d "$BQ" /tmp/page.pdf
wait_for 20 "label plug switched on" ons_is "$B" $((b_ons + 1))
wait_for 90 "label job delivered" test -s "$out/$B/job-2.bin"
zpl="$out/$B/job-2.bin"
[ "$(head -c 14 "$zpl")" = "~DGR:CUPS.GRF," ] || fail "the label job does not start with a ZPL graphic download"
for k in '^XA' '^PW1200' '^XZ'; do grep -aqF "$k" "$zpl" || fail "the label job has no $k (not ZPL for 4 in at 300 dpi?)"; done
[ "$(ons "$L")" = "$l_ons" ] || fail "the label job switched the laser's plug"
[ "$(st rejected_on)" = 0 ] || fail "the backend asked to switch a device it must not"
[ "$(st bad_token)" = 0 ] || fail "the backend sent a wrong token"
echo "   $(wc -c < "$zpl") bytes of ZPL, ^PW1200 (4 in at 300 dpi), label on_calls=$(ons "$B"), laser plug untouched"

echo "== 10. LABEL dropped from QUEUES: its queue and record gone, the rest stays"
mkconf "$conf" "LASER LABELRAW" yes
dc up -d
wait_for 90 "container healthy without LABEL" healthy
declared "$RQ" || fail "the raw queue went with LABEL"
if declared "$BQ"; then fail "$BQ still declared after it left QUEUES"; fi
records "$LQ"
echo "   $BQ and its record removed, $RQ and the $LQ record kept"
echo "PASS"
