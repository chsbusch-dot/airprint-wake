#!/bin/bash
# PID 1's child in the airprint-wake container (compose runs it under tini, `init: true`):
#   1. check airprint-wake.conf (config.sh) and write each queue's Hubitat settings to tmpfs for
#      the wake backend, then drop the token from this environment
#   2. start dbus and avahi (when AVAHI=yes), then cupsd
#   3. declare every queue in QUEUES from the config, so the config file stays the one source of
#      truth: a queue changed there is changed here at the next start, and a queue no longer
#      listed is removed
#   4. publish one static AirPrint record per AirPrint queue, keyed to the queue's printer-uuid
# cupsd's own state (printers.conf with each queue's UUID, the spool) lives in named volumes, so
# a recreate keeps queued jobs and iPhones keep recognising the printers.
set -euo pipefail

# shellcheck source=config.sh
. /usr/share/airprint-wake/config.sh

aw_validate
: "${HUBITAT_TOKEN:?HUBITAT_TOKEN is empty (airprint-wake-up.sh passes it in)}"
aw_token_ok "$HUBITAT_TOKEN" || aw_die "HUBITAT_TOKEN is not a Maker API token by shape"

# 1. Per-queue env files. cupsd hands backends a sanitised environment, so the backend reads its
# settings from /run/airprint-wake/<queue>.env (tmpfs, never in a volume or the image). root:lp
# 0640: lp runs the backend, nobody else reads the token.
install -d -m 0750 -o root -g lp /run/airprint-wake
rm -f /run/airprint-wake/*.env
umask 027
for id in "${AW_IDS[@]}"; do
  name="$(aw_q "$id" NAME)"
  {
    printf 'HUBITAT_HOST=%s\nHUBITAT_APP_ID=%s\nHUBITAT_TOKEN=%s\n' "$HUBITAT_HOST" "$HUBITAT_APP_ID" "$HUBITAT_TOKEN"
    printf 'HUBITAT_DEVICE_ID=%s\nHUBITAT_PLUG_IDS=%s\n' "$(aw_q "$id" PLUG)" "$HUBITAT_PLUG_IDS"
    for v in WAKE_TIMEOUT WAKE_POLL WAKE_SETTLE; do
      val="$(aw_q "$id" "$v")"
      if [ -n "$val" ]; then printf '%s=%s\n' "$v" "$val"; fi
    done
  } > "/run/airprint-wake/$name.env"
  chgrp lp "/run/airprint-wake/$name.env"
done
unset HUBITAT_TOKEN
umask 022

install -m 0640 -g lp /usr/share/airprint-wake/cupsd.conf /etc/cups/cupsd.conf
if [ -n "${READY_PAPER_SIZES:-}" ]; then
  sed -i "s/^ReadyPaperSizes .*/ReadyPaperSizes ${READY_PAPER_SIZES}/" /etc/cups/cupsd.conf
fi

# 2. avahi publishes the AirPrint records; CUPS itself announces nothing (cupsd.conf). IPv4 only,
# no workstation or HINFO records, only on AVAHI_IFACE when that is set.
if [ "$AVAHI" = yes ]; then
  mkdir -p /run/dbus /run/avahi-daemon
  rm -f /run/dbus/pid /run/avahi-daemon/pid
  dbus-uuidgen --ensure
  dbus-daemon --system --fork
  conf=/etc/avahi/avahi-daemon.conf
  sed -i -e 's/^#\?use-ipv6=.*/use-ipv6=no/' \
         -e 's/^#\?publish-workstation=.*/publish-workstation=no/' \
         -e 's/^#\?publish-hinfo=.*/publish-hinfo=no/' "$conf"
  if [ -n "${AVAHI_IFACE:-}" ]; then
    sed -i "s/^#\?allow-interfaces=.*/allow-interfaces=${AVAHI_IFACE}/" "$conf"
  fi
  rm -f /etc/avahi/services/*.service
  avahi-daemon --daemonize --no-chroot
fi

cupsd -f &
CUPSD=$!
trap 'kill -TERM "$CUPSD" 2>/dev/null; wait "$CUPSD"; exit 0' TERM INT
cups_up() { [ "$(lpstat -r 2>/dev/null)" = "scheduler is running" ]; }
for _ in $(seq 1 30); do cups_up && break; sleep 1; done
cups_up || { echo "cupsd did not come up" >&2; exit 1; }

# 3. Queues. A queue with a PPD (or driver URI) renders the job for its printer; one without is
# raw and passes the bytes through unchanged.
default=""
for id in "${AW_IDS[@]}"; do
  name="$(aw_q "$id" NAME)"
  host="$(aw_q "$id" HOST)"
  port="$(aw_q "$id" PORT)"
  ppd="$(aw_q "$id" PPD)"
  args=(-p "$name" -E -v "wake://$host:$port")
  if [ -n "$ppd" ]; then args+=(-m "$ppd"); fi
  args+=(-D "$(aw_q "$id" INFO)" -L "$(aw_q "$id" LOCATION)")
  read -r -a opts <<< "$(aw_q "$id" OPTIONS)"
  for kv in ${opts[@]+"${opts[@]}"}; do args+=(-o "$kv"); done
  args+=(-o printer-is-shared=true -o printer-error-policy=retry-job)
  lpadmin "${args[@]}"
  if [ -z "$default" ] || [ "$(aw_q "$id" DEFAULT)" = yes ]; then default="$name"; fi
  cupsenable "$name"
  cupsaccept "$name"
  kind=raw; if [ -n "$ppd" ]; then kind="$ppd"; fi
  echo "queue $name -> wake://$host:$port ready, $kind ($(lpstat -o "$name" | grep -c . || true) job(s) waiting)"
done
lpadmin -d "$default"

# A queue cupsd still knows from the volume but the config no longer lists goes away, with any
# jobs it held.
known=" "
for id in "${AW_IDS[@]}"; do known="$known$(aw_q "$id" NAME) "; done
while IFS= read -r q; do
  [ -n "$q" ] || continue
  case "$known" in *" $q "*) continue ;; esac
  lpadmin -x "$q"
  echo "queue $q removed (not in QUEUES)"
done < <(lpstat -e 2>/dev/null || true)

# 4. AirPrint records. iOS lists a printer only from an _ipp._tcp record with the _universal
# subtype and URF/pdl keys; the UUID ties the record to the queue's printer-uuid, so an iPhone
# that already knows the printer keeps it across a recreate.
airprint_record() {  # airprint_record <queue> <record name> <ty> <product> <note> <pdl> <URF> <key=value>...
  local q=$1 name=$2 ty=$3 product=$4 note=$5 pdl=$6 urf=$7 attrs uuid kv
  shift 7
  attrs=$(ipptool -tv "ipp://localhost/printers/$q" get-printer-attributes.test)
  uuid=$(printf '%s\n' "$attrs" | sed -n 's/^ *printer-uuid (uri) = urn:uuid://p')
  [[ "$uuid" =~ ^[0-9a-f-]{36}$ ]] || { echo "cupsd gave no printer-uuid for $q" >&2; exit 1; }
  {
    cat <<EOF
<?xml version="1.0" standalone='no'?>
<!DOCTYPE service-group SYSTEM "avahi-service.dtd">
<service-group>
  <name>$name</name>
  <service>
    <type>_ipp._tcp</type>
    <subtype>_universal._sub._ipp._tcp</subtype>
    <port>631</port>
    <txt-record>txtvers=1</txt-record>
    <txt-record>qtotal=1</txt-record>
    <txt-record>rp=printers/$q</txt-record>
    <txt-record>ty=$ty</txt-record>
    <txt-record>adminurl=https://$(hostname).local.:631/printers/$q</txt-record>
    <txt-record>note=$note</txt-record>
    <txt-record>priority=0</txt-record>
    <txt-record>product=$product</txt-record>
    <txt-record>pdl=$pdl</txt-record>
    <txt-record>UUID=$uuid</txt-record>
    <txt-record>TLS=1.2</txt-record>
    <txt-record>URF=$urf</txt-record>
EOF
    for kv in "$@"; do printf '    <txt-record>%s</txt-record>\n' "$kv"; done
    printf '  </service>\n</service-group>\n'
  } > "/etc/avahi/services/$q.service"
}
if [ "$AVAHI" = yes ]; then
  for id in "${AW_IDS[@]}"; do
    [ "$(aw_q "$id" AIRPRINT)" = yes ] || continue
    read -r -a txt <<< "$(aw_q "$id" AIRPRINT_TXT)"
    airprint_record "$(aw_q "$id" NAME)" "$(aw_q "$id" AIRPRINT_NAME)" "$(aw_q "$id" AIRPRINT_TY)" \
      "$(aw_q "$id" AIRPRINT_PRODUCT)" "$(aw_q "$id" LOCATION)" "$(aw_q "$id" AIRPRINT_PDL)" \
      "$(aw_q "$id" AIRPRINT_URF)" ${txt[@]+"${txt[@]}"}
  done
  avahi-daemon --reload
fi

wait "$CUPSD"
