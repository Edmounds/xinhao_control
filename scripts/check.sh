#!/usr/bin/env bash
# Offline only. Never open a USB device or start a GUI.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build.sh
python3 -B src/tests/test_engine.py
python3 -B src/stm32h7_self_controller/tests/test_protocol.py
python3 -B -m unittest discover -s scripts -p 'test_*.py'
python3 -B -m unittest discover -s skills/rigol-ds1104z/scripts -p 'test_*.py'
./scripts/gui.sh test
