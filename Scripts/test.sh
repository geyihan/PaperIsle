#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
developer="$(xcode-select -p)"
frameworks="$developer/Library/Developer/Frameworks"
macro="$developer/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
runner=(python3 -I -B Scripts/test_timeout.py swift test)
if [[ -f "$macro" && -d "$frameworks/Testing.framework" ]]; then
  # Command Line Tools keep the Testing macros and framework outside Xcode's lookup paths.
  exec "${runner[@]}" --build-system native --scratch-path .build/test \
    -Xswiftc -load-plugin-library -Xswiftc "$macro" -Xswiftc -F -Xswiftc "$frameworks" \
    -Xlinker -F"$frameworks" -Xlinker -rpath -Xlinker "$frameworks" \
    -Xlinker -rpath -Xlinker "$developer/Library/Developer/usr/lib" "$@"
else
  exec "${runner[@]}" "$@"
fi
