# airprint-wake

A CUPS print server in a container that turns your printer on when a job arrives.

Many people put a printer on a smart plug and let a home automation rule switch it off when it
sits idle. That saves power, but the next job finds the printer off and fails, or someone walks over
and presses the button. airprint-wake sits in between. It accepts the job at once, switches the
plug on through the Hubitat Maker API, waits until the printer answers on its port, and then
sends the job. iPhones, iPads and Macs on the network find the queues you publish as AirPrint printers and
print without a driver.

## What you need

- A Linux host on the printers' network with Docker, the Compose plugin, bash, curl and
  python3. The container uses host networking, so port 631 must be free on the host.
- A printer that accepts jobs on a raw TCP port (JetDirect, usually 9100).
- A smart plug for each printer, paired with a Hubitat hub. Check that the printer starts by
  itself when the plug restores power; many printers need a setting for that.
- A Maker API instance on the hub that exposes the printer plugs and nothing else, plus its
  access token.
- Optional: ufw on the host, if you want the up script to open the ports for you.

## How the wake works

Each queue uses the `wake` CUPS backend with a device URI like `wake://printer.example.lan:9100`.
For every job the backend:

1. Tries to connect to the printer's port. If the printer answers, it prints right away and
   never calls the hub.
2. Asks the Maker API instance for its device list. It refuses to switch anything when the
   instance exposes a device that is not one of your printer plugs, or when the queue's own
   plug is missing. It checks the list on every wake, so it also catches devices someone added to
   the instance after setup.
3. Sends "on" to the queue's plug, then polls the printer's port until it answers or
   `WAKE_TIMEOUT` runs out. If the "on" request times out, the backend keeps polling, because
   the plug may still turn on.
4. Waits `WAKE_SETTLE` seconds so the printer finishes booting, then hands the job to the
   standard CUPS socket backend.

If the printer never answers, or the hub cannot be reached, the backend exits with "retry".
The job stays queued and CUPS tries it again every minute, up to ten times. The token never shows up in a
process list: curl reads the request URL from standard input.

Switching the plug off again is up to you. A hub rule that turns it off after some idle time
works well.

## Setup

1. Clone the repository on the host.
2. Copy the example config and fill in your hub, plug and printer details. Set
   `UFW_ALLOW_FROM` to your LAN subnet, or leave it empty to skip ufw:

   ```bash
   cp airprint-wake.conf.example airprint-wake.conf
   ```

   The config can live anywhere. Point `AIRPRINT_WAKE_CONF` at it, or pass its path to the up
   script. Keeping it outside the checkout keeps it out of git.
3. Provide the Maker API token. By default the up script reads it from the `HUBITAT_TOKEN`
   environment variable. Set `HUBITAT_TOKEN_ENV` in the config to read another variable, or
   `HUBITAT_TOKEN_FILE` to read it from a file. The token is never stored in the config.
4. Start it:

   ```bash
   HUBITAT_TOKEN=... ./airprint-wake-up.sh /path/to/airprint-wake.conf
   ```

The up script validates the config, checks that the Maker API instance exposes every queue's
plug and no other device, probes the printers (a printer that is off is fine), applies the
firewall rules you asked for, then builds the image and waits for the container to become
healthy. A failed config or Maker API check stops it before it touches the firewall or the
container. When it finishes it prints each queue's IPP URL. Phones and Macs find the AirPrint
queues by themselves; other computers can add a queue by that URL. Exit code 1 means a config or host check failed, 3 means the Maker
API check failed, and 2 means the container did not become healthy.

Run the same command again after you change the config or pull a new version.

## Configuration

The config is a plain `KEY=VALUE` file that Docker Compose also reads as an env file. Values
run to the end of the line and need no quotes. Free text may not contain `<`, `>`, `&`, `#` or
double quotes. Unknown keys are refused, so a typo fails loudly instead of being ignored.
`airprint-wake.conf.example` documents every key. The main ones:

| Key | Meaning |
| --- | --- |
| `HUBITAT_HOST` | The hub, as host or host:port. |
| `HUBITAT_APP_ID` | The Maker API instance the queues share. |
| `HUBITAT_PLUG_IDS` | Every device that instance may expose, comma separated. |
| `QUEUES` | The queue ids, space separated. The first queue is the default unless another sets `Q_<id>_DEFAULT=yes`. |
| `Q_<id>_NAME` | The CUPS queue name. |
| `Q_<id>_HOST`, `Q_<id>_PORT` | The printer's address and raw port (default 9100). |
| `Q_<id>_PLUG` | The device id of this printer's plug. |
| `Q_<id>_PPD` | The driver (an lpinfo `-m` name). Leave it empty for a raw queue. |
| `Q_<id>_OPTIONS` | Default job options, such as `PageSize=w288h432 Resolution=300dpi`. |
| `Q_<id>_WAKE_TIMEOUT`, `_POLL`, `_SETTLE` | Seconds to wait for boot, between probes, and after the first answer. |
| `Q_<id>_AIRPRINT` | `yes` to publish an AirPrint record. Defaults to yes when a PPD is set. |
| `AVAHI`, `AVAHI_IFACE` | Turn Bonjour on, and limit it to one interface. |
| `READY_PAPER_SIZES` | The sizes phones offer first. |
| `UFW_ALLOW_FROM` | A subnet to allow on 631/tcp and 5353/udp. Leave it empty to skip ufw. |
| `TZ` | The container's time zone. |

Several queues can share one printer and plug. The example sets up a label printer twice: once
with a driver for documents and once raw for programs that send printer language directly.

If the host already runs avahi-daemon, the up script warns you. With two Bonjour responders on one
host, the container may advertise its queues under a different host name, so stop one of them.

## Tests

The tests need no real hub or printer. `test/fake_lan.py` plays the Maker API and printers that
take a few seconds to boot after their plug switches on.

```bash
./test/lint.sh          # bash -n, shellcheck, ruff, compose config
bash test/up_check.sh   # the up script's checks, no docker needed
bash test/backend.sh    # the wake backend against the fake, no docker needed
bash test/e2e.sh        # the image end to end, needs Docker on Linux
```

`test/e2e.sh` builds the image and prints real jobs through cupsd: PostScript to the laser, ZPL
to the label printer, raw bytes unchanged. It also checks the AirPrint records and what happens
when the Maker API instance exposes the wrong devices. It uses ports 631, 18087, 19100 and
19101 on the host, so do not run it next to a live CUPS.

## License

MIT. See `LICENSE`.
