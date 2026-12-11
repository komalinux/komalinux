use crate::resolve_effective_path;
use crate::TTY_COUNT;
use std::fs;
use std::time::Duration;

const DBUS_SEND_BINARY: &str = "/linux/resources/bin/dbus-send";

pub fn process_comm(pid: u32) -> Option<String> {
    fs::read_to_string(format!("/proc/{pid}/comm"))
        .ok()
        .map(|value| value.trim().to_string())
}

pub fn process_pid_by_comm(comm: &str) -> Option<u32> {
    let entries = fs::read_dir("/proc").ok()?;
    for entry in entries.flatten() {
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|value| value.parse::<u32>().ok())
        else {
            continue;
        };
        if process_comm(pid).as_deref() == Some(comm) {
            return Some(pid);
        }
    }
    None
}

pub fn tty_service_names() -> Vec<String> {
    (1..=TTY_COUNT).map(|index| format!("tty{index}")).collect()
}

pub fn dbus_name_owned(name: &str) -> bool {
    std::process::Command::new(DBUS_SEND_BINARY)
        .env("PATH", resolve_effective_path())
        .args([
            "--system",
            "--print-reply",
            "--reply-timeout=500",
            "--dest=org.freedesktop.DBus",
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus.GetNameOwner",
        ])
        .arg(format!("string:{name}"))
        .output()
        .map(|output| output.status.success())
        .unwrap_or(false)
}

pub fn wait_for_dbus_name(name: &str, timeout_ms: u64) -> bool {
    let attempts = (timeout_ms / 100).max(1);
    for _ in 0..attempts {
        if dbus_name_owned(name) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    false
}
