# Building LaLune for iOS

The iOS job of `build.yml` builds an **unsigned** device IPA. The package check
requires `LaLuneTunnel.appex`, the correct extension identity, matching app
and extension versions, and both arm64 executables. This doesn't prove the
package can install or launch until both targets are signed.

## TestFlight archive

Use the Flutter SDK version from `build.yml`. Prepare native libraries
and assets as its iOS job does and generate the Xcode project:

```sh
cd Frontend/ios
sh sync-backend.sh
python3 ../../scripts/prepare-ios-frameworks.py .
xcodegen generate --spec project.generated.yml
```

Open the regenerated `Runner.xcodeproj`. Both `Runner` and `LaLuneTunnel`
must use the same Apple Developer team. Register the parent iOS bundle ID
and its `.tunnel` child ID with Network Extensions / packet tunnel enabled
in both signing profiles; the app retains its existing shared container
entitlement, which its profile must also allow. With a custom app ID, set
`LALUNE_IOS_BUNDLE_ID` for both targets. Match `MARKETING_VERSION` and
`CURRENT_PROJECT_VERSION` across both and increment the build number before
archiving. Archive the Runner scheme for a generic iOS device and sign/export
it for App Store Connect. Do not upload the unsigned GitHub artifact.

For controlled device checks see [README.md](README.md).
