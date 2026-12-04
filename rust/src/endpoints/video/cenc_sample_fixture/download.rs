use super::super::*;

/// P1-6: manga images (`img_*`) must count toward the same `src_dir`
/// budget as videos and be evicted oldest-first; in-flight and
/// unrelated files must never be deleted.
#[test]
fn src_cache_prune_evicts_oldest_manga_images_too() {
    let dir = std::env::temp_dir().join(format!(
        "fqapp-prune-{}-{:?}",
        std::process::id(),
        std::thread::current().id()
    ));
    let _ = std::fs::create_dir_all(&dir);
    let write_at = |name: &str, size: usize, secs: u64| {
        let path = dir.join(name);
        std::fs::write(&path, vec![b'x'; size]).expect("write cache file");
        std::fs::File::options()
            .write(true)
            .open(&path)
            .expect("open cache file")
            .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(secs))
            .expect("set mtime");
        path
    };
    let old_video = write_at("old.mp4", 60, 50);
    let old_image = write_at("img_old.png", 60, 100);
    let new_image = write_at("img_new.png", 60, 200);
    let in_flight = write_at("img_tmp.png.part", 60, 10);
    let unrelated = write_at("notes.txt", 60, 10);

    // Total counted = 180 (video + 2 images); budget 100 forces eviction
    // of the oldest first: old video, then old image. The kept (newest)
    // image, the in-flight part file, and the unrelated file survive.
    prune_src_cache_with_budget(&dir.to_string_lossy(), &new_image, 100);

    assert!(!old_video.exists(), "oldest video must be evicted");
    assert!(!old_image.exists(), "oldest manga image must be evicted");
    assert!(new_image.exists(), "kept image must survive");
    assert!(in_flight.exists(), "in-flight .part must never be deleted");
    assert!(unrelated.exists(), "unrelated files must never be deleted");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Eviction now runs off the request path, once at a time. While a pass
/// holds the lock a newly scheduled one must skip instead of queueing, and
/// once the lock is free the next request's pass evicts.
#[tokio::test]
async fn scheduled_prune_runs_in_the_background_and_never_overlaps() {
    let dir = std::env::temp_dir().join(format!(
        "fqapp-prune-bg-{}-{:?}",
        std::process::id(),
        std::thread::current().id()
    ));
    let _ = std::fs::create_dir_all(&dir);
    let write_at = |name: &str, secs: u64| {
        let path = dir.join(name);
        std::fs::write(&path, vec![b'x'; 60]).expect("write cache file");
        std::fs::File::options()
            .write(true)
            .open(&path)
            .expect("open cache file")
            .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(secs))
            .expect("set mtime");
        path
    };
    let old_video = write_at("old.mp4", 50);
    let new_video = write_at("new.mp4", 200);
    let src_dir = dir.to_string_lossy().into_owned();

    // Hold the pass lock: a scheduled pass must skip while one is
    // already running instead of queueing behind it.
    let guard = PRUNE_LOCK.lock().await;
    schedule_prune_src_cache_with_budget(&src_dir, new_video.clone(), 100);
    for _ in 0..50 {
        tokio::task::yield_now().await;
    }
    assert!(
        old_video.exists(),
        "a scheduled pass must not run while one is already running"
    );
    drop(guard);

    // Once the lock is free the next scheduled pass evicts. Retry because
    // other tests in this binary share the same pass lock.
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
    while old_video.exists() && tokio::time::Instant::now() < deadline {
        schedule_prune_src_cache_with_budget(&src_dir, new_video.clone(), 100);
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert!(
        !old_video.exists(),
        "the scheduled pass must evict the oldest file"
    );
    assert!(new_video.exists(), "the kept file must survive");
    let _ = std::fs::remove_dir_all(&dir);
}
