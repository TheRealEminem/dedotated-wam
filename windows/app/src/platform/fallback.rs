use super::{
    CloseReport, Cpu, Memory, ProcessIdentity, ProcessSurvey, SampledProcess, QUIT_UNAVAILABLE,
};
use std::io;
use sysinfo::{ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};
use wam_core::Process;

#[derive(Default)]
pub struct Sampler {
    system: System,
    processes: Option<System>,
}

impl Sampler {
    pub fn memory(&mut self) -> io::Result<Memory> {
        self.system.refresh_memory();
        let total = self.system.total_memory();
        if total == 0 {
            return Err(io::Error::other("Physical memory totals are unavailable"));
        }
        let available = self.system.available_memory().min(total);
        Ok(Memory {
            total_bytes: total,
            available_bytes: available,
            free_bytes: Some(self.system.free_memory().min(available)),
            compressed_bytes: None,
            commit: None,
        })
    }

    pub fn cpu(&mut self, enabled: bool, per_core: bool) -> Cpu {
        if !enabled {
            return Cpu::default();
        }
        self.system.refresh_cpu_usage();
        let cores = if per_core {
            self.system
                .cpus()
                .iter()
                .map(sysinfo::Cpu::cpu_usage)
                .collect()
        } else {
            Vec::new()
        };
        Cpu {
            total: Some(self.system.global_cpu_usage()),
            cores,
        }
    }

    pub fn processes(&mut self) -> io::Result<ProcessSurvey> {
        let system = self.processes.get_or_insert_with(System::new);
        system.refresh_processes_specifics(
            ProcessesToUpdate::All,
            true,
            ProcessRefreshKind::nothing()
                .with_memory()
                .with_exe(UpdateKind::OnlyIfNotSet),
        );
        let processes = system
            .processes()
            .values()
            .map(|process| {
                let pid = process.pid().as_u32();
                SampledProcess::new(
                    Process {
                        pid,
                        parent_pid: process.parent().map(sysinfo::Pid::as_u32),
                        name: process.name().to_string_lossy().into_owned(),
                        exe_path: process
                            .exe()
                            .map(|path| path.to_string_lossy().into_owned()),
                        memory_bytes: process.memory(),
                        has_window: false,
                    },
                    Some(ProcessIdentity {
                        pid,
                        started_at: process.start_time(),
                    }),
                    |_| false,
                )
            })
            .collect::<Vec<_>>();
        if processes.is_empty() {
            return Err(io::Error::other("Process list is unavailable"));
        }
        Ok(ProcessSurvey {
            processes,
            compressed_bytes: None,
        })
    }

    pub fn close_details(&mut self) {
        self.processes = None;
    }
}

pub fn close_processes(_: &[ProcessIdentity], _: bool, _: bool) -> io::Result<CloseReport> {
    Err(io::Error::new(io::ErrorKind::Unsupported, QUIT_UNAVAILABLE))
}
