//! Durations in the config: `"100ms"`, `"10s"`, `"5m"`, `"1h"`, `"30d"`, or an integer of milliseconds.

use std::borrow::Cow;
use std::fmt;
use std::time::Duration;

use schemars::{JsonSchema, Schema, SchemaGenerator, json_schema};
use serde::de::{self, Visitor};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Dur(pub u64);

impl Dur {
    pub const fn ms(ms: u64) -> Self {
        Dur(ms)
    }
    pub const fn secs(s: u64) -> Self {
        Dur(s * 1000)
    }
    pub const fn mins(m: u64) -> Self {
        Dur(m * 60_000)
    }
    pub const fn hours(h: u64) -> Self {
        Dur(h * 3_600_000)
    }
    pub const fn days(d: u64) -> Self {
        Dur(d * 86_400_000)
    }
    pub fn as_ms(self) -> u64 {
        self.0
    }
    pub fn duration(self) -> Duration {
        Duration::from_millis(self.0)
    }

    pub fn parse(s: &str) -> Result<Self, String> {
        let s = s.trim();
        let split = s.find(|c: char| !c.is_ascii_digit()).unwrap_or(s.len());
        let (num, unit) = s.split_at(split);
        let n: u64 = num.parse().map_err(|_| format!("bad duration {s:?}: expected e.g. 100ms, 10s, 5m, 1h, 30d"))?;
        let mult = match unit {
            "" | "ms" => 1,
            "s" => 1000,
            "m" => 60_000,
            "h" => 3_600_000,
            "d" => 86_400_000,
            _ => return Err(format!("bad duration unit in {s:?}: use ms, s, m, h or d")),
        };
        n.checked_mul(mult).map(Dur).ok_or_else(|| format!("duration {s:?} is too large"))
    }
}

impl fmt::Display for Dur {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let ms = self.0;
        for (unit, size) in [("d", 86_400_000), ("h", 3_600_000), ("m", 60_000), ("s", 1000)] {
            if ms != 0 && ms.is_multiple_of(size) {
                return write!(f, "{}{unit}", ms / size);
            }
        }
        write!(f, "{ms}ms")
    }
}

impl Serialize for Dur {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for Dur {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl Visitor<'_> for V {
            type Value = Dur;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a duration such as \"10s\" or milliseconds")
            }
            fn visit_u64<E: de::Error>(self, v: u64) -> Result<Dur, E> {
                Ok(Dur(v))
            }
            fn visit_i64<E: de::Error>(self, v: i64) -> Result<Dur, E> {
                u64::try_from(v).map(Dur).map_err(|_| E::custom("duration must not be negative"))
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Dur, E> {
                Dur::parse(v).map_err(E::custom)
            }
        }
        d.deserialize_any(V)
    }
}

impl JsonSchema for Dur {
    fn schema_name() -> Cow<'static, str> {
        "Duration".into()
    }
    fn json_schema(_: &mut SchemaGenerator) -> Schema {
        json_schema!({
            "description": "A duration: \"100ms\", \"10s\", \"5m\", \"1h\", \"30d\", or an integer of milliseconds",
            "anyOf": [
                {"type": "string", "pattern": "^[0-9]+(ms|s|m|h|d)?$"},
                {"type": "integer", "minimum": 0}
            ]
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    #[test]
    fn parses_and_prints() {
        assert_eq!(Dur::parse("100ms").unwrap(), Dur(100));
        assert_eq!(Dur::parse("10s").unwrap(), Dur::secs(10));
        assert_eq!(Dur::parse("1h").unwrap(), Dur::hours(1));
        assert_eq!(Dur::parse("250").unwrap(), Dur(250));
        assert!(Dur::parse("1w").is_err());
        assert!(Dur::parse("s").is_err());
        assert_eq!(Dur::secs(90).to_string(), "90s");
        assert_eq!(Dur::mins(60).to_string(), "1h");
        assert_eq!(Dur(1500).to_string(), "1500ms");
        assert_eq!(serde_json::from_str::<Dur>("2500").unwrap(), Dur(2500));
        assert_eq!(serde_json::to_string(&Dur::days(30)).unwrap(), "\"30d\"");
    }

    proptest! {
        #[test]
        fn display_round_trips(ms in 0u64..10_000_000_000) {
            prop_assert_eq!(Dur::parse(&Dur(ms).to_string()).unwrap(), Dur(ms));
        }
    }
}
