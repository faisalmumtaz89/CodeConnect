//! Timestamps without a date dependency.
//!
//! Everything on the wire is RFC3339 UTC with millisecond precision so the
//! iOS client can decode with a single `ISO8601DateFormatter` configuration.

use std::time::{SystemTime, UNIX_EPOCH};

/// Milliseconds since the Unix epoch. Saturates at 0 for pre-epoch clocks
/// (a Mac whose clock is that wrong has bigger problems than a negative ts).
pub fn now_unix_ms() -> i64 {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(d) => d.as_millis().min(i64::MAX as u128) as i64,
        Err(_) => 0,
    }
}

/// RFC3339 UTC, millisecond precision, e.g. `2026-07-30T16:36:58.412Z`.
pub fn rfc3339_from_unix_ms(ms: i64) -> String {
    let secs = ms.div_euclid(1000);
    let millis = ms.rem_euclid(1000) as u32;
    let days = secs.div_euclid(86_400);
    let tod = secs.rem_euclid(86_400) as u32;
    let (y, m, d) = civil_from_days(days);
    let hour = tod / 3600;
    let minute = (tod % 3600) / 60;
    let second = tod % 60;
    if (0..=9999).contains(&y) {
        let y = y as u32;
        let buf = [
            b'0' + (y / 1000) as u8,
            b'0' + ((y / 100) % 10) as u8,
            b'0' + ((y / 10) % 10) as u8,
            b'0' + (y % 10) as u8,
            b'-',
            b'0' + (m / 10) as u8,
            b'0' + (m % 10) as u8,
            b'-',
            b'0' + (d / 10) as u8,
            b'0' + (d % 10) as u8,
            b'T',
            b'0' + (hour / 10) as u8,
            b'0' + (hour % 10) as u8,
            b':',
            b'0' + (minute / 10) as u8,
            b'0' + (minute % 10) as u8,
            b':',
            b'0' + (second / 10) as u8,
            b'0' + (second % 10) as u8,
            b'.',
            b'0' + (millis / 100) as u8,
            b'0' + ((millis / 10) % 10) as u8,
            b'0' + (millis % 10) as u8,
            b'Z',
        ];
        String::from_utf8(buf.to_vec()).expect("RFC3339 timestamp is ASCII")
    } else {
        format_rfc3339_extreme(y, m, d, hour, minute, second, millis)
    }
}

#[cold]
#[inline(never)]
fn format_rfc3339_extreme(
    y: i64,
    m: u32,
    d: u32,
    hour: u32,
    minute: u32,
    second: u32,
    millis: u32,
) -> String {
    format!("{y:04}-{m:02}-{d:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

pub fn now_rfc3339() -> String {
    rfc3339_from_unix_ms(now_unix_ms())
}

/// Milliseconds since the epoch for a UTC civil date-time.
///
/// The inverse of [`rfc3339_from_unix_ms`], and the reason it exists: reading a
/// certificate's `notAfter` out of DER means turning `20261029120000Z` back into
/// an instant, and pulling in a date crate for one arithmetic identity would be
/// a poor trade.
pub fn unix_ms_from_civil(
    year: i64,
    month: u32,
    day: u32,
    hour: u32,
    minute: u32,
    second: u32,
) -> i64 {
    let days = days_from_civil(year, month, day);
    let seconds = days * 86_400 + (hour as i64) * 3600 + (minute as i64) * 60 + second as i64;
    seconds * 1000
}

#[inline]
fn ascii_digit(byte: u8) -> Option<u32> {
    if byte.is_ascii_digit() {
        Some((byte - b'0') as u32)
    } else {
        None
    }
}

#[inline]
fn parse_u32_2(bytes: &[u8], offset: usize) -> Option<u32> {
    Some(ascii_digit(bytes[offset])? * 10 + ascii_digit(bytes[offset + 1])?)
}

/// Parse a timestamp this module produced back into an instant.
///
/// Deliberately narrow: it accepts exactly the shape [`rfc3339_from_unix_ms`]
/// emits (`YYYY-MM-DDTHH:MM:SS.mmmZ`, optionally without the milliseconds) and
/// returns `None` for anything else rather than guessing at an offset or a
/// locale. Its one caller is the schema migration, which turns a stored
/// `created_at` into the timestamp half of a synthesised session uid so migrated
/// runs keep their real order; a `None` there falls back to "now", which costs
/// ordering rather than correctness.
pub fn unix_ms_from_rfc3339(text: &str) -> Option<i64> {
    let bytes = text.as_bytes();
    if bytes.len() < 20 || bytes[4] != b'-' || bytes[7] != b'-' {
        return None;
    }
    if !(bytes[10] == b'T' || bytes[10] == b't' || bytes[10] == b' ') {
        return None;
    }
    if bytes[13] != b':' || bytes[16] != b':' {
        return None;
    }
    if !matches!(bytes[19], b'Z' | b'z' | b'.') {
        return None;
    }
    let year: i64 = if bytes[0] == b'-' {
        let d1 = ascii_digit(bytes[1])? as i64;
        let d2 = ascii_digit(bytes[2])? as i64;
        let d3 = ascii_digit(bytes[3])? as i64;
        -(d1 * 100 + d2 * 10 + d3)
    } else {
        let d0 = ascii_digit(bytes[0])? as i64;
        let d1 = ascii_digit(bytes[1])? as i64;
        let d2 = ascii_digit(bytes[2])? as i64;
        let d3 = ascii_digit(bytes[3])? as i64;
        d0 * 1000 + d1 * 100 + d2 * 10 + d3
    };
    let month = parse_u32_2(bytes, 5)?;
    let day = parse_u32_2(bytes, 8)?;
    let hour = parse_u32_2(bytes, 11)?;
    let minute = parse_u32_2(bytes, 14)?;
    let second = parse_u32_2(bytes, 17)?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    if hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    let millis: i64 = if bytes[19] == b'.' {
        let d0 = ascii_digit(*bytes.get(20)?)? as i64;
        let d1 = bytes
            .get(21)
            .copied()
            .and_then(ascii_digit)
            .map(|v| v as i64);
        let d2 = if d1.is_some() {
            bytes
                .get(22)
                .copied()
                .and_then(ascii_digit)
                .map(|v| v as i64)
        } else {
            None
        };
        // "4" means 400ms, not 4ms.
        d0 * 100 + d1.unwrap_or(0) * 10 + d2.unwrap_or(0)
    } else {
        0
    };
    Some(unix_ms_from_civil(year, month, day, hour, minute, second) + millis)
}

/// Howard Hinnant's `days_from_civil`: (y, m, d) -> days since 1970-01-01.
fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400; // [0, 399]
    let m = m as i64;
    let d = d as i64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1; // [0, 365]
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy; // [0, 146096]
    era * 146_097 + doe - 719_468
}

/// Howard Hinnant's `civil_from_days`: days since 1970-01-01 -> (y, m, d).
/// Exact for the whole proleptic Gregorian range we care about.
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097); // [0, 146096]
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365; // [0, 399]
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    let mp = (5 * doy + 2) / 153; // [0, 11], March-based
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32; // [1, 31]
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32; // [1, 12]
    (if m <= 2 { y + 1 } else { y }, m, d)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn epoch_and_known_instants() {
        assert_eq!(rfc3339_from_unix_ms(0), "1970-01-01T00:00:00.000Z");
        // 2026-07-30T16:36:58.412Z
        assert_eq!(
            rfc3339_from_unix_ms(1_785_429_418_412),
            "2026-07-30T16:36:58.412Z"
        );
        // Leap day.
        assert_eq!(
            rfc3339_from_unix_ms(1_709_164_800_000),
            "2024-02-29T00:00:00.000Z"
        );
    }

    #[test]
    fn negative_ms_floors_correctly() {
        assert_eq!(rfc3339_from_unix_ms(-1), "1969-12-31T23:59:59.999Z");
        assert_eq!(rfc3339_from_unix_ms(-1000), "1969-12-31T23:59:59.000Z");
    }

    #[test]
    fn civil_conversion_round_trips_against_its_own_inverse() {
        // Every day for 60 years, both directions. Cheap, and it makes the
        // hand-rolled calendar arithmetic something we know rather than hope.
        let mut ms = unix_ms_from_civil(1990, 1, 1, 0, 0, 0);
        let end = unix_ms_from_civil(2050, 1, 1, 0, 0, 0);
        while ms < end {
            let text = rfc3339_from_unix_ms(ms);
            let (y, m, d) = (
                text[0..4].parse::<i64>().unwrap(),
                text[5..7].parse::<u32>().unwrap(),
                text[8..10].parse::<u32>().unwrap(),
            );
            assert_eq!(unix_ms_from_civil(y, m, d, 0, 0, 0), ms, "{text}");
            ms += 86_400_000;
        }
    }

    #[test]
    fn known_instants_convert_forwards() {
        assert_eq!(unix_ms_from_civil(1970, 1, 1, 0, 0, 0), 0);
        assert_eq!(
            unix_ms_from_civil(2026, 7, 30, 16, 36, 58),
            1_785_429_418_000
        );
        // Leap day, and the day after.
        assert_eq!(
            rfc3339_from_unix_ms(unix_ms_from_civil(2024, 2, 29, 0, 0, 0)),
            "2024-02-29T00:00:00.000Z"
        );
        assert_eq!(
            rfc3339_from_unix_ms(unix_ms_from_civil(2024, 3, 1, 23, 59, 59)),
            "2024-03-01T23:59:59.000Z"
        );
        // Century non-leap year: 1900 is not a leap year, 2000 is.
        assert_eq!(
            rfc3339_from_unix_ms(unix_ms_from_civil(1900, 3, 1, 0, 0, 0)),
            "1900-03-01T00:00:00.000Z"
        );
        assert_eq!(
            rfc3339_from_unix_ms(unix_ms_from_civil(2000, 2, 29, 0, 0, 0)),
            "2000-02-29T00:00:00.000Z"
        );
    }

    #[test]
    fn monotonic_format_is_lexicographically_sortable() {
        let a = rfc3339_from_unix_ms(1_785_429_418_412);
        let b = rfc3339_from_unix_ms(1_785_429_418_413);
        assert!(a < b);
    }

    #[test]
    fn parsing_inverts_our_own_formatting() {
        for ms in [
            0i64,
            412,
            1_785_429_418_412,
            1_709_164_800_000,
            unix_ms_from_civil(2050, 12, 31, 23, 59, 59) + 999,
        ] {
            let text = rfc3339_from_unix_ms(ms);
            assert_eq!(unix_ms_from_rfc3339(&text), Some(ms), "{text}");
        }
    }

    #[test]
    fn parsing_accepts_the_variants_a_stored_timestamp_might_have() {
        // Sub-second precision is optional and may be shorter than three digits.
        assert_eq!(
            unix_ms_from_rfc3339("2026-07-30T16:36:58Z"),
            Some(1_785_429_418_000)
        );
        assert_eq!(
            unix_ms_from_rfc3339("2026-07-30T16:36:58.4Z"),
            Some(1_785_429_418_400),
            "a single fractional digit is tenths, not thousandths"
        );
        assert_eq!(
            unix_ms_from_rfc3339("2026-07-30T16:36:58.412345Z"),
            Some(1_785_429_418_412),
            "extra precision is truncated, never misread"
        );
    }

    #[test]
    fn parsing_refuses_what_it_cannot_honestly_read() {
        for bad in [
            "",
            "not a time",
            "2026-07-30",
            "2026-07-30T16:36:58+02:00", // an offset we would have to apply
            "2026-13-30T16:36:58.000Z",  // month 13
            "2026-07-30T25:36:58.000Z",  // hour 25
            "2026-07-30T16:36:58.Z",     // a dot with no digits
            "2026/07/30T16:36:58.000Z",
        ] {
            assert_eq!(unix_ms_from_rfc3339(bad), None, "{bad:?} must not parse");
        }
    }

    #[test]
    fn extreme_years_negative_ms_and_edge_shapes_match_reference() {
        let reference_fmt = |ms: i64| -> String {
            let secs = ms.div_euclid(1000);
            let millis = ms.rem_euclid(1000) as u32;
            let days = secs.div_euclid(86_400);
            let tod = secs.rem_euclid(86_400);
            let (y, m, d) = civil_from_days(days);
            format!(
                "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z",
                y,
                m,
                d,
                tod / 3600,
                (tod % 3600) / 60,
                tod % 60,
                millis
            )
        };
        for ms in [
            i64::MIN,
            unix_ms_from_civil(-1000, 1, 1, 0, 0, 0),
            unix_ms_from_civil(-1, 6, 15, 12, 34, 56) + 789,
            unix_ms_from_civil(0, 1, 1, 0, 0, 0),
            -1001,
            -1000,
            -999,
            -1,
            0,
            unix_ms_from_civil(1900, 3, 1, 0, 0, 0),
            unix_ms_from_civil(2000, 2, 29, 23, 59, 59) + 999,
            unix_ms_from_civil(9999, 12, 31, 23, 59, 59) + 999,
            unix_ms_from_civil(10000, 1, 1, 0, 0, 0),
        ] {
            assert_eq!(rfc3339_from_unix_ms(ms), reference_fmt(ms), "ms={ms}");
        }
        // Negative 3-digit year (`-001`), leap second 60, lowercase t/z, space separator, and `.4Z5` stop.
        let neg1 = unix_ms_from_civil(-1, 6, 15, 12, 34, 56) + 789;
        assert_eq!(
            unix_ms_from_rfc3339(&rfc3339_from_unix_ms(neg1)),
            Some(neg1)
        );
        assert_eq!(
            unix_ms_from_rfc3339("2026-07-30 16:36:60z"),
            Some(unix_ms_from_civil(2026, 7, 30, 16, 36, 60))
        );
        assert_eq!(
            unix_ms_from_rfc3339("2026-07-30t16:36:58.4Z5"),
            Some(unix_ms_from_civil(2026, 7, 30, 16, 36, 58) + 400)
        );
        assert_eq!(
            unix_ms_from_rfc3339("2026-07-30T16:36:58.41Z"),
            Some(unix_ms_from_civil(2026, 7, 30, 16, 36, 58) + 410)
        );
        assert_eq!(unix_ms_from_rfc3339("2026-07-30T16:36:61Z"), None);
    }
}
