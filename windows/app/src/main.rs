#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod monitor;
mod platform;
mod popover;
mod preferences;
mod quit;
mod tray;

fn main() -> std::process::ExitCode {
    if let Some(result) = monitor::self_test_args(std::env::args_os().skip(1)) {
        if let Err(error) = result {
            eprintln!("Self-test failed: {error}");
            return std::process::ExitCode::FAILURE;
        }
        return std::process::ExitCode::SUCCESS;
    }

    match popover::run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("Dedotated Wam: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}
