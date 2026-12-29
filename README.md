# catapult

Shared release pipeline for Swift apps. Builds, signs, notarizes, and
publishes to:

- a notarized **DMG** on S3-compatible storage (e.g. Cloudflare R2), with optional Sparkle appcast
- a **Homebrew** cask (PR against any tap)
- the **Mac App Store** (.pkg via App Store Connect)
- **iOS TestFlight / App Store** (.ipa via App Store Connect)
- **Google Play** (.aab via the Google Play Developer API)
- downloadable **MSI**, **DEB** and **AppImage** builds next to the DMG, for Compose and Tauri desktop apps
- a **GitHub release** on the app's repository, holding every platform's build

Supports **Swift Package Manager**, **Tauri** and **Cargo** macOS apps (sharing the
notarize / upload / Homebrew steps; only the build step differs), plus **iOS
Xcode-project** apps (archived and exported by `xcodebuild`, uploaded to App
Store Connect — which is what puts a build on TestFlight), plus **Android
Gradle** apps (bundled and signed by the app's own Gradle build, published to a
Google Play track), plus **Tauri mobile** apps that release on iOS and Android
together, plus **Compose Multiplatform**, **Tauri** and **Cargo** desktop apps
built on macOS, Windows and Linux.

Each app picks which channels it ships through via its `catapult.toml`.

### iOS apps in brief

iOS support is `kind = "xcodeproj"` + `platform = "ios"` in `catapult.toml`.
It only uses the `appstore` channel (DMG / Homebrew / Sparkle are macOS-only).
`release.sh` archives with `xcodebuild`, exports an App Store `.ipa`, and
uploads it with the same App Store Connect API key the macOS path uses
(`NOTARIZATION_KEY` / `_KEY_ID` / `_ISSUER_ID`). Locally:

```sh
./catapult/release.sh                    # defaults to --channels appstore for iOS
./catapult/release.sh 1.2.3              # explicit marketing version
```

See the iOS block in [catapult.toml.example](catapult.toml.example) for the
config fields. The build number is derived automatically from the latest
commit's Unix timestamp (`git log -1 --format=%ct`), so every upload is unique
and increasing. A timestamp rather than a commit count because a count can go
backwards after a rebase, a squash, or in a shallow clone, and App Store
Connect rejects a build number that is not greater than the last one.

Uploading only parks a build in App Store Connect. Add a `[testflight]` section
and `release.sh` also distributes it:

```toml
[testflight]
groups = ["Friends"]
submit_for_review = true
```

`testflight_ios.sh` then waits for processing, writes the [release
notes](#release-notes) as "What to Test", attaches the groups, and submits the
build for Beta App Review when any group is external. Pass `--no-testflight` to
upload without distributing, and re-run `./catapult/testflight_ios.sh` on its
own if processing outruns the timeout — every step is idempotent.

Two caveats. Beta App Review is only waived for later builds inside a version
train that already passed review, and catapult mints a new marketing version per
release, so essentially every release goes through review. And the App Store
Connect key needs **App Manager** or Admin to submit for review, where uploading
alone only needs Developer.

### Android apps in brief

Android support is `kind = "gradle"` + `platform = "android"` in
`catapult.toml`, and it ships only through the `play` channel. `release.sh`
runs the app's Gradle release task (`bundleRelease` by default), checks the
bundle came out signed, and publishes it to a Google Play track:

```sh
./catapult/release.sh 1.2.3              # defaults to --channels play for Android
./catapult/upload_play.sh --dry-run      # check the service account can reach the app
```

The version is the tag and the versionCode is the latest commit's Unix
timestamp, the same scheme as iOS. catapult passes them to Gradle as
`CATAPULT_VERSION` and `CATAPULT_BUILD_NUMBER`, so the app's
`build.gradle.kts` should read those. Signing stays in the app's own Gradle
config.

Publishing needs a Google Cloud service account invited in Play Console with
release permission, its JSON key base64-encoded in `PLAY_SERVICE_ACCOUNT_JSON`.
With `[play] track = "internal"`, testers get the build as soon as the upload
commits, with the [release notes](#release-notes).

### Tauri mobile apps in brief

A Tauri app ships on iOS and Android from one repo with `kind = "tauri"` and
`platforms = ["ios", "android"]` in `catapult.toml`. `release.sh` then builds
and publishes both under one version and one build number: `tauri ios build`
exports the `.ipa` that `upload_ios.sh` and `testflight_ios.sh` take from
there, and `tauri android build` makes the `.aab` that `upload_play.sh`
publishes.

```sh
./catapult/release.sh 1.2.3                     # appstore,play
./catapult/release.sh 1.2.3 --channels play     # Android only
```

### Compose desktop apps in brief

Compose Multiplatform desktop support is `kind = "compose"` in `catapult.toml`,
whose platform is then `desktop`. jpackage only builds for the OS it runs on,
so a release runs once per host and each run uploads what that host made.

| Host | Artifacts in `dist/`, each with a `.sha256` |
|------|---------------------------------------------|
| macOS | `${slug}-${version}-${target}.dmg`, signed inside out (natives inside jars too), notarized and stapled |
| Windows | `${slug}-${version}-${target}.msi`, Authenticode signed when `WINDOWS_CERTIFICATE` is set |
| Linux | `${slug}-${version}-${target}.deb` and `${slug}-${version}-${target}.AppImage` |

```sh
./catapult/release.sh 1.2.3              # s3 on any host, plus homebrew on a Mac
```

The app keeps a Gradle wrapper at its root and needs a JDK 17+. catapult runs
`createDistributable`, `packageMsi` or `packageDeb` on the `composeApp` module
(`[build] gradle_module` to change it) with `-Papp.version=<version>`. The
target triple comes from the host, so leave `arch` and `target_triple` unset.
On a Mac, catapult stamps the real version into the Info.plist (jpackage refuses
a zero major version), merges `[plist.extras]`, `[plist.usage_descriptions]` and
`[plist.env]` into it, and copies `[build] icon_assets` in as `Assets.car`. The
Linux AppImage takes its icon from `[build] linux_icon`, and appimagetool is
downloaded on first use.

Only the macOS host records the release, since the release API keeps the
extension of a version's first record and the Homebrew cask downloads the
`.dmg`. In GitHub Actions, `platform: desktop` builds on `runner` (`macos-15` by
default), `windows-latest` and `ubuntu-24.04`, and the Homebrew job takes the
DMG from the macOS leg.

### Tauri desktop apps in brief

A Tauri app releases on macOS, Windows and Linux the same way once
`catapult.toml` sets `platform = "desktop"` next to `kind = "tauri"`, without
`arch` or `target_triple` since the host decides them. Each host runs `tauri
build` for its own bundles and leaves the artifacts in the table above in
`dist/`. The macOS DMG is signed, notarized and stapled as before.

With `bundle.createUpdaterArtifacts`, the updater manifest `${slug}.json` lists
`darwin-aarch64` (the `.app.tar.gz`), `windows-x86_64` (the MSI, signed for the
updater after Authenticode), `linux-x86_64` (the AppImage) and
`linux-x86_64-deb` (the `.deb`, which an app installed from it picks first),
each with its signature. Every host writes its entries to
`dist/${slug}-${version}-${target}.updater.json`, and `upload_manifest.sh`
merges fragments into the published manifest. Run locally, `upload.sh` does
that for its own host at once. In GitHub Actions the legs run in parallel, so
the `updater-manifest` job merges every fragment once all legs succeeded. Each
leg needs `TAURI_SIGNING_PRIVATE_KEY` and its password.

### Cargo apps in brief

A plain Rust binary that is not a Tauri app ships on macOS with
`kind = "cargo"`. catapult runs `cargo build --release --locked` for
`target_triple` with `MACOSX_DEPLOYMENT_TARGET` set to `min_macos`, builds
`executable` (from `package`, when the workspace needs one named), and
assembles the `.app` around it as the Swift path does, with `icon_command` or
`icon` for `AppIcon.icns` and `Assets.car`, the generated Info.plist and the
direct entitlements, then the signed, notarized and stapled DMG.

With `platform = "desktop"` (and no `target_triple`, since the host decides it)
it builds on Windows and Linux too, each host leaving its own artifacts in
`dist/`, each with a `.sha256`:

| Host | Artifacts |
|------|-----------|
| macOS | `${slug}-${version}-${target}.dmg`, and the stapled `.app` in `${slug}-${version}-${target}.tar.gz` for an in-app updater to unpack |
| Windows | `${slug}-${version}-${target}.msi` installing the `.exe`, both Authenticode signed when `WINDOWS_CERTIFICATE` is set |
| Linux | `${slug}-${version}-${target}.tar.gz` holding the binary |

List the apt packages the Linux build needs as `build.linux_packages`.

The MSI is made as `tauri build` makes one, from `wix/cargo.wxs` with WiX 3.14,
which the build downloads and checks. It installs for every user into Program
Files with Start menu and desktop shortcuts, and offers to launch the app at the
end. It also asks whether to add the install folder to the `PATH`, ticked by
default, and an upgrade keeps the answer. Its upgrade code comes from the app's
name as Tauri's does, its manufacturer is `app.publisher` (else the second part
of `bundle_id`), and `build.windows_icon` is its `.ico`. An updater installs a
new one with `msiexec /i <msi> /passive`, adding `AUTOLAUNCHAPP=1` to open the
app once it is done.

The release version reaches the build as `CATAPULT_VERSION`, so the app's
`Cargo.toml` keeps the placeholder `0.1.0`, as every app does, and a build
script stamps the real one. The tag is then the only version and nothing can
drift from it. A build made without catapult can fall back to
`git describe --tags`, as Rigorous's `build.rs` does.

```rust
println!("cargo:rerun-if-env-changed=CATAPULT_VERSION");
let version = std::env::var("CATAPULT_VERSION").unwrap_or_else(|_| std::env::var("CARGO_PKG_VERSION").unwrap());
println!("cargo:rustc-env=APP_VERSION={version}");
```

catapult installs the toolchain a `rust-toolchain.toml` pins, and the target,
when rustup is on the PATH.

## Consuming catapult from an app

Add as a git submodule. The submodule itself is always SHA-pinned by git;
you just pick which commit to start from:

```sh
git submodule add https://github.com/douglaslassance/catapult.git catapult
cd catapult && git checkout <full-sha> && cd ..
git add .gitmodules catapult
```

`catapult` is intentionally untagged — releases happen by commit. To bump,
`cd catapult && git fetch && git checkout <new-sha> && cd .. && git add catapult`
and commit. GitHub Actions workflows use the same SHA via `@<sha>` refs
(see below), so the version of catapult that runs in CI matches what's
checked into the submodule.

Add a `catapult.toml` at the app repo root (copy
[catapult.toml.example](catapult.toml.example) and edit).

Add app-specific files at the app repo root:
- `<AppName>.entitlements` and `<AppName>-appstore.entitlements`
  (see [entitlements-direct.example](entitlements-direct.example)
  and [entitlements-appstore.example](entitlements-appstore.example))
- `cask.rb` if shipping via Homebrew
  (see [cask.rb.example](cask.rb.example))
- `.env` for local secrets (copy `catapult/env.example` to `.env`)
- `PrivacyInfo.xcprivacy` if shipping to the App Store, copied into
  `Contents/Resources` of App Store builds
- `Licenses/` for third-party notices that must ship with the binary, copied
  into `Contents/Resources/Licenses`. Sparkle's is added there automatically.

### Local use

For a full release, use the orchestration script — it runs the same flow as
the CD workflow:

```sh
./catapult/release.sh                                  # s3 + homebrew (default)
./catapult/release.sh 1.2.3                            # explicit version
./catapult/release.sh --channels s3,homebrew,appstore  # all channels
```

Individual scripts are also available if you need to run just one step:

```sh
./catapult/build.sh                # direct distribution (DMG)
./catapult/build_appstore.sh       # App Store .pkg
./catapult/verify_appstore.sh      # post-build sanity checks
./catapult/upload.sh               # push DMG/appcast to S3, record the release
./catapult/upload_appstore.sh      # upload .pkg to App Store Connect
./catapult/push_homebrew.sh        # update tap, optionally --pull-request
```

All scripts source `.env` from beside `catapult.toml` for local secrets.

For a development copy of a Swift or Tauri macOS app, `dev.sh` runs the same
bundle steps as `build.sh` in the debug configuration (`CONFIG=release` for the
other), with no DMG, notarization, updater bundle, timestamp or hardened
runtime. It signs once in `build/`, with `<SLUG>_SIGNING_IDENTITY` or else the
first Apple Development identity, and the direct entitlements, so a sandboxed
app shares the release's container. Then it installs the app to `/Applications`
and opens it.

```sh
./catapult/dev.sh                    # build, sign, install and open
./catapult/dev.sh --target desktop   # one of several [targets]
./catapult/dev.sh --no-launch        # install without opening
./catapult/dev.sh --no-install       # build and sign only
```

> **Sparkle parity.** Declaring `[sparkle]` in `catapult.toml` enables embedding
> + signing in the direct build, but you must also `import Sparkle` in your
> `Package.swift` and wire `SPUStandardUpdaterController` into your app. If
> the framework isn't a Swift Package dependency, the build script logs a
> warning and continues without embedding.

### GitHub Actions

Catapult ships one reusable workflow — `release.yml` — for the release
pipeline. Pin to the same full SHA as your submodule (never `@main`):

```yaml
# .github/workflows/cd.yml
name: CD
on:
  push:
    tags: ['*.*.*']
  workflow_dispatch:
jobs:
  release:
    uses: douglaslassance/catapult/.github/workflows/release.yml@<full-sha>
    secrets: inherit
    with:
      channels: "s3,homebrew"   # or "s3,appstore,homebrew"
      # platform: desktop       # Compose or Tauri apps, built on macOS, Windows and Linux
      # platform: ios           # with channels: "appstore"
      # platform: android       # with channels: "play"
      # platform: mobile        # Tauri on iOS and Android, with channels: "appstore,play"
```

When bumping the submodule SHA, update the `uses:` line to match.

For a repo with several targets, pass `target: "desktop"` and trigger on that
target's tags, as in `tags: ['desktop-*.*.*']`.

The Android job signs the way a local build does, through a `keystore.properties`
beside `catapult.toml`. In CI it writes that file from `ANDROID_KEYSTORE` (the
base64 `.jks`), `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and
`ANDROID_KEY_PASSWORD`, with `storeFile` as an absolute path.

A desktop app that needs more Linux packages than Tauri's lists them as
`build.linux_packages`, and the Linux leg installs them with apt.

A Tauri or Cargo desktop app with `cache.bucket` keeps its compiles in that R2
bucket, under `kache/`, through [kache](https://github.com/kunobi-ninja/kache).
Its next release, and every other app's, reuses the crates it compiled on the
same runner. Only a version tag on the default branch adds to it. The legs run
the kache release `KACHE_RELEASE` names and sign in with `CLOUDFLARE_API_TOKEN`
and `S3_ACCOUNT_ID`. Without them the cache is off and the build carries on.

### GitHub releases

The `github` channel attaches the build to the GitHub release of the tag being
released, creating the release (with empty notes, and marked a pre-release for a version
such as `1.2.0-rc.1`) when the tag has none. The apps read a release's notes
from its commits rather than from the release. Locally,
`./catapult/release.sh 1.2.3 --channels github` uploads what this host built
with `gh`. In GitHub Actions every host builds first and the `github-release`
job attaches all of it at once, so a release never shows one platform without
the others. The `.sha256` files stay out of the release, since GitHub keeps
every asset's SHA-256 itself (the `digest` of each asset in its API). The
calling workflow grants it `contents: write`:

```yaml
permissions:
  contents: write
jobs:
  release:
    uses: douglaslassance/catapult/.github/workflows/release.yml@<full-sha>
    with:
      channels: "github"        # or "github,s3,homebrew" to also publish to the bucket and the tap
      platform: desktop
```

The release goes to the calling repository in CI, else to `[github] repository`
or the repository `gh` finds from the checkout.

A repository that builds its own artifacts can still publish through Catapult.
A `catapult.toml` with only `[app]
name` and `slug`, and no `[build]`, is enough for
`./catapult/upload_github.sh <version> <file>...`.

### Release notes

Every channel but GitHub publishes the same notes. TestFlight's "What to
Test", Google Play, the Sparkle appcast and the Tauri updater manifest all take
them from `catapult_release_notes` in `config.sh`, so changing that one
function changes them everywhere. Today they list the subject of each commit
since the previous tag (the release's last 20 without one), one `- ` line each,
leaving out merges and version bumps. Play keeps the whole lines that fit its
500 characters.

An appcast whose `[sparkle] release_notes_url` is set carries no notes. Every
item, earlier ones included, links to that address instead, for a server that
builds them when Sparkle asks. Served as `text/markdown`, they need Sparkle 2.9.

Only commits touching `[notes] paths` count, else the app's path, so CI, docs
and other targets stay out of them. List any shared code the app builds from
beside its own folder. `./catapult/release_notes.sh 1.2.3` prints a release's
notes without publishing anything.

```toml
[notes]
paths = ["mobile", "Shared"]   # relative to catapult.toml
```

### Several apps in one repo

One `catapult.toml` can release several apps, say a Mac app and an iOS app that
share a name and bundle ID. Shared settings stay at the top level, and each app
gets a `[targets.<name>]` holding the same tables, which win over the shared ones.

```toml
[app]
name      = "MyApp"
bundle_id = "com.example.myapp"

[targets.desktop.app]
path       = "desktop"        # the app's folder, beside catapult.toml
tag_prefix = "desktop-"

[targets.desktop.build]
arch = "arm64"

[targets.mobile.app]
path       = "mobile"
tag_prefix = "mobile-"

[targets.mobile.build]
kind     = "xcodeproj"
platform = "ios"
```

`./catapult/release.sh --target desktop` (or `CATAPULT_TARGET=desktop`) runs
from the target's folder, so its paths resolve there. Only tags with its prefix
count as its releases, and the prefix is dropped from the version, so
`desktop-1.2.3` ships as 1.2.3. `.env` stays beside `catapult.toml`.

### Scope: release, not CI

Catapult is a **release** framework, not a CI framework. Each app implements
its own `ci.yml` (lint / build / test) — Swift apps want different tooling
than Tauri apps, and forcing a shared CI shape ends in conditionals. The
release pipeline is genuinely shared (codesign + notarize + DMG + upload +
homebrew are identical per app); CI isn't.

## `catapult.toml` schema

```toml
[app]
name        = "MyApp"                       # display + .app + executable
slug        = "myapp"                       # url/filename segment
bundle_id   = "com.example.myapp"
team_id     = "556XHQJK3G"
developer   = "Douglas Lassance"           # signing identity name
homepage    = "https://example.com/myapp"
description = "Leverageable tagging"
category    = "public.app-category.productivity"
min_macos   = "13.0"
# publisher = "Example"                     # a cargo MSI's manufacturer, else bundle_id's second part

[build]
kind          = "swift"                    # "swift", "tauri", "cargo", "xcodeproj", "gradle" or "compose"
arch          = "arm64"
target_triple = "aarch64-apple-darwin"
swift_target  = "App"                      # SPM target name (swift only)
# app_intents = true                       # for an app with App Intents: ship the metadata Siri reads (swift only)
# For Tauri: package_manager = "bun" | "pnpm" | "yarn" | "npm",
#            platform = "desktop" for Windows and Linux too (no arch or target_triple),
#            linux_packages = ["libasound2-dev"] for apt packages the Linux build needs
# For Cargo: executable = "myapp" (the binary), package = "myapp" (cargo -p, optional), no arch or swift_target,
#            platform = "desktop" for Windows and Linux too (no target_triple), linux_packages as for Tauri,
#            windows_icon = "icons/icon.ico" for the MSI
# For Compose: gradle_module = "composeApp", icon_assets = "composeApp/icons/Assets.car",
#              linux_icon = "composeApp/icons/icon.png" (no arch or target_triple)

# Optional sections — presence enables the channel
[sparkle]
feed_url = "https://example.com/myapp/myapp.xml"
release_notes_url = "https://example.com/myapp/releases.md"   # optional, linked instead of embedded

[s3]
bucket_prefix         = "myapp"
appcast_filename      = "myapp.xml"
download_url_template = "https://example.com/myapp/download/{version}/{target}"

[homebrew]
cask_name = "myapp"

[github]
repository = "example/myapp"               # optional, else the CI repository or the checkout's

[cache]
bucket = "example"                         # a Rust desktop app's R2 build cache, under kache/

[notes]
paths = ["Sources", "Shared"]              # what the release notes cover, else app.path

[appstore]
non_exempt_encryption = false

[plist.usage_descriptions]
NSDocumentsFolderUsageDescription = "MyApp needs access to your Documents folder."
```

See [catapult.toml.example](catapult.toml.example) for the
full annotated schema, including optional overrides.

## Required secrets

| Channel | Env var (local + CI) | Purpose |
|---------|----------------------|---------|
| s3      | `APPLE_SIGNING_IDENTITY` | "Developer ID Application: ..." string |
| s3      | `NOTARIZATION_KEY`, `NOTARIZATION_KEY_ID`, `NOTARIZATION_ISSUER_ID` | notarytool API key (base64 .p8) |
| s3      | `S3_ACCOUNT_ID`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`, `S3_BUCKET_NAME` | S3-compatible bucket credentials |
| s3      | `S3_PUBLIC_URL`, `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ZONE_ID`, `RELEASE_API_URL`, `RELEASE_API_TOKEN` | optional: Cloudflare cache purge, release record |
| sparkle | `SPARKLE_PUBLIC_KEY`, `SPARKLE_PRIVATE_KEY` | EdDSA key pair (private base64) |
| homebrew | `HOMEBREW_TAP_URL` | tap repo URL (defaults to Homebrew/homebrew-cask) |
| homebrew | `HOMEBREW_TAP_ACCESS_TOKEN` | GH personal access token for tap push |
| github (local) | `GH_TOKEN`, or `gh auth login` | a token that can write the app's releases (CI uses the workflow's own) |
| appstore (CI) | `APPSTORE_CERT`, `APPSTORE_CERT_PASSWORD` | Apple Distribution cert (base64 .p12) |
| appstore (CI) | `INSTALLER_CERT`, `INSTALLER_CERT_PASSWORD` | Mac Installer Distribution cert |
| appstore (CI) | `PROVISIONING_PROFILE_B64` | base64 .provisionprofile |
| appstore (iOS, CI) | `IOS_DEVELOPMENT_CERT`, `IOS_DEVELOPMENT_CERT_PASSWORD` | optional: Apple Development cert (base64 .p12) that archives reuse, so runs stop creating one each |
| play    | `PLAY_SERVICE_ACCOUNT_JSON` | Google Play service account key (base64 JSON) |
| play (CI) | `ANDROID_KEYSTORE`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD` | upload key (base64 .jks), written to `keystore.properties` |
| s3 (desktop on Windows) | `WINDOWS_CERTIFICATE`, `WINDOWS_CERTIFICATE_PASSWORD` | optional: Authenticode certificate (base64 .pfx) that signs the MSI |
| s3 (Tauri) | `TAURI_SIGNING_PRIVATE_KEY`, `TAURI_SIGNING_PRIVATE_KEY_PASSWORD` | updater signing key, needed on every host |
| cache (CI) | `CLOUDFLARE_API_TOKEN`, `S3_ACCOUNT_ID` | a token with R2 access, and the account of `cache.bucket` |

For local builds: `APPSTORE_CERT` / `INSTALLER_CERT` / provisioning profile
should already be in your keychain and `~/Library/MobileDevice/Provisioning Profiles/`.

## Requirements

- macOS with Xcode command-line tools
- Python 3.11+ (`brew install python@3.12` if your system Python is older)
- For uploads: `awscli`, `gh`, `brew` (auto-installed by scripts when missing)
- For Android: a JDK (Gradle and `jarsigner`) and `openssl`
- For Compose desktop apps: a JDK 17+ on every host, Git Bash and the Windows
  SDK's `signtool` on Windows (where `python` will do for Python), and `curl`
  on Linux to fetch appimagetool
- For Tauri desktop apps: Rust and the app's package manager on every host, Git
  Bash and `signtool` on Windows, and Tauri's Linux build dependencies
  (WebKitGTK 4.1 and friends) on Linux

## Working on catapult

Pull requests run [ci.yml](.github/workflows/ci.yml): shellcheck, shfmt,
ruff, actionlint, and a smoke test that loads the example config. To run the
same checks before pushing:

```sh
shellcheck -x ./*.sh
shfmt --diff ./*.sh            # settings come from .editorconfig; -w to fix
ruff check . && ruff format --check .
actionlint
```
