use koma_common::build::{
    active_build_id, build_dir, discover_installed_builds, read_loaded_modules, StatePaths,
};
use koma_common::config::{adm_group_id, chown_config_path, config_named_id, is_definitive_root};
use koma_common::logs::{LogPolicy, RotatingLog};
use koma_common::mountinfo::{find_exact_mount_from, read_mount_entries, resolve_mount};
use koma_common::proc::{process_pid_by_comm, tty_service_names, wait_for_dbus_name};
use koma_common::tool::{cmdline_selftest, run_tool};
use koma_common::{
    power_off, resolve_effective_path, sha256, CONFIG_SYMLINK, DEFAULT_LOG_MAX_BYTES,
    SERVICE_LOG_ROOT, SYSTEM_CONFIG_ROOT,
};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::ffi::CString;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::Shutdown;
use std::os::unix::fs::{symlink, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use x509_parser::prelude::{parse_x509_pem, FromDer, ParsedExtension, X509Certificate};

const LEGACY_MODULE_CERT: &str = "/linux/config/koma/signing_key.x509";
const SYSTEM_DATA_ROOT: &str = "/system/data";
const SERVICE_LOG_POLICY: &str = "/system/config/koma/logs.toml";
const AGETTY_BINARY: &str = "/linux/resources/bin/agetty";
const GETTY_BINARY: &str = "/linux/resources/bin/getty";
const BASH_BINARY: &str = "/bin/bash";
const SH_BINARY: &str = "/bin/sh";
const BUSYBOX_BINARY: &str = "/bin/busybox";
const SERIAL_CONSOLE_DEVICE: &str = "/dev/ttyS0";
const SERIAL_CONSOLE_PATH: &[u8] = b"/dev/ttyS0\0";
const PERSISTENT_HOSTNAME: &str = "/system/config/hostname";
const HOST_NAME_MAX: usize = 64;

const DBUS_DAEMON_BINARY: &str = "/linux/resources/bin/dbus-daemon";
const IWD_BINARY: &str = "/linux/resources/libexec/iwd";
const NETWORK_MANAGER_BINARY: &str = "/linux/resources/bin/NetworkManager";
const MACHINE_ID_FILE: &str = "/system/config/machine-id";
const DBUS_MACHINE_ID_LINK: &str = "/system/data/lib/dbus/machine-id";

type SharedLog = Arc<Mutex<RotatingLog>>;

fn load_log_policy(path: &Path) -> LogPolicy {
    match fs::read_to_string(path) {
        Ok(contents) => match toml::from_str::<LogPolicy>(&contents) {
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
                LogPolicy::default()
            }
        },
        Err(error) if error.kind() == io::ErrorKind::NotFound => LogPolicy::default(),
        Err(error) => {
            println!(
                "[WARN] logs: cannot read policy at {}: {error}; using defaults",
                path.display()
            );
            LogPolicy::default()
        }
    }
}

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

/// Give the interactive console shell a real session and controlling
/// terminal. Without TIOCSCTTY bash has no foreground terminal, so job control,
/// history, completion and `koma space shell` print "Cannot set tty process
/// group" or silently fail.
unsafe fn attach_console_terminal(device: &'static [u8]) -> io::Result<()> {
    if libc::setsid() < 0 {
        return Err(io::Error::last_os_error());
    }
    let fd = libc::open(device.as_ptr().cast(), libc::O_RDWR | libc::O_NOCTTY);
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    if libc::ioctl(fd, libc::TIOCSCTTY, 0) != 0 {
        let error = io::Error::last_os_error();
        libc::close(fd);
        return Err(error);
    }
    for target in [0, 1, 2] {
        if libc::dup2(fd, target) < 0 {
            let error = io::Error::last_os_error();
            libc::close(fd);
            return Err(error);
        }
    }
    if fd > 2 {
        libc::close(fd);
    }
    // setsid made this process the session leader; make its process group the
    // foreground group of the newly acquired controlling terminal.
    let _ = libc::tcsetpgrp(0, libc::getpgrp());
    Ok(())
}

fn run_manual_shell() {
    let (shell, args): (&str, &[&str]) = if Path::new(BASH_BINARY).exists() {
        (BASH_BINARY, &[])
    } else if Path::new(SH_BINARY).exists() {
        (SH_BINARY, &[])
    } else {
        (BUSYBOX_BINARY, &["sh"])
    };

    let effective_path = resolve_effective_path();
    println!("[INFO] launching interactive shell ({shell}) on serial console");
    for _ in 0..10 {
        if Path::new(SERIAL_CONSOLE_DEVICE).exists() {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let mut command = Command::new(shell);
    command.args(args);
    command.env("PATH", &effective_path);
    command.env("TERM", "linux");
    command.env("SHELL", shell);
    command.env("HOME", "/root");
    command.env("PS1", "koma# ");
    // Debian's /etc/bash.bashrc overwrites PS1 with user@host:cwd. Reassert the
    // documented Koma console prompt before every command without disabling
    // the system/user bashrc (history and completion stay intact).
    command.env("PROMPT_COMMAND", "PS1='koma# '");
    unsafe {
        command.pre_exec(|| attach_console_terminal(SERIAL_CONSOLE_PATH));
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
            policy: load_log_policy(Path::new(SERVICE_LOG_POLICY)),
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

/// Read the persistent image hostname without rewriting it. The value is
/// stored in /system/config/hostname (= /etc/hostname) and may have been
/// changed by the user or by an E2E suite since the previous boot.
fn read_persistent_hostname(path: &Path) -> Result<Option<String>, String> {
    let contents = match fs::read_to_string(path) {
        Ok(contents) => contents,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(format!("cannot read {}: {error}", path.display())),
    };
    let value = contents.lines().next().unwrap_or("").trim();
    if value.is_empty() {
        return Ok(None);
    }
    if value.len() > HOST_NAME_MAX {
        return Err(format!(
            "{} is longer than {HOST_NAME_MAX} bytes",
            path.display()
        ));
    }
    if value
        .bytes()
        .any(|byte| !(byte.is_ascii_alphanumeric() || b"._-".contains(&byte)))
    {
        return Err(format!(
            "{} contains characters that are not valid in a hostname",
            path.display()
        ));
    }
    Ok(Some(value.to_string()))
}

/// Apply /system/config/hostname to the kernel UTS namespace. This runs before
/// the supervisor and the network stack, so sudo, DHCP and D-Bus all see the
/// image identity instead of the host/container hostname captured by
/// mmdebstrap.
fn apply_persistent_hostname(path: &Path) -> Result<bool, String> {
    let Some(name) = read_persistent_hostname(path)? else {
        return Ok(false);
    };
    let value = CString::new(name.as_str())
        .map_err(|error| format!("invalid hostname in {}: {error}", path.display()))?;
    if unsafe { libc::sethostname(value.as_ptr(), name.len()) } != 0 {
        return Err(format!(
            "cannot set hostname from {}: {}",
            path.display(),
            io::Error::last_os_error()
        ));
    }
    Ok(true)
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
    if apply_persistent_hostname(Path::new(PERSISTENT_HOSTNAME))? {
        println!("[INFO] config: hostname persistente aplicado no kernel");
    } else {
        println!("[WARN] config: hostname persistente ausente; hostname do kernel preservado");
    }
    println!("[INFO] config: /etc -> /system/config validated");
    println!("[INFO] config: /var/run -> /run validated");
    Ok(())
}

fn report_definitive_root_state() {
    if is_definitive_root() {
        println!("[INFO] komad: raiz definitiva ext4 detectada; switch_root não será repetido");
    } else {
        println!("[INFO] komad: raiz initramfs legada detectada; switch_root do estágio 1 foi preservado");
    }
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
        let _ = std::thread::spawn(move || {
            match Command::new("/linux/resources/bin/koma-selftest")
                .arg(&suite)
                .status()
            {
                Ok(status) if status.success() => {}
                Ok(status) => println!("[FAIL] {suite}: koma-selftest exited with {status}"),
                Err(error) => {
                    println!("[FAIL] {suite}: cannot execute koma-selftest: {error}")
                }
            }
            power_off();
        });
    } else {
        let _ = std::thread::spawn(run_manual_shell);
    }
    serve(listener, daemon);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use koma_common::build::validate_build_id_format;
    use koma_common::mountinfo::{parse_mountinfo, resolve_mount_from};
    use koma_common::tool::parse_cmdline_selftest;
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
        assert_eq!(load_log_policy(&path).max_bytes, DEFAULT_LOG_MAX_BYTES);

        fs::write(&path, "max_bytes = 4096\nretention = 7\n").unwrap();
        let policy = load_log_policy(&path);
        assert_eq!(policy.max_bytes, 4096);
        assert_eq!(policy.retention, 7);

        fs::write(&path, "max_bytes = 0\nretention = 0\n").unwrap();
        let policy = load_log_policy(&path);
        assert_eq!(policy.max_bytes, DEFAULT_LOG_MAX_BYTES);
        assert_eq!(policy.retention, 0);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn persistent_hostname_is_trimmed_and_validated() {
        let root = temp_root("hostname");
        let path = root.join("hostname");
        assert_eq!(read_persistent_hostname(&path).unwrap(), None);

        fs::write(&path, "koma\n").unwrap();
        assert_eq!(
            read_persistent_hostname(&path).unwrap(),
            Some("koma".to_string())
        );

        fs::write(&path, "  koma-lab  \nextra\n").unwrap();
        assert_eq!(
            read_persistent_hostname(&path).unwrap(),
            Some("koma-lab".to_string())
        );

        fs::write(&path, "\n").unwrap();
        assert_eq!(read_persistent_hostname(&path).unwrap(), None);

        fs::write(&path, "bad host\n").unwrap();
        assert!(read_persistent_hostname(&path).is_err());

        fs::write(&path, format!("{}\n", "a".repeat(HOST_NAME_MAX + 1))).unwrap();
        assert!(read_persistent_hostname(&path).is_err());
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
