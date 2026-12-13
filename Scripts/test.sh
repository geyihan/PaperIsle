#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
developer="$(xcode-select -p)"
frameworks="$developer/Library/Developer/Frameworks"
macro="$developer/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
if [[ -f "$macro" && -d "$frameworks/Testing.framework" ]]; then
  # Command Line Tools keep the Testing macros and framework outside Xcode's lookup paths.
  exec swift test --build-system native --scratch-path .build/test \
    -Xswiftc -load-plugin-library -Xswiftc "$macro" -Xswiftc -F -Xswiftc "$frameworks" \
    -Xlinker -F"$frameworks" -Xlinker -rpath -Xlinker "$frameworks" \
    -Xlinker -rpath -Xlinker "$developer/Library/Developer/usr/lib" "$@"
else
  exec swift test "$@"
fi
