use crate::{
    platform::{Cpu, Memory},
    popover::{self, Open},
};
use tauri::{
    image::Image,
    menu::{Menu, MenuItem},
    tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent},
    AppHandle,
};
use wam_core::{Settings, Severity, GIB};

pub const ID: &str = "memory-meter";

pub fn install(app: &AppHandle) -> tauri::Result<()> {
    let open = MenuItem::with_id(app, "open", "Open", true, None::<&str>)?;
    let settings = MenuItem::with_id(app, "settings", "Settings", true, None::<&str>)?;
    let quit = MenuItem::with_id(app, "quit", "Quit", true, None::<&str>)?;
    let menu = Menu::with_items(app, &[&open, &settings, &quit])?;
    TrayIconBuilder::with_id(ID)
        .icon(meter(0.0, Severity::Normal))
        .tooltip("Dedotated Wam · Reading memory")
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| match event.id().as_ref() {
            "open" => popover::request(app.clone(), Open::Monitor, None),
            "settings" => popover::request(app.clone(), Open::Settings, None),
            "quit" => app.exit(0),
            _ => {}
        })
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Down,
                rect,
                ..
            } = event
            {
                popover::request(tray.app_handle().clone(), Open::Toggle, Some(rect));
            }
        })
        .build(app)?;
    Ok(())
}

pub fn update(app: &AppHandle, memory: &Memory, cpu: &Cpu, settings: Settings) {
    if let Some(tray) = app.tray_by_id(ID) {
        let severity = if settings.color_by_pressure {
            memory.severity()
        } else {
            Severity::Normal
        };
        let used = memory.used_percent();
        let gib = |bytes| bytes as f64 / GIB as f64;
        let memory = format!(
            "Memory {used:.0}% · {:.1} of {:.1} GB",
            gib(memory.used_bytes()),
            gib(memory.total_bytes)
        );
        let tooltip = if settings.show_cpu {
            match cpu.total {
                Some(total) => format!("CPU {total:.0}% · {memory}"),
                None => format!("CPU — · {memory}"),
            }
        } else {
            memory
        };
        let _ = tray.set_icon(Some(meter(used, severity)));
        let _ = tray.set_tooltip(Some(tooltip));
    }
}

pub fn show_error(app: &AppHandle) {
    if let Some(tray) = app.tray_by_id(ID) {
        let _ = tray.set_icon(Some(meter(0.0, Severity::Normal)));
        let _ = tray.set_tooltip(Some("Dedotated Wam · Memory reading unavailable"));
    }
}

fn meter(percent: f64, severity: Severity) -> Image<'static> {
    let fill = match severity {
        Severity::Normal => [239, 243, 249],
        Severity::Warning => [255, 166, 65],
        Severity::Critical => [255, 91, 98],
    };
    const DARK: [u8; 3] = [24, 31, 43];
    const TRACK: [u8; 3] = [95, 108, 129];
    let fill_to = 4.0 + 24.0 * (percent.clamp(0.0, 100.0) / 100.0);
    let capsule = |x: f64, y: f64, left: f64, right: f64, radius: f64| {
        (x - x.clamp(left + radius, right - radius)).powi(2) + (y - 16.0).powi(2) <= radius.powi(2)
    };
    let mut rgba = Vec::with_capacity(32 * 32 * 4);
    for y in 0..32 {
        for x in 0..32 {
            let mut channels = [0_u16; 3];
            let mut covered = 0;
            for dy in [0.25, 0.75] {
                for dx in [0.25, 0.75] {
                    let x = f64::from(x) + dx;
                    let y = f64::from(y) + dy;
                    if capsule(x, y, 2.0, 30.0, 8.0) {
                        let color = if capsule(x, y, 4.0, 28.0, 6.0) {
                            if x < fill_to {
                                fill
                            } else {
                                TRACK
                            }
                        } else {
                            DARK
                        };
                        for (sum, value) in channels.iter_mut().zip(color) {
                            *sum += u16::from(value);
                        }
                        covered += 1;
                    }
                }
            }
            if covered == 0 {
                rgba.extend_from_slice(&[0, 0, 0, 0]);
            } else {
                rgba.extend(channels.map(|channel| (channel / covered) as u8));
                rgba.push((covered * 255 / 4) as u8);
            }
        }
    }
    Image::new_owned(rgba, 32, 32)
}
