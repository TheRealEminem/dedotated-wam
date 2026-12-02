use crate::monitor::Monitor;
use std::{fs, io, path::PathBuf, sync::Mutex};
use tauri::{AppHandle, Manager};
use tauri_plugin_autostart::ManagerExt;
use wam_core::Settings;

pub struct Preferences {
    path: PathBuf,
    writes: Mutex<()>,
}

impl Preferences {
    pub fn load() -> io::Result<(Self, Settings)> {
        let path = dirs::config_dir()
            .ok_or_else(|| io::Error::other("User configuration directory is unavailable"))?
            .join("DedotatedWam")
            .join("settings.json");
        let settings = match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_default(),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Settings::default(),
            Err(error) => return Err(error),
        };
        Ok((
            Self {
                path,
                writes: Mutex::new(()),
            },
            settings,
        ))
    }

    pub fn apply(&self, app: &AppHandle, settings: Settings) -> Result<Settings, String> {
        let _write = self.writes.lock().unwrap();
        let monitor = app.state::<Monitor>();
        let previous = monitor.state.lock().unwrap().settings;
        let mut restore_autostart = None;
        if settings.open_at_login != previous.open_at_login {
            let was_enabled = app
                .autolaunch()
                .is_enabled()
                .map_err(|error| error.to_string())?;
            if settings.open_at_login != was_enabled {
                set_autostart(app, settings.open_at_login).map_err(|error| error.to_string())?;
                restore_autostart = Some(was_enabled);
            }
        }
        if let Err(error) = self.save(settings) {
            if let Some(was_enabled) = restore_autostart {
                if let Err(rollback) = set_autostart(app, was_enabled) {
                    return Err(format!("Could not save settings: {error}. Could not restore open at login: {rollback}"));
                }
            }
            return Err(format!("Could not save settings: {error}"));
        }

        monitor.state.lock().unwrap().settings = settings;
        monitor.wake();
        Ok(settings)
    }

    fn save(&self, settings: Settings) -> io::Result<()> {
        let directory = self.path.parent().expect("settings filename has a parent");
        fs::create_dir_all(directory)?;
        let mut temporary = tempfile::NamedTempFile::new_in(directory)?;
        serde_json::to_writer_pretty(&mut temporary, &settings)?;
        temporary.as_file().sync_all()?;
        temporary.persist(&self.path)?;
        Ok(())
    }
}

fn set_autostart(app: &AppHandle, enabled: bool) -> Result<(), tauri_plugin_autostart::Error> {
    let autostart = app.autolaunch();
    if enabled {
        autostart.enable()
    } else {
        autostart.disable()
    }
}
