use anyhow::{Context, Result, ensure};
use chrono::{DateTime, Local, SecondsFormat};
use serde::{Deserialize, Serialize};

pub fn now() -> i64 {
    Local::now().timestamp_millis()
}
pub fn clock(t: i64) -> String {
    DateTime::from_timestamp_millis(t)
        .map(|d| {
            d.with_timezone(&Local)
                .to_rfc3339_opts(SecondsFormat::Millis, false)
        })
        .unwrap_or_default()
}
pub fn stamp(s: &str) -> Result<i64> {
    let t = if let Ok(n) = s.parse::<i64>() {
        n
    } else {
        DateTime::parse_from_rfc3339(s)
            .context("Expected an ISO 8601 timestamp with UTC offset, or Unix milliseconds")?
            .timestamp_millis()
    };
    ensure!((0..253402214400000).contains(&t), "Timestamp out of range");
    Ok(t)
}
pub fn duration(s: &str) -> Result<i64> {
    let (num, unit) = s
        .split_at_checked(s.len().saturating_sub(1))
        .context("Expected duration such as 30m")?;
    let scale = match unit {
        "s" => 1000,
        "m" => 60000,
        "h" => 3600000,
        "d" => 86400000,
        _ => anyhow::bail!("Use s, m, h or d"),
    };
    let ms = num
        .parse::<i64>()?
        .checked_mul(scale)
        .context("Duration out of range")?;
    ensure!((1000..=31 * 86400000).contains(&ms), "Expected 1s to 31d");
    Ok(ms)
}
#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Span {
    pub start_ms: i64,
    pub end_ms: i64,
}
impl Span {
    pub fn new(a: i64, b: i64, max: i64) -> Result<Self> {
        ensure!(
            a >= 0 && a < b && b - a <= max,
            "Expected a positive interval of at most {max} ms"
        );
        Ok(Self {
            start_ms: a,
            end_ms: b,
        })
    }
    pub fn duration(self) -> i64 {
        self.end_ms - self.start_ms
    }
    pub fn iso(self) -> [String; 2] {
        [clock(self.start_ms), clock(self.end_ms)]
    }
    pub fn overlaps(self, other: Self) -> bool {
        self.start_ms < other.end_ms && self.end_ms > other.start_ms
    }
    pub fn intersection(self, other: Self) -> Option<Self> {
        self.overlaps(other).then(|| Self {
            start_ms: self.start_ms.max(other.start_ms),
            end_ms: self.end_ms.min(other.end_ms),
        })
    }
    pub fn contains(self, other: Self) -> bool {
        self.start_ms <= other.start_ms && self.end_ms >= other.end_ms
    }
    pub fn minus(self, spans: &[Span]) -> Vec<Span> {
        let mut tail = self.start_ms;
        let mut out = vec![];
        for span in merge(spans.to_vec()) {
            if let Some(s) = span.intersection(self) {
                if s.start_ms > tail {
                    out.push(Span {
                        start_ms: tail,
                        end_ms: s.start_ms,
                    });
                }
                tail = s.end_ms;
            }
        }
        if tail < self.end_ms {
            out.push(Span {
                start_ms: tail,
                end_ms: self.end_ms,
            });
        }
        out
    }
}
pub fn merge(mut input: Vec<Span>) -> Vec<Span> {
    input.sort_by_key(|s| s.start_ms);
    let mut out: Vec<Span> = vec![];
    for s in input {
        if let Some(p) = out.last_mut()
            && s.start_ms <= p.end_ms
        {
            p.end_ms = p.end_ms.max(s.end_ms)
        } else {
            out.push(s)
        }
    }
    out
}
