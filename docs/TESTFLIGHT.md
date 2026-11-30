# Shipping Sui Manga to TestFlight

## Apple account setup

Use a paid Apple Developer team with access to the app record for `com.ristache.sui`. Choose the app name in App Store Connect and associate the app ID with the private CloudKit container `iCloud.com.ristache.sui`. Deploy the container schema for TestFlight. The [App Store checklist](APP_STORE_CHECKLIST.md) covers rights, listing materials and device acceptance. See Apple’s [app record instructions](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/) and [CloudKit deployment guide](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema).

Configure automatic signing for the team's Xcode account or a team API key with provisioning access. Set `TEAM_ID` in the ignored `.shipenv` file alongside `ship.sh`, or in the shell environment. To upload, configure one of these credential pairs there.

| Upload credential | Settings |
| --- | --- |
| App Store Connect team API key | `ASC_KEY_ID` and `ASC_ISSUER_ID`. Place `AuthKey_<key ID>.p8` in `~/.appstoreconnect/private_keys/`, or set `ASC_KEY_PATH` to the file. |
| Apple Account with an app-specific password in Keychain | `APPLE_ID` and `KEYCHAIN_ITEM`. Create the item with `xcrun altool --store-password-in-keychain-item`. Sign into the team in Xcode for provisioning. |

## Build and upload

Install the project’s build prerequisites from the [README](../README.md#development). The release gate uses a Python environment with the `regex` package. The script uses the active environment or `build/parity-python/bin/python` when present. It runs the server and iOS regression suites before archiving.

Both Xcode configurations inherit the app’s marketing version and build number from [Version.xcconfig](../Version.xcconfig). Before the first upload from this checkout, check the latest build number for this version in App Store Connect.

| Command | Result |
| --- | --- |
| `./ship.sh --build-only` | Runs the gate, archives the current build and exports a signed IPA locally. |
| `./ship.sh` | Archives the next build, checks its bundle ID and version, exports it and uploads it. The script records the build number in `Version.xcconfig` after upload succeeds. Commit the updated file. |
| `./ship.sh --validate` | Also runs Apple’s validation before uploading. |
| `./ship.sh --no-bump` | Uploads the build number already in `Version.xcconfig`. Use a number still available in App Store Connect. |

Find the archive in `build/testflight/SuiManga.xcarchive` and the signed IPA in `build/testflight/export/`. After Apple processes the upload, add the build to the intended TestFlight group. See [Apple’s upload guide](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds/).
