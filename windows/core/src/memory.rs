use serde::Serialize;

/// Warn at 85% physical memory in use or 90% of the system commit limit.
const WARNING_USED_PERCENT: u128 = 85;
const WARNING_COMMIT_PERCENT: u128 = 90;
/// Mark pressure critical at 95% physical usage or 97% of the commit limit.
const CRITICAL_USED_PERCENT: u128 = 95;
const CRITICAL_COMMIT_PERCENT: u128 = 97;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub enum Severity {
    Normal,
    Warning,
    Critical,
}

impl Severity {
    pub fn from_memory(used: u64, total: u64, committed: u64, commit_limit: u64) -> Self {
        let at_least = |value, limit, percent| {
            limit != 0 && u128::from(value) * 100 >= u128::from(limit) * percent
        };
        if at_least(used, total, CRITICAL_USED_PERCENT)
            || at_least(committed, commit_limit, CRITICAL_COMMIT_PERCENT)
        {
            Self::Critical
        } else if at_least(used, total, WARNING_USED_PERCENT)
            || at_least(committed, commit_limit, WARNING_COMMIT_PERCENT)
        {
            Self::Warning
        } else {
            Self::Normal
        }
    }
}

pub const GIB: u64 = 1024 * 1024 * 1024;

pub fn format_bytes(bytes: u64) -> String {
    let gb = bytes as f64 / GIB as f64;
    let mb = bytes as f64 / (1024.0 * 1024.0);
    if gb >= 10.0 {
        format!("{gb:.1} GB")
    } else if gb >= 1.0 {
        format!("{gb:.2} GB")
    } else if mb >= 1.0 {
        format!("{mb:.0} MB")
    } else {
        format!("{:.0} KB", bytes as f64 / 1024.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn physical_usage_thresholds() {
        for (used, expected) in [
            (849, Severity::Normal),
            (850, Severity::Warning),
            (949, Severity::Warning),
            (950, Severity::Critical),
        ] {
            assert_eq!(Severity::from_memory(used, 1000, 0, 0), expected);
        }
    }

    #[test]
    fn commit_thresholds() {
        for (committed, expected) in [
            (899, Severity::Normal),
            (900, Severity::Warning),
            (969, Severity::Warning),
            (970, Severity::Critical),
            (1001, Severity::Critical),
        ] {
            assert_eq!(Severity::from_memory(0, 1000, committed, 1000), expected);
        }
        assert_eq!(
            Severity::from_memory(850, 1000, 970, 1000),
            Severity::Critical
        );
        assert_eq!(
            Severity::from_memory(950, 1000, 900, 1000),
            Severity::Critical
        );
        assert_eq!(Severity::from_memory(0, 0, 0, 0), Severity::Normal);
        assert_eq!(
            Severity::from_memory(u64::MAX, u64::MAX, 0, 0),
            Severity::Critical
        );
    }

    #[test]
    fn formats_binary_units_like_the_mac_app() {
        assert_eq!(format_bytes(10_651_018_895), "9.92 GB");
        assert_eq!(format_bytes(13 * GIB), "13.0 GB");
        assert_eq!(format_bytes(640 * 1024 * 1024), "640 MB");
        assert_eq!(format_bytes(1536), "2 KB");
    }
}
