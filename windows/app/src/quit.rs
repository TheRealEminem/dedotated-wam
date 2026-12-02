use crate::platform::{
    CloseReport, ProcessIdentity, ProcessSurvey, SampledProcess, QUIT_UNAVAILABLE,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    fmt::Write,
};
use wam_core::{format_bytes, group_processes, quit_plan, AppGroup, QuitPlan};

const QUIT_SELF: &str = "This is Dedotated Wam itself. Use Quit at the bottom.";

#[derive(Clone, Debug, PartialEq, Eq, Hash, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Target {
    Group { id: String },
    Pid { id: u32, started_at: Option<String> },
}

#[derive(Clone, Serialize)]
pub struct Row {
    target: Target,
    name: String,
    memory_bytes: u64,
    memory_label: String,
    protected: bool,
    can_quit: bool,
    quit_disabled_reason: Option<&'static str>,
    membership: Option<String>,
    has_window: bool,
    force: bool,
    process_count: usize,
}

pub struct Details {
    groups: Vec<AppGroup>,
    by_pid: HashMap<u32, SampledProcess>,
    ordered_pids: Vec<u32>,
}

impl Details {
    pub fn from_survey(survey: ProcessSurvey) -> Self {
        let processes: Vec<_> = survey
            .processes
            .iter()
            .map(|sample| sample.process.clone())
            .collect();
        let groups = group_processes(&processes);
        let mut ordered_pids: Vec<_> = processes.iter().collect();
        ordered_pids
            .sort_unstable_by_key(|process| (std::cmp::Reverse(process.memory_bytes), process.pid));
        let ordered_pids = ordered_pids
            .into_iter()
            .map(|process| process.pid)
            .collect();
        let by_pid = survey
            .processes
            .into_iter()
            .map(|sample| (sample.process.pid, sample))
            .collect();
        Self {
            groups,
            by_pid,
            ordered_pids,
        }
    }

    pub fn rows(&self, quit: &QuitState, limit: usize) -> (Vec<Row>, Vec<Row>) {
        let groups = self.groups.iter().take(limit).map(|group| {
            self.row(
                Target::Group {
                    id: group.id.clone(),
                },
                group,
                quit,
            )
        });
        let processes = self.ordered_pids.iter().take(limit).map(|pid| {
            let sample = &self.by_pid[pid];
            let target = Target::Pid {
                id: *pid,
                started_at: sample.identity.map(|id| id.started_at.to_string()),
            };
            let mut group = AppGroup::single(&sample.process);
            group.name.clone_from(&sample.process.name);
            self.row(target, &group, quit)
        });
        (groups.collect(), processes.collect())
    }

    fn row(&self, target: Target, group: &AppGroup, quit: &QuitState) -> Row {
        let identities = self.identities(group);
        let force = !group.has_window
            || identities
                .as_ref()
                .is_ok_and(|identities| quit.tried_polite(&target, identities));
        let membership = if matches!(target, Target::Group { .. }) {
            identities.as_ref().ok().map(membership)
        } else {
            None
        };
        Row {
            target,
            name: group.name.clone(),
            memory_bytes: group.memory_bytes,
            memory_label: format_bytes(group.memory_bytes),
            protected: group.protected,
            can_quit: identities.is_ok(),
            quit_disabled_reason: identities.err(),
            membership,
            has_window: group.has_window,
            force,
            process_count: group.pids.len(),
        }
    }

    fn resolve(&self, target: &Target) -> Option<AppGroup> {
        match target {
            Target::Group { id } => self.groups.iter().find(|group| group.id == *id).cloned(),
            Target::Pid { id, started_at } => {
                let sample = self.by_pid.get(id)?;
                let expected = started_at.as_deref()?.parse::<u64>().ok()?;
                (sample.identity?.started_at == expected).then(|| AppGroup::single(&sample.process))
            }
        }
    }

    fn identities(&self, group: &AppGroup) -> Result<HashSet<ProcessIdentity>, &'static str> {
        if group.pids.contains(&std::process::id()) {
            return Err(QUIT_SELF);
        }

        group
            .pids
            .iter()
            .map(|pid| {
                let sample = self.by_pid.get(pid).ok_or(QUIT_UNAVAILABLE)?;
                sample
                    .identity
                    .filter(|_| sample.can_quit)
                    .ok_or(QUIT_UNAVAILABLE)
            })
            .collect()
    }
}

// Use exact process identities to bind a row to what was displayed, even if a group name is reused.
fn membership(identities: &HashSet<ProcessIdentity>) -> String {
    let mut ordered: Vec<_> = identities.iter().collect();
    ordered.sort_unstable_by_key(|identity| identity.pid);
    let mut stamp = String::new();
    for identity in ordered {
        write!(stamp, "{}:{},", identity.pid, identity.started_at).unwrap();
    }
    stamp
}

#[derive(Default)]
pub struct QuitState {
    pending: Option<Pending>,
    next_confirmation: u32,
    polite_attempts: HashMap<Target, HashSet<ProcessIdentity>>,
    busy: bool,
}

pub struct Action {
    target: Target,
    identities: HashSet<ProcessIdentity>,
    pub force: bool,
    pub tried_polite: bool,
}

impl Action {
    pub fn processes(&self) -> Vec<ProcessIdentity> {
        self.identities.iter().copied().collect()
    }
}

struct Pending {
    action: Action,
    token: u32,
}

#[derive(Serialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum Reply {
    Confirm { confirmation: u32 },
    Requested { message: String, allow_force: bool },
}

impl QuitState {
    pub fn begin(
        &mut self,
        details: &Details,
        target: Target,
        force: bool,
        confirmation: Option<u32>,
        displayed_members: Option<&str>,
    ) -> Result<Result<Action, Reply>, &'static str> {
        if self.busy {
            return Err("A quit request is already running");
        }
        let group = details
            .resolve(&target)
            .ok_or("This target is no longer running")?;
        let identities = details.identities(&group)?;
        if matches!(target, Target::Group { .. })
            && displayed_members != Some(membership(&identities).as_str())
        {
            return Err("This app's processes changed. Choose the quit action again.");
        }
        let tried_polite = self.tried_polite(&target, &identities);
        if force && group.has_window && !tried_polite {
            return Err("Ask the app to quit before choosing Force quit");
        }
        if !force && !group.has_window {
            return Err("This target has no visible windows. Choose Force quit.");
        }

        let action = Action {
            target,
            identities,
            force,
            tried_polite,
        };
        let confirmed = self.pending.take().is_some_and(|pending| {
            confirmation == Some(pending.token)
                && pending.action.target == action.target
                && pending.action.force == action.force
                && action.identities.is_subset(&pending.action.identities)
        });
        match quit_plan(&group, confirmed, force, tried_polite) {
            QuitPlan::NeedsConfirmation => {
                self.next_confirmation = self.next_confirmation.wrapping_add(1);
                let token = self.next_confirmation;
                self.pending = Some(Pending { action, token });
                Ok(Err(Reply::Confirm {
                    confirmation: token,
                }))
            }
            QuitPlan::Polite | QuitPlan::Force => {
                // The requested method must still match if the confirmation became stale.
                if confirmation.is_some() && !confirmed {
                    return Err("This target changed. Choose the quit action again.");
                }
                self.busy = true;
                Ok(Ok(action))
            }
        }
    }

    pub fn finish(
        &mut self,
        action: Action,
        report: std::io::Result<CloseReport>,
    ) -> Result<Reply, String> {
        self.busy = false;
        let report = report.map_err(|error| error.to_string())?;
        let allow_force = !action.force && (report.affected != 0 || report.failed != 0);
        if allow_force {
            self.polite_attempts
                .insert(action.target, action.identities);
        }
        let message = match (action.force, report.affected, report.failed) {
            (false, 0, 0) => "No visible windows were available to close.".into(),
            (true, 0, 0) => "The selected processes have already exited.".into(),
            (false, 0, _) => "Windows rejected the close request.".into(),
            (true, 0, _) => "Windows rejected the force quit request.".into(),
            (false, _, 0) => "Close requested. The app may ask you to save your work.".into(),
            (true, _, 0) => "Force quit requested.".into(),
            (_, _, failed) => format!("Windows rejected {failed} of the requests."),
        };
        Ok(Reply::Requested {
            message,
            allow_force,
        })
    }

    pub fn clear_confirmation(&mut self) {
        self.pending = None;
    }

    pub fn prune_attempts(&mut self, details: &Details) {
        self.polite_attempts.retain(|target, previous| {
            details
                .resolve(target)
                .and_then(|group| details.identities(&group).ok())
                .is_some_and(|current| current.is_subset(previous))
        });
    }

    fn tried_polite(&self, target: &Target, identities: &HashSet<ProcessIdentity>) -> bool {
        self.polite_attempts
            .get(target)
            .is_some_and(|previous| identities.is_subset(previous))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wam_core::Process;

    fn sampled_process(pid: u32, name: &str, started_at: u64, has_window: bool) -> SampledProcess {
        SampledProcess {
            process: Process {
                pid,
                parent_pid: None,
                name: name.into(),
                exe_path: Some(name.into()),
                memory_bytes: 1024,
                has_window,
            },
            identity: Some(ProcessIdentity { pid, started_at }),
            can_quit: true,
        }
    }

    fn sample(name: &str, started_at: u64, has_window: bool) -> Details {
        Details::from_survey(ProcessSurvey {
            processes: vec![sampled_process(42, name, started_at, has_window)],
            compressed_bytes: None,
        })
    }

    #[test]
    fn own_pid_and_any_group_containing_it_are_disabled() {
        let own_pid = std::process::id();
        let details = Details::from_survey(ProcessSurvey {
            processes: vec![
                sampled_process(own_pid, "Editor.exe", 1, true),
                sampled_process(own_pid ^ 1, "Editor.exe", 2, true),
            ],
            compressed_bytes: None,
        });
        let mut quit = QuitState::default();
        let (groups, processes) = details.rows(&quit, 8);
        assert_eq!(groups.len(), 1);
        assert_eq!(groups[0].process_count, 2);
        let own_row = processes
            .iter()
            .find(|row| matches!(row.target, Target::Pid { id, .. } if id == own_pid))
            .unwrap();

        for row in [&groups[0], own_row] {
            assert!(!row.can_quit);
            assert_eq!(row.quit_disabled_reason, Some(QUIT_SELF));
            for force in [false, true] {
                assert_eq!(
                    quit.begin(&details, row.target.clone(), force, None, None)
                        .err(),
                    Some(QUIT_SELF)
                );
            }
        }
    }

    #[test]
    fn stale_group_row_cannot_force_quit_a_replacement() {
        let mut quit = QuitState::default();
        let first = sample("Editor.exe", 1, false);
        let replacement = sample("Editor.exe", 2, false);
        let row = first.rows(&quit, 8).0.pop().unwrap();

        assert_eq!(
            quit.begin(
                &replacement,
                row.target,
                true,
                None,
                row.membership.as_deref()
            )
            .err(),
            Some("This app's processes changed. Choose the quit action again.")
        );
    }

    #[test]
    fn a_protected_polite_confirmation_cannot_authorize_force_quit() {
        let mut quit = QuitState::default();
        let details = sample("Explorer.exe", 1, true);
        let row = details.rows(&quit, 8).0.pop().unwrap();
        let begin = |quit: &mut QuitState, force, confirmation| {
            quit.begin(
                &details,
                row.target.clone(),
                force,
                confirmation,
                row.membership.as_deref(),
            )
        };

        let Ok(Err(Reply::Confirm { confirmation })) = begin(&mut quit, false, None) else {
            panic!("Expected a confirmation for the polite request");
        };
        assert_eq!(
            begin(&mut quit, true, Some(confirmation)).err(),
            Some("Ask the app to quit before choosing Force quit")
        );
        let Ok(Ok(action)) = begin(&mut quit, false, Some(confirmation)) else {
            panic!("Expected the confirmed polite action");
        };
        assert!(!action.force);
        quit.finish(
            action,
            Ok(CloseReport {
                affected: 1,
                failed: 0,
            }),
        )
        .unwrap();

        let Ok(Err(Reply::Confirm {
            confirmation: force_confirmation,
        })) = begin(&mut quit, true, Some(confirmation))
        else {
            panic!("Expected a separate confirmation for force quit");
        };
        assert_ne!(force_confirmation, confirmation);
    }
}
