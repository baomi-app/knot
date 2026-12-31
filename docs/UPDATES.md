# In-app updates

Knot uses [Sparkle 2](https://sparkle-project.org/documentation/) to check for, download, verify, and install updates. Installing restarts the app; executable code is not replaced while it is running. Automatic checking and downloading can be changed in Settings → General.

The feed is the `appcast.xml` asset on the latest stable GitHub release. Each entry points to an immutable, versioned DMG. Both the feed and archive are EdDSA-signed; the app also retains Developer ID signing and notarization.

## One-time maintainer setup

Run `bash scripts/configure-updates.sh`, then put its **public** key in `project.yml` as `SUPublicEDKey` and run `xcodegen generate`. The private key stays in the developer's login Keychain under the Sparkle account `app.baomi.knot`. It is used only by release tools, never by the installed app. Back it up securely using Sparkle's documented export process; do not commit it.

`SPARKLE_BIN_DIR` can point to an existing Sparkle distribution's `bin` directory. Otherwise the scripts resolve the pinned package into `.build/SourcePackages`.

## Publish from the signing Mac

Knot releases are signed and published locally. Pushing a branch or tag to GitHub only updates the source. The latest download and Sparkle feed change when the GitHub Release is published.

1. Increment both `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml`. Keep `baomi.json` in sync. Sparkle compares build numbers, so each distributed build must increase.
2. Run `xcodegen generate`, test the app, and commit the generated project, source, and release notes. Push the commit and its annotated `vVERSION` tag to GitHub.
3. On the signing Mac, use a clean checkout of the tag. Install Xcode, XcodeGen and GitHub CLI, and sign in with `gh auth login` if needed. Use the existing Developer ID Application identity, notarytool profile (`KnotNotary` by default), and Sparkle key in Keychain.

For a tagged build with notes in `docs/releases/`, export `DEVELOPMENT_TEAM` with the Apple Developer team ID and run the following from the checkout.

```sh
version="$(git describe --tags --exact-match --match 'v[0-9]*' HEAD)" &&
  bash scripts/release.sh --publish --notes-file "docs/releases/${version#v}.md"
```

The script checks that the local and remote tags point to the source commit. It builds a universal DMG, signs and notarizes it, staples the ticket, and generates the checksum and signed Sparkle feed. Without `--publish`, the artifacts stay in `dist/`. A second build in the same checkout requires moving the existing DMG aside.

With `--publish`, the script uploads the DMG, checksum, and signed `appcast.xml` to a draft GitHub Release, then publishes it as latest. It refuses to replace an existing release. If an upload fails, check for a partial draft before retrying. Do not edit the generated appcast after signing.

The build uses `archive` followed by `-exportArchive` with the Developer ID export method. Export re-signs Sparkle's nested helpers individually and preserves their own entitlements. `verify-app-signing.sh` then checks the app, framework, and each helper for the expected Developer ID team, Hardened Runtime, and absence of debugging entitlements. Do not use `codesign --deep` for signing or apply Knot's entitlements to the helper processes.

Before publishing, verify a lower-build-number app against the new feed and test install/relaunch using notarized builds as described in [Sparkle's testing instructions](https://sparkle-project.org/documentation/#6-test-sparkle-out). Do not alter the installed app's Info.plist to simulate an older version: that invalidates its code signature.

Versions predating the updater need one manual installation. The first updater-enabled release must include `appcast.xml` before update checks can succeed.
