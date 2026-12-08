#!/usr/bin/env bash
# Compatibility entry point: active Otter feature tests were retired.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec bash "${ROOT}/tests/legacy-otter-migration.sh"
