#!/usr/bin/env bash

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

bash -n config/raycast/teams-video-call.sh
PYTHONDONTWRITEBYTECODE=1 python3.13 tests/test_local_tools.py
