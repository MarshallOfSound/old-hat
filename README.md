<img src="Resources/AppIcon.svg" width="96" alt="">

# Old Hat

A menu bar app that gives your Mac's apps a deadline to update, then stops them opening until they do.

**[Download](../../releases/latest/download/OldHat.zip)** · macOS 26 or later · Apple silicon

Unzip it, move it to Applications and open it. It keeps itself up to date.

## How it finds updates

Sources are tried in order:

1. A custom address you set for the app
2. Mac App Store lookup, for App Store apps
3. The update feed declared inside the app (Sparkle `SUFeedURL`, electron-builder `app-update.yml`)
4. `Resources/Sources.json`: the vendor's own appcast, JSON, manifest, download redirect or GitHub releases
5. The Homebrew registry's public JSON, for apps with no usable vendor feed (can be turned off)

Homebrew is never run and never installs anything.

## macOS

macOS is listed like an app, using the [SOFA](https://sofa.macadmins.io) feed. It follows your deadline but can
only remind you. Only updates within your current major version count.

## Rules

- The clock starts at the oldest update you've missed, so frequent releases don't reset it.
- It never starts before Old Hat first saw the app, so installing Old Hat locks nothing immediately.
- Unclear version comparisons, betas and failed checks never cause a block.
- Apps already open when a deadline passes are left alone.
- A blocked app can be opened for 15 minutes to update itself, three times a day.

## Updating

**Update** downloads the vendor's latest version and swaps it in. A download is installed only if its
signature is intact, it satisfies the installed app's own designated requirement and Team ID, Gatekeeper
accepts it, and it's newer. The old version goes to the Trash. Running apps are asked to quit first, never
forced.

Apps that come as a `.pkg`, are system-owned, or have system extensions or daemons (Santa) can't be swapped.
Old Hat downloads their installer and checks that it's notarized and carries the app's Team ID. One
approval in macOS's administrator prompt (Touch ID or password) then installs it with no windows: a root script
copies the package out of reach, repeats the checks, and runs Apple's `installer`. Builds without a Developer ID
signature get a malware warning in that prompt, so they use `sudo` if its Touch ID support is on.
Otherwise, or if it needs a restart, it opens in macOS's Installer for you to approve. App Store apps and apps with their own launcher (Discord) are sent to
their own updater, and anything without a usable download to its download page.

## Limits

- Normally a blocked app is closed as it starts, so it may appear for a moment, and quitting Old Hat turns
  blocking off. See the next section for the stricter way.
- Command-line tools aren't covered.

## Stopping apps before they open

**Stop apps before they open** turns on a small system extension that uses Apple's Endpoint Security. macOS asks it
before starting a blocked app, so none of the app's code runs. It keeps working when Old Hat isn't open, and
needs two approvals: the extension itself, and Full Disk Access, which macOS requires for this.

It's built to fail safely:

- macOS consults it only about apps with a deadline. Nothing else is ever held up.
- A rule names one exact build by its code directory hash, so an updated app opens straight away.
- It refuses rules for anything that's part of macOS or isn't inside an app.
- If it stops responding, apps open.
- It takes rules only from Old Hat, checked by code signature, and each user's rules apply only to them.

It's included only in builds signed with two Developer ID provisioning profiles: `app.oldhat.mac` with System
Extension, and `app.oldhat.mac.blocker` with Endpoint Security, which Apple has to approve. Without them
the setting doesn't appear.

## Building

    ./build.sh            # needs Xcode 26 or later; produces "build/Old Hat.app"
    swift test
    "build/Old Hat.app/Contents/MacOS/OldHat" --check   # print every app's status

The icon is drawn in `tools/make_icon.py`, which writes the layered `AppIcon.icon` (open it in Icon Composer) and
a flat `AppIcon.svg`.

## Releasing

Push a tag on `main`: `v1.2.0` for everyone, or `v1.2.0-beta.1` for people who turned on **Get beta versions**.
`.github/workflows/release.yml` tests and builds it, waits for approval, then signs, notarizes and publishes it.

Old Hat checks this repository's releases every four hours. It installs a new one only if it's newer, notarized
and signed by the same developer, and reopens itself when no window is open.

The workflow needs a `release` environment with these secrets: `SIGNING_CERTIFICATE`, `KMS_KEY_VERSION`,
`WORKLOAD_IDENTITY_PROVIDER` and `NOTARY_SECRET`. `APP_PROFILE` and `BLOCKER_PROFILE` (base64) are optional and
add the extension described above. To make a signed build without publishing, see `tools/release.sh`.

## Refreshing Sources.json

    tools/build_sources.py CASK_JSON CASK_CHECKOUT Resources/Sources.json

`CASK_JSON` is https://formulae.brew.sh/api/cask.json and `CASK_CHECKOUT` is a clone of
Homebrew/homebrew-cask. Vendor feeds are kept only if their live answer matches the known current
version; GitHub entries are matched by tag format instead. Hand-written entries are in `tools/curated.json`.

    tools/installomator.py LABELS_DIR Resources/Sources.json

Run this second. It reads (never runs) the labels in Installomator's `fragments/labels` and adds developer Team
IDs, missing links and GitHub-hosted apps. A label is used only when it clearly describes the same vendor. If an
installed app's Team ID isn't one of those listed, Old Hat won't update it automatically.

## License

MIT. The app list is derived from homebrew-cask and Installomator; see `THIRD_PARTY_NOTICES`.
