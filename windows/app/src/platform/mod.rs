#[cfg(not(windows))]
mod fallback;
#[cfg(windows)]
mod windows;

#[cfg(not(windows))]
pub use fallback::{close_processes, Sampler};
#[cfg(windows)]
pub use windows::{attach_parent_console, close_processes, Sampler};

use serde::Serialize;
#[cfg(windows)]
use sysinfo::System;
use wam_core::{Process, Severity};

#[derive(Clone, Serialize)]
pub struct Memory {
    pub total_bytes: u64,
    pub available_bytes: u64,
    pub free_bytes: Option<u64>,
    pub compressed_bytes: Option<u64>,
    pub commit: Option<Commit>,
}

impl Memory {
    pub fn used_bytes(&self) -> u64 {
        self.total_bytes - self.available_bytes
    }

    pub fn used_percent(&self) -> f64 {
        self.used_bytes() as f64 * 100.0 / self.total_bytes as f64
    }

    pub fn severity(&self) -> Severity {
        let (committed, limit) = self
            .commit
            .as_ref()
            .map_or((0, 0), |commit| (commit.used_bytes, commit.limit_bytes));
        Severity::from_memory(self.used_bytes(), self.total_bytes, committed, limit)
    }
}

#[derive(Clone, Serialize)]
pub struct Commit {
    pub used_bytes: u64,
    pub limit_bytes: u64,
}

#[derive(Clone, Default, Serialize)]
pub struct Cpu {
    pub total: Option<f32>,
    pub cores: Vec<f32>,
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub struct ProcessIdentity {
    pub pid: u32,
    pub started_at: u64,
}

pub struct SampledProcess {
    pub process: Process,
    pub identity: Option<ProcessIdentity>,
    pub can_quit: bool,
}

impl SampledProcess {
    fn new(
        process: Process,
        identity: Option<ProcessIdentity>,
        can_open_for_quit: impl FnOnce(ProcessIdentity) -> bool,
    ) -> Self {
        let can_quit = process.pid != std::process::id() && identity.is_some_and(can_open_for_quit);
        Self {
            process,
            identity,
            can_quit,
        }
    }
}

pub struct ProcessSurvey {
    pub processes: Vec<SampledProcess>,
    pub compressed_bytes: Option<u64>,
}

#[derive(Default)]
pub struct CloseReport {
    pub affected: usize,
    pub failed: usize,
}

#[cfg(windows)]
fn cpu_cores(system: &mut Option<System>, requested: bool) -> Vec<f32> {
    if !requested {
        *system = None;
        return Vec::new();
    }
    let system = system.get_or_insert_with(System::new);
    system.refresh_cpu_usage();
    system.cpus().iter().map(sysinfo::Cpu::cpu_usage).collect()
}

pub const QUIT_UNAVAILABLE: &str = if cfg!(windows) {
    "Access denied or the process has exited"
} else {
    "Process quitting is available on Windows"
};
