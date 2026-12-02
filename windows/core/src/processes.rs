use std::collections::{HashMap, HashSet};

#[derive(Clone, Debug)]
pub struct Process {
    pub pid: u32,
    pub parent_pid: Option<u32>,
    pub name: String,
    pub exe_path: Option<String>,
    pub memory_bytes: u64,
    pub has_window: bool,
}

impl Process {
    fn executable_name(&self) -> &str {
        self.exe_path
            .as_deref()
            .and_then(|path| path.rsplit(['/', '\\']).next())
            .filter(|name| !name.is_empty())
            .unwrap_or(&self.name)
    }

    pub fn protected(&self) -> bool {
        self.exe_path.is_none() || is_protected(&self.name) || is_protected(self.executable_name())
    }
}

#[derive(Clone, Debug)]
pub struct AppGroup {
    pub id: String,
    pub name: String,
    pub pids: Vec<u32>,
    pub memory_bytes: u64,
    pub has_window: bool,
    pub protected: bool,
}

impl AppGroup {
    pub fn single(process: &Process) -> Self {
        Self {
            id: executable_key(process.executable_name()),
            name: display_name(process.executable_name()),
            pids: vec![process.pid],
            memory_bytes: process.memory_bytes,
            has_window: process.has_window,
            protected: process.protected(),
        }
    }
}

fn executable_key(name: &str) -> String {
    strip_exe(name).trim().to_lowercase()
}

fn strip_exe(name: &str) -> &str {
    match name.split_at_checked(name.len().saturating_sub(4)) {
        Some((stem, suffix)) if suffix.eq_ignore_ascii_case(".exe") => stem,
        _ => name,
    }
}

pub fn display_name(executable: &str) -> String {
    match executable_key(executable).as_str() {
        "msedge" => "Microsoft Edge",
        "code" => "Visual Studio Code",
        "chrome" => "Google Chrome",
        "explorer" => "File Explorer",
        "firefox" => "Mozilla Firefox",
        "notepad" => "Notepad",
        "taskmgr" => "Task Manager",
        "windowsterminal" => "Windows Terminal",
        "dedotated-wam" => "Dedotated Wam",
        _ => strip_exe(executable),
    }
    .to_owned()
}

pub fn is_protected(executable: &str) -> bool {
    matches!(
        executable_key(executable).as_str(),
        "" | "system"
            | "system idle process"
            | "registry"
            | "idle"
            | "smss"
            | "csrss"
            | "wininit"
            | "winlogon"
            | "services"
            | "lsass"
            | "lsaiso"
            | "svchost"
            | "dwm"
            | "explorer"
            | "fontdrvhost"
            | "sihost"
            | "ctfmon"
            | "taskhostw"
            | "runtimebroker"
            | "searchhost"
            | "startmenuexperiencehost"
            | "shellexperiencehost"
            | "applicationframehost"
            | "msmpeng"
            | "nissrv"
            | "securityhealthservice"
            | "audiodg"
            | "spoolsv"
            | "memory compression"
            | "memcompression"
            | "dedotated-wam"
    )
}

pub fn group_processes(processes: &[Process]) -> Vec<AppGroup> {
    let by_pid: HashMap<_, _> = processes
        .iter()
        .map(|process| (process.pid, process))
        .collect();
    let keys: HashMap<_, _> = processes
        .iter()
        .map(|process| (process.pid, executable_key(process.executable_name())))
        .collect();
    let mut groups: HashMap<_, AppGroup> = HashMap::new();
    for process in processes {
        let owner = app_owner(process, &by_pid, &keys);
        let inaccessible = owner.exe_path.is_none();
        let group = groups
            .entry((&keys[&owner.pid], inaccessible))
            .or_insert_with(|| {
                let mut group = AppGroup::single(owner);
                if inaccessible {
                    // An inaccessible process may have the same name as a known executable.
                    group.id.insert_str(0, "inaccessible:");
                }
                group.pids.clear();
                group.memory_bytes = 0;
                group
            });
        group.pids.push(process.pid);
        group.memory_bytes = group.memory_bytes.saturating_add(process.memory_bytes);
        group.has_window |= process.has_window;
        group.protected |= process.protected();
    }
    let mut groups: Vec<_> = groups.into_values().collect();
    for group in &mut groups {
        group.pids.sort_unstable();
    }
    groups.sort_unstable_by(|a, b| b.memory_bytes.cmp(&a.memory_bytes).then(a.id.cmp(&b.id)));
    groups
}

fn app_owner<'a>(
    process: &'a Process,
    by_pid: &HashMap<u32, &'a Process>,
    keys: &HashMap<u32, String>,
) -> &'a Process {
    if process.has_window || process.protected() {
        return process;
    }
    let mut owner = process;
    let mut parent_pid = process.parent_pid;
    let mut visited = HashSet::from([process.pid]);
    while let Some(parent) = parent_pid.and_then(|pid| by_pid.get(&pid)).copied() {
        if !visited.insert(parent.pid) {
            break;
        }
        if parent.protected() {
            // A protected parent can launch unrelated apps.
            break;
        } else if keys[&parent.pid] == keys[&owner.pid] {
            owner = parent;
        } else if parent.has_window {
            return parent;
        }
        if owner.has_window {
            break;
        }
        parent_pid = parent.parent_pid;
    }
    owner
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QuitPlan {
    NeedsConfirmation,
    Polite,
    Force,
}

pub fn quit_plan(
    group: &AppGroup,
    confirmed: bool,
    force_requested: bool,
    polite_attempted: bool,
) -> QuitPlan {
    if group.protected && !confirmed {
        QuitPlan::NeedsConfirmation
    } else if group.has_window && !(force_requested && polite_attempted) {
        QuitPlan::Polite
    } else {
        QuitPlan::Force
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn process(
        pid: u32,
        parent_pid: Option<u32>,
        name: &str,
        memory: u64,
        window: bool,
    ) -> Process {
        Process {
            pid,
            parent_pid,
            name: name.into(),
            exe_path: Some(format!(r"C:\Apps\{name}")),
            memory_bytes: memory,
            has_window: window,
        }
    }

    #[test]
    fn rolls_up_helpers_and_sorts_groups_by_memory() {
        let groups = group_processes(&[
            process(1, None, "chrome.exe", 10, true),
            process(2, Some(1), "renderer.exe", 8, false),
            process(3, Some(2), "plugin.exe", 17, false),
            process(4, Some(1), "CHROME.EXE", 4, false),
            process(5, Some(4), "chrome.exe", 3, false),
            process(6, Some(90), "Chrome.exe", 2, false),
            process(7, Some(90), "msedge.exe", 9, false),
            process(8, None, "MSEDGE.EXE", 7, false),
            process(9, Some(1), "Code.exe", 100, true),
        ]);
        assert_eq!(
            groups
                .iter()
                .map(|group| group.name.as_str())
                .collect::<Vec<_>>(),
            ["Visual Studio Code", "Google Chrome", "Microsoft Edge"]
        );
        assert_eq!(groups[1].pids, [1, 2, 3, 4, 5, 6]);
        assert_eq!(groups[1].memory_bytes, 44);
        assert_eq!(groups[2].pids, [7, 8]);
        assert_eq!(groups[2].memory_bytes, 16);
        assert_eq!(display_name("Explorer.ExE"), "File Explorer");
        assert_eq!(display_name("My App.EXE"), "My App");
    }

    #[test]
    fn keeps_system_hosts_and_unrelated_children_apart_and_handles_cycles() {
        let groups = group_processes(&[
            process(1, None, "explorer.exe", 10, true),
            process(2, Some(1), "Editor.exe", 20, false),
            process(3, Some(4), "loop.exe", 2, false),
            process(4, Some(3), "loop.exe", 2, false),
        ]);
        assert_eq!(groups[0].pids, [2]);
        assert!(!groups[0].protected);
        assert_eq!(groups[1].pids, [1]);
        assert!(groups[1].protected);
        assert_eq!(groups[2].pids, [3, 4]);
    }

    #[test]
    fn inaccessible_helper_stays_separate_from_its_app_and_children() {
        let groups = group_processes(&[
            process(1, None, "Editor.exe", 100, true),
            Process {
                exe_path: None,
                ..process(2, Some(1), "Editor.exe", 20, false)
            },
            process(3, Some(2), "Renderer.exe", 10, false),
        ]);

        assert_eq!(groups.len(), 3);
        assert_eq!(groups[0].pids, [1]);
        assert!(!groups[0].protected);
        assert_eq!(quit_plan(&groups[0], false, false, false), QuitPlan::Polite);
        assert_eq!(groups[1].pids, [2]);
        assert!(groups[1].protected);
        assert_ne!(groups[1].id, groups[0].id);
        assert_eq!(groups[2].pids, [3]);
    }

    #[test]
    fn protection_matches_system_names_case_insensitively() {
        for name in [
            "System",
            "Registry",
            "Idle",
            "smss.exe",
            "csrss.exe",
            "wininit.exe",
            "winlogon.exe",
            "services.exe",
            "lsass.exe",
            "lsaiso.exe",
            "svchost.exe",
            "dwm.exe",
            "explorer.exe",
            "fontdrvhost.exe",
            "sihost.exe",
            "ctfmon.exe",
            "taskhostw.exe",
            "RuntimeBroker.exe",
            "SearchHost.exe",
            "StartMenuExperienceHost.exe",
            "ShellExperienceHost.exe",
            "MsMpEng.exe",
            "NisSrv.exe",
            "SecurityHealthService.exe",
            "audiodg.exe",
            "spoolsv.exe",
            "Memory Compression",
            "dedotated-wam.exe",
        ] {
            assert!(is_protected(&name.to_uppercase()), "{name}");
        }
        assert!(!is_protected("chrome.exe"));
        assert!(Process {
            exe_path: None,
            ..process(42, None, "unknown.exe", 0, false)
        }
        .protected());
    }

    #[test]
    fn protected_actions_need_explicit_confirmation() {
        let mut group = AppGroup::single(&process(1, None, "Explorer.EXE", 0, true));
        assert_eq!(
            quit_plan(&group, false, false, false),
            QuitPlan::NeedsConfirmation
        );
        assert_eq!(quit_plan(&group, true, false, false), QuitPlan::Polite);
        assert_eq!(
            quit_plan(&group, false, true, true),
            QuitPlan::NeedsConfirmation
        );
        assert_eq!(quit_plan(&group, true, true, true), QuitPlan::Force);
        group.has_window = false;
        assert_eq!(
            quit_plan(&group, false, true, false),
            QuitPlan::NeedsConfirmation
        );
        assert_eq!(quit_plan(&group, true, true, false), QuitPlan::Force);
    }

    #[test]
    fn plain_apps_never_need_confirmation_and_windowed_apps_get_a_polite_attempt() {
        let mut group = AppGroup::single(&process(2, None, "editor.exe", 0, true));
        assert_eq!(quit_plan(&group, false, false, false), QuitPlan::Polite);
        assert_eq!(quit_plan(&group, false, true, false), QuitPlan::Polite);
        assert_eq!(quit_plan(&group, false, true, true), QuitPlan::Force);
        group.has_window = false;
        assert_eq!(quit_plan(&group, false, true, false), QuitPlan::Force);
    }
}
