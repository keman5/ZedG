#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")" && pwd)
cache="$root/.artifacts"
release=1.31.0
source_dir="$cache/upstream-$release"
source_archive="zedg-zh-cn-source-v$release.tar.gz"
source_checksum=29e3760a0cd6a3e7572182d7a467f806bbfa35f60b816b5928508048909b880a
toolchain=1.100.0
target=aarch64-apple-darwin
patch="$root/patches/project-search.patch"
mode=${1:-install}

case "$mode" in
  --prepare|--check|--test|install) ;;
  *) echo "用法: $0 [--prepare | --check | --test | install]" >&2; exit 2 ;;
esac
if [[ $(uname -s) != Darwin || $(uname -m) != arm64 ]]; then
  echo '此脚本用于 Apple Silicon macOS。' >&2
  exit 1
fi

mkdir -p "$cache"
if [[ ! -f "$cache/$source_archive" ]]; then
  gh release download "v$release" -R WenYin-Community/ZedG -p "$source_archive" --dir "$cache"
fi
(cd "$cache" && echo "$source_checksum  $source_archive" | shasum -a 256 -c)
if [[ ! -f "$source_dir/Cargo.lock" ]]; then
  mkdir -p "$source_dir"
  tar -xf "$cache/$source_archive" -C "$source_dir"
fi

if [[ $(rustc --version 2>/dev/null || true) != "rustc $toolchain "* ]]; then
  toolchain_bin="$cache/rustup/toolchains/$toolchain-$target/bin"
  if [[ ! -x "$toolchain_bin/cargo" ]]; then
    curl -fLsS --retry 3 "https://static.rust-lang.org/rustup/dist/$target/rustup-init" -o "$cache/rustup-init"
    chmod +x "$cache/rustup-init"
    RUSTUP_HOME="$cache/rustup" CARGO_HOME="$cache/rustup-cargo" RUSTUP_INIT_SKIP_PATH_CHECK=yes \
      "$cache/rustup-init" --no-modify-path --profile minimal --default-toolchain "$toolchain" -y
  fi
  toolchain_lib="$toolchain_bin/../lib"
  if [[ -f "$toolchain_lib/libLLVM.dylib" && ! -e "$toolchain_lib/rustlib/$target/lib/libLLVM.dylib" ]]; then
    ln -s ../../../libLLVM.dylib "$toolchain_lib/rustlib/$target/lib/libLLVM.dylib"
  fi
  export PATH="$toolchain_bin:$PATH"
fi

if [[ "$mode" != --prepare ]] && ! command -v cmake >/dev/null; then
  cmake_version=4.1.3
  cmake_archive="cmake-$cmake_version-macos-universal.tar.gz"
  cmake_checksum=c49928ef376f563214902d0a9b5de619febc7d3cef9a42b8ce8e208911d3e50b
  cmake_bin="$cache/cmake-$cmake_version-macos-universal/CMake.app/Contents/bin"
  if [[ ! -x "$cmake_bin/cmake" ]]; then
    if [[ ! -f "$cache/$cmake_archive" ]]; then
      gh release download "v$cmake_version" -R Kitware/CMake -p "$cmake_archive" --dir "$cache"
    fi
    (cd "$cache" && echo "$cmake_checksum  $cmake_archive" | shasum -a 256 -c)
    tar -xf "$cache/$cmake_archive" -C "$cache"
  fi
  export PATH="$cmake_bin:$PATH"
fi

cd "$source_dir"
if [[ "$mode" == --prepare ]]; then
  CARGO_NET_GIT_FETCH_WITH_CLI=true cargo fetch --locked --target "$target"
  exit
fi

export GIT_CEILING_DIRECTORIES="$cache"
if git apply --reverse --check "$patch" 2>/dev/null; then
  :
elif git apply --check "$patch"; then
  git apply "$patch"
else
  echo "无法应用项目搜索补丁。请清理 .artifacts/upstream-$release 后重试。" >&2
  exit 1
fi

if command -v go >/dev/null; then
  go clean -cache
fi

export CARGO_NET_GIT_FETCH_WITH_CLI=true
export CARGO_PROFILE_RELEASE_FAST_DEBUG=0
export CARGO_PROFILE_DEV_DEBUG=0
export CARGO_PROFILE_TEST_DEBUG=0
export ZED_RELEASE_CHANNEL
ZED_RELEASE_CHANNEL=$(<crates/zed/RELEASE_CHANNEL)
export RELEASE_CHANNEL="$ZED_RELEASE_CHANNEL"
jobs=${ZEDG_BUILD_JOBS:-4}
if [[ "$mode" == --check ]]; then
  cargo check --locked --jobs "$jobs" --target "$target" -p zed
  exit
fi
test_search() {
  cargo test --profile release-fast --locked --jobs "$jobs" --target "$target" -p search --lib search_panel
}
if [[ "$mode" == --test ]]; then
  test_search
  exit
fi

if ! xcrun --sdk macosx metal --version >/dev/null 2>&1; then
  xcodebuild -downloadComponent MetalToolchain
fi

destination=/Applications/ZedG.app
plist_buddy=/usr/libexec/PlistBuddy
previous_build=$($plist_buddy -c 'Print :CFBundleVersion' "$destination/Contents/Info.plist" 2>/dev/null || true)
if [[ ! "$previous_build" =~ ^[1-9][0-9]*$ ]]; then previous_build=0; fi
export GITHUB_RUN_NUMBER=$((previous_build + 1))
export ZED_COMMIT_SHA
ZED_COMMIT_SHA=$(git -C "$root" rev-parse HEAD)

cargo build --profile release-fast --locked --jobs "$jobs" --target "$target" -p zed -p cli
if [[ ${ZEDG_VERIFY_SEARCH:-0} == 1 ]]; then
  test_search
fi

staging=$(mktemp -d /Applications/.zedg-build.XXXXXX)
cleanup_install() {
  if [[ ! -e "$destination" && -e "$staging/previous.app" ]]; then
    mv "$staging/previous.app" "$destination" || return
  fi
  rm -rf "$staging"
}
trap cleanup_install EXIT
app="$staging/ZedG.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
for executable in zed cli; do
  install -m 755 "target/$target/release-fast/$executable" "$app/Contents/MacOS/$executable"
  strip -x "$app/Contents/MacOS/$executable"
done
if [[ -f "$destination/Contents/Resources/AppIcon.icns" ]]; then
  cp "$destination/Contents/Resources/AppIcon.icns" "$app/Contents/Resources/"
else
  mkdir "$staging/AppIcon.iconset"
  for size in 16 32 128 256 512; do
    sips -z "$size" "$size" crates/zed/resources/app-icon@2x.png --out "$staging/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" crates/zed/resources/app-icon@2x.png --out "$staging/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "$staging/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
fi
cp crates/zed/resources/Document.icns "$app/Contents/Resources/"
info="$app/Contents/Info.plist"
$plist_buddy -c 'Add :CFBundleExecutable string zed' \
  -c 'Add :CFBundleIdentifier string dev.zed.ZedG' -c 'Add :CFBundleName string ZedG' \
  -c 'Add :CFBundleIconFile string AppIcon' -c 'Add :CFBundlePackageType string APPL' \
  -c "Add :CFBundleShortVersionString string $release" \
  -c "Add :CFBundleVersion string $GITHUB_RUN_NUMBER" "$info"
python3 - "$info" crates/zed/resources/info/*.plist <<'PYPLIST'
import plistlib
import sys
from pathlib import Path

info = Path(sys.argv[1])
metadata = plistlib.loads(info.read_bytes())
for fragment in map(Path, sys.argv[2:]):
    metadata.update(plistlib.loads(b"<plist><dict>" + fragment.read_bytes() + b"</dict></plist>"))
metadata.setdefault("CFBundleURLTypes", [{"CFBundleURLSchemes": ["zed"]}])
info.write_bytes(plistlib.dumps(metadata))
PYPLIST
plutil -lint "$info"
codesign --force --sign - "$app/Contents/MacOS/cli"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

if [[ -e "$destination" ]]; then
  mv "$destination" "$staging/previous.app"
fi
mv "$app" "$destination"
rm -rf "$cache"
echo "已安装 $destination ($release, build $GITHUB_RUN_NUMBER)"
