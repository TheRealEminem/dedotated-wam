use crate::{
    monitor::{self, Monitor, Snapshot},
    platform,
    preferences::Preferences,
    quit::{Reply, Target},
    tray,
};
use std::{
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex,
    },
    time::Duration,
};
use tauri::{
    AppHandle, Emitter, Manager, PhysicalPosition, PhysicalSize, Rect, RunEvent, WebviewUrl,
    WebviewWindow, WebviewWindowBuilder, WindowEvent,
};
use wam_core::Settings;

const WIDTH: f64 = 360.0;
const START_HEIGHT: f64 = 510.0;
const TRAY_GAP: f64 = 8.0;

#[derive(Default)]
struct Popover {
    generation: AtomicU64,
    // Tray requests that arrive while the worker is building a hidden window.
    opening: Mutex<Option<Vec<OpenRequest>>>,
}

struct OpenRequest {
    intent: Open,
    anchor: Option<Rect>,
}

pub enum Open {
    Toggle,
    Monitor,
    Settings,
}

pub fn run() -> tauri::Result<()> {
    let app = tauri::Builder::default()
        .plugin(
            tauri_plugin_autostart::Builder::new()
                .app_name("Dedotated Wam")
                .build(),
        )
        .invoke_handler(tauri::generate_handler![
            get_snapshot,
            get_settings,
            set_settings,
            quit_app,
            open_settings,
            resize_popover,
            close_popover,
            quit_monitor,
        ])
        .setup(|app| {
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);
            let (preferences, settings) = Preferences::load()?;
            let (monitor, wake) = Monitor::new(settings);
            app.manage(preferences);
            app.manage(monitor);
            app.manage(Popover::default());
            tray::install(app.handle())?;
            monitor::start(app.handle().clone(), wake)?;
            Ok(())
        })
        .build(tauri::generate_context!())?;
    app.run(|_, event| {
        if let RunEvent::ExitRequested {
            code: None, api, ..
        } = event
        {
            api.prevent_exit();
        }
    });
    Ok(())
}

pub fn request(app: AppHandle, intent: Open, anchor: Option<Rect>) {
    let dispatcher = app.clone();
    if let Err(error) = dispatcher.run_on_main_thread(move || {
        if let Err(error) = open(&app, OpenRequest { intent, anchor }) {
            eprintln!("Could not open popover: {error}");
        }
    }) {
        eprintln!("Could not dispatch popover request: {error}");
    }
}

fn open(app: &AppHandle, request: OpenRequest) -> tauri::Result<()> {
    let popover = app.state::<Popover>();
    {
        let mut opening = popover.opening.lock().unwrap();
        if let Some(queued) = opening.as_mut() {
            queued.push(request);
            return Ok(());
        }
    }

    let OpenRequest { intent, anchor } = request;
    let monitor = app.state::<Monitor>();
    let current = monitor.state.lock().unwrap().window.clone();
    if let Some(window) = current
        .as_deref()
        .and_then(|label| app.get_webview_window(label))
    {
        match intent {
            Open::Toggle => return destroy(&window),
            Open::Monitor => window.emit("show-monitor", ())?,
            Open::Settings => show_settings(&window)?,
        }
        popover.generation.fetch_add(1, Ordering::Relaxed);
        return window.set_focus();
    }

    let label = {
        let mut state = monitor.state.lock().unwrap();
        state.window_number += 1;
        format!("popover-{}", state.window_number)
    };
    *popover.opening.lock().unwrap() = Some(Vec::new());
    let app = app.clone();
    // Tauri recommends creating WebView2 windows from a separate thread.
    tauri::async_runtime::spawn_blocking(move || {
        let result = build_window(&app, label, intent);
        let dispatcher = app.clone();
        if let Err(error) = dispatcher.run_on_main_thread(move || finish_open(&app, result, anchor))
        {
            eprintln!("Could not dispatch popover creation result: {error}");
        }
    });
    Ok(())
}

fn build_window(app: &AppHandle, label: String, intent: Open) -> tauri::Result<WebviewWindow> {
    let builder = WebviewWindowBuilder::new(app, &label, WebviewUrl::App("index.html".into()))
        .title("Dedotated Wam")
        .inner_size(WIDTH, START_HEIGHT)
        .decorations(false)
        .always_on_top(true)
        .skip_taskbar(true)
        .resizable(false)
        .visible(false);
    let builder = if matches!(intent, Open::Settings) {
        builder.initialization_script("window.wamShowSettings = true;")
    } else {
        builder
    };
    let window = builder.build()?;
    let observed = window.clone();
    window.on_window_event(move |event| match event {
        WindowEvent::Focused(false) => {
            let generation = observed
                .state::<Popover>()
                .generation
                .load(Ordering::Relaxed);
            let window = observed.clone();
            tauri::async_runtime::spawn_blocking(move || {
                // Give the tray click time to toggle an existing window when the taskbar takes focus.
                std::thread::sleep(Duration::from_millis(150));
                let app = window.app_handle().clone();
                let _ = app.run_on_main_thread(move || {
                    let popover = window.state::<Popover>();
                    if popover.generation.load(Ordering::Relaxed) == generation
                        && matches!(window.is_focused(), Ok(false))
                    {
                        let _ = destroy(&window);
                    }
                });
            });
        }
        WindowEvent::Destroyed => observed.state::<Monitor>().forget_window(&label),
        _ => {}
    });
    Ok(window)
}

fn finish_open(app: &AppHandle, result: tauri::Result<WebviewWindow>, anchor: Option<Rect>) {
    if let Err(error) = result.and_then(|window| show(&window, anchor)) {
        eprintln!("Could not open popover: {error}");
    }

    let popover = app.state::<Popover>();
    let queued = popover.opening.lock().unwrap().take().unwrap_or_default();
    for request in queued {
        if let Err(error) = open(app, request) {
            eprintln!("Could not open popover: {error}");
        }
    }
}

fn show(window: &WebviewWindow, anchor: Option<Rect>) -> tauri::Result<()> {
    let monitor = window.state::<Monitor>();
    monitor.state.lock().unwrap().window = Some(window.label().to_owned());
    let show = || -> tauri::Result<()> {
        place(window, START_HEIGHT, anchor)?;
        window
            .state::<Popover>()
            .generation
            .fetch_add(1, Ordering::Relaxed);
        window.show()?;
        window.set_focus()
    };
    if let Err(error) = show() {
        let _ = destroy(window);
        return Err(error);
    }
    monitor.wake();
    Ok(())
}

fn place(window: &WebviewWindow, height: f64, anchor: Option<Rect>) -> tauri::Result<()> {
    let anchor = anchor.or_else(|| {
        window
            .app_handle()
            .tray_by_id(tray::ID)?
            .rect()
            .ok()
            .flatten()
    });
    let anchor = anchor.map(|rect| {
        (
            rect.position.to_physical::<f64>(1.0),
            rect.size.to_physical::<f64>(1.0),
        )
    });
    let monitor = match anchor {
        Some((point, size)) => {
            window.monitor_from_point(point.x + size.width / 2.0, point.y + size.height / 2.0)?
        }
        None => None,
    };
    let Some(monitor) = monitor.or(window.primary_monitor()?) else {
        return Ok(());
    };

    let work = monitor.work_area();
    let scale = monitor.scale_factor();
    let gap = TRAY_GAP * scale;
    let left = f64::from(work.position.x);
    let top = f64::from(work.position.y);
    let right = left + f64::from(work.size.width);
    let bottom = top + f64::from(work.size.height);
    let width = (WIDTH * scale).min(f64::from(work.size.width));
    let height = (height.clamp(165.0, 900.0) * scale).min(f64::from(work.size.height));
    let (x, y) = if let Some((point, size)) = anchor {
        let x = point.x + (size.width - width) / 2.0;
        let center_x = point.x + size.width / 2.0;
        let center_y = point.y + size.height / 2.0;
        if center_y < top {
            (x, point.y + size.height + gap)
        } else if center_x < left {
            (point.x + size.width + gap, center_y - height / 2.0)
        } else if center_x >= right {
            (point.x - width - gap, center_y - height / 2.0)
        } else {
            (x, point.y - height - gap)
        }
    } else {
        (
            right - width - gap,
            if cfg!(target_os = "macos") {
                top + gap
            } else {
                bottom - height - gap
            },
        )
    };
    // Work-area dimensions are physical pixels, including on a secondary high-DPI display.
    window.set_position(PhysicalPosition::new(
        x.clamp(left, right - width).round() as i32,
        y.clamp(top, bottom - height).round() as i32,
    ))?;
    window.set_size(PhysicalSize::new(
        width.round() as u32,
        height.round() as u32,
    ))
}

fn destroy(window: &WebviewWindow) -> tauri::Result<()> {
    window.destroy()?;
    window.state::<Monitor>().forget_window(window.label());
    Ok(())
}

fn show_settings(window: &WebviewWindow) -> tauri::Result<()> {
    let monitor = window.state::<Monitor>();
    monitor.state.lock().unwrap().quit.clear_confirmation();
    window.eval("window.wamShowSettings = true;")?;
    window.emit("show-settings", ())
}

#[tauri::command]
fn get_snapshot(window: WebviewWindow) -> Option<Snapshot> {
    let monitor = window.state::<Monitor>();
    let state = monitor.state.lock().unwrap();
    (state.window.as_deref() == Some(window.label()))
        .then_some(state.snapshot.as_ref())
        .flatten()
        .cloned()
}

#[tauri::command]
fn get_settings(window: WebviewWindow) -> Settings {
    window.state::<Monitor>().state.lock().unwrap().settings
}

#[tauri::command]
async fn set_settings(app: AppHandle, settings: Settings) -> Result<Settings, String> {
    tauri::async_runtime::spawn_blocking(move || app.state::<Preferences>().apply(&app, settings))
        .await
        .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn quit_app(
    window: WebviewWindow,
    target: Target,
    force: bool,
    confirmation: Option<u32>,
    membership: Option<String>,
) -> Result<Reply, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let monitor = window.state::<Monitor>();
        let action = {
            let mut state = monitor.state.lock().unwrap();
            if state.window.as_deref() != Some(window.label()) {
                return Err("The popover is closed".into());
            }
            let state = &mut *state;
            let details = state.details.as_ref().ok_or("No recent process sample")?;
            match state
                .quit
                .begin(details, target, force, confirmation, membership.as_deref())?
            {
                Ok(action) => action,
                Err(reply) => return Ok(reply),
            }
        };
        let report =
            platform::close_processes(&action.processes(), action.force, action.tried_polite);
        let reply = monitor.state.lock().unwrap().quit.finish(action, report);
        monitor.wake();
        reply
    })
    .await
    .map_err(|error| error.to_string())?
}

#[tauri::command]
fn open_settings(window: WebviewWindow) -> Result<(), String> {
    show_settings(&window).map_err(|error| error.to_string())
}

#[tauri::command]
async fn resize_popover(window: WebviewWindow, height: f64) -> Result<(), String> {
    place(&window, height, None).map_err(|error| error.to_string())
}

#[tauri::command]
fn close_popover(window: WebviewWindow) -> Result<(), String> {
    destroy(&window).map_err(|error| error.to_string())
}

#[tauri::command]
fn quit_monitor(app: AppHandle) {
    app.exit(0);
}
