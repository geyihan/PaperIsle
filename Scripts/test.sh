#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 -I -B Scripts/test_timeout.py python3 -I -B Scripts/swiftpm.py test "$@"
