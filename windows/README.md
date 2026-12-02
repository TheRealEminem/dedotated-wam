# Dedotated Wam for Windows

Dedotated Wam shows memory usage in the notification area. Left-click the meter for memory pressure, commit charge, recent usage and the eight biggest apps or processes. Right-click to open settings or quit the monitor. CPU usage is off until you enable it in Settings.

## Build and run on Windows

Install Rust with the MSVC toolchain, the Visual Studio C++ Build Tools and Windows SDK, Microsoft Edge WebView2, and Node.js for the Tauri CLI. The frontend is plain HTML, CSS and JavaScript.

From the repository root:

```powershell
cd windows/app
npx --yes @tauri-apps/cli@2 dev
npx --yes @tauri-apps/cli@2 build
```

For an explicit NSIS installer architecture, install the corresponding Rust target and C++ build tools, then run one of these commands from `windows/app`:

```powershell
npx --yes @tauri-apps/cli@2 build --target x86_64-pc-windows-msvc
npx --yes @tauri-apps/cli@2 build --target aarch64-pc-windows-msvc
```

Targeted installers land under `windows/target/<triple>/release/bundle/nsis/`. Settings are stored in `%APPDATA%\DedotatedWam\settings.json`.

## Verify

From the repository root, run the platform-independent rules and grouping tests:

```powershell
cargo test --manifest-path windows/Cargo.toml -p wam-core
```

Run the executable with `--self-test` to sample real memory and running processes once and print JSON without initializing the tray or window. It exits nonzero if sampling or writing fails. For scripts on Windows, use the output file and wait for the GUI-subsystem executable to exit:

```powershell
$run = Start-Process -FilePath .\dedotated-wam.exe -ArgumentList '--self-test --self-test-out sample.json' -PassThru -Wait
if ($run.ExitCode -ne 0) { throw "Dedotated Wam self-test failed" }
Get-Content sample.json | ConvertFrom-Json
```

The macOS development build can show real memory and process groups through sysinfo. Commit charge, compression, and process quitting are Windows features. Windows uses an available-memory total when the standby and free lists cannot be read separately. A process's total working set is used on Windows builds where private working set is unavailable. [Microsoft memory counters](https://learn.microsoft.com/en-us/windows/win32/api/psapi/ns-psapi-process_memory_counters_ex2)

Polite quit sends a close request to visible top-level windows owned by the selected processes. A Windows app whose window belongs to a separate host may appear windowless.

Auto-close, storage, cleaner, heat and battery features are outside this release.
