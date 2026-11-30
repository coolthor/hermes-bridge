use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

const MAX_BYTES: u64 = 5 * 1024 * 1024;
static LOG: OnceLock<BoundedLog> = OnceLock::new();

pub fn configure(directory: &Path) -> io::Result<()> {
    let filename = match std::env::var("HERMES_BRIDGE_LOG").as_deref() {
        Ok("launchd") => "launchd.log",
        Ok("legacy") => "bridge.log",
        _ => return Ok(()),
    };
    let _ = LOG.set(BoundedLog::open(directory.join(filename), MAX_BYTES)?);
    Ok(())
}

pub fn is_enabled() -> bool {
    LOG.get().is_some()
}

pub struct Writer;

impl Write for Writer {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        match LOG.get() {
            Some(log) => log.write(bytes),
            None => io::stdout().write(bytes),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match LOG.get() {
            Some(log) => log
                .file
                .lock()
                .unwrap()
                .as_mut()
                .map_or(Ok(()), File::flush),
            None => io::stdout().flush(),
        }
    }
}

pub fn line(args: std::fmt::Arguments<'_>) {
    // Keep each line together across the bridge's async tasks and rotation.
    let _ = Writer.write_all(format!("{args}\n").as_bytes());
}

struct BoundedLog {
    path: PathBuf,
    previous: PathBuf,
    max_bytes: u64,
    file: Mutex<Option<File>>,
}

impl BoundedLog {
    fn open(path: PathBuf, max_bytes: u64) -> io::Result<Self> {
        let previous = path.with_extension("log.1");
        let file = Self::open_file(&path)?;
        Ok(Self {
            path,
            previous,
            max_bytes,
            file: Mutex::new(Some(file)),
        })
    }

    fn open_file(path: &Path) -> io::Result<File> {
        let file = OpenOptions::new()
            .append(true)
            .create(true)
            .mode(0o600)
            .open(path)?;
        super::restrict_file(path);
        Ok(file)
    }

    fn write(&self, bytes: &[u8]) -> io::Result<usize> {
        const OVERSIZED: &[u8] = b"[oversized log entry omitted]\n";
        let entry = if bytes.len() as u64 <= self.max_bytes {
            bytes
        } else {
            OVERSIZED
        };
        let mut slot = self.file.lock().unwrap();
        if let Some(file) = slot.as_ref() {
            let size = file.metadata()?.len();
            if size.saturating_add(entry.len() as u64) > self.max_bytes {
                if size > self.max_bytes {
                    // An older launcher could have left an unbounded file.
                    file.set_len(self.max_bytes)?;
                }
                fs::rename(&self.path, &self.previous)?;
                *slot = None;
            }
        }
        if slot.is_none() {
            *slot = Some(Self::open_file(&self.path)?);
        }
        slot.as_mut().unwrap().write_all(entry)?;
        Ok(bytes.len())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn retains_one_private_backup_and_bounds_existing_and_new_logs() -> io::Result<()> {
        let path =
            std::env::temp_dir().join(format!("hermes-bridge-log-test-{}", rand::random::<u64>()));
        fs::create_dir(&path)?;
        let log_path = path.join("bridge.log");
        let result = (|| {
            fs::write(&log_path, [b'o'; 80])?;
            let log = BoundedLog::open(log_path.clone(), 64)?;
            let entry = [b'x'; 48];
            log.write(&entry)?;
            assert_eq!(fs::metadata(&log.previous)?.len(), 64);
            log.write(&[b'y'; 80])?;
            assert_eq!(fs::read(&log.previous)?, entry);
            assert_eq!(fs::read(&log_path)?, b"[oversized log entry omitted]\n");
            for file in [&log.path, &log.previous] {
                assert_eq!(fs::metadata(file)?.permissions().mode() & 0o777, 0o600);
            }
            assert_eq!(fs::read_dir(&path)?.count(), 2);
            Ok(())
        })();
        fs::remove_dir_all(path)?;
        result
    }
}
