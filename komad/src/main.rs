use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::ffi::CString;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::Shutdown;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{symlink, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use x509_parser::prelude::{parse_x509_pem, FromDer, ParsedExtension, X509Certificate};

const DEFAULT_PATH: &str =
    "/linux/resources/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
const LINUX_MODULES_ROOT: &str = "/linux/resources/lib/modules";
const LEGACY_MODULE_CERT: &str = "/linux/config/koma/signing_key.x509";
const SYSTEM_CONFIG_ROOT: &str = "/system/config";
const SYSTEM_DATA_ROOT: &str = "/system/data";
const CONFIG_SYMLINK: &str = "/etc";
const USERLAND_SELFTEST_MARKER: &str = "/system/config/koma/userland-selftest-state";
const USERLAND_SELFTEST_HOSTNAME_FILE: &str = "/system/config/hostname";
const USERLAND_SELFTEST_HOSTNAME_VALUE: &str = "koma-selftest";

const SERVICE_LOG_ROOT: &str = "/system/data/logs";
const SERVICE_LOG_POLICY: &str = "/system/config/koma/logs.toml";
const DEFAULT_LOG_MAX_BYTES: u64 = 1024 * 1024;
const DEFAULT_LOG_RETENTION: usize = 3;
const AGETTY_BINARY: &str = "/linux/resources/bin/agetty";
const GETTY_BINARY: &str = "/linux/resources/bin/getty";
const TTY_COUNT: usize = 6;

const DBUS_DAEMON_BINARY: &str = "/linux/resources/bin/dbus-daemon";
const DBUS_SEND_BINARY: &str = "/linux/resources/bin/dbus-send";
const DBUS_LAUNCH_HELPER: &str = "/usr/lib/dbus-1.0/dbus-daemon-launch-helper";
const IWD_BINARY: &str = "/linux/resources/libexec/iwd";
const NETWORK_MANAGER_BINARY: &str = "/linux/resources/bin/NetworkManager";
const NMCLI_BINARY: &str = "/linux/resources/bin/nmcli";
const MACHINE_ID_FILE: &str = "/system/config/machine-id";
const DBUS_MACHINE_ID_LINK: &str = "/system/data/lib/dbus/machine-id";
const CA_BUNDLE_PATH: &str = "/etc/ssl/certs/ca-certificates.crt";
const FIRMWARE_ROOT: &str = "/linux/resources/lib/firmware";
const NETWORK_SELFTEST_MARKER: &str = "/system/config/koma/network-selftest-state";
const TEST_NETWORK_CONNECTION: &str = "koma-ethernet";
const CONCURRENT_NETWORK_DAEMONS: &[&str] = &[
    "dhcpcd",
    "dhclient",
    "udhcpc",
    "systemd-networkd",
    "wpa_supplicant",
    "connman",
    "netctl",
];

static SUPERVISOR: OnceLock<Supervisor> = OnceLock::new();
static SHUTDOWN_REQUESTED: AtomicBool = AtomicBool::new(false);

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "command", rename_all = "lowercase")]
enum Request {
    Status,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Response {
    ok: bool,
    message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    status: Option<StatusResponse>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StatusResponse {
    build_id: String,
    installed_builds: Vec<String>,
    modules: Vec<String>,
}

#[derive(Debug, Default)]
struct DaemonState {
    paths: StatePaths,
}

#[derive(Debug, Clone)]
struct StatePaths {
    builds: PathBuf,
}

impl Default for StatePaths {
    fn default() -> Self {
        Self {
            builds: PathBuf::from("/system/data/koma/builds"),
        }
    }
}

fn resolve_effective_path() -> String {
    match std::env::var("PATH") {
        Ok(val) if !val.trim().is_empty() => val,
        _ => DEFAULT_PATH.to_string(),
    }
}

fn sha256(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

fn validate_build_id_format(build_id: &str) -> Result<(), String> {
    let Some((kernel_version, counter)) = build_id.rsplit_once("-koma.") else {
        return Err(format!(
            "invalid build ID {build_id}; expected <kernel-version>-koma.<counter>"
        ));
    };
    if kernel_version.is_empty()
        || !kernel_version
            .chars()
            .all(|character| character.is_ascii_alphanumeric() || ".-_".contains(character))
        || counter.is_empty()
        || !counter.bytes().all(|byte| byte.is_ascii_digit())
        || counter.parse::<u64>().is_err()
        || counter == "0"
    {
        return Err(format!(
            "invalid build ID {build_id}; expected <kernel-version>-koma.<counter>"
        ));
    }
    Ok(())
}

fn cmdline_selftest() -> Option<String> {
    let cmdline = fs::read_to_string("/proc/cmdline").unwrap_or_default();
    parse_cmdline_selftest(&cmdline)
}

fn parse_cmdline_selftest(cmdline: &str) -> Option<String> {
    cmdline
        .split_whitespace()
        .find_map(|argument| argument.strip_prefix("koma.selftest="))
        .map(str::to_string)
}

fn run_komasys(args: &[&str]) -> Result<String, String> {
    let effective_path = resolve_effective_path();
    let mut command = std::process::Command::new("/linux/resources/bin/komasys");
    command.env("PATH", &effective_path);
    command.args(args);
    let output = command
        .output()
        .map_err(|error| format!("cannot execute komasys: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "komasys failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

fn run_space_isolation_selftest() -> Result<(), String> {
    let create = std::process::Command::new("/linux/resources/bin/koma")
        .args(["space", "create", "dev"])
        .output()
        .map_err(|error| format!("cannot create test space: {error}"))?;
    if !create.status.success() {
        return Err(format!(
            "cannot create test space: {}",
            String::from_utf8_lossy(&create.stderr).trim()
        ));
    }

    let host_marker = Path::new("/system/data/koma/space-host-sentinel");
    fs::write(host_marker, b"host-only")
        .map_err(|error| format!("cannot create /system/data/koma test sentinel: {error}"))?;
    let write_targets = [
        "/linux/resources/.koma-space-selftest",
        "/linux/config/.koma-space-selftest",
        "/system/data/.koma-space-selftest",
        "/system/data/koma/.koma-space-selftest",
        "/system/temp/.koma-space-selftest",
        "/usr/.koma-space-selftest",
        "/etc/.koma-space-selftest",
        "/var/.koma-space-selftest",
        "/srv/.koma-space-selftest",
        "/tmp/.koma-space-selftest",
    ];
    for path in write_targets {
        match fs::remove_file(path) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(format!("cannot prepare space test path {path}: {error}")),
        }
    }

    let mut shell = std::process::Command::new("/linux/resources/bin/koma")
        .args(["space", "shell", "dev"])
        .env("SHELL", "/bin/sh")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .map_err(|error| format!("cannot launch koma space shell: {error}"))?;
    let commands = concat!(
        "set -e\n",
        "printf 'KOMA_SPACE=%s\\nPS1=%s\\n' \"$KOMA_SPACE\" \"$PS1\"\n",
        "touch /linux/resources/.koma-space-selftest /linux/config/.koma-space-selftest ",
        "/system/data/.koma-space-selftest /system/data/koma/.koma-space-selftest ",
        "/system/temp/.koma-space-selftest ",
        "/usr/.koma-space-selftest /etc/.koma-space-selftest /var/.koma-space-selftest ",
        "/srv/.koma-space-selftest /tmp/.koma-space-selftest\n",
        "if [ -e /system/data/koma/space-host-sentinel ]; then echo HOST_STATE_EXPOSED; exit 29; fi\n",
        "if [ -e /system/spaces ]; then echo SPACE_STORAGE_EXPOSED; exit 30; fi\n",
        "if nested_err=$(/linux/resources/bin/koma space list 2>&1); then echo NESTED_SPACE_LIST_ALLOWED; exit 31; fi\n",
        "case \"$nested_err\" in *\"space ativo\"*) ;; *) echo \"NESTED_SPACE_LIST_BAD_ERROR: $nested_err\"; exit 32;; esac\n",
        "if nested_err=$(/linux/resources/bin/koma space create nested 2>&1); then echo NESTED_SPACE_CREATE_ALLOWED; exit 33; fi\n",
        "case \"$nested_err\" in *\"space ativo\"*) ;; *) echo \"NESTED_SPACE_CREATE_BAD_ERROR: $nested_err\"; exit 34;; esac\n",
        "if nested_err=$(/linux/resources/bin/koma space run dev /bin/true 2>&1); then echo NESTED_SPACE_RUN_ALLOWED; exit 35; fi\n",
        "case \"$nested_err\" in *\"space ativo\"*) ;; *) echo \"NESTED_SPACE_RUN_BAD_ERROR: $nested_err\"; exit 36;; esac\n",
        "exit\n",
    );
    shell
        .stdin
        .take()
        .ok_or_else(|| "space shell stdin was not piped".to_string())?
        .write_all(commands.as_bytes())
        .map_err(|error| format!("cannot send commands to space shell: {error}"))?;
    let shell_output = shell
        .wait_with_output()
        .map_err(|error| format!("cannot wait for space shell: {error}"))?;
    let stdout = String::from_utf8_lossy(&shell_output.stdout);
    if !shell_output.status.success() {
        return Err(format!(
            "space shell failed: {}{}",
            stdout,
            String::from_utf8_lossy(&shell_output.stderr)
        ));
    }
    if !stdout.lines().any(|line| line == "KOMA_SPACE=dev") {
        return Err(format!("space shell did not export KOMA_SPACE: {stdout}"));
    }
    if !stdout
        .lines()
        .any(|line| line.starts_with("PS1=root@") && line.contains("[space:dev]# "))
    {
        return Err(format!("space shell prompt is malformed: {stdout}"));
    }

    let run_output = std::process::Command::new("/linux/resources/bin/koma")
        .args([
            "space",
            "run",
            "dev",
            "/bin/sh",
            "-c",
            "printf 'RUN_SPACE=%s\\n' \"$KOMA_SPACE\"",
        ])
        .output()
        .map_err(|error| format!("cannot run command in space: {error}"))?;
    if !run_output.status.success()
        || !String::from_utf8_lossy(&run_output.stdout).contains("RUN_SPACE=dev")
    {
        return Err(format!(
            "space run did not export KOMA_SPACE: {}{}",
            String::from_utf8_lossy(&run_output.stdout),
            String::from_utf8_lossy(&run_output.stderr)
        ));
    }

    for path in write_targets {
        if Path::new(path).exists() {
            return Err(format!("space write escaped into the host: {path}"));
        }
    }
    match fs::read(host_marker) {
        Ok(contents) if contents == b"host-only" => {}
        _ => return Err("space changed the host /system/data/koma sentinel".to_string()),
    }
    fs::remove_file(host_marker)
        .map_err(|error| format!("cannot remove /system/data/koma test sentinel: {error}"))?;
    let remove = std::process::Command::new("/linux/resources/bin/koma")
        .args(["space", "rm", "dev"])
        .status()
        .map_err(|error| format!("cannot remove test space: {error}"))?;
    if !remove.success() {
        return Err("cannot remove test space after isolation checks".to_string());
    }
    Ok(())
}

fn power_off() -> ! {
    println!("[INFO] powering off guest");
    unsafe {
        libc::reboot(libc::RB_POWER_OFF);
    }
    std::process::exit(0);
}

fn run_manual_shell() {
    let shell = if Path::new("/bin/sh").exists() {
        "/bin/sh"
    } else {
        "/bin/busybox"
    };

    let effective_path = resolve_effective_path();
    println!("[INFO] launching interactive shell on serial console");
    for _ in 0..10 {
        if Path::new("/dev/ttyS0").exists() {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let mut command = Command::new(shell);
    if shell.ends_with("busybox") {
        command.arg("sh");
    }
    command.env("PATH", &effective_path);
    command.env("TERM", "linux");
    command.env("PS1", "koma# ");
    unsafe {
        command.pre_exec(|| {
            if libc::setsid() < 0 {
                return Err(std::io::Error::last_os_error());
            }
            let serial = b"/dev/ttyS0\0";
            let fd = libc::open(serial.as_ptr().cast(), libc::O_RDWR);
            if fd >= 0 {
                libc::dup2(fd, 0);
                libc::dup2(fd, 1);
                libc::dup2(fd, 2);
                if fd > 2 {
                    libc::close(fd);
                }
            }
            Ok(())
        });
    }
    match command.spawn() {
        Ok(mut child) => {
            let _ = child.wait();
        }
        Err(error) => {
            println!("[FAIL] manual shell failed to spawn: {error}");
        }
    }
}

fn default_log_max_bytes() -> u64 {
    DEFAULT_LOG_MAX_BYTES
}

fn default_log_retention() -> usize {
    DEFAULT_LOG_RETENTION
}

#[derive(Debug, Clone, Deserialize, Serialize)]
struct LogPolicy {
    #[serde(default = "default_log_max_bytes")]
    max_bytes: u64,
    #[serde(default = "default_log_retention")]
    retention: usize,
}

impl Default for LogPolicy {
    fn default() -> Self {
        Self {
            max_bytes: DEFAULT_LOG_MAX_BYTES,
            retention: DEFAULT_LOG_RETENTION,
        }
    }
}

impl LogPolicy {
    fn load(path: &Path) -> Self {
        match fs::read_to_string(path) {
            Ok(contents) => match toml::from_str::<Self>(&contents) {
                Ok(mut policy) => {
                    if policy.max_bytes == 0 {
                        policy.max_bytes = DEFAULT_LOG_MAX_BYTES;
                    }
                    policy
                }
                Err(error) => {
                    println!(
                        "[WARN] logs: invalid policy at {}: {error}; using defaults",
                        path.display()
                    );
                    Self::default()
                }
            },
            Err(error) if error.kind() == io::ErrorKind::NotFound => Self::default(),
            Err(error) => {
                println!(
                    "[WARN] logs: cannot read policy at {}: {error}; using defaults",
                    path.display()
                );
                Self::default()
            }
        }
    }
}

fn adm_group_id() -> u32 {
    match fs::read_to_string(Path::new(SYSTEM_CONFIG_ROOT).join("group")) {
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

fn tty_service_names() -> Vec<String> {
    (1..=TTY_COUNT).map(|index| format!("tty{index}")).collect()
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct NetworkService {
    name: &'static str,
    comm: &'static str,
    binary: &'static str,
    args: Vec<&'static str>,
    dbus_name: Option<&'static str>,
}

fn network_service_plan() -> Vec<NetworkService> {
    vec![
        NetworkService {
            name: "dbus",
            comm: "dbus-daemon",
            binary: DBUS_DAEMON_BINARY,
            args: vec!["--system", "--nofork", "--nopidfile", "--nosyslog"],
            dbus_name: Some("org.freedesktop.DBus"),
        },
        NetworkService {
            name: "iwd",
            comm: "iwd",
            binary: IWD_BINARY,
            args: Vec::new(),
            dbus_name: Some("net.connman.iwd"),
        },
        NetworkService {
            name: "NetworkManager",
            comm: "NetworkManager",
            binary: NETWORK_MANAGER_BINARY,
            args: vec!["--no-daemon"],
            dbus_name: Some("org.freedesktop.NetworkManager"),
        },
    ]
}

/// Shutdown must tear the network stack down in reverse dependency order.
fn shutdown_priority(service: &str) -> usize {
    match service {
        "NetworkManager" => 0,
        "iwd" => 1,
        "dbus" => 2,
        "systemd-udevd" => 3,
        _ => 4,
    }
}

fn sort_services_for_shutdown(services: &mut [(String, u32)]) {
    services.sort_by(|left, right| {
        shutdown_priority(&left.0)
            .cmp(&shutdown_priority(&right.0))
            .then_with(|| left.0.cmp(&right.0))
    });
}

struct RotatingLog {
    directory: PathBuf,
    current: PathBuf,
    file: fs::File,
    max_bytes: u64,
    retention: usize,
    size: u64,
}

impl RotatingLog {
    fn open(root: &Path, service: &str, policy: &LogPolicy, gid: u32) -> io::Result<Self> {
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

    fn write_all(&mut self, data: &[u8]) -> io::Result<()> {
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

type SharedLog = Arc<Mutex<RotatingLog>>;

fn process_comm(pid: u32) -> Option<String> {
    fs::read_to_string(format!("/proc/{pid}/comm"))
        .ok()
        .map(|value| value.trim().to_string())
}

fn process_parent_pid(pid: u32) -> Option<u32> {
    let status = fs::read_to_string(format!("/proc/{pid}/status")).ok()?;
    status.lines().find_map(|line| {
        line.strip_prefix("PPid:")
            .and_then(|value| value.trim().parse::<u32>().ok())
    })
}

fn process_pid_by_comm(comm: &str) -> Option<u32> {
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

fn wait_for_process_comm(comm: &str, timeout_ms: u64) -> Option<u32> {
    let attempts = (timeout_ms / 50).max(1);
    for _ in 0..attempts {
        if let Some(pid) = process_pid_by_comm(comm) {
            return Some(pid);
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    None
}

fn dbus_name_owned(name: &str) -> bool {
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

fn wait_for_dbus_name(name: &str, timeout_ms: u64) -> bool {
    let attempts = (timeout_ms / 100).max(1);
    for _ in 0..attempts {
        if dbus_name_owned(name) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    false
}

struct Supervisor {
    root: PathBuf,
    policy: LogPolicy,
    gid: u32,
    logs: Mutex<HashMap<String, SharedLog>>,
    children: Mutex<HashMap<String, u32>>,
}

impl Supervisor {
    fn init() -> Result<Self, String> {
        let root = PathBuf::from(SERVICE_LOG_ROOT);
        fs::create_dir_all(&root)
            .map_err(|error| format!("cannot create {}: {error}", root.display()))?;
        let gid = adm_group_id();
        fs::set_permissions(&root, fs::Permissions::from_mode(0o750))
            .map_err(|error| format!("cannot set mode on {}: {error}", root.display()))?;
        chown_config_path(&root, 0, gid)
            .map_err(|error| format!("cannot chown {}: {error}", root.display()))?;
        Ok(Self {
            root,
            policy: LogPolicy::load(Path::new(SERVICE_LOG_POLICY)),
            gid,
            logs: Mutex::new(HashMap::new()),
            children: Mutex::new(HashMap::new()),
        })
    }

    fn logger(&self, service: &str) -> Result<SharedLog, String> {
        let mut logs = self
            .logs
            .lock()
            .map_err(|_| "service log registry is poisoned".to_string())?;
        if let Some(logger) = logs.get(service) {
            return Ok(logger.clone());
        }
        let logger = Arc::new(Mutex::new(
            RotatingLog::open(&self.root, service, &self.policy, self.gid)
                .map_err(|error| format!("cannot open log for {service}: {error}"))?,
        ));
        logs.insert(service.to_string(), logger.clone());
        Ok(logger)
    }

    fn write_line(&self, service: &str, line: &str) {
        self.write_bytes(service, format!("{line}\n").as_bytes());
    }

    fn write_bytes(&self, service: &str, bytes: &[u8]) {
        if let Ok(logger) = self.logger(service) {
            if let Ok(mut logger) = logger.lock() {
                let _ = logger.write_all(bytes);
            }
        }
    }

    fn spawn_service(&self, service: &str, program: &str, args: &[String]) -> io::Result<Child> {
        let logger = self.logger(service).ok();
        let mut command = Command::new(program);
        command
            .args(args)
            .env("PATH", resolve_effective_path())
            .stdin(Stdio::null());
        if logger.is_some() {
            command.stdout(Stdio::piped()).stderr(Stdio::piped());
        } else {
            command.stdout(Stdio::null()).stderr(Stdio::null());
        }
        let mut child = command.spawn()?;
        if let Some(logger) = logger {
            if let Some(stdout) = child.stdout.take() {
                spawn_log_pump(stdout, logger.clone());
            }
            if let Some(stderr) = child.stderr.take() {
                spawn_log_pump(stderr, logger);
            }
        }
        if let Ok(mut children) = self.children.lock() {
            children.insert(service.to_string(), child.id());
        }
        Ok(child)
    }

    fn supervise_existing(
        &'static self,
        service: String,
        program: String,
        args: Vec<String>,
        child: Child,
    ) {
        std::thread::spawn(move || {
            self.supervise_loop(service, program, args, Some(child));
        });
    }

    fn supervise_loop(
        &'static self,
        service: String,
        program: String,
        args: Vec<String>,
        mut child: Option<Child>,
    ) {
        loop {
            if SHUTDOWN_REQUESTED.load(Ordering::SeqCst) {
                self.stop_service(&service);
                return;
            }

            if let Some(mut running) = child.take() {
                let status = running.wait();
                if let Ok(mut children) = self.children.lock() {
                    children.remove(&service);
                }
                if SHUTDOWN_REQUESTED.load(Ordering::SeqCst) {
                    return;
                }
                let status = match status {
                    Ok(status) => format!("{status}"),
                    Err(error) => format!("wait failed: {error}"),
                };
                let message = format!(
                    "supervisor: {} exited with {}; restarting after {} ms",
                    service, status, 250
                );
                self.write_line(&service, &message);
                self.write_line("komad", &message);
                std::thread::sleep(Duration::from_millis(250));
                if SHUTDOWN_REQUESTED.load(Ordering::SeqCst) {
                    return;
                }
            }

            match self.spawn_service(&service, &program, &args) {
                Ok(spawned) => {
                    let message = format!("supervisor: {service} started (pid {})", spawned.id());
                    self.write_line(&service, &message);
                    self.write_line("komad", &message);
                    child = Some(spawned);
                }
                Err(error) => {
                    let message = format!("supervisor: cannot start {service}: {error}");
                    self.write_line("komad", &message);
                    println!("[WARN] {message}");
                    std::thread::sleep(Duration::from_secs(1));
                }
            }
        }
    }

    fn stop_service(&self, service: &str) {
        if let Ok(children) = self.children.lock() {
            if let Some(pid) = children.get(service) {
                unsafe {
                    libc::kill(*pid as libc::pid_t, libc::SIGTERM);
                }
            }
        }
    }

    fn stop_all_services(&self) {
        let mut services = match self.children.lock() {
            Ok(children) => children
                .iter()
                .map(|(name, pid)| (name.clone(), *pid))
                .collect::<Vec<_>>(),
            Err(_) => Vec::new(),
        };
        sort_services_for_shutdown(&mut services);
        for (_, pid) in &services {
            unsafe {
                libc::kill(*pid as libc::pid_t, libc::SIGTERM);
            }
        }
        if !services.is_empty() {
            std::thread::sleep(Duration::from_millis(500));
        }
        for (_, pid) in services {
            unsafe {
                libc::kill(pid as libc::pid_t, libc::SIGKILL);
            }
        }
    }

    fn start_tty_supervision(&'static self) {
        if !is_definitive_root() {
            return;
        }
        let agetty = if Path::new(AGETTY_BINARY).is_file() {
            AGETTY_BINARY
        } else if Path::new(GETTY_BINARY).is_file() {
            GETTY_BINARY
        } else {
            let message = "tty: agetty/getty ausente; supervisão de TTY desativada";
            self.write_line("komad", message);
            println!("[WARN] {message}");
            return;
        };

        let mut supervised = Vec::new();
        for tty in tty_service_names() {
            let device = format!("/dev/{tty}");
            if !Path::new(&device).exists() {
                let message = format!("tty: {device} ausente; TTY ignorado");
                self.write_line("komad", &message);
                println!("[WARN] {message}");
                continue;
            }
            let args = vec!["--noclear".to_string(), tty.clone(), "linux".to_string()];
            match self.spawn_service(&tty, agetty, &args) {
                Ok(child) => {
                    let message = format!(
                        "supervisor: {} iniciado (pid {}) em {}",
                        tty,
                        child.id(),
                        device
                    );
                    self.write_line(&tty, &message);
                    self.supervise_existing(tty.clone(), agetty.to_string(), args, child);
                    supervised.push(tty);
                }
                Err(error) => {
                    let message = format!("tty: cannot start {tty}: {error}");
                    self.write_line("komad", &message);
                    println!("[WARN] {message}");
                }
            }
        }
        let message = format!(
            "tty: supervisão ativa em {}",
            if supervised.is_empty() {
                "nenhum TTY".to_string()
            } else {
                supervised.join(", ")
            }
        );
        self.write_line("komad", &message);
        println!("[INFO] {message}");
    }

    fn start_network_stack(&'static self) {
        if let Err(error) = ensure_network_state_directories() {
            let message = format!("network: cannot prepare state directories: {error}");
            self.write_line("komad", &message);
            println!("[WARN] {message}");
            return;
        }
        if !Path::new(DBUS_DAEMON_BINARY).is_file() {
            let message = "network: dbus-daemon ausente; pilha de rede desativada";
            self.write_line("komad", message);
            println!("[WARN] {message}");
            return;
        }

        let plan = network_service_plan();
        let mut dbus_ready = false;
        for service in plan {
            if service.name != "dbus" && !dbus_ready {
                let message = format!(
                    "network: {} não iniciado porque o barramento D-Bus não está pronto",
                    service.name
                );
                self.write_line("komad", &message);
                println!("[WARN] {message}");
                continue;
            }
            if !Path::new(service.binary).is_file() {
                let message = format!(
                    "network: {} ausente em {}; serviço ignorado",
                    service.name, service.binary
                );
                self.write_line("komad", &message);
                println!("[WARN] {message}");
                continue;
            }

            let args = service
                .args
                .iter()
                .map(|value| value.to_string())
                .collect::<Vec<_>>();
            let already_running = process_pid_by_comm(service.comm);
            if let Some(pid) = already_running {
                let message = format!(
                    "network: {} já está em execução (pid {pid}); supervisão preservada",
                    service.name
                );
                self.write_line("komad", &message);
                println!("[INFO] {message}");
            } else {
                match self.spawn_service(service.name, service.binary, &args) {
                    Ok(child) => {
                        let message =
                            format!("supervisor: {} iniciado (pid {})", service.name, child.id());
                        self.write_line(service.name, &message);
                        self.write_line("komad", &message);
                        self.supervise_existing(
                            service.name.to_string(),
                            service.binary.to_string(),
                            args,
                            child,
                        );
                        println!("[INFO] network: {} iniciado", service.name);
                    }
                    Err(error) => {
                        let message = format!("network: cannot start {}: {error}", service.name);
                        self.write_line("komad", &message);
                        println!("[WARN] {message}");
                        if service.name == "dbus" {
                            return;
                        }
                        continue;
                    }
                }
            }

            let ready = match service.dbus_name {
                Some(name) => wait_for_dbus_name(name, 5000),
                None => true,
            };
            if service.name == "dbus" {
                dbus_ready = ready || Path::new("/run/dbus/system_bus_socket").exists();
            }
            if ready {
                let message = format!("network: {} pronto no D-Bus", service.name);
                self.write_line("komad", &message);
                println!("[INFO] {message}");
            } else {
                let message = format!(
                    "network: {} não confirmou o nome D-Bus; supervisão continua",
                    service.name
                );
                self.write_line("komad", &message);
                println!("[WARN] {message}");
            }
        }

        let message = "network: pilha supervisionada na ordem dbus -> iwd -> NetworkManager";
        self.write_line("komad", message);
        println!("[INFO] {message}");
    }

    fn start_kernel_log_collector(&'static self) {
        let logger = match self.logger("kernel") {
            Ok(logger) => logger,
            Err(error) => {
                println!("[WARN] logs: cannot open kernel log: {error}");
                return;
            }
        };
        std::thread::spawn(move || {
            let path = if Path::new("/dev/kmsg").exists() {
                "/dev/kmsg"
            } else {
                "/proc/kmsg"
            };
            let file = match fs::File::open(path) {
                Ok(file) => file,
                Err(error) => {
                    if let Ok(mut logger) = logger.lock() {
                        let _ = logger.write_all(
                            format!(
                                "komad: kernel log unavailable ({path}: {error}); boot continues\n"
                            )
                            .as_bytes(),
                        );
                    }
                    return;
                }
            };
            let mut reader = BufReader::new(file);
            let mut line = Vec::new();
            loop {
                line.clear();
                match reader.read_until(b'\n', &mut line) {
                    Ok(0) => std::thread::sleep(Duration::from_millis(200)),
                    Ok(_) => {
                        if !line.ends_with(b"\n") {
                            line.push(b'\n');
                        }
                        if let Ok(mut logger) = logger.lock() {
                            if logger.write_all(&line).is_err() {
                                std::thread::sleep(Duration::from_millis(200));
                            }
                        }
                    }
                    Err(_) => {
                        std::thread::sleep(Duration::from_millis(200));
                    }
                }
            }
        });
        println!("[INFO] logs: kernel collector started from /dev/kmsg");
    }
}

fn spawn_log_pump<R>(mut reader: R, logger: SharedLog)
where
    R: Read + Send + 'static,
{
    std::thread::spawn(move || {
        let mut buffer = [0u8; 4096];
        loop {
            match reader.read(&mut buffer) {
                Ok(0) => break,
                Ok(count) => {
                    if let Ok(mut logger) = logger.lock() {
                        if logger.write_all(&buffer[..count]).is_err() {
                            break;
                        }
                    } else {
                        break;
                    }
                }
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
    });
}

fn supervisor() -> Option<&'static Supervisor> {
    SUPERVISOR.get()
}

fn log_service_line(service: &str, line: &str) {
    if let Some(supervisor) = supervisor() {
        supervisor.write_line(service, line);
    }
}

fn initialize_supervisor() -> Result<(), String> {
    let supervisor = Supervisor::init()?;
    let _ = SUPERVISOR.set(supervisor);
    log_service_line("komad", "komad: service supervisor initialized");
    Ok(())
}

extern "C" fn shutdown_signal_handler(_signal: libc::c_int) {
    SHUTDOWN_REQUESTED.store(true, Ordering::SeqCst);
}

fn install_shutdown_handlers() {
    unsafe {
        libc::signal(libc::SIGTERM, shutdown_signal_handler as libc::sighandler_t);
        libc::signal(libc::SIGINT, shutdown_signal_handler as libc::sighandler_t);
        libc::signal(libc::SIGQUIT, shutdown_signal_handler as libc::sighandler_t);
    }
}

fn start_shutdown_guard() {
    let Some(supervisor) = supervisor() else {
        return;
    };
    std::thread::spawn(move || loop {
        if SHUTDOWN_REQUESTED.load(Ordering::SeqCst) {
            supervisor.write_line("komad", "komad: shutdown requested; stopping services");
            supervisor.stop_all_services();
            power_off();
        }
        std::thread::sleep(Duration::from_millis(100));
    });
}

fn expect_exact_mount(entries: &[MountEntry], path: &str) -> Result<MountEntry, String> {
    find_exact_mount_from(entries, path)
        .ok_or_else(|| format!("findmnt {path}: mount point is missing"))
}

fn expect_resolved_mount(entries: &[MountEntry], path: &str) -> Result<MountEntry, String> {
    resolve_mount_from(entries, path)
        .ok_or_else(|| format!("findmnt {path}: no filesystem contains this path"))
}

fn expect_ext4_writable(entry: &MountEntry, path: &str) -> Result<(), String> {
    if entry.fs_type != "ext4" {
        return Err(format!(
            "findmnt {path}: expected ext4, found {}",
            entry.fs_type
        ));
    }
    if mount_is_read_only(entry) || !mount_has_option(entry, "rw") {
        return Err(format!(
            "findmnt {path}: expected rw, found {}",
            entry.options
        ));
    }
    Ok(())
}

fn check_compat_symlinks() -> Result<(), String> {
    for (alias, target) in COMPAT_SYMLINKS {
        let destination = fs::read_link(alias)
            .map_err(|error| format!("compatibility symlink {alias} is invalid: {error}"))?;
        if destination != Path::new(target) {
            return Err(format!(
                "compatibility symlink {alias} points to {}, expected {target}",
                destination.display()
            ));
        }
        if !Path::new(alias).exists() {
            return Err(format!("compatibility symlink {alias} is dangling"));
        }
    }
    Ok(())
}

fn check_directory_writable(directory: &str) -> Result<(), String> {
    let path = Path::new(directory).join(format!(".koma-selftest-3b-write-{}", std::process::id()));
    fs::write(&path, b"ok")
        .map_err(|error| format!("cannot write a marker in {directory}: {error}"))?;
    fs::File::open(&path)
        .and_then(|file| file.sync_all())
        .map_err(|error| format!("cannot sync marker in {directory}: {error}"))?;
    fs::remove_file(&path).map_err(|error| format!("cannot remove marker in {directory}: {error}"))
}

fn read_selftest_marker(path: &str) -> Result<Option<String>, String> {
    match fs::read_to_string(path) {
        Ok(value) => Ok(Some(value)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(format!("cannot read persistence marker {path}: {error}")),
    }
}

fn check_persistence_markers() -> Result<&'static str, String> {
    let system_marker = read_selftest_marker(SELFTEST_SYSTEM_MARKER)?;
    let home_marker = read_selftest_marker(SELFTEST_HOME_MARKER)?;
    match (system_marker, home_marker) {
        (None, None) => {
            write_atomic(
                Path::new(SELFTEST_SYSTEM_MARKER),
                SELFTEST_MARKER_VALUE.as_bytes(),
            )?;
            write_atomic(
                Path::new(SELFTEST_HOME_MARKER),
                SELFTEST_MARKER_VALUE.as_bytes(),
            )?;
            unsafe {
                libc::sync();
            }
            Ok("boot1")
        }
        (Some(system), Some(home))
            if system == SELFTEST_MARKER_VALUE && home == SELFTEST_MARKER_VALUE =>
        {
            Ok("boot2")
        }
        (Some(_), Some(_)) => Err("persistence markers contain unexpected contents".to_string()),
        _ => Err("only one of the /system and /home persistence markers exists".to_string()),
    }
}

fn run_disk_boot_selftest(suite: &str) {
    println!("[INFO] running 3b disk boot selftest {suite}");
    let result = (|| -> Result<&'static str, String> {
        let pid1 = fs::read_to_string("/proc/1/comm")
            .map_err(|error| format!("cannot read /proc/1/comm: {error}"))?;
        if pid1.trim() != "komad" {
            return Err(format!("PID 1 is {}, expected komad", pid1.trim()));
        }

        let active = active_build_id()?;
        let catalog = Path::new(LINUX_MODULES_ROOT).join(&active);
        if !catalog.join("modules.dep").is_file() {
            return Err(format!(
                "module catalog for the active build is missing: {}",
                catalog.display()
            ));
        }
        let module_path = run_tool("/linux/resources/bin/modinfo", &["-n", "virtio_net"])?;
        if !module_path.contains(&format!("/modules/{active}/")) {
            return Err(format!(
                "modinfo resolved virtio_net outside the active Build ID {active}: {module_path}"
            ));
        }
        println!(
            "[INFO] module catalog: {}/modules.dep (virtio_net -> {})",
            catalog.display(),
            module_path.trim()
        );

        // findmnt accepts a single positional target and, unlike --target, it
        // requires that target to be an exact mount point. Use --target for
        // each path so /linux, /system and /home resolve to the containing
        // filesystem even when they are ordinary directories on the root.
        for target in ["/linux", "/system", "/system/temp", "/home"] {
            let findmnt_output = std::process::Command::new("/linux/resources/bin/findmnt")
                .args(["-no", "FSTYPE,OPTIONS", "--target", target])
                .output()
                .map_err(|error| format!("cannot execute findmnt for {target}: {error}"))?;
            if !findmnt_output.status.success() {
                return Err(format!(
                    "findmnt {target} failed: {}",
                    String::from_utf8_lossy(&findmnt_output.stderr).trim()
                ));
            }
            let line = String::from_utf8_lossy(&findmnt_output.stdout);
            let line = line.trim();
            if line.is_empty() {
                return Err(format!("findmnt {target} returned no output"));
            }
            println!("[INFO] findmnt: {target} {line}");
        }

        let entries = read_mount_entries()
            .map_err(|error| format!("cannot read /proc/self/mountinfo: {error}"))?;

        let linux = expect_resolved_mount(&entries, "/linux")?;
        expect_ext4_writable(&linux, "/linux")?;
        println!(
            "[INFO] findmnt /linux: FSTYPE={} OPTIONS={} SOURCE={}",
            linux.fs_type, linux.options, linux.source
        );

        let esp = expect_exact_mount(&entries, "/linux/boot/efi")?;
        if esp.fs_type != "vfat" {
            return Err(format!(
                "findmnt /linux/boot/efi: expected vfat, found {}",
                esp.fs_type
            ));
        }
        if !mount_is_read_only(&esp) {
            return Err(format!(
                "findmnt /linux/boot/efi: expected ro, found {}",
                esp.options
            ));
        }
        println!(
            "[INFO] findmnt /linux/boot/efi: FSTYPE={} OPTIONS={} SOURCE={}",
            esp.fs_type, esp.options, esp.source
        );

        let system = expect_resolved_mount(&entries, "/system")?;
        expect_ext4_writable(&system, "/system")?;
        println!(
            "[INFO] findmnt /system: FSTYPE={} OPTIONS={} SOURCE={}",
            system.fs_type, system.options, system.source
        );

        let system_temp = expect_exact_mount(&entries, "/system/temp")?;
        if system_temp.fs_type != "tmpfs" {
            return Err(format!(
                "findmnt /system/temp: expected tmpfs, found {}",
                system_temp.fs_type
            ));
        }
        for option in ["nosuid", "nodev"] {
            if !mount_has_option(&system_temp, option) {
                return Err(format!(
                    "findmnt /system/temp: missing option {option} in {}",
                    system_temp.options
                ));
            }
        }
        let system_temp_mode = fs::metadata("/system/temp")
            .map_err(|error| format!("cannot inspect /system/temp mode: {error}"))?
            .mode()
            & 0o7777;
        if system_temp_mode != 0o1777 {
            return Err(format!(
                "/system/temp: expected mode 1777, found {system_temp_mode:o}"
            ));
        }
        println!(
            "[INFO] findmnt /system/temp: FSTYPE={} OPTIONS={} SOURCE={}",
            system_temp.fs_type, system_temp.options, system_temp.source
        );

        let home = expect_resolved_mount(&entries, "/home")?;
        expect_ext4_writable(&home, "/home")?;
        println!(
            "[INFO] findmnt /home: FSTYPE={} OPTIONS={} SOURCE={}",
            home.fs_type, home.options, home.source
        );

        check_compat_symlinks()?;
        check_directory_writable("/linux")?;
        check_directory_writable("/")?;
        check_directory_writable("/system")?;
        check_directory_writable("/home")?;
        check_persistence_markers()
    })();

    match result {
        Ok(phase) => {
            println!("[PASS] {suite} {phase}");
            if phase == "boot2" {
                println!("[PASS] {suite}");
            }
        }
        Err(error) => println!("[FAIL] {suite}: {error}"),
    }
    power_off();
}

fn driver_bound_count(bus: &str, driver: &str) -> Result<usize, String> {
    let root = format!("/sys/bus/{bus}/drivers/{driver}");
    let entries = fs::read_dir(&root)
        .map_err(|error| format!("cannot inspect {bus} driver {driver}: {error}"))?;
    let mut count = 0;
    for entry in entries.flatten() {
        let path = entry.path();
        if !entry
            .file_type()
            .map(|kind| kind.is_symlink())
            .unwrap_or(false)
        {
            continue;
        }
        if fs::canonicalize(&path)
            .map(|target| target.to_string_lossy().contains("/devices/"))
            .unwrap_or(false)
        {
            count += 1;
        }
    }
    Ok(count)
}

fn network_interface_driver(name: &str) -> Option<String> {
    fs::read_link(format!("/sys/class/net/{name}/device/driver"))
        .ok()
        .and_then(|path| {
            path.file_name()
                .map(|value| value.to_string_lossy().to_string())
        })
}

fn run_udev_selftest(suite: &str) {
    println!("[INFO] running 3c udev selftest {suite}");
    let result = (|| -> Result<(), String> {
        if !is_definitive_root() {
            return Err("3c udev selftest requires the definitive ext4 root".to_string());
        }
        let active = active_build_id()?;

        for (bus, driver) in [
            ("pci", "e1000"),
            ("virtio", "virtio_net"),
            ("pci", "ata_piix"),
        ] {
            let count = driver_bound_count(bus, driver)?;
            if count == 0 {
                return Err(format!("{driver} is not bound to any {bus} device"));
            }
            println!("[INFO] udev: {driver} vinculado a {count} dispositivo(s) {bus}");
        }

        let lsmod = run_tool("/linux/resources/bin/lsmod", &[])?;
        for module in ["e1000", "virtio_net", "ata_piix"] {
            if !lsmod
                .lines()
                .any(|line| line.split_whitespace().next() == Some(module))
            {
                return Err(format!(
                    "lsmod does not list the automatically loaded {module}"
                ));
            }
        }
        println!("[INFO] udev: lsmod lista e1000, virtio_net e ata_piix");

        let mut interfaces = 0;
        let net_entries = fs::read_dir("/sys/class/net")
            .map_err(|error| format!("cannot scan /sys/class/net: {error}"))?;
        for entry in net_entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if name == "lo" {
                continue;
            }
            let query = format!("--path=/sys/class/net/{name}");
            let info = run_tool(
                "/linux/resources/bin/udevadm",
                &["info", "--query=property", query.as_str()],
            )?;
            if !info.lines().any(|line| line == format!("INTERFACE={name}")) {
                return Err(format!("udevadm info has no INTERFACE for {name}"));
            }
            let driver = network_interface_driver(&name).unwrap_or_else(|| "unknown".to_string());
            println!("[INFO] udev: udevadm info {name} driver={driver}");
            interfaces += 1;
        }
        if interfaces == 0 {
            return Err("udevadm info found no network interface".to_string());
        }

        for module in ["e1000", "virtio_net", "ata_piix"] {
            let path = run_tool("/linux/resources/bin/modinfo", &["-n", module])?;
            if !path.contains(&format!("/modules/{active}/")) {
                return Err(format!(
                    "modinfo resolved {module} outside the active Build ID {active}: {path}"
                ));
            }
            run_tool("/linux/resources/bin/modprobe", &["-n", "-v", module])
                .map_err(|error| format!("modprobe -n {module} failed offline: {error}"))?;
            println!("[INFO] udev: modprobe -n {module} resolved in {active}");
        }

        let modules_root = Path::new("/linux/resources/lib/modules");
        let mut builds: Vec<String> = fs::read_dir(modules_root)
            .map_err(|error| format!("cannot scan {}: {error}", modules_root.display()))?
            .flatten()
            .filter(|entry| entry.path().is_dir())
            .map(|entry| entry.file_name().to_string_lossy().to_string())
            .collect();
        builds.sort();
        if builds != vec![active.clone()] {
            return Err(format!(
                "module catalog mixes Build IDs: found {builds:?}, expected [{active}]"
            ));
        }
        println!("[INFO] udev: catálogo de módulos contém somente {active}");

        for module in read_loaded_modules() {
            let path = run_tool("/linux/resources/bin/modinfo", &["-n", module.as_str()])
                .map_err(|error| format!("cannot resolve loaded module {module}: {error}"))?;
            if !path.contains(&format!("/modules/{active}/")) {
                return Err(format!(
                    "loaded module {module} comes from a foreign Build ID: {path}"
                ));
            }
        }
        println!("[INFO] udev: todos os módulos carregados pertencem a {active}");

        Ok(())
    })();

    match result {
        Ok(()) => println!("[PASS] {suite}"),
        Err(error) => println!("[FAIL] {suite}: {error}"),
    }
    power_off();
}

const SELFTEST_STATE_PHASE: &str = "/system/data/koma/selftest-3d-phase";
const GRUB_MENU_PATH: &str = "/system/data/koma/boot/grub.cfg";

fn check_installed_builds_and_menu() -> Result<Vec<String>, String> {
    let paths = StatePaths::default();
    let active = active_build_id()?;
    let installed = discover_installed_builds(&paths)?;
    if !installed.iter().any(|build| build == &active) {
        return Err(format!(
            "active build {active} is not listed among the installed builds: {installed:?}"
        ));
    }

    let listed = run_komasys(&["builds"])?;
    for build in &installed {
        if !listed.lines().any(|line| line.trim() == build) {
            return Err(format!(
                "komasys builds is missing the installed build {build}"
            ));
        }
    }

    let menu = fs::read_to_string(GRUB_MENU_PATH)
        .map_err(|error| format!("cannot read {GRUB_MENU_PATH}: {error}"))?;
    let default_marker = format!("# Default build: {active}");
    if !menu.contains(&default_marker) {
        return Err(format!(
            "GRUB menu does not mark the active build as default: {default_marker}"
        ));
    }
    for build in &installed {
        let entry = format!("menuentry \"Koma OS {build}\"");
        if !menu.contains(&entry) {
            return Err(format!("GRUB menu is missing the entry: {entry}"));
        }
        let kernel = format!("/system/data/koma/builds/{build}/vmlinuz");
        if !menu.contains(&kernel) {
            return Err(format!("GRUB menu is missing the kernel: {kernel}"));
        }
        let initramfs = format!("/system/data/koma/builds/{build}/initramfs.cpio");
        if !menu.contains(&initramfs) {
            return Err(format!("GRUB menu is missing the initramfs: {initramfs}"));
        }
    }
    Ok(installed)
}

fn state_selftest_phase() -> Result<String, String> {
    match fs::read_to_string(SELFTEST_STATE_PHASE) {
        Ok(value) => {
            let value = value.trim().to_string();
            if value.is_empty() {
                Ok("boot1".to_string())
            } else {
                Ok(value)
            }
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok("boot1".to_string()),
        Err(error) => Err(format!("cannot read state selftest phase: {error}")),
    }
}

fn set_state_selftest_phase(phase: &str) -> Result<(), String> {
    write_atomic(
        Path::new(SELFTEST_STATE_PHASE),
        format!("{phase}\n").as_bytes(),
    )
}

fn expect_status(markers: &[&str]) -> Result<String, String> {
    let status = run_komasys(&["status"])?;
    for marker in markers {
        if !status.contains(marker) {
            return Err(format!("komasys status is missing {marker:?}: {status}"));
        }
    }
    Ok(status)
}

fn run_state_selftest(suite: &str) {
    println!("[INFO] running 3d state selftest {suite}");
    let result = (|| -> Result<&'static str, String> {
        if !is_definitive_root() {
            return Err("3d state selftest requires the definitive ext4 root".to_string());
        }
        let phase = state_selftest_phase()?;
        println!("[INFO] 3d state selftest phase: {phase}");

        match phase.as_str() {
            "boot1" => {
                let status = expect_status(&["build_id:"])?;
                println!("[INFO] 3d boot1 status: {status}");
                let installed = check_installed_builds_and_menu()?;
                println!("[INFO] 3d boot1 installed builds: {installed:?}");
                check_directory_writable("/linux")?;
                check_directory_writable("/system")?;
                check_directory_writable("/home")?;
                set_state_selftest_phase("boot2")?;
                Ok("boot1")
            }
            "boot2" => {
                let status = expect_status(&["build_id:"])?;
                println!("[INFO] 3d boot2 status: {status}");
                let installed = check_installed_builds_and_menu()?;
                println!("[INFO] 3d boot2 installed builds: {installed:?}");
                match fs::remove_file(SELFTEST_STATE_PHASE) {
                    Ok(()) => {}
                    Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                    Err(error) => {
                        return Err(format!("cannot remove state selftest phase: {error}"))
                    }
                }
                Ok("boot2")
            }
            other => Err(format!("unknown 3d state selftest phase: {other}")),
        }
    })();

    match result {
        Ok(phase) => {
            println!("[PASS] {suite} {phase}");
            if phase == "boot2" {
                println!("[PASS] {suite}");
            }
        }
        Err(error) => println!("[FAIL] {suite}: {error}"),
    }
    power_off();
}

fn check_accounts() -> Result<(), String> {
    let passwd = fs::read_to_string("/system/config/passwd")
        .map_err(|error| format!("cannot read /system/config/passwd: {error}"))?;
    let koma_line = passwd
        .lines()
        .find(|line| line.starts_with("koma:"))
        .ok_or_else(|| "the koma test account is missing from /etc/passwd".to_string())?;
    let fields: Vec<&str> = koma_line.split(':').collect();
    if fields.len() < 7 {
        return Err(format!("invalid koma entry in /etc/passwd: {koma_line}"));
    }
    let uid: u32 = fields[2]
        .parse()
        .map_err(|error| format!("invalid koma uid: {error}"))?;
    let gid: u32 = fields[3]
        .parse()
        .map_err(|error| format!("invalid koma gid: {error}"))?;
    if uid != 1000 || gid != 1000 {
        return Err(format!("koma has uid={uid} gid={gid}, expected 1000/1000"));
    }
    if fields[5] != "/home/koma" || fields[6] != "/bin/sh" {
        return Err(format!(
            "koma home/shell are {} and {}, expected /home/koma and /bin/sh",
            fields[5], fields[6]
        ));
    }

    let group = fs::read_to_string("/system/config/group")
        .map_err(|error| format!("cannot read /system/config/group: {error}"))?;
    for name in ["audio", "video", "input", "netdev", "wheel", "adm"] {
        if !group
            .lines()
            .any(|line| line.split(':').next() == Some(name))
        {
            return Err(format!("required group {name} is missing from /etc/group"));
        }
    }

    let shadow = fs::read_to_string("/system/config/shadow")
        .map_err(|error| format!("cannot read /system/config/shadow: {error}"))?;
    let koma_shadow = shadow
        .lines()
        .find(|line| line.split(':').next() == Some("koma"))
        .ok_or_else(|| "the koma entry is missing from /etc/shadow".to_string())?;
    let hash = koma_shadow.split(':').nth(1).unwrap_or("");
    if !hash.starts_with("$6$") {
        return Err("the koma password is not stored as a SHA-512 crypt hash".to_string());
    }
    if shadow.contains("koma\n") {
        return Err("the koma password appears in clear text in /etc/shadow".to_string());
    }

    let sudoers = fs::read_to_string("/system/config/sudoers")
        .map_err(|error| format!("cannot read /system/config/sudoers: {error}"))?;
    if !sudoers.contains("%wheel ALL=(ALL:ALL) ALL") {
        return Err("/etc/sudoers does not authorize the wheel group".to_string());
    }

    let home = fs::metadata("/home/koma")
        .map_err(|error| format!("cannot inspect /home/koma: {error}"))?;
    if !home.is_dir() {
        return Err("/home/koma is not a directory".to_string());
    }
    if home.uid() != 1000 || home.gid() != 1000 {
        return Err(format!(
            "/home/koma has uid={} gid={}, expected 1000/1000",
            home.uid(),
            home.gid()
        ));
    }
    let mode = home.mode() & 0o777;
    if mode != 0o750 {
        return Err(format!("/home/koma has mode {mode:o}, expected 750"));
    }
    Ok(())
}

fn run_sudo_rs_as_koma(arguments: &[&str]) -> Result<std::process::Output, String> {
    let mut command = Command::new("/linux/resources/bin/setpriv");
    command
        .args([
            "--reuid=1000",
            "--regid=1000",
            "--init-groups",
            "/linux/resources/bin/sudo",
            "-S",
            "-p",
            "",
        ])
        .args(arguments)
        .env("PATH", resolve_effective_path())
        .env("HOME", "/home/koma")
        .env("USER", "koma")
        .env("LOGNAME", "koma")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command
        .spawn()
        .map_err(|error| format!("cannot launch sudo-rs as koma: {error}"))?;
    child
        .stdin
        .take()
        .ok_or_else(|| "sudo-rs stdin was not piped".to_string())?
        .write_all(b"koma\n")
        .map_err(|error| format!("cannot send the test password to sudo-rs: {error}"))?;
    child
        .wait_with_output()
        .map_err(|error| format!("cannot wait for sudo-rs: {error}"))
}

fn check_sudo_rs() -> Result<(), String> {
    run_tool("/linux/resources/bin/visudo", &["-c"])
        .map_err(|error| format!("visudo rejected the image-time policy: {error}"))?;

    let output = run_sudo_rs_as_koma(&["id"])?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    if !output.status.success() || !stdout.contains("uid=0(root)") {
        return Err(format!(
            "sudo-rs authentication as koma failed: {} {}",
            stdout,
            String::from_utf8_lossy(&output.stderr)
        ));
    }

    let listing = run_sudo_rs_as_koma(&["-l"])?;
    if !listing.status.success() {
        return Err(format!(
            "sudo -l failed for koma: {}",
            String::from_utf8_lossy(&listing.stderr)
        ));
    }

    println!("[INFO] sudo-rs: autenticação de koma, sudo -l e execução privilegiada validadas");
    Ok(())
}

fn check_disk_tools() -> Result<(), String> {
    let directory = Path::new("/system/temp/koma-userland-selftest");
    let _ = fs::remove_dir_all(directory);
    fs::create_dir_all(directory)
        .map_err(|error| format!("cannot create {}: {error}", directory.display()))?;

    let ext4_image = directory.join("ext4.img");
    let file = fs::File::create(&ext4_image)
        .map_err(|error| format!("cannot create {}: {error}", ext4_image.display()))?;
    file.set_len(16 * 1024 * 1024)
        .map_err(|error| format!("cannot size {}: {error}", ext4_image.display()))?;
    drop(file);
    let ext4 = ext4_image.to_string_lossy().to_string();
    run_tool(
        "/linux/resources/bin/mke2fs",
        &["-q", "-F", "-t", "ext4", &ext4],
    )?;
    run_tool("/linux/resources/bin/e2fsck", &["-fn", &ext4])?;

    let fat_image = directory.join("fat.img");
    let file = fs::File::create(&fat_image)
        .map_err(|error| format!("cannot create {}: {error}", fat_image.display()))?;
    file.set_len(16 * 1024 * 1024)
        .map_err(|error| format!("cannot size {}: {error}", fat_image.display()))?;
    drop(file);
    let fat = fat_image.to_string_lossy().to_string();
    run_tool("/linux/resources/bin/mkfs.fat", &["-F", "32", &fat])?;
    run_tool("/linux/resources/bin/fsck.fat", &["-n", &fat])?;

    let mountpoint = directory.join("mnt");
    fs::create_dir_all(&mountpoint)
        .map_err(|error| format!("cannot create {}: {error}", mountpoint.display()))?;
    let mountpoint_string = mountpoint.to_string_lossy().to_string();
    run_tool(
        "/linux/resources/bin/mount",
        &["-t", "tmpfs", "tmpfs", &mountpoint_string],
    )?;
    fs::write(mountpoint.join("probe"), b"mounted")
        .map_err(|error| format!("cannot write into the tmpfs probe: {error}"))?;
    run_tool("/linux/resources/bin/umount", &[&mountpoint_string])?;

    run_tool("/linux/resources/bin/cfdisk", &["--version"])?;
    let _ = fs::remove_dir_all(directory);
    println!("[INFO] userland: mkfs.ext4, fsck.ext4, mkfs.vfat, fsck.vfat, mount, umount e cfdisk validados");
    Ok(())
}

fn check_pseudo_terminals() -> Result<(), String> {
    let entries = read_mount_entries()
        .map_err(|error| format!("cannot read /proc/self/mountinfo: {error}"))?;
    for (target, expected) in [("/dev/pts", "devpts"), ("/dev/shm", "tmpfs")] {
        let entry = expect_exact_mount(&entries, target)?;
        if entry.fs_type != expected {
            return Err(format!(
                "findmnt {target}: expected {expected}, found {}",
                entry.fs_type
            ));
        }
    }
    if !Path::new("/dev/pts/ptmx").exists() {
        return Err("/dev/pts/ptmx is missing after mounting devpts".to_string());
    }
    println!("[INFO] mounts: /dev/pts (devpts) e /dev/shm (tmpfs) validados");
    Ok(())
}

fn command_line_matches_tty(cmdline: &[u8], tty: &str) -> bool {
    let arguments = cmdline
        .split(|byte| *byte == 0)
        .filter(|argument| !argument.is_empty())
        .map(|argument| String::from_utf8_lossy(argument).to_string())
        .collect::<Vec<_>>();
    let Some(program) = arguments.first() else {
        return false;
    };
    let name = Path::new(program)
        .file_name()
        .map(|name| name.to_string_lossy().to_string())
        .unwrap_or_default();
    if name != "agetty" && name != "getty" {
        return false;
    }
    arguments
        .iter()
        .skip(1)
        .any(|argument| argument == tty || argument.ends_with(&format!("/{tty}")))
}

fn login_pid_for_tty(tty: &str) -> Option<u32> {
    let entries = fs::read_dir("/proc").ok()?;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(pid) = name.to_str().and_then(|value| value.parse::<u32>().ok()) else {
            continue;
        };
        let cmdline = match fs::read(entry.path().join("cmdline")) {
            Ok(cmdline) => cmdline,
            Err(_) => continue,
        };
        if command_line_matches_tty(&cmdline, tty) {
            return Some(pid);
        }
    }
    None
}

fn wait_for_tty_processes() -> Result<HashMap<String, u32>, String> {
    for _ in 0..100 {
        let mut pids = HashMap::new();
        for tty in tty_service_names() {
            if let Some(pid) = login_pid_for_tty(&tty) {
                pids.insert(tty, pid);
            }
        }
        if pids.len() == TTY_COUNT {
            return Ok(pids);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let missing = tty_service_names()
        .into_iter()
        .filter(|tty| login_pid_for_tty(tty).is_none())
        .collect::<Vec<_>>();
    Err(format!(
        "the komad supervisor did not start login sessions on: {}",
        missing.join(", ")
    ))
}

fn check_tty_supervision() -> Result<(), String> {
    let pids = wait_for_tty_processes()?;
    let old_pid = *pids
        .get("tty1")
        .ok_or_else(|| "tty1 has no supervised agetty".to_string())?;
    unsafe {
        libc::kill(old_pid as libc::pid_t, libc::SIGTERM);
    }

    let mut restarted = None;
    for _ in 0..100 {
        match login_pid_for_tty("tty1") {
            Some(pid) if pid != old_pid => {
                restarted = Some(pid);
                break;
            }
            _ => std::thread::sleep(Duration::from_millis(100)),
        }
    }
    let new_pid = restarted.ok_or_else(|| {
        "komad did not restart agetty on tty1 after the supervised process exited".to_string()
    })?;
    let tty_log = Path::new(SERVICE_LOG_ROOT).join("tty1/current.log");
    let contents = fs::read_to_string(&tty_log)
        .map_err(|error| format!("cannot read {}: {error}", tty_log.display()))?;
    if !contents.contains("supervisor:") {
        return Err(format!(
            "{} does not record the supervisor restart",
            tty_log.display()
        ));
    }
    println!(
        "[INFO] tty: supervisão ativa em tty1..tty{}; tty1 reiniciado (pid {} -> {})",
        TTY_COUNT, old_pid, new_pid
    );
    Ok(())
}

fn check_log_rotation(root: &Path) -> Result<(), String> {
    let policy = LogPolicy {
        max_bytes: 1024,
        retention: 3,
    };
    let mut logger = RotatingLog::open(root, "rotation-selftest", &policy, adm_group_id())
        .map_err(|error| format!("cannot create the rotation selftest log: {error}"))?;
    for _ in 0..12 {
        logger
            .write_all(&[b'x'; 512])
            .map_err(|error| format!("rotation selftest write failed: {error}"))?;
    }
    drop(logger);

    let directory = root.join("rotation-selftest");
    for index in 1..=3 {
        let path = directory.join(format!("current.log.{index}"));
        let metadata = fs::metadata(&path)
            .map_err(|error| format!("rotation did not create {}: {error}", path.display()))?;
        if metadata.len() == 0 || metadata.len() > policy.max_bytes {
            return Err(format!(
                "{} has unexpected size {}",
                path.display(),
                metadata.len()
            ));
        }
    }
    if directory.join("current.log.4").exists() {
        return Err("rotation kept more files than the configured retention".to_string());
    }
    Ok(())
}

fn check_service_logs() -> Result<(), String> {
    let root = Path::new(SERVICE_LOG_ROOT);
    for service in ["komad", "systemd-udevd", "kernel"] {
        let current = root.join(service).join("current.log");
        let metadata = fs::metadata(&current)
            .map_err(|error| format!("missing service log {}: {error}", current.display()))?;
        if !metadata.is_file() {
            return Err(format!("{} is not a regular file", current.display()));
        }
        let alias = root.join(format!("{service}.log"));
        let target = fs::symlink_metadata(&alias)
            .map_err(|error| format!("missing service log alias {}: {error}", alias.display()))?;
        if !target.file_type().is_symlink() {
            return Err(format!("{} is not a log alias symlink", alias.display()));
        }
    }

    let komad_log = root.join("komad/current.log");
    let contents = fs::read_to_string(&komad_log)
        .map_err(|error| format!("cannot read {}: {error}", komad_log.display()))?;
    if !contents.contains("tty: supervisão ativa") {
        return Err(format!(
            "{} does not record the TTY supervision startup",
            komad_log.display()
        ));
    }

    let kernel_log = root.join("kernel/current.log");
    let mut kernel_size = 0;
    for _ in 0..100 {
        kernel_size = fs::metadata(&kernel_log)
            .map(|data| data.len())
            .unwrap_or(0);
        if kernel_size > 0 {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    if kernel_size == 0 {
        return Err("the kernel log collector did not write any record".to_string());
    }

    check_log_rotation(root)?;
    println!(
        "[INFO] logs: komad, systemd-udevd, kernel e tty1..tty{} separados em {}; rotação por tamanho validada",
        TTY_COUNT,
        root.display()
    );
    Ok(())
}

fn check_coreutils() -> Result<(), String> {
    run_tool("/linux/resources/bin/coreutils", &["--version"])?;
    for tool in ["id", "ls", "cp", "mv", "rm", "cat", "chmod", "chown", "env"] {
        let path = Path::new("/linux/resources/bin").join(tool);
        let metadata = fs::symlink_metadata(&path)
            .map_err(|error| format!("coreutils applet {tool} is missing: {error}"))?;
        if metadata.file_type().is_symlink() {
            let target = fs::read_link(&path)
                .map_err(|error| format!("cannot read the {tool} symlink: {error}"))?;
            if target == Path::new("busybox") {
                return Err(format!("BusyBox still shadows the coreutils applet {tool}"));
            }
        }
    }

    let help = run_tool("/linux/resources/bin/setpriv", &["--help"])?;
    for option in ["--reuid", "--regid", "--init-groups"] {
        if !help.contains(option) {
            return Err(format!(
                "setpriv is missing the required option {option}: {help}"
            ));
        }
    }
    if !Path::new("/linux/resources/bin/getty").exists() {
        return Err("the getty alias for util-linux agetty is missing".to_string());
    }

    let id = run_tool("/linux/resources/bin/id", &["koma"])?;
    if !id.contains("uid=1000(koma)") {
        return Err(format!("id koma returned unexpected output: {id}"));
    }
    for group in ["audio", "video", "input", "netdev", "wheel"] {
        if !id.contains(&format!("({group})")) {
            return Err(format!("id koma does not include the {group} group: {id}"));
        }
    }
    let listing = run_tool("/linux/resources/bin/ls", &["-1", "/system/config"])?;
    if !listing.lines().any(|line| line == "passwd") {
        return Err("coreutils ls did not list the image-time passwd file".to_string());
    }
    println!(
        "[INFO] userland: coreutils, setpriv completo, getty e grupos suplementares validados"
    );
    Ok(())
}

fn check_userland_config() -> Result<(), String> {
    let config_link = Path::new(CONFIG_SYMLINK);
    let target = fs::read_link(config_link)
        .map_err(|error| format!("{} is not a symlink: {error}", config_link.display()))?;
    if target != Path::new(SYSTEM_CONFIG_ROOT) {
        return Err(format!(
            "{} points to {}, expected {}",
            config_link.display(),
            target.display(),
            SYSTEM_CONFIG_ROOT
        ));
    }
    for (relative, mode) in [
        ("passwd", 0o644),
        ("group", 0o644),
        ("shadow", 0o640),
        ("gshadow", 0o640),
        ("hostname", 0o644),
        ("sudoers", 0o440),
        ("shells", 0o644),
        ("nsswitch.conf", 0o644),
        ("koma/logs.toml", 0o644),
        ("pam.d/login", 0o644),
        ("pam.d/sudo", 0o644),
        ("pam.d/other", 0o644),
    ] {
        let path = Path::new(SYSTEM_CONFIG_ROOT).join(relative);
        let metadata = fs::symlink_metadata(&path).map_err(|error| {
            format!("configuration file {} is missing: {error}", path.display())
        })?;
        if !metadata.is_file() || metadata.file_type().is_symlink() {
            return Err(format!("{} is not a regular file", path.display()));
        }
        let actual = metadata.mode() & 0o777;
        if actual != mode {
            return Err(format!(
                "{} has mode {:o}, expected {:o}",
                path.display(),
                actual,
                mode
            ));
        }
    }
    let udev = fs::read_link("/system/config/udev")
        .map_err(|error| format!("/etc/udev is not a symlink: {error}"))?;
    if udev != Path::new("/linux/config/udev") {
        return Err(format!(
            "/etc/udev points to {}, expected /linux/config/udev",
            udev.display()
        ));
    }
    check_accounts()?;
    check_coreutils()?;
    check_sudo_rs()?;
    check_disk_tools()?;
    Ok(())
}

fn run_userland_selftest(suite: &str) {
    println!("[INFO] running 4a userland selftest {suite}");
    let result = (|| -> Result<&'static str, String> {
        if !is_definitive_root() {
            return Err("4a userland selftest requires the definitive ext4 root".to_string());
        }
        let pid1 = fs::read_to_string("/proc/1/comm")
            .map_err(|error| format!("cannot read /proc/1/comm: {error}"))?;
        if pid1.trim() != "komad" {
            return Err(format!("PID 1 is {}, expected komad", pid1.trim()));
        }

        check_userland_config()?;
        check_pseudo_terminals()?;
        check_tty_supervision()?;
        check_service_logs()?;

        let phase = match fs::read_to_string(USERLAND_SELFTEST_MARKER) {
            Ok(value) if value.trim() == "boot1" => "boot2",
            Ok(value) => {
                return Err(format!(
                    "unexpected userland selftest marker contents: {value:?}"
                ));
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => "boot1",
            Err(error) => {
                return Err(format!("cannot read userland selftest marker: {error}"));
            }
        };

        match phase {
            "boot1" => {
                write_atomic(
                    Path::new(USERLAND_SELFTEST_HOSTNAME_FILE),
                    format!("{USERLAND_SELFTEST_HOSTNAME_VALUE}\n").as_bytes(),
                )?;
                write_atomic(Path::new(USERLAND_SELFTEST_MARKER), b"boot1\n")?;
                unsafe {
                    libc::sync();
                }
                println!("[INFO] userland: marcador persistente criado no boot1");
            }
            "boot2" => {
                let hostname = fs::read_to_string(USERLAND_SELFTEST_HOSTNAME_FILE)
                    .map_err(|error| format!("cannot read the persistent hostname: {error}"))?;
                if hostname.trim() != USERLAND_SELFTEST_HOSTNAME_VALUE {
                    return Err(format!(
                        "the persistent hostname was not preserved: {hostname:?}"
                    ));
                }
                write_atomic(Path::new(USERLAND_SELFTEST_HOSTNAME_FILE), b"koma\n")?;
                fs::remove_file(USERLAND_SELFTEST_MARKER).map_err(|error| {
                    format!("cannot remove the userland selftest marker: {error}")
                })?;
                println!("[INFO] userland: hostname e marcador preservados no boot2");
            }
            _ => unreachable!(),
        }

        Ok(phase)
    })();

    match result {
        Ok(phase) => {
            println!("[PASS] {suite} {phase}");
            if phase == "boot2" {
                println!("[PASS] {suite}");
            }
        }
        Err(error) => println!("[FAIL] {suite}: {error}"),
    }
    power_off();
}

fn count_pem_certificates(bundle: &[u8]) -> Result<usize, String> {
    let mut remaining = bundle;
    let mut count = 0;
    loop {
        let mut offset = 0;
        while offset < remaining.len() && remaining[offset].is_ascii_whitespace() {
            offset += 1;
        }
        remaining = &remaining[offset..];
        if remaining.is_empty() {
            break;
        }
        let (rest, pem) = parse_x509_pem(remaining)
            .map_err(|error| format!("invalid PEM certificate #{count}: {error:?}"))?;
        let (der_rest, _certificate) = X509Certificate::from_der(&pem.contents)
            .map_err(|error| format!("invalid X.509 certificate #{count}: {error:?}"))?;
        if !der_rest.is_empty() {
            return Err(format!(
                "unexpected trailing DER data in certificate #{count}"
            ));
        }
        count += 1;
        remaining = rest;
    }
    Ok(count)
}

fn check_ca_bundle() -> Result<(), String> {
    let bundle = fs::read(CA_BUNDLE_PATH)
        .map_err(|error| format!("cannot read CA bundle {CA_BUNDLE_PATH}: {error}"))?;
    let count = count_pem_certificates(&bundle)?;
    if count < 100 {
        return Err(format!(
            "CA bundle {CA_BUNDLE_PATH} contains only {count} valid certificates"
        ));
    }
    let ssl_link = fs::read_link("/system/config/ssl")
        .map_err(|error| format!("/system/config/ssl is not a symlink: {error}"))?;
    if ssl_link != Path::new("/linux/resources/lib/ssl") {
        return Err(format!(
            "/system/config/ssl points to {}, expected /linux/resources/lib/ssl",
            ssl_link.display()
        ));
    }
    println!("[INFO] ca-certificates: bundle válido com {count} certificados em {CA_BUNDLE_PATH}");
    Ok(())
}

fn count_files(root: &Path) -> Result<usize, String> {
    let entries =
        fs::read_dir(root).map_err(|error| format!("cannot scan {}: {error}", root.display()))?;
    let mut count = 0;
    for entry in entries {
        let entry = entry.map_err(|error| format!("cannot read {}: {error}", root.display()))?;
        let file_type = entry
            .file_type()
            .map_err(|error| format!("cannot inspect {}: {error}", entry.path().display()))?;
        if file_type.is_dir() {
            count += count_files(&entry.path())?;
        } else if file_type.is_file() || file_type.is_symlink() {
            count += 1;
        }
    }
    Ok(count)
}

fn check_firmware_tree() -> Result<(), String> {
    let root = Path::new(FIRMWARE_ROOT);
    if !root.is_dir() {
        return Err(format!("firmware directory {FIRMWARE_ROOT} is missing"));
    }
    let alias = Path::new("/lib/firmware");
    let metadata =
        fs::metadata(alias).map_err(|error| format!("/lib/firmware does not resolve: {error}"))?;
    if !metadata.is_dir() {
        return Err("/lib/firmware is not a directory".to_string());
    }
    if !root.join("rtl_nic/rtl8168h-2.fw").is_file() {
        return Err(format!(
            "essential Realtek firmware is missing under {FIRMWARE_ROOT}"
        ));
    }
    let has_iwlwifi = fs::read_dir(root)
        .map_err(|error| format!("cannot scan {FIRMWARE_ROOT}: {error}"))?
        .flatten()
        .any(|entry| {
            let name = entry.file_name().to_string_lossy().to_string();
            name.starts_with("iwlwifi-") && name.ends_with(".ucode")
        });
    if !has_iwlwifi {
        return Err(format!(
            "essential iwlwifi firmware is missing under {FIRMWARE_ROOT}"
        ));
    }
    let count = count_files(root)?;
    if count < 100 {
        return Err(format!(
            "firmware tree {FIRMWARE_ROOT} contains only {count} files"
        ));
    }
    println!(
        "[INFO] firmware: {count} blobs em {FIRMWARE_ROOT}; /lib/firmware resolve para a base"
    );
    Ok(())
}

fn check_network_services() -> Result<(), String> {
    for (service, comm, bus_name) in [
        ("dbus", "dbus-daemon", "org.freedesktop.DBus"),
        ("iwd", "iwd", "net.connman.iwd"),
        (
            "NetworkManager",
            "NetworkManager",
            "org.freedesktop.NetworkManager",
        ),
    ] {
        let pid = wait_for_process_comm(comm, 15_000)
            .ok_or_else(|| format!("{service} ({comm}) is not running"))?;
        if process_parent_pid(pid) != Some(1) {
            return Err(format!(
                "{service} (pid {pid}) is not a direct child of komad/PID 1"
            ));
        }
        let log = Path::new(SERVICE_LOG_ROOT)
            .join(service)
            .join("current.log");
        let contents = fs::read_to_string(&log)
            .map_err(|error| format!("missing {service} log {}: {error}", log.display()))?;
        if !contents.contains("supervisor:") {
            return Err(format!(
                "{} does not record the supervisor startup",
                log.display()
            ));
        }
        if !wait_for_dbus_name(bus_name, 10_000) {
            return Err(format!(
                "{service} is running but does not own the D-Bus name {bus_name}; see {}",
                log.display()
            ));
        }
        println!(
            "[INFO] network: {service} ativo (pid {pid}, ppid 1), supervisionado e dono de {bus_name}"
        );
    }
    Ok(())
}

fn check_dbus_launch_helper() -> Result<(), String> {
    let path = Path::new(DBUS_LAUNCH_HELPER);
    let metadata = fs::metadata(path).map_err(|error| {
        format!(
            "D-Bus launch helper is missing at {}: {error}",
            path.display()
        )
    })?;
    let mode = metadata.mode();
    if metadata.uid() != 0 {
        return Err(format!(
            "{} must be owned by root, found uid {}",
            path.display(),
            metadata.uid()
        ));
    }
    if mode & 0o4000 == 0 {
        return Err(format!(
            "{} is not setuid (mode {:o}, uid {}, gid {})",
            path.display(),
            mode,
            metadata.uid(),
            metadata.gid()
        ));
    }
    let messagebus_gid = config_named_id("/system/config/group", "messagebus");
    if messagebus_gid == 0 {
        return Err("the messagebus group is missing from /system/config/group".to_string());
    }
    if metadata.gid() != messagebus_gid {
        return Err(format!(
            "{} must belong to messagebus (gid {messagebus_gid}), found gid {}",
            path.display(),
            metadata.gid()
        ));
    }
    println!("[INFO] network: dbus-daemon-launch-helper setuid root com grupo messagebus");
    Ok(())
}

fn check_nm_dispatcher_activation() -> Result<(), String> {
    let log = Path::new(SERVICE_LOG_ROOT).join("dbus/current.log");
    let activation_marker = "Activating service name='org.freedesktop.nm_dispatcher'";
    let failure_markers = [
        "Failed to execute program org.freedesktop.nm_dispatcher",
        "Activated service 'org.freedesktop.nm_dispatcher' failed",
    ];
    let mut activated = false;
    for _ in 0..100 {
        let contents = fs::read_to_string(&log)
            .map_err(|error| format!("cannot read {}: {error}", log.display()))?;
        if let Some(marker) = failure_markers
            .iter()
            .find(|marker| contents.contains(*marker))
        {
            return Err(format!(
                "org.freedesktop.nm_dispatcher activation failed ({marker}); see {}",
                log.display()
            ));
        }
        if contents.contains(activation_marker) {
            activated = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    if !activated {
        return Err(format!(
            "NetworkManager did not activate org.freedesktop.nm_dispatcher; see {}",
            log.display()
        ));
    }
    // Give the one-shot dispatcher time to run and report any late exec failure.
    std::thread::sleep(Duration::from_millis(500));
    let contents = fs::read_to_string(&log)
        .map_err(|error| format!("cannot read {}: {error}", log.display()))?;
    if let Some(marker) = failure_markers
        .iter()
        .find(|marker| contents.contains(*marker))
    {
        return Err(format!(
            "org.freedesktop.nm_dispatcher activation failed ({marker}); see {}",
            log.display()
        ));
    }
    println!("[INFO] network: org.freedesktop.nm_dispatcher ativado pelo D-Bus");
    Ok(())
}

fn check_no_concurrent_network_daemons() -> Result<(), String> {
    for daemon in CONCURRENT_NETWORK_DAEMONS {
        if let Some(pid) = process_pid_by_comm(daemon) {
            return Err(format!(
                "concurrent network daemon {daemon} is running with pid {pid}"
            ));
        }
    }
    // Catch applets whose argv[0] differs from /proc/<pid>/comm.
    let entries = fs::read_dir("/proc")
        .map_err(|error| format!("cannot scan /proc for network daemons: {error}"))?;
    for entry in entries.flatten() {
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|value| value.parse::<u32>().ok())
        else {
            continue;
        };
        let cmdline = match fs::read(entry.path().join("cmdline")) {
            Ok(cmdline) => cmdline,
            Err(_) => continue,
        };
        for argument in cmdline
            .split(|byte| *byte == 0)
            .filter(|value| !value.is_empty())
        {
            let name = Path::new(std::ffi::OsStr::from_bytes(argument))
                .file_name()
                .map(|value| value.to_string_lossy().to_string())
                .unwrap_or_default();
            if CONCURRENT_NETWORK_DAEMONS
                .iter()
                .any(|daemon| *daemon == name)
            {
                return Err(format!(
                    "concurrent network daemon {name} is running with pid {pid}"
                ));
            }
        }
    }
    println!("[INFO] network: nenhum daemon de rede concorrente ativo");
    Ok(())
}

fn wired_interface() -> Result<String, String> {
    let entries = fs::read_dir("/sys/class/net")
        .map_err(|error| format!("cannot scan /sys/class/net: {error}"))?;
    let mut fallback = None;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name == "lo" {
            continue;
        }
        let driver = fs::read_link(format!("/sys/class/net/{name}/device/driver"))
            .ok()
            .and_then(|path| {
                path.file_name()
                    .map(|value| value.to_string_lossy().to_string())
            });
        if driver.as_deref() == Some("e1000") {
            return Ok(name);
        }
        if fallback.is_none() && driver.is_some() {
            fallback = Some(name);
        }
    }
    fallback.ok_or_else(|| "no wired network interface with a device driver was found".to_string())
}

fn run_nmcli(arguments: &[&str]) -> Result<String, String> {
    let output = Command::new(NMCLI_BINARY)
        .env("PATH", resolve_effective_path())
        .args(arguments)
        .output()
        .map_err(|error| format!("cannot execute nmcli: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "nmcli {} failed: {}",
            arguments.join(" "),
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

fn wait_for_nmcli(timeout_ms: u64) -> Result<(), String> {
    let attempts = (timeout_ms / 100).max(1);
    let mut last_error = String::new();
    for _ in 0..attempts {
        match run_nmcli(&["general", "status"]) {
            Ok(_) => return Ok(()),
            Err(error) => last_error = error,
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    Err(format!(
        "NetworkManager did not answer nmcli within {timeout_ms} ms: {last_error}"
    ))
}

fn nmcli_connection_active(name: &str) -> bool {
    run_nmcli(&["-t", "-f", "NAME", "connection", "show", "--active"])
        .map(|output| output.lines().any(|line| line.trim() == name))
        .unwrap_or(false)
}

fn wait_for_ipv4(interface: &str, timeout_ms: u64) -> Result<String, String> {
    let attempts = (timeout_ms / 100).max(1);
    let mut last = String::new();
    for _ in 0..attempts {
        if let Ok(output) = run_nmcli(&["-t", "-f", "IP4.ADDRESS", "device", "show", interface]) {
            last = output.clone();
            for line in output.lines() {
                if let Some(address) = line.split_once(':').map(|(_, value)| value.trim()) {
                    if address.contains('.') && !address.starts_with("169.254.") {
                        return Ok(address.to_string());
                    }
                }
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    Err(format!(
        "interface {interface} did not receive an IPv4 address via NetworkManager; last nmcli output: {last}"
    ))
}

fn wait_for_resolver_config(timeout_ms: u64) -> Result<String, String> {
    let attempts = (timeout_ms / 100).max(1);
    let mut last = String::new();
    for _ in 0..attempts {
        if let Ok(contents) = fs::read_to_string("/etc/resolv.conf") {
            last = contents.clone();
            if let Some(address) = contents.lines().find_map(|line| {
                line.trim()
                    .strip_prefix("nameserver ")
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
            }) {
                return Ok(address.to_string());
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    Err(format!(
        "NetworkManager did not write a nameserver to /etc/resolv.conf; last contents: {last:?}"
    ))
}

fn network_profile_path() -> Result<PathBuf, String> {
    let directory = Path::new(SYSTEM_CONFIG_ROOT).join("NetworkManager/system-connections");
    let entries = fs::read_dir(&directory)
        .map_err(|error| format!("cannot scan {}: {error}", directory.display()))?;
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let contents = fs::read_to_string(&path).unwrap_or_default();
        if contents.contains(&format!("id={TEST_NETWORK_CONNECTION}")) {
            return Ok(path);
        }
    }
    Err(format!(
        "NetworkManager profile {TEST_NETWORK_CONNECTION} is missing from {}",
        directory.display()
    ))
}

fn create_network_profile(interface: &str) -> Result<PathBuf, String> {
    let _ = run_nmcli(&["connection", "delete", TEST_NETWORK_CONNECTION]);
    run_nmcli(&[
        "connection",
        "add",
        "type",
        "ethernet",
        "ifname",
        interface,
        "con-name",
        TEST_NETWORK_CONNECTION,
        "ipv4.method",
        "auto",
        "ipv6.method",
        "auto",
        "autoconnect",
        "yes",
    ])
    .map_err(|error| format!("cannot create the persistent wired profile: {error}"))?;
    run_nmcli(&["connection", "up", TEST_NETWORK_CONNECTION])
        .map_err(|error| format!("cannot activate the persistent wired profile: {error}"))?;
    let address = wait_for_ipv4(interface, 60_000)?;
    let path = network_profile_path()?;
    let mode = fs::metadata(&path)
        .map_err(|error| format!("cannot inspect {}: {error}", path.display()))?
        .mode()
        & 0o777;
    if mode != 0o600 {
        return Err(format!(
            "{} has mode {:o}, expected 600",
            path.display(),
            mode
        ));
    }
    println!(
        "[INFO] network: perfil {TEST_NETWORK_CONNECTION} ativo em {interface} com IPv4 {address}"
    );
    Ok(path)
}

fn check_iwd_supervision() -> Result<(), String> {
    let old_pid = wait_for_process_comm("iwd", 5_000)
        .ok_or_else(|| "iwd is not running before the restart check".to_string())?;
    unsafe {
        libc::kill(old_pid as libc::pid_t, libc::SIGTERM);
    }
    let mut restarted = None;
    for _ in 0..200 {
        if let Some(pid) = process_pid_by_comm("iwd") {
            if pid != old_pid {
                restarted = Some(pid);
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let new_pid = restarted.ok_or_else(|| {
        "komad did not restart iwd after the supervised process exited".to_string()
    })?;
    if process_parent_pid(new_pid) != Some(1) {
        return Err(format!(
            "restarted iwd (pid {new_pid}) is not a direct child of komad/PID 1"
        ));
    }
    let log = Path::new(SERVICE_LOG_ROOT).join("iwd/current.log");
    let contents = fs::read_to_string(&log)
        .map_err(|error| format!("cannot read {}: {error}", log.display()))?;
    if !contents.contains("supervisor:") {
        return Err(format!(
            "{} does not record the iwd supervisor restart",
            log.display()
        ));
    }
    println!("[INFO] network: iwd reiniciado pelo komad (pid {old_pid} -> {new_pid})");
    Ok(())
}

fn run_network_selftest(suite: &str) {
    println!("[INFO] running 4b network selftest {suite}");
    let result = (|| -> Result<&'static str, String> {
        if !is_definitive_root() {
            return Err("4b network selftest requires the definitive ext4 root".to_string());
        }

        check_ca_bundle()?;
        check_firmware_tree()?;
        check_dbus_launch_helper()?;
        check_network_services()?;
        check_no_concurrent_network_daemons()?;

        let phase = match fs::read_to_string(NETWORK_SELFTEST_MARKER) {
            Ok(value) if value.starts_with("boot1\n") => "boot2",
            Ok(value) => {
                return Err(format!(
                    "unexpected network selftest marker contents: {value:?}"
                ));
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => "boot1",
            Err(error) => return Err(format!("cannot read network selftest marker: {error}")),
        };

        match phase {
            "boot1" => {
                check_iwd_supervision()?;
                wait_for_nmcli(20_000)?;
                let interface = wired_interface()?;
                let profile = create_network_profile(&interface)?;
                let nameserver = wait_for_resolver_config(10_000)?;
                check_nm_dispatcher_activation()?;
                let digest = sha256(
                    &fs::read(&profile)
                        .map_err(|error| format!("cannot read {}: {error}", profile.display()))?,
                );
                write_atomic(
                    Path::new(NETWORK_SELFTEST_MARKER),
                    format!("boot1\n{interface}\n{digest}\n").as_bytes(),
                )?;
                unsafe {
                    libc::sync();
                }
                println!(
                    "[INFO] network: perfil persistente criado em {} (sha256 {digest}); DNS {nameserver} em /etc/resolv.conf",
                    profile.display()
                );
            }
            "boot2" => {
                let marker = fs::read_to_string(NETWORK_SELFTEST_MARKER)
                    .map_err(|error| format!("cannot read network selftest marker: {error}"))?;
                let mut lines = marker.lines();
                let _phase = lines.next();
                let _boot1_interface = lines.next();
                let expected_digest = lines
                    .next()
                    .ok_or_else(|| "network selftest marker has no profile digest".to_string())?;
                wait_for_nmcli(20_000)?;
                let interface = wired_interface()?;
                let profile = network_profile_path()?;
                let digest = sha256(
                    &fs::read(&profile)
                        .map_err(|error| format!("cannot read {}: {error}", profile.display()))?,
                );
                if digest != expected_digest {
                    return Err(format!(
                        "persistent network profile changed across reboot: {} != {}",
                        digest, expected_digest
                    ));
                }
                if !nmcli_connection_active(TEST_NETWORK_CONNECTION) {
                    run_nmcli(&["connection", "up", TEST_NETWORK_CONNECTION]).map_err(|error| {
                        format!("cannot reactivate the persisted profile: {error}")
                    })?;
                }
                let address = wait_for_ipv4(&interface, 60_000)?;
                let nameserver = wait_for_resolver_config(10_000)?;
                println!(
                    "[INFO] network: perfil {TEST_NETWORK_CONNECTION} preservado e ativo em {interface} com IPv4 {address}; DNS {nameserver}"
                );
                fs::remove_file(NETWORK_SELFTEST_MARKER)
                    .map_err(|error| format!("cannot remove network selftest marker: {error}"))?;
            }
            _ => unreachable!(),
        }

        Ok(phase)
    })();

    match result {
        Ok(phase) => {
            println!("[PASS] {suite} {phase}");
            if phase == "boot2" {
                println!("[PASS] {suite}");
            }
        }
        Err(error) => println!("[FAIL] {suite}: {error}"),
    }
    power_off();
}

fn run_selftest(suite: &str) {
    println!("[INFO] running selftest {suite}");

    if suite.starts_with("qemu-network-") {
        run_network_selftest(suite);
        return;
    }

    if suite.starts_with("qemu-userland-") {
        run_userland_selftest(suite);
        return;
    }

    if suite.starts_with("qemu-state-") {
        run_state_selftest(suite);
        return;
    }

    if suite.starts_with("qemu-udev-") {
        run_udev_selftest(suite);
        return;
    }

    if suite.starts_with("qemu-disk-boot-") || suite.starts_with("disk-boot-") {
        run_disk_boot_selftest(suite);
        return;
    }

    if suite.starts_with("qemu-space-") {
        match run_space_isolation_selftest() {
            Ok(()) => println!("[PASS] {suite}"),
            Err(error) => println!("[FAIL] {suite}: {error}"),
        }
        power_off();
    }

    println!("[FAIL] {suite}: unknown selftest suite");
    power_off();
}

fn read_loaded_modules() -> Vec<String> {
    if let Ok(content) = fs::read_to_string("/proc/modules") {
        content
            .lines()
            .filter_map(|line| line.split_whitespace().next().map(str::to_string))
            .collect()
    } else {
        Vec::new()
    }
}

const EXT4_SUPER_MAGIC: i64 = 0xEF53;
const SELFTEST_SYSTEM_MARKER: &str = "/system/data/koma/selftest-3b-system";
const SELFTEST_HOME_MARKER: &str = "/home/selftest-3b-home";
const SELFTEST_MARKER_VALUE: &str = "koma-3b-persistent-marker\n";

const COMPAT_SYMLINKS: &[(&str, &str)] = &[
    ("/usr", "/linux/resources"),
    ("/boot", "/linux/boot"),
    ("/etc", "/system/config"),
    ("/bin", "/linux/resources/bin"),
    ("/sbin", "/linux/resources/bin"),
    ("/lib", "/linux/resources/lib"),
    ("/lib64", "/linux/resources/lib"),
    ("/var", "/system/data"),
    ("/srv", "/system/data"),
    ("/tmp", "/system/temp"),
];

#[derive(Debug, Clone, PartialEq, Eq)]
struct MountEntry {
    root: String,
    mount_point: String,
    options: String,
    fs_type: String,
    source: String,
    super_options: String,
}

fn parse_mountinfo_line(line: &str) -> Option<MountEntry> {
    let (left, right) = line.split_once(" - ")?;
    let left_fields: Vec<&str> = left.split_whitespace().collect();
    let right_fields: Vec<&str> = right.split_whitespace().collect();
    if left_fields.len() < 6 || right_fields.len() < 3 {
        return None;
    }
    Some(MountEntry {
        root: left_fields[3].to_string(),
        mount_point: left_fields[4].to_string(),
        options: left_fields[5].to_string(),
        fs_type: right_fields[0].to_string(),
        source: right_fields[1].to_string(),
        super_options: right_fields[2..].join(" "),
    })
}

fn parse_mountinfo(contents: &str) -> Vec<MountEntry> {
    contents.lines().filter_map(parse_mountinfo_line).collect()
}

fn resolve_mount_from(entries: &[MountEntry], path: &str) -> Option<MountEntry> {
    entries
        .iter()
        .filter(|entry| {
            path == entry.mount_point
                || (path.starts_with(&entry.mount_point)
                    && (entry.mount_point == "/"
                        || path.as_bytes().get(entry.mount_point.len()) == Some(&b'/')))
        })
        .max_by_key(|entry| entry.mount_point.len())
        .cloned()
}

fn find_exact_mount_from(entries: &[MountEntry], path: &str) -> Option<MountEntry> {
    entries
        .iter()
        .filter(|entry| entry.mount_point == path)
        .next_back()
        .cloned()
}

fn read_mount_entries() -> io::Result<Vec<MountEntry>> {
    fs::read_to_string("/proc/self/mountinfo").map(|contents| parse_mountinfo(&contents))
}

fn resolve_mount(path: &str) -> Option<MountEntry> {
    read_mount_entries()
        .ok()
        .and_then(|entries| resolve_mount_from(&entries, path))
}

fn mount_has_option(entry: &MountEntry, option: &str) -> bool {
    entry.options.split(',').any(|value| value == option)
        || entry.super_options.split(',').any(|value| value == option)
}

fn mount_is_read_only(entry: &MountEntry) -> bool {
    entry.options.split(',').any(|value| value == "ro")
}

fn chown_config_path(path: &Path, uid: u32, gid: u32) -> io::Result<()> {
    if unsafe { libc::geteuid() } != 0 {
        return Ok(());
    }
    let path_cstr = CString::new(path.as_os_str().as_bytes())
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let result = unsafe { libc::chown(path_cstr.as_ptr(), uid, gid) };
    if result == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

fn write_atomic_mode(path: &Path, contents: &[u8], mode: u32) -> Result<(), String> {
    let parent = path
        .parent()
        .ok_or_else(|| format!("path has no parent: {}", path.display()))?;
    fs::create_dir_all(parent)
        .map_err(|error| format!("cannot create {}: {error}", parent.display()))?;
    let temporary = path.with_extension(format!("tmp-{}", std::process::id()));
    let result = (|| -> Result<(), String> {
        let _ = fs::remove_file(&temporary);
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(mode)
            .open(&temporary)
            .map_err(|error| format!("cannot create {}: {error}", temporary.display()))?;
        file.write_all(contents)
            .map_err(|error| format!("cannot write {}: {error}", temporary.display()))?;
        file.sync_all()
            .map_err(|error| format!("cannot sync {}: {error}", temporary.display()))?;
        drop(file);
        fs::set_permissions(&temporary, fs::Permissions::from_mode(mode))
            .map_err(|error| format!("cannot set mode on {}: {error}", temporary.display()))?;
        fs::rename(&temporary, path)
            .map_err(|error| format!("cannot promote {}: {error}", path.display()))?;
        fs::File::open(parent)
            .and_then(|directory| directory.sync_all())
            .map_err(|error| format!("cannot sync {}: {error}", parent.display()))
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

fn valid_machine_id(value: &str) -> bool {
    let value = value.trim();
    value.len() == 32 && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn generate_machine_id() -> String {
    let mut bytes = [0u8; 16];
    match fs::File::open("/dev/urandom").and_then(|mut file| file.read_exact(&mut bytes)) {
        Ok(()) => hex::encode(bytes),
        Err(_) => {
            let seed = format!(
                "{}:{}:{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_nanos(),
                std::env::consts::ARCH
            );
            sha256(seed.as_bytes())[..32].to_string()
        }
    }
}

/// Generate `/system/config/machine-id` only when it is absent, empty or
/// invalid. A valid identifier is never rewritten, so a user-provided value and
/// the D-Bus/NetworkManager identity stay stable across reboots.
fn ensure_machine_id(path: &Path) -> Result<bool, String> {
    match fs::read_to_string(path) {
        Ok(value) if valid_machine_id(&value) => return Ok(false),
        Ok(_) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(format!("cannot read {}: {error}", path.display())),
    }
    let value = generate_machine_id();
    if !valid_machine_id(&value) {
        return Err("generated machine-id is invalid".to_string());
    }
    write_atomic_mode(path, format!("{value}\n").as_bytes(), 0o444)?;
    Ok(true)
}

fn config_named_id(path: &str, name: &str) -> u32 {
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

fn ensure_network_state_directories() -> Result<(), String> {
    for (path, mode) in [
        ("/system/data/lib", 0o755),
        ("/system/data/lib/dbus", 0o755),
        ("/system/data/lib/iwd", 0o700),
        ("/system/data/lib/NetworkManager", 0o755),
        ("/run/dbus", 0o755),
        ("/run/iwd", 0o700),
        ("/run/NetworkManager", 0o755),
    ] {
        fs::create_dir_all(path).map_err(|error| format!("cannot create {path}: {error}"))?;
        fs::set_permissions(path, fs::Permissions::from_mode(mode))
            .map_err(|error| format!("cannot set mode on {path}: {error}"))?;
    }

    let bus_uid = config_named_id("/system/config/passwd", "messagebus");
    let bus_gid = config_named_id("/system/config/group", "messagebus");
    if bus_uid == 0 || bus_gid == 0 {
        println!(
            "[WARN] network: messagebus user/group is missing; dbus-daemon may refuse to start"
        );
    }
    for path in ["/run/dbus", "/system/data/lib/dbus"] {
        chown_config_path(Path::new(path), bus_uid, bus_gid)
            .map_err(|error| format!("cannot chown {path}: {error}"))?;
    }

    let link = Path::new(DBUS_MACHINE_ID_LINK);
    match fs::symlink_metadata(link) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            let actual = fs::read_link(link)
                .map_err(|error| format!("cannot read {}: {error}", link.display()))?;
            if actual != Path::new(MACHINE_ID_FILE) {
                println!(
                    "[WARN] network: {} points to {}, expected {}",
                    link.display(),
                    actual.display(),
                    MACHINE_ID_FILE
                );
            }
        }
        Ok(_) => {
            println!(
                "[WARN] network: {} exists but is not a symlink; keeping it",
                link.display()
            );
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            symlink(MACHINE_ID_FILE, link)
                .map_err(|error| format!("cannot create {}: {error}", link.display()))?;
        }
        Err(error) => return Err(format!("cannot inspect {}: {error}", link.display())),
    }
    Ok(())
}

/// `/var` is a persistent alias to `/system/data`, but `/run` is a fresh
/// tmpfs mounted by the initramfs/komad. Software built against merged-/var
/// layouts (notably iwd's ELL D-Bus client) still opens
/// `/var/run/dbus/system_bus_socket`, so expose the standard `/var/run -> /run`
/// compatibility symlink. Without it iwd never reaches the bus that dbus-daemon
/// listens on.
fn ensure_var_run_alias(data_root: &Path) -> Result<(), String> {
    let link = data_root.join("run");
    match fs::symlink_metadata(&link) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            let actual = fs::read_link(&link)
                .map_err(|error| format!("cannot read {}: {error}", link.display()))?;
            if actual != Path::new("/run") {
                fs::remove_file(&link)
                    .map_err(|error| format!("cannot replace stale {}: {error}", link.display()))?;
                symlink("/run", &link)
                    .map_err(|error| format!("cannot create {}: {error}", link.display()))?;
            }
        }
        Ok(_) => {
            return Err(format!(
                "{} exists but is not a symlink to /run",
                link.display()
            ));
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            fs::create_dir_all(data_root)
                .map_err(|error| format!("cannot create {}: {error}", data_root.display()))?;
            symlink("/run", &link)
                .map_err(|error| format!("cannot create {}: {error}", link.display()))?;
        }
        Err(error) => return Err(format!("cannot inspect {}: {error}", link.display())),
    }
    Ok(())
}

fn initialize_runtime_config() -> Result<(), String> {
    let link = Path::new(CONFIG_SYMLINK);
    let config_root = Path::new(SYSTEM_CONFIG_ROOT);
    match fs::read_link(link) {
        Ok(target) if target == config_root => {}
        Ok(target) => {
            println!(
                "[WARN] config: {} points to {}, expected {}",
                link.display(),
                target.display(),
                config_root.display()
            );
        }
        Err(error) => {
            return Err(format!(
                "{} is not a symlink to {}: {error}",
                link.display(),
                config_root.display()
            ));
        }
    }
    ensure_var_run_alias(Path::new(SYSTEM_DATA_ROOT))?;
    if ensure_machine_id(&config_root.join("machine-id"))? {
        println!("[INFO] config: machine-id generated in /system/config/machine-id");
    }
    println!("[INFO] config: /etc -> /system/config validated");
    println!("[INFO] config: /var/run -> /run validated");
    Ok(())
}

fn filesystem_magic(path: &str) -> io::Result<i64> {
    let path_cstr =
        CString::new(path).map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let mut stat = std::mem::MaybeUninit::<libc::statfs>::zeroed();
    let result = unsafe { libc::statfs(path_cstr.as_ptr(), stat.as_mut_ptr()) };
    if result == 0 {
        let stat = unsafe { stat.assume_init() };
        Ok(stat.f_type as i64)
    } else {
        Err(io::Error::last_os_error())
    }
}

fn is_definitive_root_magic(magic: i64) -> bool {
    magic == EXT4_SUPER_MAGIC
}

fn is_definitive_root() -> bool {
    filesystem_magic("/")
        .map(is_definitive_root_magic)
        .unwrap_or(false)
}

fn report_definitive_root_state() {
    if is_definitive_root() {
        println!("[INFO] komad: raiz definitiva ext4 detectada; switch_root não será repetido");
    } else {
        println!("[INFO] komad: raiz initramfs legada detectada; switch_root do estágio 1 foi preservado");
    }
}

fn run_tool(path: &str, args: &[&str]) -> Result<String, String> {
    let output = std::process::Command::new(path)
        .env("PATH", resolve_effective_path())
        .args(args)
        .output()
        .map_err(|error| format!("cannot execute {path}: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "{path} {} failed: {}",
            args.join(" "),
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

fn wait_for_udev_control_socket() -> bool {
    for _ in 0..100 {
        if Path::new("/run/udev/control").exists() {
            return true;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    false
}

fn start_systemd_udev() -> Result<(), String> {
    if !is_definitive_root() {
        println!("[INFO] udev: raiz initramfs legada detectada; systemd-udevd não será iniciado");
        return Ok(());
    }

    let udevd = Path::new("/linux/resources/lib/systemd/systemd-udevd");
    let udevadm = Path::new("/linux/resources/bin/udevadm");
    if !udevd.exists() || !udevadm.exists() {
        println!("[INFO] udev: systemd-udevd ausente; modo legado de initramfs preservado");
        return Ok(());
    }

    fs::create_dir_all("/run/udev").map_err(|error| format!("cannot create /run/udev: {error}"))?;

    let supervisor =
        supervisor().ok_or_else(|| "service supervisor is not initialized".to_string())?;
    if Path::new("/run/udev/control").exists() {
        println!("[INFO] udev: systemd-udevd já está em execução");
        log_service_line("komad", "udev: systemd-udevd already running");
    } else {
        let udevd_path = udevd.to_string_lossy().to_string();
        let args = vec!["--resolve-names=never".to_string()];
        let child = supervisor
            .spawn_service("systemd-udevd", &udevd_path, &args)
            .map_err(|error| format!("cannot spawn systemd-udevd: {error}"))?;
        if !wait_for_udev_control_socket() {
            return Err("systemd-udevd did not create /run/udev/control".to_string());
        }
        supervisor.supervise_existing("systemd-udevd".to_string(), udevd_path, args, child);
        println!("[INFO] udev: systemd-udevd iniciado");
        log_service_line("komad", "udev: systemd-udevd started under supervision");
    }

    run_tool(
        udevadm.to_string_lossy().as_ref(),
        &["trigger", "--action=add"],
    )?;
    println!("[INFO] udev: udevadm trigger --action=add");

    run_tool(
        udevadm.to_string_lossy().as_ref(),
        &["settle", "--timeout=60"],
    )?;
    println!("[INFO] udev: udevadm settle");
    Ok(())
}

fn mount_system_temp() -> io::Result<()> {
    if let Some(entry) = resolve_mount("/system/temp") {
        if entry.mount_point == "/system/temp" && entry.fs_type == "tmpfs" {
            return Ok(());
        }
    }

    fs::create_dir_all("/system/temp")?;
    let fstype_cstr = CString::new("tmpfs")
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let target_cstr = CString::new("/system/temp")
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let options_cstr = CString::new("mode=1777")
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let result = unsafe {
        libc::mount(
            fstype_cstr.as_ptr(),
            target_cstr.as_ptr(),
            fstype_cstr.as_ptr(),
            libc::MS_NOSUID | libc::MS_NODEV,
            options_cstr.as_ptr().cast(),
        )
    };
    if result == 0 || io::Error::last_os_error().raw_os_error() == Some(libc::EBUSY) {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

fn mount_fs(fstype: &str, target: &str) -> std::io::Result<()> {
    fs::create_dir_all(target)?;
    let fstype_cstr =
        CString::new(fstype).map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let target_cstr =
        CString::new(target).map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let res = unsafe {
        libc::mount(
            fstype_cstr.as_ptr(),
            target_cstr.as_ptr(),
            fstype_cstr.as_ptr(),
            0,
            std::ptr::null(),
        )
    };
    if res == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::EBUSY) {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

fn mount_fs_with_options(
    source: &str,
    fstype: &str,
    target: &str,
    options: Option<&str>,
    flags: libc::c_ulong,
) -> io::Result<()> {
    let already_mounted = read_mount_entries()
        .map(|entries| find_exact_mount_from(&entries, target).is_some())
        .unwrap_or(false);
    if already_mounted {
        return Ok(());
    }

    fs::create_dir_all(target)?;
    let source_cstr =
        CString::new(source).map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let fstype_cstr =
        CString::new(fstype).map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let target_cstr =
        CString::new(target).map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let options_cstr = options
        .map(CString::new)
        .transpose()
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let data = options_cstr
        .as_ref()
        .map(|value| value.as_ptr().cast())
        .unwrap_or(std::ptr::null());
    let res = unsafe {
        libc::mount(
            source_cstr.as_ptr(),
            target_cstr.as_ptr(),
            fstype_cstr.as_ptr(),
            flags,
            data,
        )
    };
    if res == 0 || io::Error::last_os_error().raw_os_error() == Some(libc::EBUSY) {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

fn mount_pseudo_terminals() -> io::Result<()> {
    mount_fs_with_options(
        "devpts",
        "devpts",
        "/dev/pts",
        Some("gid=5,mode=620,ptmxmode=0666"),
        0,
    )?;
    mount_fs_with_options(
        "tmpfs",
        "tmpfs",
        "/dev/shm",
        Some("mode=1777"),
        libc::MS_NOSUID | libc::MS_NODEV,
    )?;
    let ptmx = Path::new("/dev/ptmx");
    if !ptmx.exists() {
        let _ = symlink("pts/ptmx", ptmx);
    }
    println!("[INFO] mounts: /dev/pts (devpts) e /dev/shm (tmpfs) prontos");
    Ok(())
}

fn active_build_id() -> Result<String, String> {
    let release = fs::read_to_string("/proc/sys/kernel/osrelease")
        .map_err(|error| format!("cannot read /proc/sys/kernel/osrelease: {error}"))?;
    let release = release.trim().to_string();
    if release.is_empty() {
        return Err("active build id is empty".to_string());
    }
    validate_build_id_format(&release)?;
    Ok(release)
}

fn build_dir(paths: &StatePaths, build_id: &str) -> PathBuf {
    paths.builds.join(build_id)
}

fn active_module_certificate(paths: &StatePaths, build_id: &str) -> PathBuf {
    // The running kernel carries the module-signing key for its own osrelease.
    // The per-build certificate must be validated against that key; the shared
    // /linux/config copy is only a fallback for in-memory boots where no
    // build cache is present.
    let installed = build_dir(paths, build_id).join("signing_key.x509");
    if installed.is_file() {
        installed
    } else {
        PathBuf::from(LEGACY_MODULE_CERT)
    }
}

fn parse_asymmetric_keys_from_proc_keys(proc_keys: &str) -> Vec<(u32, String)> {
    let mut keys = Vec::new();
    for line in proc_keys.lines() {
        if line.contains("asymmetri") {
            let fields: Vec<&str> = line.split_whitespace().collect();
            if let Some(serial_hex) = fields.first() {
                if let Ok(serial) = u32::from_str_radix(serial_hex, 16) {
                    let desc = line.split(": ").skip(1).collect::<Vec<_>>().join(": ");
                    keys.push((serial, desc));
                }
            }
        }
    }
    keys
}

fn proc_keys_contains_subject_key_id(proc_keys: &str, subject_key_id: &[u8]) -> bool {
    let ski_hex = hex::encode(subject_key_id);
    for (_serial, desc) in parse_asymmetric_keys_from_proc_keys(proc_keys) {
        if desc
            .to_ascii_lowercase()
            .contains(&ski_hex.to_ascii_lowercase())
        {
            return true;
        }
    }
    false
}

fn validate_active_module_key(cert_path: &Path) -> Result<(), String> {
    let cert_pem = fs::read(cert_path)
        .map_err(|error| format!("cannot read active module-signing certificate: {error}"))?;
    let proc_keys = fs::read_to_string("/proc/keys")
        .map_err(|error| format!("cannot read kernel keyring at /proc/keys: {error}"))?;
    validate_module_key_in_proc_keys(&cert_pem, &proc_keys)
}

fn validate_module_key_in_proc_keys(cert_pem: &[u8], proc_keys: &str) -> Result<(), String> {
    let subject_key_id = parse_module_signing_certificate(cert_pem)?;
    if !proc_keys_contains_subject_key_id(proc_keys, &subject_key_id) {
        return Err(format!(
            "active module-signing key {} is absent from /proc/keys",
            hex::encode(subject_key_id)
        ));
    }
    Ok(())
}

fn parse_module_signing_certificate(pem_bytes: &[u8]) -> Result<Vec<u8>, String> {
    let (remaining, pem) = parse_x509_pem(pem_bytes)
        .map_err(|error| format!("invalid module-signing X.509 PEM: {error:?}"))?;
    if !remaining.iter().all(u8::is_ascii_whitespace) {
        return Err("unexpected data after module-signing X.509 certificate".to_string());
    }
    let (remaining, certificate) = X509Certificate::from_der(&pem.contents)
        .map_err(|error| format!("invalid module-signing X.509 certificate: {error:?}"))?;
    if !remaining.is_empty() {
        return Err("unexpected data after module-signing X.509 certificate DER".to_string());
    }
    let subject_key_id = certificate
        .extensions()
        .iter()
        .find_map(|extension| match extension.parsed_extension() {
            ParsedExtension::SubjectKeyIdentifier(identifier) => Some(identifier.0.to_vec()),
            _ => None,
        })
        .ok_or_else(|| "module-signing certificate has no subject key identifier".to_string())?;
    if subject_key_id.is_empty() {
        return Err("module-signing certificate has an empty subject key identifier".to_string());
    }
    Ok(subject_key_id)
}

fn write_atomic(path: &Path, contents: &[u8]) -> Result<(), String> {
    let parent = path
        .parent()
        .ok_or_else(|| format!("path has no parent: {}", path.display()))?;
    fs::create_dir_all(parent)
        .map_err(|error| format!("cannot create {}: {error}", parent.display()))?;
    let temporary = path.with_extension(format!("tmp-{}", std::process::id()));
    fs::write(&temporary, contents)
        .map_err(|error| format!("cannot write {}: {error}", temporary.display()))?;
    fs::File::open(&temporary)
        .and_then(|file| file.sync_all())
        .map_err(|error| format!("cannot sync {}: {error}", temporary.display()))?;
    fs::rename(&temporary, path)
        .map_err(|error| format!("cannot promote {}: {error}", path.display()))?;
    fs::File::open(parent)
        .and_then(|directory| directory.sync_all())
        .map_err(|error| format!("cannot sync {}: {error}", parent.display()))
}

fn build_sort_key(build_id: &str) -> Option<(Vec<u64>, u64)> {
    let (kernel_version, counter) = build_id.rsplit_once("-koma.")?;
    let version = kernel_version
        .split('.')
        .map(str::parse::<u64>)
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    let counter = counter.parse::<u64>().ok()?;
    Some((version, counter))
}

fn sort_installed_builds(builds: &mut [String]) {
    builds.sort_by(
        |left, right| match (build_sort_key(left), build_sort_key(right)) {
            (Some(left_key), Some(right_key)) => {
                right_key.cmp(&left_key).then_with(|| right.cmp(left))
            }
            _ => right.cmp(left),
        },
    );
}

fn build_module_catalog_dir(build_path: &Path, build_id: &str) -> Option<PathBuf> {
    // Build caches extracted by build-disk-image.sh and komad keep the catalog
    // flat under modules/; older layouts may nest it under modules/<build_id>/.
    let candidates = [
        build_path.join("modules"),
        build_path.join("modules").join(build_id),
    ];
    candidates
        .into_iter()
        .find(|candidate| candidate.join("modules.dep").is_file())
}

fn is_installed_build_dir(path: &Path) -> bool {
    let Ok(metadata) = fs::symlink_metadata(path) else {
        return false;
    };
    if !metadata.is_dir() {
        return false;
    }
    let Some(build_id) = path.file_name().and_then(|name| name.to_str()) else {
        return false;
    };
    if [
        "vmlinuz",
        "initramfs.cpio",
        "manifest.json",
        "manifest.sig",
        "signing_key.x509",
    ]
    .iter()
    .any(|name| !path.join(name).is_file())
    {
        return false;
    }
    build_module_catalog_dir(path, build_id).is_some()
}

fn discover_installed_builds(paths: &StatePaths) -> Result<Vec<String>, String> {
    let entries = match fs::read_dir(&paths.builds) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => {
            return Err(format!(
                "cannot scan installed builds in {}: {error}",
                paths.builds.display()
            ))
        }
    };
    let mut builds = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if validate_build_id_format(&name).is_err() {
            continue;
        }
        if is_installed_build_dir(&entry.path()) {
            builds.push(name);
        }
    }
    sort_installed_builds(&mut builds);
    Ok(builds)
}

fn handle_request(daemon: &mut DaemonState, request: Request) -> Response {
    match request {
        Request::Status => {
            let active = active_build_id().unwrap_or_else(|_| "unknown".to_string());
            let installed_builds = match discover_installed_builds(&daemon.paths) {
                Ok(builds) => builds,
                Err(error) => {
                    return Response {
                        ok: false,
                        message: error,
                        status: None,
                    }
                }
            };
            let modules = read_loaded_modules();
            Response {
                ok: true,
                message: "status".to_string(),
                status: Some(StatusResponse {
                    build_id: active,
                    installed_builds,
                    modules,
                }),
            }
        }
    }
}

fn prepare_socket() -> std::io::Result<UnixListener> {
    let dir = Path::new("/run/koma");
    fs::create_dir_all(dir)?;
    let socket = "/run/koma/komad.sock";
    let _ = fs::remove_file(socket);
    UnixListener::bind(socket)
}

fn serve(listener: UnixListener, daemon: Arc<Mutex<DaemonState>>) {
    for incoming in listener.incoming() {
        match incoming {
            Ok(stream) => {
                let daemon = daemon.clone();
                std::thread::spawn(move || handle_client(stream, &daemon));
            }
            Err(error) => {
                eprintln!("komad: failed to accept client connection: {error}");
                break;
            }
        }
    }
}

fn handle_client(mut stream: UnixStream, daemon: &Arc<Mutex<DaemonState>>) {
    let reader_stream = match stream.try_clone() {
        Ok(reader_stream) => reader_stream,
        Err(error) => {
            eprintln!("komad: failed to clone client connection: {error}");
            return;
        }
    };
    let mut reader = BufReader::new(reader_stream);
    let mut line = String::new();
    match reader.read_line(&mut line) {
        Ok(0) => return,
        Ok(_) => {}
        Err(error) => {
            eprintln!("komad: failed to read client request: {error}");
            return;
        }
    }
    let response = match serde_json::from_str::<Request>(line.trim()) {
        Ok(request) => match daemon.lock() {
            Ok(mut state) => handle_request(&mut state, request),
            Err(error) => Response {
                ok: false,
                message: format!("daemon state lock is poisoned: {error}"),
                status: None,
            },
        },
        Err(error) => Response {
            ok: false,
            message: format!("invalid request: {error}"),
            status: None,
        },
    };
    let mut payload = match serde_json::to_vec(&response) {
        Ok(payload) => payload,
        Err(error) => {
            eprintln!("komad: failed to serialize client response: {error}");
            return;
        }
    };
    payload.push(b'\n');
    if let Err(error) = stream.write_all(&payload) {
        eprintln!("komad: failed to write client response: {error}");
    }
    if let Err(error) = stream.shutdown(Shutdown::Write) {
        eprintln!("komad: failed to close client response: {error}");
    }
}

fn main() -> Result<(), String> {
    let effective_path = resolve_effective_path();
    std::env::set_var("PATH", effective_path);

    let pid = unsafe { libc::getpid() };
    if pid != 1 && Path::new("/run/koma/komad.sock").exists() {
        println!("[FAIL] komad is already running as PID 1");
        std::process::exit(1);
    }

    mount_fs("proc", "/proc").map_err(|error| error.to_string())?;
    mount_fs("sysfs", "/sys").map_err(|error| error.to_string())?;
    mount_fs("devtmpfs", "/dev").map_err(|error| error.to_string())?;
    mount_fs("tmpfs", "/run").map_err(|error| error.to_string())?;
    mount_pseudo_terminals().map_err(|error| format!("cannot mount pseudo-terminals: {error}"))?;
    report_definitive_root_state();
    mount_system_temp().map_err(|error| format!("cannot mount /system/temp: {error}"))?;
    initialize_runtime_config().map_err(|error| {
        println!("[FAIL] runtime configuration is invalid: {error}");
        error
    })?;
    initialize_supervisor().map_err(|error| format!("cannot initialize service logs: {error}"))?;
    log_service_line("komad", "komad: PID 1 started");
    install_shutdown_handlers();
    start_shutdown_guard();
    start_systemd_udev().map_err(|error| format!("cannot initialize systemd-udevd: {error}"))?;
    if let Some(supervisor) = supervisor() {
        supervisor.start_network_stack();
        supervisor.start_tty_supervision();
        supervisor.start_kernel_log_collector();
    }

    let paths = StatePaths::default();
    let active = active_build_id()?;
    let active_certificate = active_module_certificate(&paths, &active);
    validate_active_module_key(&active_certificate)
        .map_err(|error| format!("{error} (certificate: {})", active_certificate.display()))?;
    println!(
        "[INFO] module signing key for {active} validated from {}",
        active_certificate.display()
    );

    let daemon = Arc::new(Mutex::new(DaemonState { paths }));
    let listener = prepare_socket().map_err(|error| error.to_string())?;
    println!("[INFO] komad listening on /run/koma/komad.sock");

    if let Some(suite) = cmdline_selftest() {
        let _ = std::thread::spawn(move || run_selftest(&suite));
    } else {
        let _ = std::thread::spawn(run_manual_shell);
    }
    serve(listener, daemon);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn temp_root(name: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!(
            "koma-test-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&root).unwrap();
        root
    }

    #[test]
    fn build_id_format_accepts_versioned_ids_and_rejects_legacy_forms() {
        assert!(validate_build_id_format("6.18.64-koma.1").is_ok());
        assert!(validate_build_id_format("6.18.64-koma.42").is_ok());
        assert!(validate_build_id_format("6.18.64-koma.0").is_err());
        assert!(validate_build_id_format("6.18.64-koma-1").is_err());
        assert!(validate_build_id_format("6.18.64").is_err());
        assert!(validate_build_id_format("6.18.64-koma.").is_err());
    }

    #[test]
    fn selftest_argument_is_extracted_from_the_kernel_cmdline() {
        assert_eq!(
            parse_cmdline_selftest("console=ttyS0 koma.selftest=qemu-disk-boot-6.18.64-koma.1"),
            Some("qemu-disk-boot-6.18.64-koma.1".to_string())
        );
        assert_eq!(parse_cmdline_selftest("console=ttyS0"), None);
    }

    #[test]
    fn sha256_matches_the_known_test_vector() {
        assert_eq!(
            sha256(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn parses_mountinfo_and_resolves_the_deepest_mount() {
        let contents = concat!(
            "36 25 0:32 / / rw,relatime shared:1 - ext4 /dev/vda2 rw\n",
            "37 36 0:33 / /linux rw,relatime shared:2 - ext4 /dev/vda2 rw\n",
            "38 36 0:34 / /system rw,relatime shared:3 - ext4 /dev/vda2 rw\n",
            "39 36 0:35 / /system/temp rw,nosuid,nodev shared:4 - tmpfs tmpfs rw\n"
        );
        let entries = parse_mountinfo(contents);
        assert_eq!(entries.len(), 4);
        assert_eq!(
            resolve_mount_from(&entries, "/system/temp/x")
                .unwrap()
                .mount_point,
            "/system/temp"
        );
        assert_eq!(
            resolve_mount_from(&entries, "/system/config")
                .unwrap()
                .mount_point,
            "/system"
        );
        assert_eq!(
            resolve_mount_from(&entries, "/linux/resources")
                .unwrap()
                .mount_point,
            "/linux"
        );
        assert!(resolve_mount_from(&entries, "/nowhere").is_some());
    }

    #[test]
    fn mount_resolution_does_not_confuse_prefix_siblings() {
        let entries = parse_mountinfo(concat!(
            "36 25 0:32 / / rw shared:1 - ext4 /dev/vda2 rw\n",
            "37 36 0:33 / /linux rw shared:2 - ext4 /dev/vda2 rw\n"
        ));
        assert_eq!(
            resolve_mount_from(&entries, "/linuxx").unwrap().mount_point,
            "/"
        );
        assert_eq!(
            resolve_mount_from(&entries, "/linux/boot")
                .unwrap()
                .mount_point,
            "/linux"
        );
    }

    #[test]
    fn log_policy_defaults_and_overrides_are_loaded() {
        let root = temp_root("log-policy");
        let path = root.join("logs.toml");
        assert_eq!(LogPolicy::load(&path).max_bytes, DEFAULT_LOG_MAX_BYTES);

        fs::write(&path, "max_bytes = 4096\nretention = 7\n").unwrap();
        let policy = LogPolicy::load(&path);
        assert_eq!(policy.max_bytes, 4096);
        assert_eq!(policy.retention, 7);

        fs::write(&path, "max_bytes = 0\nretention = 0\n").unwrap();
        let policy = LogPolicy::load(&path);
        assert_eq!(policy.max_bytes, DEFAULT_LOG_MAX_BYTES);
        assert_eq!(policy.retention, 0);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn log_rotation_renames_by_size_and_respects_retention() {
        let root = temp_root("log-rotation");
        let policy = LogPolicy {
            max_bytes: 1024,
            retention: 3,
        };
        let mut logger =
            RotatingLog::open(&root, "rotation", &policy, 0).expect("open rotating log");
        for _ in 0..12 {
            logger.write_all(&[b'x'; 512]).unwrap();
        }
        drop(logger);

        let directory = root.join("rotation");
        for index in 1..=3 {
            let path = directory.join(format!("current.log.{index}"));
            let metadata = fs::metadata(&path).unwrap();
            assert!(metadata.len() > 0 && metadata.len() <= policy.max_bytes);
        }
        assert!(!directory.join("current.log.4").exists());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn network_service_plan_is_ordered_and_runs_in_foreground() {
        let plan = network_service_plan();
        let names: Vec<&str> = plan.iter().map(|service| service.name).collect();
        assert_eq!(names, vec!["dbus", "iwd", "NetworkManager"]);
        for service in &plan {
            if service.name == "dbus" {
                assert!(service.args.contains(&"--nofork"));
            }
            if service.name == "NetworkManager" {
                assert!(service.args.contains(&"--no-daemon"));
            }
        }
    }

    #[test]
    fn shutdown_stops_the_network_stack_in_reverse_dependency_order() {
        let mut services = vec![
            ("dbus".to_string(), 1),
            ("NetworkManager".to_string(), 1),
            ("iwd".to_string(), 1),
            ("systemd-udevd".to_string(), 1),
        ];
        sort_services_for_shutdown(&mut services);
        let names: Vec<&str> = services.iter().map(|(name, _)| name.as_str()).collect();
        assert_eq!(
            names,
            vec!["NetworkManager", "iwd", "dbus", "systemd-udevd"]
        );
    }

    #[test]
    fn machine_id_is_generated_once_with_restricted_permissions() {
        let root = temp_root("machine-id");
        let path = root.join("machine-id");
        assert!(ensure_machine_id(&path).unwrap());
        let first = fs::read_to_string(&path).unwrap();
        assert!(valid_machine_id(&first));
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o444
        );
        assert!(!ensure_machine_id(&path).unwrap());
        assert_eq!(fs::read_to_string(&path).unwrap(), first);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn invalid_machine_id_is_regenerated_without_touching_valid_ones() {
        let root = temp_root("machine-id-invalid");
        let path = root.join("machine-id");
        fs::write(&path, "not-a-machine-id\n").unwrap();
        assert!(ensure_machine_id(&path).unwrap());
        assert!(valid_machine_id(&fs::read_to_string(&path).unwrap()));

        let value = fs::read_to_string(&path).unwrap();
        assert!(!ensure_machine_id(&path).unwrap());
        assert_eq!(fs::read_to_string(&path).unwrap(), value);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn var_run_alias_is_created_and_repaired_idempotently() {
        let root = temp_root("var-run-alias");
        let data = root.join("data");
        let link = data.join("run");
        ensure_var_run_alias(&data).unwrap();
        assert_eq!(fs::read_link(&link).unwrap(), Path::new("/run"));
        ensure_var_run_alias(&data).unwrap();
        assert_eq!(fs::read_link(&link).unwrap(), Path::new("/run"));

        fs::remove_file(&link).unwrap();
        symlink("/somewhere/else", &link).unwrap();
        ensure_var_run_alias(&data).unwrap();
        assert_eq!(fs::read_link(&link).unwrap(), Path::new("/run"));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn generates_valid_machine_ids() {
        let value = generate_machine_id();
        assert_eq!(value.len(), 32);
        assert!(value.chars().all(|character| character.is_ascii_hexdigit()));
        assert!(valid_machine_id(&format!("{value}\n")));
    }

    #[test]
    fn parses_asymmetric_keys_directly_from_proc_keys() {
        let proc_keys = concat!(
            "00000001 12 3 abcd0000 1000 1000 asymmetri 00000000 0 0 0 0 0 0 0 0000: Koma OS 6.18.64-koma.1\n",
            "00000002 4 2 00000000 1000 1000 keyring 00000000 0 0 0 0 0 0 0 0000: system_keyring\n"
        );
        let keys = parse_asymmetric_keys_from_proc_keys(proc_keys);
        assert_eq!(keys.len(), 1);
        assert!(keys[0].1.contains("Koma OS"));
    }

    fn generate_test_x509_pem(key_id_bytes: &[u8]) -> Vec<u8> {
        let mut params = rcgen::CertificateParams::new(vec!["koma-module-signing".to_string()])
            .expect("certificate parameters");
        params.key_usages = vec![
            rcgen::KeyUsagePurpose::DigitalSignature,
            rcgen::KeyUsagePurpose::KeyCertSign,
        ];
        // SubjectKeyIdentifier (2.5.29.14) carries an OCTET STRING.
        let mut content = vec![0x04, key_id_bytes.len() as u8];
        content.extend_from_slice(key_id_bytes);
        let mut custom = rcgen::CustomExtension::from_oid_content(&[2, 5, 29, 14], content);
        custom.set_criticality(false);
        params.custom_extensions = vec![custom];
        let key = rcgen::KeyPair::generate().unwrap();
        let certificate = params.self_signed(&key).unwrap();
        certificate.pem().into_bytes()
    }

    #[test]
    fn extracts_subject_key_identifier_from_module_certificate() {
        let raw_id = [0x11u8; 20];
        let pem = generate_test_x509_pem(&raw_id);
        let subject_key_id = parse_module_signing_certificate(&pem).unwrap();
        assert_eq!(subject_key_id, raw_id);

        let proc_keys = format!(
            "00000001 12 3 abcd0000 1000 1000 asymmetri 00000000 0 0 0 0 0 0 0 Koma OS 6.18.64-koma.1: {}\n",
            hex::encode(raw_id)
        );
        assert!(validate_module_key_in_proc_keys(&pem, &proc_keys).is_ok());
        assert!(validate_module_key_in_proc_keys(&pem, "").is_err());
    }

    #[test]
    fn rejects_invalid_module_signing_certificate() {
        assert!(parse_module_signing_certificate(b"not a certificate").is_err());
    }
}
