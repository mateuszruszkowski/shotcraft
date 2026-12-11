#!/usr/bin/env bash
set -euo pipefail

# Build ShotCraft locally and optionally install into /Applications/ShotCraft.app.
# Uses Local.xcconfig (gitignored) when present for persistent Apple Development signing.
#
# Usage:
#   scripts/build-local.sh [--release] [--install] [--launch]

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root"

configuration="Debug"
install_app=0
launch_app=0

for arg in "$@"; do
  case "$arg" in
    --release) configuration="Release" ;;
    --debug) configuration="Debug" ;;
    --install) install_app=1 ;;
    --launch) install_app=1; launch_app=1 ;;
    -h|--help)
      sed -n '3,10p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

derived_data="$repo_root/.build-local/DerivedData"
build_args=(
  -project "$repo_root/macshot.xcodeproj"
  -scheme macshot
  -configuration "$configuration"
  -destination 'platform=macOS'
  -derivedDataPath "$derived_data"
)

if [[ -f "$repo_root/Local.xcconfig" ]]; then
  build_args+=(-xcconfig "$repo_root/Local.xcconfig")
else
  echo "Note: Local.xcconfig not found; building without code signing." >&2
  build_args+=(CODE_SIGNING_ALLOWED=NO)
fi

xcodebuild "${build_args[@]}" build

app_src="$derived_data/Build/Products/$configuration/ShotCraft.app"
if [[ ! -d "$app_src" ]]; then
  echo "Expected app bundle not found at: $app_src" >&2
  exit 1
fi

echo "Built: $app_src"

if (( install_app )); then
  app_dst="/Applications/ShotCraft.app"
  if pgrep -x ShotCraft >/dev/null 2>&1; then
    pkill -x ShotCraft || true
    sleep 0.5
  fi
  rm -rf "$app_dst"
  ditto "$app_src" "$app_dst"
  echo "Installed: $app_dst"
  codesign --verify --deep --strict "$app_dst" 2>&1 || true

  if (( launch_app )); then
    open -a "$app_dst"
    echo "Launched: $app_dst"
  fi
fi
