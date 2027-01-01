#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# -le 1 ]] || { echo "仅接受一个打包模式" >&2; exit 1; }
target="${1-release}"
case "$target" in
  debug) mode=debug ;;
  release|candidate|developer) mode=release ;;
  *) echo "构建配置只能是 debug、candidate、developer 或 release" >&2; exit 1;;
esac
distribution=(python3 -I -B Scripts/distribution.py)
target="$("${distribution[@]}" preflight "$target")"
settings=Config/Info.plist
name="$(plutil -extract CFBundleName raw "$settings")"
exe="$(plutil -extract CFBundleExecutable raw "$settings")"
helper="$(plutil -extract PaperIsleMCPExecutable raw "$settings")"
[[ "$helper" =~ ^[A-Za-z0-9_-]+$ ]] || exit 1
build=(python3 -I -B Scripts/swiftpm.py build -c "$mode")
if [[ "$mode" == release ]]; then
  # SwiftPM otherwise emits source and object paths even with optimization.
  build+=(-debug-info-format none)
fi
"${build[@]}"
bin="$("${build[@]}" --show-bin-path)"
stage="$(mktemp -d .build/package.XXXXXXXX)"
cleanup_package_stage() {
  if [[ -d "$stage/previous.app" && -d "$bundle" ]]; then
    if [[ ! -e "$destination" && ! -L "$destination" ]]; then
      mv "$stage/previous.app" "$destination" || return
    else
      echo "调试目标有并发变化，旧版保留在 $stage" >&2
      return
    fi
  fi
  rm -rf "$stage"
}
trap cleanup_package_stage EXIT
bundle="$stage/$name.app"
install -d "$bundle/Contents/MacOS" "$bundle/Contents/Helpers" "$bundle/Contents/Resources" "$stage/App.iconset"
install -m 755 "$bin/$exe" "$bundle/Contents/MacOS/"
install -m 755 "$bin/$helper" "$bundle/Contents/Helpers/"
if [[ "$mode" == release ]]; then
  # Strip only debug records from the staged copies. Signing must come last.
  xcrun strip -S "$bundle/Contents/MacOS/$exe" "$bundle/Contents/Helpers/$helper"
fi
install -m 644 "$settings" "$bundle/Contents/Info.plist"
for action in PaperIsleOmniTimer PaperIsleOmniCompanion; do
  plugin="$(plutil -extract "$action.file" raw "$settings")"
  [[ "$plugin" != */* && "$plugin" == *.omnifocusjs && ! -L "Resources/$plugin" && -f "Resources/$plugin" ]] || exit 1
  install -m 644 "Resources/$plugin" "$bundle/Contents/Resources/"
done
"$bin/ExampleBuilder" "Examples/DemoLibrary.json" "$bundle/Contents/Resources/ExampleLibrary"
swift Scripts/Icon.swift "$stage/App.iconset"
iconutil --convert icns "$stage/App.iconset" --output "$bundle/Contents/Resources/$exe.icns"
"${distribution[@]}" sign "$target" "$stage"
if [[ "$mode" == release ]]; then
  # Check final bytes, including generated demo files, before changing dist.
  python3 -I -B - "$bundle" "$PWD" "$bin" <<'PY'
from pathlib import Path
import sys
import unicodedata

bundle = Path(sys.argv[1])
roots = (Path.home(), Path.cwd(), Path(sys.argv[2]), Path(sys.argv[3]))
markers = {"/Users/", "/var/folders/", "/private/tmp/", ".build/"}
markers.update(str(root) for root in roots if root.is_absolute() and root.parent != root)
patterns = {unicodedata.normalize(form, marker).encode(encoding)
            for marker in markers for form in ("NFC", "NFD")
            for encoding in ("utf-8", "utf-16-le", "utf-16-be")}
checked = 0
for path in bundle.rglob("*"):
    if path.is_symlink():
        raise SystemExit("发布包内存在未检查的符号链接，已停止生成镜像。")
    if path.is_file():
        data = path.read_bytes()
        if any(pattern in data for pattern in patterns):
            raise SystemExit(f"发布包中发现本机路径，已停止生成镜像。请检查 {path.relative_to(bundle)}")
        checked += 1
print(f"发布包本机路径检查通过，共 {checked} 个文件。")
PY
  mkdir "$stage/volume"
  ditto "$bundle" "$stage/volume/$name.app"
  ln -s /Applications "$stage/volume/Applications"
  hdiutil create -quiet -srcfolder "$stage/volume" -volname "$name" -format UDZO "$stage/image.dmg"
  "${distribution[@]}" package "$target" "$stage"
  exit 0
else
  destination=".build/$name-debug.app"
fi
if [[ -e "$destination" || -L "$destination" ]]; then
  [[ ! -L "$destination" && -f "$destination/Contents/Info.plist" && "$(plutil -extract CFBundleIdentifier raw "$destination/Contents/Info.plist")" == "$(plutil -extract CFBundleIdentifier raw "$settings")" ]] || exit 1
  mv "$destination" "$stage/previous.app"
fi
mv "$bundle" "$destination"
echo "已构建 $destination"
