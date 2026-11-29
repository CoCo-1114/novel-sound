//! Pool persistence for the sandbox. Temporary files exist only in guest memory.

use std::{collections::HashMap, io, path::Path, sync::Mutex};

use once_cell::sync::Lazy;

use super::capability;

const POOL: &str = "device_pool.json";
static TEMP: Lazy<Mutex<HashMap<String, Vec<u8>>>> = Lazy::new(|| Mutex::new(HashMap::new()));

pub async fn create_dir_all(_path: impl AsRef<Path>) -> io::Result<()> {
    Ok(())
}

pub async fn read(path: impl AsRef<Path>) -> io::Result<Vec<u8>> {
    let path = key(path.as_ref())?;
    if path == POOL {
        return capability(1, b"device_pool").map_err(|_| not_found());
    }
    TEMP.lock()
        .unwrap()
        .get(path)
        .cloned()
        .ok_or_else(not_found)
}

pub async fn write(path: impl AsRef<Path>, data: impl AsRef<[u8]>) -> io::Result<()> {
    let path = key(path.as_ref())?;
    if path == POOL {
        let input = [b"device_pool\0".as_slice(), data.as_ref()].concat();
        capability(2, &input).map_err(|_| io::Error::other("pool storage unavailable"))?;
    } else {
        TEMP.lock()
            .unwrap()
            .insert(path.to_owned(), data.as_ref().to_vec());
    }
    Ok(())
}

pub async fn remove_file(path: impl AsRef<Path>) -> io::Result<()> {
    let path = key(path.as_ref())?;
    if path == POOL {
        capability(3, b"device_pool").map_err(|_| io::Error::other("pool storage unavailable"))?;
    } else {
        TEMP.lock().unwrap().remove(path);
    }
    Ok(())
}

pub async fn rename(from: impl AsRef<Path>, to: impl AsRef<Path>) -> io::Result<()> {
    let data = read(&from).await?;
    write(&to, data).await?;
    remove_file(&from).await
}

fn key(path: &Path) -> io::Result<&str> {
    path.file_name()
        .and_then(|name| name.to_str())
        .ok_or_else(not_found)
}

fn not_found() -> io::Error {
    io::ErrorKind::NotFound.into()
}
