mod memory;
mod processes;
mod settings;

pub use memory::{format_bytes, Severity, GIB};
pub use processes::{
    display_name, group_processes, is_protected, quit_plan, AppGroup, Process, QuitPlan,
};
pub use settings::Settings;
