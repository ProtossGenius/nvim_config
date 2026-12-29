#!/usr/bin/env bash
# Executable helper to benchmark JDTLS startup speed in any directory.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$SCRIPT_DIR/time_jdtls.py" "$@"
