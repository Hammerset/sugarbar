#!/usr/bin/env bash
# Build a release Sugarbar.app signed with the owner's Apple Development team, for personal use.
# Not notarized / not for distribution.
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="Sugarbar"
DIST="dist"
APP="${DIST}/${APP_NAME}.app"
BUILD_DIR=".build/xcode"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "error: xcodegen not found. Install it with 'brew install xcodegen' (the .xcodeproj is generated, not committed)." >&2
  exit 1
fi

echo "==> Generating Sugarbar.xcodeproj from project.yml"
xcodegen generate

# An ad-hoc signature changes with every build, and macOS then asks for the login password once
# per Keychain item. The team signature and its Mac provisioning profile keep the identity stable.
echo "==> Building release (signed with the development team)"
xcodebuild \
  -project "${APP_NAME}.xcodeproj" \
  -scheme "${APP_NAME}" \
  -configuration Release \
  -derivedDataPath "${BUILD_DIR}" \
  -allowProvisioningUpdates \
  build

BUILT="${BUILD_DIR}/Build/Products/Release/${APP_NAME}.app"

echo "==> Assembling ${APP}"
mkdir -p "${DIST}"
rm -rf "${APP}"
cp -R "${BUILT}" "${APP}"

codesign --verify --strict "${APP}"

echo "OK: built ${APP}"
echo "  Run it:   open ${APP}"
echo "  Install:  cp -R ${APP} /Applications/   (recommended so launch-at-login sticks)"
