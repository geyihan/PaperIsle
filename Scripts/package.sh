#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# -le 1 ]] || { echo "仅接受一个打包模式" >&2; exit 1; }
target="${1-release}"
case "$target" in
  debug) mode=debug ;;
  release|candidate|rehearsal|developer) mode=release ;;
  *) echo "构建配置只能是 debug、candidate、rehearsal、developer 或 release" >&2; exit 1;;
esac
distribution=(python3 -I -B Scripts/distribution.py)
target="$("${distribution[@]}" preflight "$target")"
build=(python3 -I -B Scripts/swiftpm.py build -c "$mode")
if [[ "$mode" == release ]]; then
  # SwiftPM otherwise emits source and object paths even with optimization.
  build+=(-debug-info-format none)
fi
"${build[@]}"
bin="$("${build[@]}" --show-bin-path)"
exec python3 -I -B Scripts/run_scope.py package "$target" "$bin"
