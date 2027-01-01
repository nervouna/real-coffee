pub mod codec;
#[cfg(feature = "native")]
mod engine;

#[cfg(test)]
#[cfg(feature = "native")]
mod tests;

#[cfg(feature = "native")]
pub use engine::{
    DeviceInfo, SessionEpoch, SessionTokens, SignInOutcome, SyncIfChangedOutcome, SyncSummary,
    TrashCancellation, TrashOutcome, VaultEngine, VaultStatus,
};
#[cfg(feature = "native")]
pub type VaultService = VaultEngine;

#[cfg(feature = "native")]
pub(crate) fn now_utc_iso8601() -> String {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    now_utc_iso8601_at(secs)
}

#[must_use]
pub fn now_utc_iso8601_at(epoch_secs: u64) -> String {
    format_utc_iso8601(epoch_secs)
}

fn format_utc_iso8601(epoch_secs: u64) -> String {
    let days = i64::try_from(epoch_secs / 86_400).unwrap_or(0);
    let secs_of_day = epoch_secs % 86_400;
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let year_base = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = year_base + i64::from(month <= 2);

    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
}
