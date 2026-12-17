use std::future::Future;
use std::time::Duration;

/// Runs `op` up to `attempts` times, sleeping 1 s, 2 s, 4 s... between the tries.
pub async fn with_backoff<F, Fut, T, E>(mut op: F, attempts: u32) -> Result<T, E>
where
    F: FnMut(u32) -> Fut,
    Fut: Future<Output = Result<T, E>>,
{
    let mut wait = Duration::from_secs(1);
    let mut n = 1;
    loop {
        match op(n).await {
            Ok(v) => return Ok(v),
            Err(e) if n >= attempts => return Err(e),
            Err(_) => {
                tokio::time::sleep(wait).await;
                wait *= 2;
                n += 1;
            }
        }
    }
}
