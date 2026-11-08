use std::time::Duration;

/// Calls `check(n)` up to `attempts` times, waiting 500 ms between the calls, and returns the first
/// `Some`. After the last call it gives up with `None` without waiting again.
pub async fn poll_until<F, T>(mut check: F, attempts: u32) -> Option<T>
where
    F: FnMut(u32) -> Option<T>,
{
    for n in 1..=attempts {
        if let Some(found) = check(n) {
            return Some(found);
        }
        if n < attempts {
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
    }
    None
}
