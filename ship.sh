#!/usr/bin/env bash
# Build Sui Manga and push a new build to TestFlight.
#
# One-time setup: create .shipenv next to this script (it is gitignored):
#
#   TEAM_ID=ABCDE12345          # paid team, from developer.apple.com/account -> Membership
#   APPLE_ID=you@example.com     # Apple ID for upload
#   KEYCHAIN_ITEM=HOSHI_SHIP    # keychain item holding an app-specific password
#   # optional instead: ASC_KEY_ID + ASC_ISSUER_ID for an App Store Connect API key
#
# Create the keychain item once with:
#   xcrun altool --store-password-in-keychain-item --item HOSHI_SHIP -u <appleid> -p <pw>
#
# Usage:
#   ./ship.sh              # bump build number, archive, upload
#   ./ship.sh --validate   # also run altool --validate-app first (slower: uploads twice)
#   ./ship.sh --no-bump    # reuse current build number
#   ./ship.sh --build-only # archive + export .ipa only; does NOT bump, does NOT upload

set -euo pipefail

cd "$(dirname "$0")"

PROJECT="Hoshi Reader.xcodeproj"
SCHEME="Hoshi Reader"
VERSION_FILE="Version.xcconfig"
BUILD_DIR="build/testflight"
ARCHIVE="$BUILD_DIR/SuiManga.xcarchive"

BUMP=1
UPLOAD=1
VALIDATE=0
for arg in "$@"; do
	case "$arg" in
		--no-bump)    BUMP=0 ;;
		--validate)   VALIDATE=1 ;;
		# A local test build must not consume a build number or dirty the tree.
		--build-only) UPLOAD=0; BUMP=0 ;;
		*) echo "unknown flag: $arg" >&2; exit 2 ;;
	esac
done

# The ignored local file and CI environment variables support the same settings.
if [[ -f .shipenv ]]; then
    source ./.shipenv
fi
: "${TEAM_ID:?Set TEAM_ID in .shipenv or the environment}"

mkdir -p "$BUILD_DIR"
exec 9>"$BUILD_DIR/ship.lock"
/usr/bin/lockf -s -t 0 9 || { echo "error: another release is running" >&2; exit 1; }

# --- Upload credentials ------------------------------------------------------
# Two supported auth modes, checked in this order:
#   1. App-specific password held in the login keychain (APPLE_ID + KEYCHAIN_ITEM).
#      Generated instantly at account.apple.com, no Apple review. This is the default.
#   2. App Store Connect API key (ASC_KEY_ID + ASC_ISSUER_ID), if you ever request one.
# xcodebuild's -allowProvisioningUpdates works off the Xcode-registered account, so
# it only needs explicit auth args in API-key mode.
AUTH_ARGS=()
if [[ -n "${ASC_KEY_ID:-}" ]]; then
	signing_key="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
	if [[ -f "$signing_key" && -n "${ASC_ISSUER_ID:-}" ]]; then
		AUTH_ARGS=(
			-authenticationKeyPath "$signing_key"
			-authenticationKeyID "$ASC_KEY_ID"
			-authenticationKeyIssuerID "$ASC_ISSUER_ID"
		)
	fi
fi

# altool arguments for whichever mode is configured.
ALTOOL_AUTH=()
if [[ -n "${APPLE_ID:-}" && -n "${KEYCHAIN_ITEM:-}" ]]; then
	ALTOOL_AUTH=(-u "$APPLE_ID" -p "@keychain:$KEYCHAIN_ITEM")
elif [[ -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" ]]; then
	ALTOOL_AUTH=(--apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID")
    if [[ -n "${ASC_KEY_PATH:-}" ]]; then
        [[ -r "$ASC_KEY_PATH" && "${ASC_KEY_PATH##*/}" == "AuthKey_${ASC_KEY_ID}.p8" ]] || {
            echo "error: ASC_KEY_PATH must name the readable AuthKey_<key ID>.p8 file" >&2
            exit 1
        }
        export API_PRIVATE_KEYS_DIR="$(dirname "$ASC_KEY_PATH")"
    fi
fi

if (( UPLOAD )); then
	(( ${#ALTOOL_AUTH[@]} > 0 )) || {
		echo "error: no upload credentials in .shipenv" >&2
		echo "       set APPLE_ID + KEYCHAIN_ITEM (app-specific password), or" >&2
		echo "       ASC_KEY_ID + ASC_ISSUER_ID (App Store Connect API key)" >&2
		exit 1
	}
	if [[ "${ALTOOL_AUTH[0]}" == "-u" ]]; then
		security find-generic-password -l "$KEYCHAIN_ITEM" >/dev/null 2>&1 || {
			echo "error: keychain item '$KEYCHAIN_ITEM' not found" >&2
			echo "       xcrun altool --store-password-in-keychain-item --item $KEYCHAIN_ITEM \\" >&2
			echo "                    -u $APPLE_ID -p <app-specific-password>" >&2
			exit 1
		}
	fi
fi

# bash 3.2 (the system bash) errors on "${arr[@]}" when the array is empty under
# set -u, hence the ${arr[@]+...} guard at each use site below.

# Xcode reads this same configuration for Debug and Release. Test bundles may
# declare their own version independently of the distributed application.
version_setting() {
    awk -v key="$1" '$1 == key { count++; value = $3; if (NF != 3 || $2 != "=") exit 1 }
        END { if (count != 1) exit 1; print value }' "$VERSION_FILE"
}
MARKETING=$(version_setting MARKETING_VERSION)
CURRENT_BUILD=$(version_setting CURRENT_PROJECT_VERSION)
[[ "$MARKETING" =~ ^[0-9]+(\.[0-9]+){0,2}$ && "$CURRENT_BUILD" =~ ^[1-9][0-9]*$ ]] || {
    echo "error: invalid release version in $VERSION_FILE" >&2
    exit 1
}
BUILD_NUM=$((CURRENT_BUILD + BUMP))

# The release gate owns its simulator. Use the project environment when the
# caller hasn't activated a different one.
GATE_PYTHON=python3
if [[ -z "${VIRTUAL_ENV:-}" && -x build/parity-python/bin/python ]]; then
    GATE_PYTHON=build/parity-python/bin/python
fi
bash tools/prepare-hoshi-core.sh
"$GATE_PYTHON" tools/test_ios_parity.py
echo "==> Sui Manga ${MARKETING} (${BUILD_NUM})  team ${TEAM_ID}"

# --- archive -----------------------------------------------------------------
rm -rf "$ARCHIVE"
mkdir -p "$BUILD_DIR"

xcodebuild archive \
	-project "$PROJECT" \
	-scheme "$SCHEME" \
	-configuration Release \
	-destination 'generic/platform=iOS' \
	-archivePath "$ARCHIVE" \
	-allowProvisioningUpdates \
	${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} \
	DEVELOPMENT_TEAM="$TEAM_ID" \
	CURRENT_PROJECT_VERSION="$BUILD_NUM" \
	CODE_SIGN_STYLE=Automatic

ARCHIVE_INFO="$ARCHIVE/Info.plist"
for field in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion; do
    case "$field" in
        CFBundleIdentifier) expected=com.ristache.sui ;;
        CFBundleShortVersionString) expected=$MARKETING ;;
        CFBundleVersion) expected=$BUILD_NUM ;;
    esac
    actual=$(/usr/libexec/PlistBuddy -c "Print :ApplicationProperties:$field" "$ARCHIVE_INFO")
    [[ "$actual" == "$expected" ]] || {
        echo "error: archived $field is $actual (expected $expected)" >&2
        exit 1
    }
done

# --- export ------------------------------------------------------------------
EXPORT_OPTS="$BUILD_DIR/ExportOptions.generated.plist"
cp ExportOptions.plist "$EXPORT_OPTS"
# Set first (fails cleanly rc=1 if absent), then Add. PlistBuddy exits 0 on some
# real errors, so assert the value afterwards instead of trusting the exit code.
/usr/libexec/PlistBuddy -c "Set :teamID ${TEAM_ID}" "$EXPORT_OPTS" 2>/dev/null \
	|| /usr/libexec/PlistBuddy -c "Add :teamID string ${TEAM_ID}" "$EXPORT_OPTS" >/dev/null
[[ "$(/usr/libexec/PlistBuddy -c 'Print :teamID' "$EXPORT_OPTS" 2>/dev/null)" == "$TEAM_ID" ]] || {
	echo "error: teamID was not injected into $EXPORT_OPTS" >&2
	exit 1
}

rm -rf "$BUILD_DIR/export"
xcodebuild -exportArchive \
	-archivePath "$ARCHIVE" \
	-exportPath "$BUILD_DIR/export" \
	-exportOptionsPlist "$EXPORT_OPTS" \
	-allowProvisioningUpdates \
	${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"}

IPA=$(/usr/bin/find "$BUILD_DIR/export" -maxdepth 1 -name '*.ipa' -print -quit)
[[ -n "$IPA" ]] || { echo "error: no .ipa produced" >&2; exit 1; }
echo "==> exported $IPA"

if (( ! UPLOAD )); then
	echo "==> --build-only, stopping here"
	exit 0
fi

# --- upload ------------------------------------------------------------------
if (( VALIDATE )); then
	xcrun altool --validate-app \
		-f "$IPA" -t ios \
		"${ALTOOL_AUTH[@]}"
fi

xcrun altool --upload-app \
	-f "$IPA" -t ios \
	"${ALTOOL_AUTH[@]}"

echo "==> Uploaded ${MARKETING} (${BUILD_NUM}) for processing in TestFlight."
if (( BUMP )); then
    # The archive used an override. A failed archive, export or upload leaves
    # the checked-in value untouched. Preserve any edits made during the run.
    if [[ "$(version_setting CURRENT_PROJECT_VERSION)" != "$CURRENT_BUILD" ]]; then
        echo "error: upload succeeded but the local build number changed. Record build $BUILD_NUM in $VERSION_FILE." >&2
        exit 1
    fi
    updated=$(mktemp "${VERSION_FILE}.XXXXXX")
    trap 'rm -f "$updated"' EXIT
    awk -v build="$BUILD_NUM" '$1 == "CURRENT_PROJECT_VERSION" {
        print "CURRENT_PROJECT_VERSION = " build; next
    } { print }' "$VERSION_FILE" > "$updated"
    chmod 644 "$updated"
    mv "$updated" "$VERSION_FILE"
    [[ "$(version_setting CURRENT_PROJECT_VERSION)" == "$BUILD_NUM" ]] || {
        echo "error: upload succeeded. Record build $BUILD_NUM in $VERSION_FILE." >&2
        exit 1
    }
    echo "==> Commit the build bump in $VERSION_FILE."
fi
