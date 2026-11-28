# Dedotated Wam

macOS menu bar app: CPU and memory meters, plus automatic closing of apps under memory pressure.

## Build

- Built with SwiftPM and the Command Line Tools only. There is no Xcode project; do not add one.
- `Scripts/build-app.sh --run` builds, signs (ad hoc) and restarts the app. `Scripts/test.sh` runs the tests.
- `Scripts/build-app.sh --dmg` builds for Apple silicon and Intel and packs `dist/DedotatedWam-<version>.dmg` with its checksum. The version comes from `Resources/Info.plist`.
- Use `Scripts/test.sh`, not a bare `swift test`: without Xcode, `swift test` intermittently fails with "plugin for module 'TestingMacros' not found". The script passes the plugin folder explicitly.
- Do not use `@State`. In the current SDK it is a macro whose plugin ships only with full Xcode, so it fails to compile here. Use `@Local` (`Sources/DedotatedWam/Local.swift`) instead.
- Swift language mode is 5 on purpose (`Package.swift`).

## Layout

- `Sources/WamCore`: no UI. Samplers, `WamSettings`, `AppCatalog`, `ProcessCatalog`, `TriagePlanner` and `TriageEngine`. Anything that decides what gets closed belongs here and gets a test.
- `Sources/DedotatedWam`: AppKit status item and popover, SwiftUI views, `Monitor` (sampling loop and the only place apps are closed automatically).

## Rules that matter

- Auto-close must default to off (`WamSettings.mode`), and a test pins this.
- macOS memory pressure "Warning" alone must not trigger closing by default (`softOnPressureWarning`): a busy Mac sits at Warning for hours while working fine. A test pins this too.
- After any change to what gets closed or how, run `Scripts/drill.sh`. It is the only check that closes real processes, and it may close only its own throwaway targets.
- The sampling and triage loop runs on its own queue, not the main thread, so it keeps working when the UI is starved. Keep UI work out of `Monitor.tick`.
- Keep the idle footprint small: the popover and settings views are created on open and dropped on close.
- The catalog (`AppCatalog.swift`) is generic. Nothing about a particular person or machine goes in the repo; personal choices live in `~/Library/Application Support/DedotatedWam/settings.json`.
- When unsure which tier an app belongs in, pick the more protective one.
- A rule can name a background process instead of an app. It is an `AppRule` whose `bundleID` starts with `process:`; use `AppRule.process(named:)` and `processName`, never build the string by hand.
- Quit buttons in the popover must soft-lock anything protected (`WamSettings.isProtected`, `RunningProcess.isProtected`): a second, explicit click, never one.

## Checking UI changes

- `--render-previews <folder>` draws every menu bar style, the popover and each settings tab into PNGs with made-up data.
- `--print-snapshot` prints live readings and the current closing order.
- `--drill <bundle id | process:name> ...` runs the real monitor as if memory were critical, with in-memory settings that list only those targets. Use it through `Scripts/drill.sh`.
- `WAM_DEBUG=1` prints where the status item landed, which tells "hidden by a menu bar manager" from "not drawn".

## Download page and releases

- `docs/` is the public download page (GitHub Pages, from `main`). One file, `docs/index.html`, with its own look: black circuit board, gold contacts, LED meter. Screenshots there must come from `--render-previews`, never from the live app, and never the Priorities tab, which lists the real installed apps.
- The page's button links to `releases/latest/download/DedotatedWam.dmg`, so every release must carry that file as well as the versioned one and its `.sha256`. `Scripts/build-app.sh --dmg` makes all three.
- Before a release: bump both versions in `Resources/Info.plist` and run `Scripts/test.sh` and `Scripts/drill.sh`. Pushing the tag builds and publishes the disk image (see CI); `Scripts/build-app.sh --dmg` still builds it by hand.

## CI

GitHub Actions, in `.github/workflows`. The repo is public, so runner minutes are free and the only cost is waiting.

- `test.yml` (**Test**) runs on every pull request and push to `main`, except when only `*.md`, `docs/` or `LICENSE` changed. Two jobs side by side on `macos-26`: **Unit tests** (`Scripts/test.sh`) and **Build and launch** (`Scripts/build-app.sh`, then `Scripts/smoke.sh`).
- `release.yml` (**Release**) runs when a `v*` tag is pushed, by hand, and on pull requests that touch packaging (`Scripts/build-app.sh`, `Scripts/smoke.sh`, `Resources/Info.plist`, `Package.swift` or the workflow itself). Jobs:
  - **Unit tests**.
  - **Universal disk image**: `Scripts/build-app.sh --dmg`, then checks that the app holds `arm64` and `x86_64` and that the three release files agree. On a tag it first checks the tag equals `v` + `CFBundleShortVersionString` and fails before building if not.
  - **Launch from the disk image**: mounts the image and runs `Scripts/smoke.sh` on the app inside, on `macos-15`, `macos-15-intel`, `macos-26`, `macos-26-intel` and `xcode-27` (GitHub's preview image for macOS 27).
  - **Publish the GitHub release**: tags only. Attaches `DedotatedWam.dmg`, `DedotatedWam-<version>.dmg` and its `.sha256`. It refuses to touch a release that already exists.
- Without a tag, a Release run is a test build: every check runs, nothing is published, and the disk image is the `disk-image` artifact on the run for 5 days.
- To release: bump both versions in `Resources/Info.plist`, run `Scripts/drill.sh` on a Mac, merge, then push the tag `v<version>`. The release gets generated notes; edit them on GitHub afterwards.
- `Scripts/smoke.sh [app]` is the launch check: signature, `--print-snapshot` and `--render-previews`. It closes nothing, so it is safe anywhere. If drawing takes over 90 seconds it stops and prints where the app is stuck.
- `macos-26-intel` runs the launch check with `--no-previews`: on that image the system icon service never answers, and the popover's app icons (`NSWorkspace.icon(forFile:)`, called while drawing) wait on it forever. Intel on macOS 15 draws everything.
- `Scripts/drill.sh` never runs in CI: it opens and closes real apps, so it needs a Mac with a logged-in user.
- The runners build with Xcode 26 (Swift 6.3, macOS 26 SDK), which is older than a Mac on macOS 27 with Swift 6.4. The code must compile with both. The older compiler gives up sooner on long arithmetic inside a closure ("unable to type-check this expression in reasonable time"): give the closure explicit types and split the expression.
- Runners have full Xcode, not just the Command Line Tools. `Scripts/test.sh` works with both; keep it that way instead of special-casing the workflows.
- Runner labels are pinned (`macos-26`, not `macos-latest`) so a new image is a deliberate change. GitHub has no macOS 14 runner, so macOS 15 is the oldest system the release is launched on.
