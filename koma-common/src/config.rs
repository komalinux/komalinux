use crate::EXT4_SUPER_MAGIC;
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

pub fn adm_group_id() -> u32 {
    match fs::read_to_string(Path::new(crate::SYSTEM_CONFIG_ROOT).join("group")) {
        Ok(contents) => contents
            .lines()
            .find_map(|line| {
                let mut fields = line.split(':');
                if fields.next() == Some("adm") {
                    fields.nth(1).and_then(|value| value.parse::<u32>().ok())
                } else {
                    None
                }
            })
            .unwrap_or(0),
        Err(_) => 0,
    }
}

pub fn config_named_id(path: &str, name: &str) -> u32 {
    fs::read_to_string(path)
        .ok()
        .and_then(|contents| {
            contents.lines().find_map(|line| {
                let mut fields = line.split(':');
                if fields.next() == Some(name) {
                    fields.nth(1).and_then(|value| value.parse::<u32>().ok())
                } else {
                    None
                }
            })
        })
        .unwrap_or(0)
}

pub fn chown_config_path(path: &Path, uid: u32, gid: u32) -> io::Result<()> {
    if unsafe { libc::geteuid() } != 0 {
        return Ok(());
    }
    let path_cstr = std::ffi::CString::new(path.as_os_str().as_bytes())
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let result = unsafe { libc::chown(path_cstr.as_ptr(), uid, gid) };
    if result == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

pub fn filesystem_magic(path: &str) -> io::Result<i64> {
    let path_cstr = std::ffi::CString::new(path)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let mut stat = std::mem::MaybeUninit::<libc::statfs>::zeroed();
    let result = unsafe { libc::statfs(path_cstr.as_ptr(), stat.as_mut_ptr()) };
    if result == 0 {
        let stat = unsafe { stat.assume_init() };
        #[allow(clippy::unnecessary_cast)]
        let magic = stat.f_type as i64;
        Ok(magic)
    } else {
        Err(io::Error::last_os_error())
    }
}

pub fn is_definitive_root_magic(magic: i64) -> bool {
    magic == EXT4_SUPER_MAGIC
}

pub fn is_definitive_root() -> bool {
    filesystem_magic("/")
        .map(is_definitive_root_magic)
        .unwrap_or(false)
}
