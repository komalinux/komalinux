use crate::config::adm_group_id;
use crate::config::chown_config_path;
use crate::{DEFAULT_LOG_MAX_BYTES, DEFAULT_LOG_RETENTION};
use std::fs;
use std::io::{self, Write};
use std::os::unix::fs::{symlink, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

fn default_log_max_bytes() -> u64 {
    DEFAULT_LOG_MAX_BYTES
}

fn default_log_retention() -> usize {
    DEFAULT_LOG_RETENTION
}

#[derive(Debug, Clone, serde::Deserialize, serde::Serialize)]
pub struct LogPolicy {
    #[serde(default = "default_log_max_bytes")]
    pub max_bytes: u64,
    #[serde(default = "default_log_retention")]
    pub retention: usize,
}

impl Default for LogPolicy {
    fn default() -> Self {
        Self {
            max_bytes: DEFAULT_LOG_MAX_BYTES,
            retention: DEFAULT_LOG_RETENTION,
        }
    }
}

pub struct RotatingLog {
    directory: PathBuf,
    current: PathBuf,
    file: fs::File,
    max_bytes: u64,
    retention: usize,
    size: u64,
}

impl RotatingLog {
    pub fn open(root: &Path, service: &str, policy: &LogPolicy, gid: u32) -> io::Result<Self> {
        let directory = root.join(service);
        fs::create_dir_all(&directory)?;
        fs::set_permissions(&directory, fs::Permissions::from_mode(0o750))?;
        chown_config_path(&directory, 0, gid)?;

        let current = directory.join("current.log");
        let file = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o640)
            .open(&current)?;
        fs::set_permissions(&current, fs::Permissions::from_mode(0o640))?;
        chown_config_path(&current, 0, gid)?;
        let size = file.metadata()?.len();

        let alias = root.join(format!("{service}.log"));
        let target = Path::new(service).join("current.log");
        match fs::symlink_metadata(&alias) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                if fs::read_link(&alias)? != target {
                    fs::remove_file(&alias)?;
                    symlink(&target, &alias)?;
                }
            }
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                symlink(&target, &alias)?;
            }
            Err(error) => return Err(error),
        }

        Ok(Self {
            directory,
            current,
            file,
            max_bytes: policy.max_bytes.max(1),
            retention: policy.retention,
            size,
        })
    }

    fn rotated_path(&self, index: usize) -> PathBuf {
        self.directory.join(format!("current.log.{index}"))
    }

    fn rotate(&mut self) -> io::Result<()> {
        if self.retention == 0 {
            fs::remove_file(&self.current)?;
        } else {
            let _ = fs::remove_file(self.rotated_path(self.retention));
            for index in (1..self.retention).rev() {
                match fs::rename(self.rotated_path(index), self.rotated_path(index + 1)) {
                    Ok(()) => {}
                    Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                    Err(error) => return Err(error),
                }
            }
            match fs::rename(&self.current, self.rotated_path(1)) {
                Ok(()) => {}
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error),
            }
        }

        let gid = adm_group_id();
        self.file = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o640)
            .open(&self.current)?;
        fs::set_permissions(&self.current, fs::Permissions::from_mode(0o640))?;
        let _ = chown_config_path(&self.current, 0, gid);
        self.size = 0;
        Ok(())
    }

    pub fn write_all(&mut self, data: &[u8]) -> io::Result<()> {
        if data.is_empty() {
            return Ok(());
        }
        if self.size > 0 && self.size.saturating_add(data.len() as u64) > self.max_bytes {
            self.rotate()?;
        }
        self.file.write_all(data)?;
        self.size = self.size.saturating_add(data.len() as u64);
        Ok(())
    }
}
