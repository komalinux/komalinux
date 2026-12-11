//! Helpers shared by the Koma OS userspace binaries.
//!
//! The `komad` init daemon and the `koma-selftest` harness must agree on build
//! discovery, mount parsing and service logging. Keeping those routines in one
//! crate guarantees that a fix on one side cannot silently drift from the other.

pub mod build;
pub mod config;
pub mod logs;
pub mod mountinfo;
pub mod proc;
pub mod tool;

use sha2::{Digest, Sha256};

pub const DEFAULT_PATH: &str =
    "/linux/resources/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
pub const CONFIG_SYMLINK: &str = "/etc";
pub const SYSTEM_CONFIG_ROOT: &str = "/system/config";
pub const SERVICE_LOG_ROOT: &str = "/system/data/logs";
pub const DEFAULT_LOG_MAX_BYTES: u64 = 1024 * 1024;
pub const DEFAULT_LOG_RETENTION: usize = 3;
pub const TTY_COUNT: usize = 6;
pub const EXT4_SUPER_MAGIC: i64 = 0xEF53;

pub fn resolve_effective_path() -> String {
    match std::env::var("PATH") {
        Ok(val) if !val.trim().is_empty() => val,
        _ => DEFAULT_PATH.to_string(),
    }
}

pub fn sha256(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

pub fn power_off() -> ! {
    println!("[INFO] powering off guest");
    unsafe {
        libc::reboot(libc::RB_POWER_OFF);
    }
    std::process::exit(0);
}
