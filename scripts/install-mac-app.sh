#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
applications_dir="${EMAIL_CHECK_APPLICATIONS_DIR:-$HOME/Applications}"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/email-check-build.XXXXXX")"
stage_dir=""
app_name="Email Check.app"
destination="$applications_dir/$app_name"

cleanup() {
  if [[ -n "$stage_dir" && ( -e "$stage_dir/previous.app" || -L "$stage_dir/previous.app" ) && ! -e "$destination" && ! -L "$destination" ]]; then
    if ! mv "$stage_dir/previous.app" "$destination"; then
      printf 'Could not restore the previous app. It is at %s\n' "$stage_dir/previous.app" >&2
      stage_dir=""
    fi
  fi
  if [[ -n "$stage_dir" ]]; then
    rm -rf "$stage_dir"
  fi
  rm -rf "$build_dir"
}
trap cleanup EXIT

xcodebuild -project "$project_dir/apple/EmailCheck.xcodeproj" \
  -scheme EmailCheck -configuration Release -destination 'platform=macOS' \
  -derivedDataPath "$build_dir" build

mkdir -p "$applications_dir"
stage_dir="$(mktemp -d "$applications_dir/.email-check-install.XXXXXX")"
ditto "$build_dir/Build/Products/Release/$app_name" "$stage_dir/$app_name"
if [[ -e "$destination" || -L "$destination" ]]; then
  mv "$destination" "$stage_dir/previous.app"
fi
mv "$stage_dir/$app_name" "$destination"
printf 'Installed %s\n' "$destination"
