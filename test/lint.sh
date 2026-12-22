#!/usr/bin/env bash
# The static gate: shell syntax, shellcheck, ruff and py_compile, and compose config where
# docker exists. Needs shellcheck and ruff on PATH.
set -euo pipefail
cd "$(dirname "$0")/.."
sh_files=(airprint-wake-up.sh config.sh entrypoint.sh wake test/*.sh)
for f in "${sh_files[@]}"; do bash -n "$f"; done
shellcheck -x -s bash "${sh_files[@]}"
ruff check test/fake_lan.py
python3 -m py_compile test/fake_lan.py
if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
  HUBITAT_TOKEN=x AIRPRINT_WAKE_CONF=airprint-wake.conf.example docker compose -f compose.yaml config --quiet
  echo "compose config ok"
fi
echo "lint ok"
