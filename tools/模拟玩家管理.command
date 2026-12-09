#!/bin/bash
set -euo pipefail

tool_dir="$(cd "$(dirname "$0")" && pwd)"
cd "$tool_dir/.."
exec python3 tools/mock_players.py interactive
