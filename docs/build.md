# Build and verify Agent Listen

Use macOS 26 or later with full Xcode 26 or later, the macOS SDK, stable Rust with Cargo, rustfmt and Clippy, CMake and Python 3. The official ZIP is built on Apple silicon. Python is used to collect distribution notices during the build. The installed application has no Python dependency.

## Development

```sh
make check
make release
codesign --verify --deep --strict dist/AgentListen.app
dist/AgentListen.app/Contents/MacOS/agent-listen --version
```

`make check` runs formatting checks, Clippy, the Rust unit and CLI integration tests and Swift type checks. Tests use generated audio and temporary stores. The control test starts a paused service with no configured sources. A development sandbox must allow creation of a private Unix socket.

Run `make preview` in a logged-in macOS session for synthetic GUI checks. It builds a standalone test window that uses its own executable for fixture responses, checks query focus and scroll restoration, and saves light and dark screenshots under `target/preview/`. It never launches the recorder or opens the real library.

`make build` builds the debug app. `make release` builds an optimized bundle for the current architecture. Both use the locked Rust dependencies, build libopus, compile the native helpers and bundle the skills, icon and license notices. The default signing identity is ad hoc. Run local builds from a stable path. Avoid opening a development and release build with the same bundle identifier at the same time.

For experiments, set `AGENT_LISTEN_HOME` to a dedicated, short, absolute private path for both the app process and CLI. Never point tests at a live store. Changing a shell variable alone does not affect an app launched by Finder.

## Local installation

Run one of these commands from the repository root.

```sh
# Build the current checkout in release mode and install it in /Applications.
make install

# Install a trusted, extracted release without rebuilding the app.
make install APP="$HOME/Downloads/AgentListen.app"
```

The installer runs with `xcrun swift`. Set `INSTALL_DIR="$HOME/Applications"` to use another existing, writable directory. Keep the same destination across updates so the CLI and skill links continue to work.

The installer verifies a staged copy before quitting the running app. It rejects downgrades. When the installed app uses a signing certificate, the replacement must satisfy its signing requirement.

An identical bundle leaves the recorder running. For an update, the installer swaps bundles and reopens the app only if it was running. Recording resumes according to the saved settings, with a short gap during the restart. On first install, open the app and follow the [setup guide](../README.md#install).

To update a Developer ID release, `make install` looks in your keychain for a Developer ID Application identity from the same team. If you do not have that identity, use the extracted release with `APP=...`. For a first build, use `IDENTITY="$SIGNING_IDENTITY"` to choose a signing identity. The default on a fresh install is ad hoc, which may require new permission grants after an update. Local builds skip notarization.

## Before a release

- Match the version in `Cargo.toml`, `Cargo.lock` and `macos/Info.plist`. Increase the bundle build number for each release. Build in a clean checkout and inspect the files under `Contents`.
- Open the app. Confirm it starts paused on an empty store. Check both UI languages, handling of permission refusal and visibility of the selected microphone and application sources.
- Use a permitted synthetic phrase with a correction. Check the local draft, a timestamped direct audio clip, the endpoint of a delegated read and the saved note. Check a text-only harness. Ensure a missing chunk shows up as a gap.
- Exercise pause, restart and approval cancellation. Verify saved audio can still be replayed after rolling retention expires. Keep recordings, user settings, logs, secrets and personal test scripts outside the checkout.

## Signed distribution

Use a Developer ID Application certificate and a previously configured Keychain notary profile on the signing Mac. Keep credentials off build machines. For a separately built unsigned bundle, copy it to `dist/AgentListen.app`. Replace the first command with `make sign IDENTITY="$SIGNING_IDENTITY"`.

```sh
make release IDENTITY="$SIGNING_IDENTITY"
cd dist
codesign --verify --deep --strict AgentListen.app
ditto -c -k --sequesterRsrc --keepParent AgentListen.app submission.zip
xcrun notarytool submit submission.zip --keychain-profile "$NOTARY_PROFILE" --wait
```

Continue when Apple returns `Accepted`. Staple the ticket before creating the release ZIP.

```sh
xcrun stapler staple AgentListen.app
xcrun stapler validate AgentListen.app
spctl --assess --type execute --verbose=2 AgentListen.app
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' AgentListen.app/Contents/Info.plist)
archive="AgentListen-$version-macos-$(uname -m).zip"
ditto -c -k --sequesterRsrc --keepParent AgentListen.app "$archive"
shasum -a 256 "$archive" > SHA256SUMS
mkdir verify
ditto -x -k "$archive" verify
codesign --verify --deep --strict verify/AgentListen.app
xcrun stapler validate verify/AgentListen.app
spctl --assess --type execute --verbose=2 verify/AgentListen.app
```

Publish the final ZIP and `SHA256SUMS` with the matching Git tag. Download the published assets into an empty directory, verify with `shasum -a 256 -c SHA256SUMS` and repeat the extraction checks.
