# airprint-wake: CUPS queues that accept a job at once, switch the printer's smart plug on
# through the Hubitat Maker API, and print when the printer is up. See README.md.
# Base pinned by digest (debian:trixie-slim).
FROM debian:trixie-slim@sha256:62bd423aeee912639ca8ee681c2b762cb3e25137e0a92b20be455898a9f034ad

# Extra driver packages, for PPDs that CUPS and cups-filters do not ship. The default brings HP's
# PostScript PPDs (postscript-hp:0/ppd/hplip/HP/...); set to "" to leave it out.
ARG DRIVER_PACKAGES="printer-driver-postscript-hp"

# cups: scheduler + filters (PDF in, PostScript or raster out); avahi + dbus: the AirPrint
# records; curl + jq: the wake backend.
# hadolint ignore=DL3008
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      cups cups-filters avahi-daemon dbus curl jq ca-certificates ${DRIVER_PACKAGES} \
 && rm -rf /var/lib/apt/lists/*

COPY cupsd.conf config.sh /usr/share/airprint-wake/
COPY --chmod=0755 wake /usr/lib/cups/backend/wake
COPY --chmod=0755 entrypoint.sh /usr/local/bin/airprint-wake-entrypoint

EXPOSE 631
ENTRYPOINT ["/usr/local/bin/airprint-wake-entrypoint"]
