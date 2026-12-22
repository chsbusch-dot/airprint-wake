#!/bin/bash
# Bring up (or rebuild) airprint-wake on this host.
#
#   ./airprint-wake-up.sh [<config file>]
#
# The config file defaults to $AIRPRINT_WAKE_CONF, else ./airprint-wake.conf next to this
# script. It may live anywhere (outside the checkout keeps it out of git). The Maker API token
# comes from the environment variable the config names in HUBITAT_TOKEN_ENV (default
# HUBITAT_TOKEN), or from the file in HUBITAT_TOKEN_FILE; it is never read from the config.
#
# Steps: check the config (the same rules the container applies), prove the Maker API instance
# exposes exactly the printer plugs and every queue's own plug, probe the printers, open
# 631/tcp and 5353/udp in ufw from UFW_ALLOW_FROM (when set), build, recreate, and wait for the
# container to be healthy.
#
# Exit codes: 1 a precondition failed (nothing changed), 2 the container is not healthy,
# 3 the Maker API proof failed (nothing changed).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here"
# shellcheck source=config.sh
. "$here/config.sh"

conf_file="${1:-${AIRPRINT_WAKE_CONF:-$here/airprint-wake.conf}}"
case "$conf_file" in /*) ;; *) conf_file="$PWD/$conf_file" ;; esac
aw_load_conf "$conf_file"
aw_validate

aw_shape UFW_ALLOW_FROM "${UFW_ALLOW_FROM:-}" '^([0-9a-fA-F.:]+(/[0-9]+)?)?$' "is not an address or CIDR"
aw_shape TZ "${TZ:-}" '^[A-Za-z0-9_+/-]*$' "is not a time zone name"
tok_env="${HUBITAT_TOKEN_ENV:-HUBITAT_TOKEN}"
aw_shape HUBITAT_TOKEN_ENV "$tok_env" '^[A-Za-z_][A-Za-z0-9_]*$' "is not a variable name"
if [ -n "${HUBITAT_TOKEN_FILE:-}" ]; then
  [ -r "$HUBITAT_TOKEN_FILE" ] || aw_die "cannot read HUBITAT_TOKEN_FILE $HUBITAT_TOKEN_FILE"
  IFS= read -r token < "$HUBITAT_TOKEN_FILE" || true
else
  token="${!tok_env:-}"
fi
aw_token_ok "$token" || aw_die "no Maker API token: set $tok_env (or HUBITAT_TOKEN_FILE in the config)"

if [ -n "${AVAHI_IFACE:-}" ] && [ ! -e "/sys/class/net/$AVAHI_IFACE" ]; then
  aw_die "AVAHI_IFACE=$AVAHI_IFACE is not an interface on this host"
fi
if [ "$AVAHI" = yes ] && systemctl is-active --quiet avahi-daemon 2>/dev/null; then
  echo "WARNING: the host runs its own avahi-daemon; the container's will publish under a renamed host" >&2
fi

# What docker compose interpolates: the token, the config path, the volume names.
HUBITAT_TOKEN="$token"
AIRPRINT_WAKE_CONF="$conf_file"
export HUBITAT_TOKEN AIRPRINT_WAKE_CONF
if [ -n "${AIRPRINT_WAKE_ETC_VOLUME:-}" ]; then export AIRPRINT_WAKE_ETC_VOLUME; fi
if [ -n "${AIRPRINT_WAKE_SPOOL_VOLUME:-}" ]; then export AIRPRINT_WAKE_SPOOL_VOLUME; fi
container="${AIRPRINT_WAKE_CONTAINER:-airprint-wake}"
docker compose config --quiet

# The proof: the instance exposes only HUBITAT_PLUG_IDS, and every queue's plug is among them.
required=""
for id in "${AW_IDS[@]}"; do
  p="$(aw_q "$id" PLUG)"
  case ",$required," in *",$p,"*) ;; *) required="${required:+$required,}$p" ;; esac
done
devices="$(printf 'url = "http://%s/apps/api/%s/devices?access_token=%s"\n' \
  "$HUBITAT_HOST" "$HUBITAT_APP_ID" "$token" | curl -fsS --max-time 10 -K -)" || {
  echo "Maker API $HUBITAT_HOST app $HUBITAT_APP_ID did not answer (wrong app id or token?)" >&2; exit 3; }
printf '%s' "$devices" | python3 -c '
import json, sys
app, allowed, required = sys.argv[1], sys.argv[2].split(","), sys.argv[3].split(",")
try:
    devs = {str(d["id"]): d.get("label") or d.get("name") or "" for d in json.load(sys.stdin)}
except (ValueError, TypeError, KeyError, AttributeError):
    sys.exit("Maker API app %s returned no device list" % app)
for i, label in devs.items():
    print("Maker API app %s exposes device %s: %s" % (app, i, label))
extra = [i for i in devs if i not in allowed]
missing = [i for i in required if i not in devs]
if extra:
    sys.exit("Maker API app %s exposes %s, not a printer plug (HUBITAT_PLUG_IDS=%s); remove it in the Hubitat UI"
             % (app, ",".join(extra), ",".join(allowed)))
if missing:
    sys.exit("Maker API app %s does not expose %s, the plug of a configured queue (README setup)"
             % (app, ",".join(missing)))
' "$HUBITAT_APP_ID" "$HUBITAT_PLUG_IDS" "$required" || exit 3

probed=" "
for id in "${AW_IDS[@]}"; do
  hp="$(aw_q "$id" HOST):$(aw_q "$id" PORT)"
  case "$probed" in *" $hp "*) continue ;; esac
  probed="$probed$hp "
  if timeout 3 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "${hp%:*}" "${hp##*:}" 2>/dev/null; then
    echo "printer $hp answers now"
  else
    echo "printer $hp does not answer now (fine if it is off)"
  fi
done

if [ -n "${UFW_ALLOW_FROM:-}" ]; then
  sudo ufw allow from "$UFW_ALLOW_FROM" to any port 631 proto tcp comment 'airprint-wake IPP (CUPS)' >/dev/null
  sudo ufw allow from "$UFW_ALLOW_FROM" to any port 5353 proto udp comment 'airprint-wake Bonjour (avahi)' >/dev/null
fi

docker compose build --pull
docker compose up -d --force-recreate

health() { docker inspect -f '{{.State.Health.Status}}' "$container" 2>/dev/null || true; }
for _ in $(seq 1 30); do
  [ "$(health)" = healthy ] && break
  sleep 2
done
[ "$(health)" = healthy ] || {
  docker logs --tail 30 "$container" >&2; echo "$container is not healthy after 60 s" >&2; exit 2; }

docker logs "$container" 2>&1 | grep '^queue ' | tail -"${#AW_IDS[@]}"
docker exec "$container" lpstat -p -o
for id in "${AW_IDS[@]}"; do
  ap=""; if [ "$(aw_q "$id" AIRPRINT)" = yes ] && [ "$AVAHI" = yes ]; then ap=", on AirPrint"; fi
  echo "queue $(aw_q "$id" NAME) is up$ap: ipp://$(hostname -f 2>/dev/null || hostname):631/printers/$(aw_q "$id" NAME)"
done
