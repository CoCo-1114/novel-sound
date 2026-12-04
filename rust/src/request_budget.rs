//! Absolute deadlines for requests.

use std::future::Future;
use std::time::Duration;

use tokio::time::Instant;

pub(crate) const HTTP_REQUEST_TIMEOUT: Duration = Duration::from_secs(20);

pub(crate) async fn within<F: Future>(limit: Duration, work: F) -> Result<F::Output, ()> {
    let deadline = Instant::now() + limit;
    let result = tokio::time::timeout_at(deadline, work)
        .await
        .map_err(|_| ())?;
    // CPU work can finish after the deadline without yielding to the timer.
    if Instant::now() >= deadline {
        Err(())
    } else {
        Ok(result)
    }
}
