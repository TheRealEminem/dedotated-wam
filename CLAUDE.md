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

- `Sources/WamCore`: no UI. Samplers, `WamSettings`, `AppCatalog`, `ProcessCatalog`, `TriagePlanner` and `TriageEngine`. Anything that decides what gets closed belongs here and gets a test. Also the task manager groundwork: `ProcessCPU.swift` (per-process CPU and its history), `Disk.swift` (volumes, disk speed, swap), `Cleaner.swift`, `Thermal.swift` and `SMC.swift` (temperatures, throttling and the record of when it starts).
- `Sources/DedotatedWam`: AppKit status item and popover, SwiftUI views, `Monitor` (sampling loop and the only place apps are closed automatically). `DetailsView.swift` is the window behind the popover (CPU, Storage, Heat), `Charts.swift` draws its charts by hand, `CleanerView.swift` is the cleaner's screen and model.

## Rules that matter

- Auto-close must default to off (`WamSettings.mode`), and a test pins this.
- CPU (`showCPU`) and the extra tools (`showExtras`) default to off for fresh installs and on when an upgrade is missing those settings. Auto-close UI is always shown while `mode != .off`. Tests pin these rules.
- macOS memory pressure "Warning" alone must not trigger closing by default (`softOnPressureWarning`): a busy Mac sits at Warning for hours while working fine. A test pins this too.
- After any change to what gets closed or how, run `Scripts/drill.sh`. It is the only check that closes real processes, and it may close only its own throwaway targets.
- The sampling and triage loop runs on its own queue, not the main thread, so it keeps working when the UI is starved. Keep UI work out of `Monitor.tick`.
- Keep the idle footprint small: the popover and settings views are created on open and dropped on close.
- The catalog (`AppCatalog.swift`) is generic. Nothing about a particular person or machine goes in the repo; personal choices live in `~/Library/Application Support/DedotatedWam/settings.json`.
- When unsure which tier an app belongs in, pick the more protective one.
- A rule can name a background process instead of an app. It is an `AppRule` whose `bundleID` starts with `process:`; use `AppRule.process(named:)` and `processName`, never build the string by hand.
- The cleaner deletes files, so: never call `Cleaner.clean` on a real home folder while developing or testing. Tests and previews use a temporary folder with a pretend home inside it; the read-only `scan` may be run for real. The catalog holds only things that are rebuilt or downloaded again, `CleanerItem` has no public initializer on purpose (only a scan can make one), and `clean` re-checks every item at the moment of removal. Any new category needs a one-sentence reason it is safe and a test.
- `PSCPUSource` starts `/bin/ps` to name root's processes. It runs only while the details window is open (`Monitor.watchingDetails`), never in the always-on loop.
- Private interfaces (the HID temperature sensors, the SMC, the responsible-pid call) are looked up at run time and a failure means "no reading", never a crash. The SMC is only ever read. A temperature the code cannot be sure of is left out, never estimated.
- Temperatures default to Celsius (`WamSettings.temperatureUnit`), whatever the Mac's region; a test pins this.
- The heavier readings in `Snapshot` (timelines, the sensor list, swap files) are filled only while the details window is open. Keep it that way: the idle app is about 16 MB and 1% of a core.
- Quit buttons in the popover must soft-lock anything protected (`WamSettings.isProtected`, `RunningProcess.isProtected`): a second, explicit click, never one.

## Checking UI changes

- `--render-previews <folder>` draws every menu bar style, the popover and General settings into PNGs with made-up data. The first-run versions end in `-basic.png`. The versions with all features enabled keep their original names, as do the details tabs, cleaner and other settings tabs.
- `--print-snapshot` prints live readings and the current closing order, then CPU users, heat, storage and what the cleaner would offer (it only looks).
- `--open-details cpu|storage|heat` opens the details window at launch, for a look at the real window with live data.
- `--drill <bundle id | process:name> ...` runs the real monitor as if memory were critical, with in-memory settings that list only those targets. Use it through `Scripts/drill.sh`.
- `WAM_DEBUG=1` prints where the status item landed, which tells "hidden by a menu bar manager" from "not drawn".

## Download page and releases

- `docs/` is the public download page (GitHub Pages, from `main`). One file, `docs/index.html`, with its own look: black circuit board, gold contacts, LED meter. Screenshots there must come from `--render-previews`, never from the live app, and never the Priorities tab, which lists the real installed apps.
- The page's button links to `releases/latest/download/DedotatedWam.dmg`, so every release must carry that file as well as the versioned one and its `.sha256`. `Scripts/build-app.sh --dmg` makes all three.
- Before a release: bump both versions in `Resources/Info.plist`, run `Scripts/test.sh` and `Scripts/drill.sh`, then build the disk image.

## CI

- `.github/workflows/test.yml` runs `core-tests` and `windows-build` in parallel on pull requests and pushes to any branch that change `windows/**` or the workflow itself.
- `.github/workflows/release.yml` (Windows build) runs on manual dispatch. The `plan` job selects x64, arm64, or both, and `build` packages and smoke-tests each selected target before uploading the NSIS installer. Start an x64 test build with `gh workflow run release.yml -f platforms=windows-x64`.
- The Windows app itself can only be built and tested on the Windows runners. The pure Rust core tests also run on Linux.
- The macOS app still has no CI. `Scripts/drill.sh` opens real apps and must only run on a Mac with a logged-in user. Never run it on a CI runner.

## Windows

- `windows/` is a Rust workspace. `core/` holds portable rules and tests, `app/` holds the Tauri 2 tray app, and `ui/` holds its static popover.
- Run `cargo test --manifest-path windows/Cargo.toml -p wam-core` from the repository root. From `windows/app`, use `npx --yes @tauri-apps/cli@2 dev` or `npx --yes @tauri-apps/cli@2 build --target <triple>`. Use `dedotated-wam --self-test --self-test-out <path>` for a headless sample.
- Keep first run simple with CPU off by default. A protected app or process needs two explicit clicks for either quit action. Create the popover on open and destroy it on close. Auto-close is outside the first Windows version.
- Building the Windows installer and testing live Win32 behavior require a Windows runner. The portable core and the macOS development fallback can be checked locally.
