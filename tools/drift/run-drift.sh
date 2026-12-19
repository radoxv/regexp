#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
case "${1:-draft}" in
    draft) exec make drift-bridge ;;
    gate) exec make drift-gate ;;
    *) printf 'Usage: %s [draft|gate]\n' "$0" >&2; exit 2 ;;
esac
