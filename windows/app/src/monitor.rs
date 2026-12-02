use crate::{
    platform::{Cpu, Memory, Sampler},
    quit::{Details, QuitState, Row},
    tray,
};
use serde::Serialize;
use std::{
    collections::VecDeque,
    ffi::OsString,
    io::{self, Write},
    path::PathBuf,
    sync::{mpsc, Mutex},
    thread,
    time::{Duration, Instant},
};
use tauri::{AppHandle, Emitter, Manager};
use wam_core::{Settings, Severity};

const HISTORY_SECONDS: u64 = 180;

#[derive(Clone, Serialize)]
pub struct Snapshot {
    revision: u64,
    memory: Memory,
    used_percent: f64,
    severity: Severity,
    cpu: Cpu,
    memory_history: Vec<HistoryPoint>,
    cpu_history: Vec<HistoryPoint>,
    groups: Vec<Row>,
    processes: Vec<Row>,
    process_error: Option<String>,
}

#[derive(Clone, Serialize)]
struct HistoryPoint {
    seconds_ago: f64,
    percent: f64,
}

#[derive(Default)]
struct History(VecDeque<(Instant, f64)>);

impl History {
    fn add(&mut self, at: Instant, percent: Option<f64>) {
        while self
            .0
            .front()
            .is_some_and(|(when, _)| at.duration_since(*when).as_secs() >= HISTORY_SECONDS)
        {
            self.0.pop_front();
        }
        // Opening the popover and changing settings can wake the sampler between regular ticks.
        if let Some(percent) = percent {
            if self
                .0
                .back()
                .is_some_and(|(when, _)| at.duration_since(*when) < Duration::from_millis(900))
            {
                self.0.pop_back();
            }
            self.0.push_back((at, percent));
        }
    }

    fn points(&self, at: Instant) -> Vec<HistoryPoint> {
        self.0
            .iter()
            .map(|(when, percent)| HistoryPoint {
                seconds_ago: at.duration_since(*when).as_secs_f64(),
                percent: *percent,
            })
            .collect()
    }
}

pub struct Monitor {
    pub state: Mutex<State>,
    wake: mpsc::SyncSender<()>,
}

pub struct State {
    pub settings: Settings,
    pub window: Option<String>,
    pub window_number: u64,
    pub details: Option<Details>,
    pub quit: QuitState,
    pub snapshot: Option<Snapshot>,
}

impl Monitor {
    pub fn new(settings: Settings) -> (Self, mpsc::Receiver<()>) {
        let (wake, receiver) = mpsc::sync_channel(1);
        let state = State {
            settings,
            window: None,
            window_number: 0,
            details: None,
            quit: QuitState::default(),
            snapshot: None,
        };
        (
            Self {
                state: Mutex::new(state),
                wake,
            },
            receiver,
        )
    }

    pub fn wake(&self) {
        let _ = self.wake.try_send(());
    }

    pub fn forget_window(&self, label: &str) {
        let mut state = self.state.lock().unwrap();
        if state.window.as_deref() == Some(label) {
            state.window = None;
            state.details = None;
            state.snapshot = None;
            state.quit.clear_confirmation();
            self.wake();
        }
    }
}

pub fn start(app: AppHandle, wake: mpsc::Receiver<()>) -> io::Result<()> {
    thread::Builder::new()
        .name("wam-sampler".into())
        .spawn(move || {
            let monitor = app.state::<Monitor>();
            let mut sampler = Sampler::default();
            let mut memory_history = History::default();
            let mut cpu_history = History::default();
            let mut previous_window = None;
            let mut revision = 0;
            loop {
                let (settings, window) = {
                    let state = monitor.state.lock().unwrap();
                    (state.settings, state.window.clone())
                };
                if window != previous_window {
                    sampler.close_details();
                    previous_window.clone_from(&window);
                }
                if !settings.show_cpu {
                    cpu_history.0.clear();
                }

                match sampler.memory() {
                    Ok(mut memory) => {
                        let cpu = sampler.cpu(settings.show_cpu, window.is_some());
                        let now = Instant::now();
                        memory_history.add(now, Some(memory.used_percent()));
                        cpu_history.add(now, cpu.total.map(f64::from));
                        tray::update(&app, &memory, &cpu, settings);

                        if let Some(label) = window {
                            let (details, process_error) = match sampler.processes() {
                                Ok(survey) => {
                                    memory.compressed_bytes = survey.compressed_bytes;
                                    (Some(Details::from_survey(survey)), None)
                                }
                                Err(error) => {
                                    (None, Some(format!("Could not read processes: {error}")))
                                }
                            };
                            let snapshot = {
                                let mut state = monitor.state.lock().unwrap();
                                if state.window.as_deref() == Some(&label) {
                                    let (groups, processes) = details.as_ref().map_or_else(
                                        || (Vec::new(), Vec::new()),
                                        |details| {
                                            state.quit.prune_attempts(details);
                                            details.rows(&state.quit, 8)
                                        },
                                    );
                                    revision += 1;
                                    let snapshot = Snapshot {
                                        revision,
                                        used_percent: memory.used_percent(),
                                        severity: memory.severity(),
                                        memory,
                                        cpu,
                                        memory_history: memory_history.points(now),
                                        cpu_history: cpu_history.points(now),
                                        groups,
                                        processes,
                                        process_error,
                                    };
                                    state.details = details;
                                    state.snapshot = Some(snapshot.clone());
                                    Some(snapshot)
                                } else {
                                    None
                                }
                            };
                            if let Some(snapshot) = snapshot {
                                let _ = app.emit_to(label.as_str(), "snapshot", snapshot);
                            }
                        }
                    }
                    Err(error) => {
                        tray::show_error(&app);
                        if let Some(label) = window {
                            let mut state = monitor.state.lock().unwrap();
                            if state.window.as_deref() == Some(&label) {
                                state.details = None;
                                state.snapshot = None;
                                state.quit.clear_confirmation();
                            }
                            drop(state);
                            let _ =
                                app.emit_to(label.as_str(), "sampling-error", error.to_string());
                        }
                    }
                }

                match wake.recv_timeout(Duration::from_secs(settings.refresh_seconds)) {
                    Ok(()) | Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
        })?;
    Ok(())
}

pub fn self_test_args(args: impl Iterator<Item = OsString>) -> Option<io::Result<()>> {
    let mut args = args.peekable();
    let mut requested = false;
    let mut output = None;
    while let Some(arg) = args.next() {
        if arg == "--self-test" {
            requested = true;
        } else if arg == "--self-test-out" {
            requested = true;
            if args
                .peek()
                .is_none_or(|path| path == "--self-test" || path == "--self-test-out")
            {
                return Some(Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "--self-test-out needs a path",
                )));
            }
            output = args.next().map(PathBuf::from);
        }
    }
    if !requested {
        return None;
    }

    #[cfg(windows)]
    if output.is_none() {
        crate::platform::attach_parent_console();
    }
    Some(self_test(output))
}

fn self_test(output: Option<PathBuf>) -> io::Result<()> {
    let mut sampler = Sampler::default();
    let mut memory = sampler.memory()?;
    let survey = sampler.processes()?;
    memory.compressed_bytes = survey.compressed_bytes;
    let details = Details::from_survey(survey);
    let (groups, processes) = details.rows(&QuitState::default(), usize::MAX);
    if groups.is_empty() {
        return Err(io::Error::other("No process groups were sampled"));
    }
    let snapshot = Snapshot {
        revision: 1,
        used_percent: memory.used_percent(),
        severity: memory.severity(),
        memory,
        cpu: Cpu::default(),
        memory_history: Vec::new(),
        cpu_history: Vec::new(),
        groups,
        processes,
        process_error: None,
    };
    let mut writer: Box<dyn Write> = match output {
        Some(path) => Box::new(std::fs::File::create(path)?),
        None => Box::new(io::stdout().lock()),
    };
    serde_json::to_writer(&mut writer, &snapshot)?;
    writeln!(writer)?;
    writer.flush()
}
