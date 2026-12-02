use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct Settings {
    pub show_cpu: bool,
    pub color_by_pressure: bool,
    pub refresh_seconds: u64,
    pub open_at_login: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            show_cpu: false,
            color_by_pressure: true,
            refresh_seconds: 2,
            open_at_login: false,
        }
    }
}

impl<'de> Deserialize<'de> for Settings {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let json = Value::deserialize(deserializer)?;
        let defaults = Self::default();
        let boolean = |key, fallback| json.get(key).and_then(Value::as_bool).unwrap_or(fallback);
        Ok(Self {
            show_cpu: boolean("show_cpu", defaults.show_cpu),
            color_by_pressure: boolean("color_by_pressure", defaults.color_by_pressure),
            refresh_seconds: json
                .get("refresh_seconds")
                .and_then(Value::as_u64)
                .filter(|seconds| matches!(seconds, 1 | 2 | 3 | 5))
                .unwrap_or(defaults.refresh_seconds),
            open_at_login: boolean("open_at_login", defaults.open_at_login),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_run_defaults() {
        let settings = Settings::default();
        assert!(!settings.show_cpu);
        assert!(settings.color_by_pressure);
        assert_eq!(settings.refresh_seconds, 2);
        assert!(!settings.open_at_login);
        assert_eq!(serde_json::from_str::<Settings>("{}").unwrap(), settings);
    }

    #[test]
    fn malformed_fields_default_independently() {
        let settings: Settings = serde_json::from_str(
            r#"{"show_cpu":"yes","color_by_pressure":0,"refresh_seconds":4,"open_at_login":true,"future":[0]}"#,
        )
        .unwrap();
        assert_eq!(
            settings,
            Settings {
                open_at_login: true,
                ..Settings::default()
            }
        );
        for json in ["null", "[]", r#"{"show_cpu":null,"refresh_seconds":-1}"#] {
            assert_eq!(
                serde_json::from_str::<Settings>(json).unwrap(),
                Settings::default()
            );
        }
    }

    #[test]
    fn settings_round_trip() {
        for refresh_seconds in [1, 2, 3, 5] {
            let settings = Settings {
                show_cpu: true,
                color_by_pressure: false,
                refresh_seconds,
                open_at_login: true,
            };
            let json = serde_json::to_string(&settings).unwrap();
            assert_eq!(serde_json::from_str::<Settings>(&json).unwrap(), settings);
        }
    }
}
