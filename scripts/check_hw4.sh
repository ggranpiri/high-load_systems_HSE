#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
command -v helm >/dev/null
python3 -m venv .venv
.venv/bin/python -m pip install -r scripts/requirements.txt
.venv/bin/python scripts/tools_hw4.py
.venv/bin/python scripts/provider_mirror.py
export TOFU="$PWD/build/hw4/bin/tofu"
export KUBECONFORM="$PWD/build/hw4/bin/kubeconform"
export PROMTOOL="$PWD/build/hw4/bin/promtool"
export TF_CLI_CONFIG_FILE="$PWD/build/hw3/tofu.tfrc"
export CHART_CACHE="$PWD/build/hw4/charts"
export VALIDATION_BUILD_DIR="$PWD/build/hw4/platform"
.venv/bin/python scripts/validate_operations.py
