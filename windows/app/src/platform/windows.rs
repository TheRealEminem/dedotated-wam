use super::{
    cpu_cores, CloseReport, Commit, Cpu, Memory, ProcessIdentity, ProcessSurvey, SampledProcess,
};
use std::{
    collections::{HashMap, HashSet},
    io,
    mem::size_of,
    ptr,
    time::Instant,
};
use sysinfo::System;
use wam_core::Process;
use windows_sys::Win32::{
    Foundation::{
        CloseHandle, ERROR_INVALID_PARAMETER, ERROR_NO_MORE_FILES, FILETIME, HANDLE, HWND,
        INVALID_HANDLE_VALUE, LPARAM, WAIT_OBJECT_0, WAIT_TIMEOUT,
    },
    System::{
        Console::{AttachConsole, ATTACH_PARENT_PROCESS},
        Diagnostics::ToolHelp::{
            CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W,
            TH32CS_SNAPPROCESS,
        },
        Performance::{
            PdhAddEnglishCounterW, PdhCloseQuery, PdhCollectQueryData, PdhGetFormattedCounterValue,
            PdhOpenQueryW, PDH_CSTATUS_NEW_DATA, PDH_CSTATUS_VALID_DATA, PDH_FMT,
            PDH_FMT_COUNTERVALUE, PDH_FMT_DOUBLE, PDH_FMT_LARGE, PDH_HCOUNTER, PDH_HQUERY,
        },
        ProcessStatus::{
            K32GetPerformanceInfo, K32GetProcessMemoryInfo, PERFORMANCE_INFORMATION,
            PROCESS_MEMORY_COUNTERS, PROCESS_MEMORY_COUNTERS_EX2,
        },
        SystemInformation::{GetSystemTimeAsFileTime, GlobalMemoryStatusEx, MEMORYSTATUSEX},
        Threading::{
            GetActiveProcessorGroupCount, GetProcessTimes, GetSystemTimes, OpenProcess,
            QueryFullProcessImageNameW, TerminateProcess, WaitForSingleObject,
            PROCESS_ACCESS_RIGHTS, PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SYNCHRONIZE,
            PROCESS_TERMINATE,
        },
    },
    UI::WindowsAndMessaging::{
        EnumWindows, GetWindowThreadProcessId, IsWindowVisible, PostMessageW, WM_CLOSE,
    },
};

#[derive(Default)]
pub struct Sampler {
    free_pages: Option<PdhCounter>,
    free_probe_at: Option<Instant>,
    previous_cpu: Option<(u64, u64)>,
    multi_group_cpu: Option<PdhCounter>,
    multi_group_probe_at: Option<Instant>,
    cores: Option<System>,
}

impl Sampler {
    pub fn memory(&mut self) -> io::Result<Memory> {
        let mut status = MEMORYSTATUSEX {
            dwLength: size_of::<MEMORYSTATUSEX>() as u32,
            ..Default::default()
        };
        // Each Win32 structure is writable and initialized with the API's expected length.
        if unsafe { GlobalMemoryStatusEx(&mut status) } == 0 {
            return Err(io::Error::last_os_error());
        }
        if status.ullTotalPhys == 0 {
            return Err(io::Error::other("Physical memory totals are unavailable"));
        }
        let available = status.ullAvailPhys.min(status.ullTotalPhys);
        if self.free_pages.is_none()
            && self
                .free_probe_at
                .is_none_or(|probe| probe.elapsed().as_secs() >= 60)
        {
            self.free_probe_at = Some(Instant::now());
            self.free_pages = PdhCounter::open(r"\Memory\Free & Zero Page List Bytes");
        }
        let free_bytes = self.free_pages.as_ref().and_then(PdhCounter::bytes);
        if free_bytes.is_none() {
            self.free_pages = None;
        }
        Ok(Memory {
            total_bytes: status.ullTotalPhys,
            available_bytes: available,
            free_bytes: free_bytes.map(|bytes| bytes.min(available)),
            compressed_bytes: None,
            commit: commit(),
        })
    }

    pub fn cpu(&mut self, enabled: bool, per_core: bool) -> Cpu {
        let cores = cpu_cores(&mut self.cores, enabled && per_core);
        let total = if !enabled {
            self.previous_cpu = None;
            self.multi_group_cpu = None;
            self.multi_group_probe_at = None;
            None
        } else if unsafe { GetActiveProcessorGroupCount() } > 1 {
            // GetSystemTimes covers only the caller's primary group on these machines.
            if self.multi_group_cpu.is_none()
                && self
                    .multi_group_probe_at
                    .is_none_or(|probe| probe.elapsed().as_secs() >= 60)
            {
                self.multi_group_probe_at = Some(Instant::now());
                self.multi_group_cpu =
                    PdhCounter::open(r"\Processor Information(_Total)\% Processor Time");
            }
            self.multi_group_cpu.as_ref().and_then(PdhCounter::percent)
        } else {
            system_cpu_times().and_then(|(idle, total)| {
                let (previous_idle, previous_total) = self.previous_cpu.replace((idle, total))?;
                let elapsed = total.checked_sub(previous_total)?;
                let idle_elapsed = idle.checked_sub(previous_idle)?;
                (elapsed != 0)
                    .then(|| 100.0 * elapsed.saturating_sub(idle_elapsed) as f32 / elapsed as f32)
            })
        };
        Cpu { total, cores }
    }

    pub fn processes(&mut self) -> io::Result<ProcessSurvey> {
        let mut now = FILETIME::default();
        // Capture the time before taking the snapshot to reject a PID reused during enumeration.
        unsafe { GetSystemTimeAsFileTime(&mut now) };
        let snapshot = Handle::new(unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) })?;
        let visible_pids: HashSet<_> = visible_windows()?.into_iter().map(|(pid, _)| pid).collect();
        let mut entry = PROCESSENTRY32W {
            dwSize: size_of::<PROCESSENTRY32W>() as u32,
            ..Default::default()
        };
        if unsafe { Process32FirstW(snapshot.0, &mut entry) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut processes = Vec::new();
        let mut compressed_bytes = None;
        let mut path_buffer = vec![0_u16; 32_768];
        loop {
            let pid = entry.th32ProcessID;
            let name = String::from_utf16_lossy(
                entry
                    .szExeFile
                    .split(|&unit| unit == 0)
                    .next()
                    .unwrap_or_default(),
            );
            let handle = open_process(pid, PROCESS_QUERY_LIMITED_INFORMATION).ok();
            let started_at = handle.as_ref().and_then(process_start);
            if started_at.is_none_or(|started| started <= filetime(now)) {
                let exe_path = handle
                    .as_ref()
                    .and_then(|handle| image_path(handle, &mut path_buffer));
                let memory = handle.as_ref().and_then(process_memory);
                if name.eq_ignore_ascii_case("Memory Compression")
                    || name.eq_ignore_ascii_case("MemCompression")
                {
                    compressed_bytes = memory.map(|(_, working_set)| working_set);
                }
                let identity = started_at.map(|started_at| ProcessIdentity { pid, started_at });
                processes.push(SampledProcess::new(
                    Process {
                        pid,
                        parent_pid: (entry.th32ParentProcessID != 0)
                            .then_some(entry.th32ParentProcessID),
                        name,
                        exe_path,
                        memory_bytes: memory.map_or(0, |(preferred, _)| preferred),
                        has_window: visible_pids.contains(&pid),
                    },
                    identity,
                    |identity| matches!(open_target(identity), Ok(Some(_))),
                ));
            }
            if unsafe { Process32NextW(snapshot.0, &mut entry) } == 0 {
                let error = io::Error::last_os_error();
                if error.raw_os_error() != Some(ERROR_NO_MORE_FILES as i32) {
                    return Err(error);
                }
                break;
            }
        }
        let start_times: HashMap<_, _> = processes
            .iter()
            .filter_map(|sample| sample.identity.map(|id| (id.pid, id.started_at)))
            .collect();
        for sample in &mut processes {
            if let (Some(child), Some(parent)) = (sample.identity, sample.process.parent_pid) {
                if start_times
                    .get(&parent)
                    .is_some_and(|start| *start > child.started_at)
                {
                    sample.process.parent_pid = None;
                }
            }
        }
        Ok(ProcessSurvey {
            processes,
            compressed_bytes,
        })
    }

    pub fn close_details(&mut self) {
        self.cores = None;
    }
}

struct PdhCounter {
    query: PDH_HQUERY,
    counter: PDH_HCOUNTER,
}

impl PdhCounter {
    fn open(path: &str) -> Option<Self> {
        let mut query = ptr::null_mut();
        if unsafe { PdhOpenQueryW(ptr::null(), 0, &mut query) } != 0 {
            return None;
        }
        let mut handle = Self {
            query,
            counter: ptr::null_mut(),
        };
        let path: Vec<u16> = path.encode_utf16().chain([0]).collect();
        if unsafe { PdhAddEnglishCounterW(handle.query, path.as_ptr(), 0, &mut handle.counter) }
            != 0
        {
            return None;
        }
        Some(handle)
    }

    fn bytes(&self) -> Option<u64> {
        let value = self.read(PDH_FMT_LARGE)?;
        // The Large format selects the largeValue union field.
        u64::try_from(unsafe { value.Anonymous.largeValue }).ok()
    }

    fn percent(&self) -> Option<f32> {
        let value = self.read(PDH_FMT_DOUBLE)?;
        // The Double format selects the doubleValue union field.
        let percent = unsafe { value.Anonymous.doubleValue };
        percent
            .is_finite()
            .then_some(percent.clamp(0.0, 100.0) as f32)
    }

    fn read(&self, format: PDH_FMT) -> Option<PDH_FMT_COUNTERVALUE> {
        let mut value = PDH_FMT_COUNTERVALUE::default();
        (unsafe { PdhCollectQueryData(self.query) } == 0
            && unsafe {
                PdhGetFormattedCounterValue(self.counter, format, ptr::null_mut(), &mut value)
            } == 0
            && matches!(value.CStatus, PDH_CSTATUS_VALID_DATA | PDH_CSTATUS_NEW_DATA))
        .then_some(value)
    }
}

impl Drop for PdhCounter {
    fn drop(&mut self) {
        // Closing the query also releases its counter.
        unsafe { PdhCloseQuery(self.query) };
    }
}

fn commit() -> Option<Commit> {
    let size = size_of::<PERFORMANCE_INFORMATION>() as u32;
    let mut info = PERFORMANCE_INFORMATION {
        cb: size,
        ..Default::default()
    };
    if unsafe { K32GetPerformanceInfo(&mut info, size) } == 0 || info.CommitLimit == 0 {
        return None;
    }
    Some(Commit {
        used_bytes: info.CommitTotal as u64 * info.PageSize as u64,
        limit_bytes: info.CommitLimit as u64 * info.PageSize as u64,
    })
}

fn filetime(time: FILETIME) -> u64 {
    (u64::from(time.dwHighDateTime) << 32) | u64::from(time.dwLowDateTime)
}

fn system_cpu_times() -> Option<(u64, u64)> {
    let (mut idle, mut kernel, mut user) =
        (Default::default(), Default::default(), Default::default());
    (unsafe { GetSystemTimes(&mut idle, &mut kernel, &mut user) } != 0)
        .then(|| (filetime(idle), filetime(kernel) + filetime(user)))
}

struct Handle(HANDLE);

impl Handle {
    fn new(handle: HANDLE) -> io::Result<Self> {
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            Err(io::Error::last_os_error())
        } else {
            Ok(Self(handle))
        }
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        unsafe { CloseHandle(self.0) };
    }
}

fn open_process(pid: u32, rights: PROCESS_ACCESS_RIGHTS) -> io::Result<Handle> {
    Handle::new(unsafe { OpenProcess(rights, 0, pid) })
}

fn process_start(handle: &Handle) -> Option<u64> {
    let (mut start, mut end, mut kernel, mut user) = (
        FILETIME::default(),
        FILETIME::default(),
        FILETIME::default(),
        FILETIME::default(),
    );
    (unsafe { GetProcessTimes(handle.0, &mut start, &mut end, &mut kernel, &mut user) } != 0)
        .then(|| filetime(start))
}

fn image_path(handle: &Handle, buffer: &mut [u16]) -> Option<String> {
    let mut len = buffer.len() as u32;
    (unsafe { QueryFullProcessImageNameW(handle.0, 0, buffer.as_mut_ptr(), &mut len) } != 0)
        .then(|| String::from_utf16_lossy(&buffer[..len as usize]))
}

fn process_memory(handle: &Handle) -> Option<(u64, u64)> {
    let size = size_of::<PROCESS_MEMORY_COUNTERS_EX2>() as u32;
    let mut extended = PROCESS_MEMORY_COUNTERS_EX2 {
        cb: size,
        // An older Windows build may return only the original counter fields.
        PrivateWorkingSetSize: usize::MAX,
        ..Default::default()
    };
    let counters =
        (&mut extended as *mut PROCESS_MEMORY_COUNTERS_EX2).cast::<PROCESS_MEMORY_COUNTERS>();
    if unsafe { K32GetProcessMemoryInfo(handle.0, counters, size) } != 0 {
        let private = extended.PrivateWorkingSetSize as u64;
        let working_set = extended.WorkingSetSize as u64;
        let preferred = if extended.PrivateWorkingSetSize == usize::MAX {
            working_set
        } else {
            private
        };
        return Some((preferred, working_set));
    }
    let size = size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
    let mut counters = PROCESS_MEMORY_COUNTERS {
        cb: size,
        ..Default::default()
    };
    (unsafe { K32GetProcessMemoryInfo(handle.0, &mut counters, size) } != 0).then(|| {
        let working_set = counters.WorkingSetSize as u64;
        (working_set, working_set)
    })
}

fn window_pid(window: HWND) -> u32 {
    let mut pid = 0;
    unsafe { GetWindowThreadProcessId(window, &mut pid) };
    pid
}

fn visible_windows() -> io::Result<Vec<(u32, HWND)>> {
    // EnumWindows calls this synchronously with the address of the live Vec below.
    unsafe extern "system" fn collect(window: HWND, data: LPARAM) -> i32 {
        if unsafe { IsWindowVisible(window) } != 0 {
            let pid = window_pid(window);
            if pid != 0 {
                unsafe { &mut *(data as *mut Vec<(u32, HWND)>) }.push((pid, window));
            }
        }
        1
    }

    let mut windows: Vec<(u32, HWND)> = Vec::new();
    if unsafe {
        EnumWindows(
            Some(collect),
            (&mut windows as *mut Vec<(u32, HWND)>) as LPARAM,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(windows)
}

fn open_target(identity: ProcessIdentity) -> io::Result<Option<Handle>> {
    let handle = match open_process(
        identity.pid,
        PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE | PROCESS_SYNCHRONIZE,
    ) {
        Err(error) if error.raw_os_error() == Some(ERROR_INVALID_PARAMETER as i32) => {
            return Ok(None)
        }
        result => result?,
    };
    let start = process_start(&handle).ok_or_else(io::Error::last_os_error)?;
    if start != identity.started_at {
        return Ok(None);
    }
    match unsafe { WaitForSingleObject(handle.0, 0) } {
        WAIT_OBJECT_0 => Ok(None),
        WAIT_TIMEOUT => Ok(Some(handle)),
        _ => Err(io::Error::last_os_error()),
    }
}

pub fn close_processes(
    identities: &[ProcessIdentity],
    force: bool,
    tried_polite: bool,
) -> io::Result<CloseReport> {
    // Preflight every member before acting, and keep the verified handles open through the request.
    let handles = identities
        .iter()
        .map(|identity| open_target(*identity).map(|handle| (identity.pid, handle)))
        .collect::<io::Result<Vec<_>>>()?;
    let is_target = |pid| {
        handles
            .iter()
            .any(|(target, handle)| *target == pid && handle.is_some())
    };
    let windows = if force && tried_polite {
        Vec::new()
    } else {
        visible_windows()?
    };
    if force && windows.iter().any(|(pid, _)| is_target(*pid)) {
        return Err(io::Error::other(
            "A selected process now has a window. Ask it to close first.",
        ));
    }

    let mut report = CloseReport::default();
    if force {
        for handle in handles.iter().filter_map(|(_, handle)| handle.as_ref()) {
            if unsafe { TerminateProcess(handle.0, 1) } != 0 {
                report.affected += 1;
            } else if unsafe { WaitForSingleObject(handle.0, 0) } != WAIT_OBJECT_0 {
                report.failed += 1;
            }
        }
    } else {
        for (pid, window) in windows {
            if is_target(pid) && window_pid(window) == pid {
                if unsafe { PostMessageW(window, WM_CLOSE, 0, 0) } != 0 {
                    report.affected += 1;
                } else {
                    report.failed += 1;
                }
            }
        }
    }
    Ok(report)
}

pub fn attach_parent_console() {
    // GUI-subsystem builds have no console by default. An already attached console is also fine.
    unsafe { AttachConsole(ATTACH_PARENT_PROCESS) };
}
