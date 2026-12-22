#!/bin/zsh

set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
app_variant="production"
install=false
launch=false
build_configuration=""

while (( $# > 0 )); do
	case "$1" in
		--dev)
			app_variant="development"
			;;
		--nightly)
			app_variant="nightly"
			;;
		--production)
			app_variant="production"
			;;
		--configuration)
            (( $# >= 2 )) || { print -u2 -- "--configuration requires debug or release"; exit 2; }
            build_configuration="$2"
            shift
            ;;
		--install)
			install=true
			;;
		--launch)
			launch=true
			;;
		*)
			print -u2 -- "Unknown argument: $1"
			exit 2
			;;
	esac
    shift
done

if [[ -z "$build_configuration" ]]; then
    [[ "$app_variant" == "development" ]] && build_configuration=debug || build_configuration=release
fi
if [[ "$build_configuration" != debug && "$build_configuration" != release ]]; then
    print -u2 -- "--configuration must be debug or release"
    exit 2
fi
if [[ "$app_variant" == production && "$build_configuration" != release ]]; then
    print -u2 -- "Production packages require release configuration"
    exit 2
fi
source_revision="$(git -C "$repo_root" rev-parse HEAD)"

if [[ "$app_variant" == "nightly" ]]; then
	app_name="OpenRecorderNightly"
	bundle_identifier="dev.openrecorder.app.nightly"
elif [[ "$app_variant" == "development" ]]; then
	app_name="${OPEN_RECORDER_DEV_APP_NAME:-Open Recorder Dev}"
	bundle_identifier="${OPEN_RECORDER_DEV_BUNDLE_IDENTIFIER:-dev.openrecorder.app.dev}"
else
	app_name="${OPEN_RECORDER_APP_NAME:-Open Recorder}"
	bundle_identifier="${OPEN_RECORDER_BUNDLE_IDENTIFIER:-dev.openrecorder.app}"
fi

bundle_dir="$repo_root/release/${app_name}.app"
contents_dir="$bundle_dir/Contents"
macos_dir="$contents_dir/MacOS"
resources_dir="$contents_dir/Resources"

swift_resource_bundle_name="OpenRecorderMac_OpenRecorderMac.bundle"


info_plist="$repo_root/apps/macos/Resources/Info.plist"
icon_source="$repo_root/apps/macos/Resources/AppIcon.icns"

set_plist_string() {
	local key="$1"
	local value="$2"

	if /usr/libexec/PlistBuddy -c "Print :$key" "$contents_dir/Info.plist" >/dev/null 2>&1; then
		/usr/libexec/PlistBuddy -c "Set :$key $value" "$contents_dir/Info.plist"
	else
		/usr/libexec/PlistBuddy -c "Add :$key string $value" "$contents_dir/Info.plist"
	fi
}

binary_has_rpath() {
	local binary="$1"
	local expected_rpath="$2"

	otool -l "$binary" | awk '
		$1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
		in_rpath && $1 == "path" { print $2; in_rpath = 0 }
	' | grep -Fxq "$expected_rpath"
}

cd "$repo_root/apps/rust-service"
rust_flags=()
[[ "$build_configuration" == release ]] && rust_flags+=(--release)
CARGO_INCREMENTAL=0 cargo build "${rust_flags[@]}"
rust_target_dir="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
service_binary="$rust_target_dir/$build_configuration/open-recorder-service"

cd "$repo_root/apps/macos"
swift build -c "$build_configuration"
swift_bin_path="$(swift build -c "$build_configuration" --show-bin-path)"
swift_binary="$swift_bin_path/OpenRecorderMac"
swift_resource_bundle="$swift_bin_path/$swift_resource_bundle_name"
for required_path in "$swift_binary" "$service_binary" "$swift_resource_bundle"; do
    [[ -e "$required_path" ]] || { print -u2 -- "Missing $build_configuration artifact: $required_path"; exit 1; }
done

zsh "$repo_root/scripts/build-caption-helper.zsh"
caption_helper_build_dir="${CAPTION_HELPER_BUILD_DIR:-$repo_root/apps/macos/.caption-helper/build}"

rm -rf "$bundle_dir"
mkdir -p "$macos_dir" "$resources_dir"

cp "$swift_binary" "$macos_dir/OpenRecorderMac"
cp "$service_binary" "$macos_dir/open-recorder-service"
cp "$caption_helper_build_dir/bin/whisper-cli" "$macos_dir/whisper-cli"
cp "$caption_helper_build_dir/whisper-LICENSE" "$resources_dir/whisper-LICENSE"
cp "$info_plist" "$contents_dir/Info.plist"
cp -R "$swift_resource_bundle" "$resources_dir/"

sparkle_xcframework="$(find "$repo_root/apps/macos/.build/artifacts/sparkle" -type d -name "Sparkle.xcframework" -print 2>/dev/null | head -n 1 || true)"
if [[ -z "$sparkle_xcframework" || ! -d "$sparkle_xcframework" ]]; then
	print -u2 -- "Sparkle.xcframework not found under apps/macos/.build/artifacts/sparkle. Run 'cd apps/macos && swift package resolve' first."
	exit 1
fi

sparkle_framework_source="$sparkle_xcframework/macos-arm64_x86_64/Sparkle.framework"
if [[ ! -d "$sparkle_framework_source" ]]; then
	print -u2 -- "Sparkle macOS framework slice not found at: $sparkle_framework_source"
	exit 1
fi

mkdir -p "$contents_dir/Frameworks"
rm -rf "$contents_dir/Frameworks/Sparkle.framework"
ditto "$sparkle_framework_source" "$contents_dir/Frameworks/Sparkle.framework"
set_plist_string "CFBundleName" "$app_name"
set_plist_string "CFBundleDisplayName" "$app_name"
set_plist_string "CFBundleIdentifier" "$bundle_identifier"
set_plist_string "OpenRecorderBuildConfiguration" "$build_configuration"
set_plist_string "OpenRecorderSourceRevision" "$source_revision"

if [[ "$app_variant" == "nightly" ]]; then
    # Nightly is manually installed and must never own production project files.
    for key in SUFeedURL SUPublicEDKey SUEnableAutomaticChecks SUScheduledCheckInterval SUAllowsAutomaticUpdates UTExportedTypeDeclarations CFBundleDocumentTypes; do
        /usr/libexec/PlistBuddy -c "Delete :$key" "$contents_dir/Info.plist" 2>/dev/null || true
    done
fi

if [[ -f "$icon_source" ]]; then
	cp "$icon_source" "$resources_dir/AppIcon.icns"
	/usr/libexec/PlistBuddy -c "Set :CFBundleIconFile AppIcon" "$contents_dir/Info.plist"
fi

chmod +x "$macos_dir/OpenRecorderMac" "$macos_dir/open-recorder-service"
frameworks_rpath="@executable_path/../Frameworks"
if ! binary_has_rpath "$macos_dir/OpenRecorderMac" "$frameworks_rpath"; then
	if ! command -v install_name_tool >/dev/null 2>&1; then
		print -u2 -- "install_name_tool is required to add $frameworks_rpath to OpenRecorderMac"
		exit 1
	fi
	install_name_tool -add_rpath "$frameworks_rpath" "$macos_dir/OpenRecorderMac"
fi
# Strip local symbols only from the copies that will be signed. SwiftPM keeps
# the unstripped executable and matching dSYM in its build directory.
strip -x "$macos_dir/OpenRecorderMac" "$macos_dir/open-recorder-service" "$macos_dir/whisper-cli"
python3 "$repo_root/scripts/verify-macos-build.py" "$bundle_dir" --configuration "$build_configuration" --revision "$source_revision" --architecture "$(uname -m)" --swift-bin-path "$swift_bin_path" --rust-bin-path "$rust_target_dir/$build_configuration" --version "$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$info_plist")"
find "$bundle_dir" \( -name '._*' -o -name '.__CodeSignature' \) -delete
if [[ "$app_variant" == "development" ]]; then
	zsh "$repo_root/scripts/sign-macos-development-app.zsh" "$bundle_dir"
else
	zsh "$repo_root/scripts/sign-macos-production-app.zsh" "$bundle_dir"
fi

if [[ "$app_variant" == "nightly" ]]; then
    zsh "$repo_root/scripts/verify-macos-production-signature.zsh" "$bundle_dir"
    zsh "$repo_root/scripts/notarize-macos-production-app.zsh" "$bundle_dir"
fi

print -- "Packaged $bundle_dir"

if [[ "$install" == true ]]; then
	install_dir="${OPEN_RECORDER_INSTALL_DIR:-/Applications}"
	installed_bundle="$install_dir/${app_name}.app"
    if [[ "$app_variant" == "nightly" ]] && /usr/bin/pgrep -f '/OpenRecorderNightly[.]app/Contents/MacOS/OpenRecorderMac' >/dev/null; then
        print -u2 -- "Quit OpenRecorderNightly before installing this build. The existing app was not replaced."
        exit 1
    fi
	temp_bundle="$install_dir/.${app_name}.app.installing.$$"

	rm -rf "$temp_bundle"
	ditto "$bundle_dir" "$temp_bundle"
	find "$temp_bundle" \( -name '._*' -o -name '.__CodeSignature' \) -delete
	if [[ "$app_variant" != "nightly" ]]; then
		xattr -r -d com.apple.quarantine "$temp_bundle" 2>/dev/null || true
	fi
	rm -rf "$installed_bundle"
	mv "$temp_bundle" "$installed_bundle"
	/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$installed_bundle" 2>/dev/null || true
	print -- "Installed $installed_bundle"

	if [[ "$launch" == true ]]; then
		open -n "$installed_bundle"
	fi
elif [[ "$launch" == true ]]; then
	open -n "$bundle_dir"
fi
