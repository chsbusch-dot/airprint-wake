# shellcheck shell=bash
# Shared config rules for airprint-wake, sourced by entrypoint.sh (inside the container, where
# docker compose has put airprint-wake.conf into the environment) and by airprint-wake-up.sh (on
# the host, which reads the file with aw_load_conf). One set of rules, so a config the host
# accepts is a config the container accepts.
#
# Every value is checked by shape: the wake backend sources the per-queue env files that the
# entrypoint writes, and the AirPrint records are XML, so no quote, space, '<' or '&' may get in
# where it does not belong.

aw_die() { echo "airprint-wake: $*" >&2; exit 1; }

# The keys a config file may set. Anything else (PATH, LD_PRELOAD, a typo) is refused, because
# docker compose would put it into the container's environment unchecked.
AW_KEY_RE='^(QUEUES|HUBITAT_(HOST|APP_ID|PLUG_IDS|TOKEN_ENV|TOKEN_FILE)|AVAHI|AVAHI_IFACE|READY_PAPER_SIZES|TZ|UFW_ALLOW_FROM|AIRPRINT_WAKE_(ETC|SPOOL)_VOLUME|Q_[A-Z][A-Z0-9]*_(NAME|HOST|PORT|PLUG|PPD|INFO|LOCATION|OPTIONS|DEFAULT|WAKE_TIMEOUT|WAKE_POLL|WAKE_SETTLE|AIRPRINT|AIRPRINT_NAME|AIRPRINT_TY|AIRPRINT_PRODUCT|AIRPRINT_PDL|AIRPRINT_URF|AIRPRINT_TXT))$'

# aw_load_conf <file>: read a docker compose env_file into shell variables, without running it.
# Same reading as compose: KEY=VALUE per line, the value is the rest of the line, a value in
# matching quotes loses them, blank lines and lines starting with # are skipped. A later line
# wins over an earlier one.
aw_load_conf() {
  local file=$1 line key val n=0
  [ -r "$file" ] || aw_die "cannot read config file $file"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    [[ "$line" == *=* ]] || aw_die "$file line $n is not KEY=VALUE"
    key="${line%%=*}"
    val="${line#*=}"
    [[ "$key" =~ $AW_KEY_RE ]] || aw_die "$file line $n: unknown key '$key'"
    if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then val="${BASH_REMATCH[1]}"; fi
    printf -v "$key" '%s' "$val"
  done < "$file"
}

aw_shape() {  # aw_shape <name> <value> <regex> <complaint>
  [[ "$2" =~ $3 ]] || aw_die "$1 $4, got '$2'"
}

# aw_q <queue id> <key>: print Q_<id>_<key>, empty when unset.
aw_q() { local v="Q_$1_$2"; printf '%s' "${!v:-}"; }

# No '#' either: docker compose reads ' #' in an unquoted value as the start of a comment.
AW_TEXT_RE='^[^<>&"#[:cntrl:]]*$'
AW_DEFAULT_PDL=application/pdf,application/postscript,image/jpeg,image/png,image/pwg-raster,image/urf
AW_DEFAULT_URF=V1.4,CP1,W8,PQ4,RS300,FN3

aw_in_plugs() { [[ ",$HUBITAT_PLUG_IDS," == *",$1,"* ]]; }

# aw_validate: check the whole config and fill in the defaults. Sets AW_IDS (the queue ids in
# order) and, per queue, Q_<id>_NAME, Q_<id>_PORT, Q_<id>_INFO, Q_<id>_AIRPRINT and the
# AIRPRINT_* defaults, so callers read one finished set of values.
aw_validate() {
  local id name names="" v kv words
  [ -n "${HUBITAT_HOST:-}" ] || aw_die "HUBITAT_HOST is empty (the hub's address, host or host:port)"
  aw_shape HUBITAT_HOST "$HUBITAT_HOST" '^[A-Za-z0-9.:-]+$' "has odd characters"
  aw_shape HUBITAT_APP_ID "${HUBITAT_APP_ID:-}" '^[0-9]+$' "is not a number (the Maker API app id)"
  aw_shape HUBITAT_PLUG_IDS "${HUBITAT_PLUG_IDS:-}" '^[0-9]+(,[0-9]+)*$' \
    "is not a comma-separated list of device ids"
  AVAHI="${AVAHI:-yes}"
  aw_shape AVAHI "$AVAHI" '^(yes|no)$' "is not yes or no"
  aw_shape AVAHI_IFACE "${AVAHI_IFACE:-}" '^[A-Za-z0-9._-]*$' "is not an interface name"
  aw_shape READY_PAPER_SIZES "${READY_PAPER_SIZES:-}" '^([A-Za-z0-9_.]+(,[A-Za-z0-9_.]+)*)?$' \
    "is not a comma-separated list of PPD size names"
  [ -n "${QUEUES:-}" ] || aw_die "QUEUES is empty (list the queue ids, space-separated)"
  read -r -a words <<< "$QUEUES"
  AW_IDS=()
  for id in "${words[@]}"; do
    aw_shape "a queue id in QUEUES" "$id" '^[A-Z][A-Z0-9]*$' \
      "must be capital letters and digits, starting with a letter"
    case " ${AW_IDS[*]} " in *" $id "*) aw_die "queue id $id is listed twice in QUEUES" ;; esac
    AW_IDS+=("$id")
  done

  for id in "${AW_IDS[@]}"; do
    name="$(aw_q "$id" NAME)"; name="${name:-$id}"
    aw_shape "Q_${id}_NAME" "$name" '^[A-Za-z0-9_-]+$' "has odd characters"
    case " $names " in *" $name "*) aw_die "two queues are named $name" ;; esac
    names="$names $name"
    printf -v "Q_${id}_NAME" '%s' "$name"

    v="$(aw_q "$id" HOST)"
    [ -n "$v" ] || aw_die "Q_${id}_HOST is empty (the printer's address)"
    aw_shape "Q_${id}_HOST" "$v" '^[A-Za-z0-9.-]+$' "has odd characters"
    v="$(aw_q "$id" PORT)"; v="${v:-9100}"
    aw_shape "Q_${id}_PORT" "$v" '^[0-9]+$' "is not a number"
    printf -v "Q_${id}_PORT" '%s' "$v"
    v="$(aw_q "$id" PLUG)"
    aw_shape "Q_${id}_PLUG" "$v" '^[0-9]+$' "is not a device id"
    aw_in_plugs "$v" || aw_die "Q_${id}_PLUG ($v) is not in HUBITAT_PLUG_IDS"
    aw_shape "Q_${id}_DEFAULT" "$(aw_q "$id" DEFAULT)" '^(yes|no)?$' "is not yes or no"
    aw_shape "Q_${id}_PPD" "$(aw_q "$id" PPD)" '^[A-Za-z0-9._:/+-]*$' "is not a PPD or driver name"
    for v in WAKE_TIMEOUT WAKE_POLL WAKE_SETTLE; do
      aw_shape "Q_${id}_$v" "$(aw_q "$id" "$v")" '^[0-9]*$' "is not a number of seconds"
    done
    v="$(aw_q "$id" INFO)"; v="${v:-$name}"
    aw_shape "Q_${id}_INFO" "$v" "$AW_TEXT_RE" "may not hold <, >, &, # or quotes"
    printf -v "Q_${id}_INFO" '%s' "$v"
    aw_shape "Q_${id}_LOCATION" "$(aw_q "$id" LOCATION)" "$AW_TEXT_RE" "may not hold <, >, &, # or quotes"
    read -r -a words <<< "$(aw_q "$id" OPTIONS)"
    for kv in ${words[@]+"${words[@]}"}; do
      aw_shape "a word in Q_${id}_OPTIONS" "$kv" '^[A-Za-z0-9_-]+=[A-Za-z0-9._-]+$' "is not option=value"
    done

    # AirPrint: on by default for a queue with a driver, off for a raw one (an iPhone sends PDF
    # or an image, which a raw queue passes to the printer unchanged).
    v="$(aw_q "$id" AIRPRINT)"
    if [ -z "$v" ]; then if [ -n "$(aw_q "$id" PPD)" ]; then v=yes; else v=no; fi; fi
    aw_shape "Q_${id}_AIRPRINT" "$v" '^(yes|no)$' "is not yes or no"
    printf -v "Q_${id}_AIRPRINT" '%s' "$v"
    [ "$v" = yes ] || continue
    v="$(aw_q "$id" AIRPRINT_NAME)"; v="${v:-$(aw_q "$id" INFO)}"
    aw_shape "Q_${id}_AIRPRINT_NAME" "$v" "$AW_TEXT_RE" "may not hold <, >, &, # or quotes"
    printf -v "Q_${id}_AIRPRINT_NAME" '%s' "$v"
    v="$(aw_q "$id" AIRPRINT_TY)"; v="${v:-$(aw_q "$id" AIRPRINT_NAME)}"
    aw_shape "Q_${id}_AIRPRINT_TY" "$v" "$AW_TEXT_RE" "may not hold <, >, &, # or quotes"
    printf -v "Q_${id}_AIRPRINT_TY" '%s' "$v"
    v="$(aw_q "$id" AIRPRINT_PRODUCT)"; v="${v:-($(aw_q "$id" AIRPRINT_TY))}"
    aw_shape "Q_${id}_AIRPRINT_PRODUCT" "$v" "$AW_TEXT_RE" "may not hold <, >, &, # or quotes"
    printf -v "Q_${id}_AIRPRINT_PRODUCT" '%s' "$v"
    v="$(aw_q "$id" AIRPRINT_PDL)"; v="${v:-$AW_DEFAULT_PDL}"
    aw_shape "Q_${id}_AIRPRINT_PDL" "$v" '^[a-z0-9/.+-]+(,[a-z0-9/.+-]+)*$' "is not a list of MIME types"
    printf -v "Q_${id}_AIRPRINT_PDL" '%s' "$v"
    v="$(aw_q "$id" AIRPRINT_URF)"; v="${v:-$AW_DEFAULT_URF}"
    aw_shape "Q_${id}_AIRPRINT_URF" "$v" '^[A-Za-z0-9.]+(,[A-Za-z0-9.]+)*$' "is not a URF list"
    printf -v "Q_${id}_AIRPRINT_URF" '%s' "$v"
    read -r -a words <<< "$(aw_q "$id" AIRPRINT_TXT)"
    for kv in ${words[@]+"${words[@]}"}; do
      aw_shape "a word in Q_${id}_AIRPRINT_TXT" "$kv" '^[A-Za-z0-9_-]+=[A-Za-z0-9._,-]+$' "is not key=value"
    done
  done
}

# aw_token_ok <token>: the shape of a Hubitat Maker API access token.
aw_token_ok() { [[ "$1" =~ ^[A-Za-z0-9-]{16,64}$ ]]; }
