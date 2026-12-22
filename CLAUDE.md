# airprint-wake

A CUPS print server in a container whose `wake` backend switches a printer's smart plug on through
the Hubitat Maker API before it sends the job. Bash, plus a small Python fake for the tests.

## Layout
- `wake`: the CUPS backend. `config.sh`: config parser and rules, shared by the up script and the
  entrypoint. `entrypoint.sh`: declares the queues and AirPrint records. `airprint-wake-up.sh`:
  checks and brings the stack up on a host.
- `airprint-wake.conf.example`: the only config in git. Real configs live outside the checkout.
- `test/`: `lint.sh`, `up_check.sh` and `backend.sh` run without docker; `e2e.sh` needs docker on
  Linux. `lib.sh` holds the shared setup, `fake_lan.py` plays the hub and the printers.

## Quality gate
`.github/workflows/ci.yml` runs on every push and pull request:
- `gate` (local runner pool when `ACTIONS_LOCAL_RUNNER` is set, else hosted): `test/lint.sh`,
  `test/up_check.sh`, `test/backend.sh`.
- `e2e` (always hosted, it needs docker and host networking): `test/e2e.sh`.

Local, before pushing:

```bash
./test/lint.sh && bash test/up_check.sh && bash test/backend.sh
```

Run `bash test/e2e.sh` too when the Dockerfile, entrypoint, cupsd.conf or backend changes (on
macOS: inside a colima VM, `colima ssh -- bash -c 'cd <repo> && bash test/e2e.sh'`).

## Conventions
- This repository is meant to be shareable: no real addresses, hostnames, device ids, names or
  secret names. Examples use `example.lan`, `192.0.2.x` and the ids in the example config.
- The Maker API token never goes into the config, git, an argv or a log. Tests assert it stays
  out of the process list and the up script's output.
- New config keys go into `AW_KEY_RE` and `aw_validate` in `config.sh`, the example config, the
  README table and a case in `test/up_check.sh`.
- Shell: `set -euo pipefail`, shellcheck clean, distinct exit codes (see the up script header and
  the backend's CUPS codes).
- README and other public text: no em or en dashes.

## Workflow
Branch, then PR to `main`. Never push to `main` directly, never force-push. Tickets live in Linear
(team WOR); PR bodies say `Closes WOR-<n>`. Never change the repository's visibility.
