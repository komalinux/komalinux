use koma_common::build::{
    active_build_id, discover_installed_builds, read_loaded_modules, StatePaths,
};
use koma_common::config::{adm_group_id, config_named_id, is_definitive_root};
use koma_common::logs::{LogPolicy, RotatingLog};
use koma_common::mountinfo::{
    find_exact_mount_from, read_mount_entries, resolve_mount_from, MountEntry,
};
use koma_common::proc::{process_pid_by_comm, tty_service_names, wait_for_dbus_name};
use koma_common::tool::{cmdline_selftest, run_tool};
use koma_common::{
    power_off, resolve_effective_path, sha256, CONFIG_SYMLINK, SERVICE_LOG_ROOT,
    SYSTEM_CONFIG_ROOT, TTY_COUNT,
};
use std::collections::HashMap;
use std::fs;
use std::io::{self, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;
use x509_parser::prelude::{parse_x509_pem, FromDer, X509Certificate};

const LINUX_MODULES_ROOT: &str = "/linux/resources/lib/modules";
const USERLAND_SELFTEST_MARKER: &str = "/system/config/koma/userland-selftest-state";
const USERLAND_SELFTEST_HOSTNAME_FILE: &str = "/system/config/hostname";
const USERLAND_SELFTEST_HOSTNAME_VALUE: &str = "koma-selftest";
const DBUS_LAUNCH_HELPER: &str = "/usr/lib/dbus-1.0/dbus-daemon-launch-helper";
const NMCLI_BINARY: &str = "/linux/resources/bin/nmcli";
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

fn main() {
    let suite = std::env::args().nth(1).or_else(cmdline_selftest);
    match suite {
        Some(suite) => run_selftest(&suite),
        None => {
            eprintln!("usage: koma-selftest <suite>");
            std::process::exit(2);
        }
    }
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

fn process_parent_pid(pid: u32) -> Option<u32> {
    let status = fs::read_to_string(format!("/proc/{pid}/status")).ok()?;
    status.lines().find_map(|line| {
        line.strip_prefix("PPid:")
            .and_then(|value| value.trim().parse::<u32>().ok())
    })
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
    let path = Path::new(directory).join(format!(".koma-selftest-write-{}", std::process::id()));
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
    println!("[INFO] running disk-boot selftest {suite}");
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
    println!("[INFO] running udev selftest {suite}");
    let result = (|| -> Result<(), String> {
        if !is_definitive_root() {
            return Err("udev selftest requires the definitive ext4 root".to_string());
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

const SELFTEST_STATE_PHASE: &str = "/system/data/koma/selftest-state-phase";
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
        let initramfs = format!("/system/data/koma/builds/{build}/initramfs.cpio.zst");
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
    println!("[INFO] running state selftest {suite}");
    let result = (|| -> Result<&'static str, String> {
        if !is_definitive_root() {
            return Err("state selftest requires the definitive ext4 root".to_string());
        }
        let phase = state_selftest_phase()?;
        println!("[INFO] state selftest phase: {phase}");

        match phase.as_str() {
            "boot1" => {
                let status = expect_status(&["build_id:"])?;
                println!("[INFO] boot1 status: {status}");
                let installed = check_installed_builds_and_menu()?;
                println!("[INFO] boot1 installed builds: {installed:?}");
                check_directory_writable("/linux")?;
                check_directory_writable("/system")?;
                check_directory_writable("/home")?;
                set_state_selftest_phase("boot2")?;
                Ok("boot1")
            }
            "boot2" => {
                let status = expect_status(&["build_id:"])?;
                println!("[INFO] boot2 status: {status}");
                let installed = check_installed_builds_and_menu()?;
                println!("[INFO] boot2 installed builds: {installed:?}");
                match fs::remove_file(SELFTEST_STATE_PHASE) {
                    Ok(()) => {}
                    Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                    Err(error) => {
                        return Err(format!("cannot remove state selftest phase: {error}"))
                    }
                }
                Ok("boot2")
            }
            other => Err(format!("unknown state selftest phase: {other}")),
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
    if fields[5] != "/home/koma" || fields[6] != "/bin/bash" {
        return Err(format!(
            "koma home/shell are {} and {}, expected /home/koma and /bin/bash",
            fields[5], fields[6]
        ));
    }

    let group = fs::read_to_string("/system/config/group")
        .map_err(|error| format!("cannot read /system/config/group: {error}"))?;
    for name in ["audio", "video", "input", "netdev", "wheel", "sudo", "adm"] {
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
    let sudoers_dropin = fs::read_to_string("/system/config/sudoers.d/koma").unwrap_or_default();
    let wheel_policy = "%wheel ALL=(ALL:ALL) ALL";
    if !sudoers.contains(wheel_policy) && !sudoers_dropin.contains(wheel_policy) {
        return Err("/etc/sudoers does not authorize the wheel group".to_string());
    }
    let sudo_policy = "%sudo ALL=(ALL:ALL) ALL";
    if !sudoers.contains(sudo_policy) && !sudoers_dropin.contains(sudo_policy) {
        return Err("/etc/sudoers does not authorize the sudo group".to_string());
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
    run_tool("/linux/resources/bin/ls", &["--version"])?;
    for tool in ["id", "ls", "cp", "mv", "rm", "cat", "chmod", "chown", "env"] {
        let path = Path::new("/linux/resources/bin").join(tool);
        let metadata = fs::symlink_metadata(&path)
            .map_err(|error| format!("coreutils tool {tool} is missing: {error}"))?;
        if metadata.file_type().is_symlink() {
            let target = fs::read_link(&path)
                .map_err(|error| format!("cannot read the {tool} symlink: {error}"))?;
            if target == Path::new("busybox") {
                return Err(format!("BusyBox still shadows the coreutils tool {tool}"));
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
    for group in ["audio", "video", "input", "netdev", "wheel", "sudo"] {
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
        ("hosts", 0o644),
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
    let hosts = fs::read_to_string("/system/config/hosts")
        .map_err(|error| format!("cannot read /system/config/hosts: {error}"))?;
    for expected in ["127.0.0.1 localhost", "127.0.1.1 koma"] {
        if !hosts.lines().any(|line| line.trim() == expected) {
            return Err(format!(
                "/system/config/hosts is missing the entry '{expected}': {hosts}"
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

fn current_kernel_hostname() -> Result<String, String> {
    let mut buffer = [0u8; 256];
    if unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len()) } != 0 {
        return Err(format!(
            "cannot read the kernel hostname: {}",
            io::Error::last_os_error()
        ));
    }
    let length = buffer
        .iter()
        .position(|byte| *byte == 0)
        .unwrap_or(buffer.len());
    Ok(String::from_utf8_lossy(&buffer[..length]).into_owned())
}

fn run_userland_selftest(suite: &str) {
    println!("[INFO] running userland selftest {suite}");
    let result = (|| -> Result<&'static str, String> {
        if !is_definitive_root() {
            return Err("userland selftest requires the definitive ext4 root".to_string());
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
                let hostname = fs::read_to_string(USERLAND_SELFTEST_HOSTNAME_FILE)
                    .map_err(|error| format!("cannot read the image hostname: {error}"))?;
                if hostname.trim() != "koma" {
                    return Err(format!(
                        "the image hostname is not the koma default: {hostname:?}"
                    ));
                }
                let kernel_hostname = current_kernel_hostname()?;
                if kernel_hostname != "koma" {
                    return Err(format!(
                        "komad did not apply /system/config/hostname at boot: kernel={kernel_hostname:?}"
                    ));
                }
                write_atomic(
                    Path::new(USERLAND_SELFTEST_HOSTNAME_FILE),
                    format!("{USERLAND_SELFTEST_HOSTNAME_VALUE}\n").as_bytes(),
                )?;
                write_atomic(Path::new(USERLAND_SELFTEST_MARKER), b"boot1\n")?;
                unsafe {
                    libc::sync();
                }
                println!(
                    "[INFO] userland: hostname koma aplicado no kernel e marcador criado no boot1"
                );
            }
            "boot2" => {
                let hostname = fs::read_to_string(USERLAND_SELFTEST_HOSTNAME_FILE)
                    .map_err(|error| format!("cannot read the persistent hostname: {error}"))?;
                if hostname.trim() != USERLAND_SELFTEST_HOSTNAME_VALUE {
                    return Err(format!(
                        "the persistent hostname was not preserved: {hostname:?}"
                    ));
                }
                let kernel_hostname = current_kernel_hostname()?;
                if kernel_hostname != USERLAND_SELFTEST_HOSTNAME_VALUE {
                    return Err(format!(
                        "komad did not apply the persisted hostname at boot: kernel={kernel_hostname:?}"
                    ));
                }
                write_atomic(Path::new(USERLAND_SELFTEST_HOSTNAME_FILE), b"koma\n")?;
                fs::remove_file(USERLAND_SELFTEST_MARKER).map_err(|error| {
                    format!("cannot remove the userland selftest marker: {error}")
                })?;
                println!(
                    "[INFO] userland: hostname aplicado no kernel e marcador preservados no boot2"
                );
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
    println!("[INFO] running network selftest {suite}");
    let result = (|| -> Result<&'static str, String> {
        if !is_definitive_root() {
            return Err("network selftest requires the definitive ext4 root".to_string());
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

fn dpkg_package_installed(package: &str) -> Result<bool, String> {
    let output = Command::new("/usr/bin/dpkg-query")
        .env("PATH", resolve_effective_path())
        .args(["-W", "-f=${Status}", package])
        .output()
        .map_err(|error| format!("cannot execute dpkg-query: {error}"))?;
    if !output.status.success() {
        return Ok(false);
    }
    Ok(String::from_utf8_lossy(&output.stdout).contains("install ok installed"))
}

fn run_apt_koma(args: &[&str]) -> Result<String, String> {
    let empty_sources = "/run/koma-apt-empty-sources";
    fs::create_dir_all(empty_sources)
        .map_err(|error| format!("cannot create {empty_sources}: {error}"))?;
    let sourceparts = format!("Dir::Etc::sourceparts={empty_sources}");
    let output = Command::new("/usr/bin/apt-get")
        .env("PATH", resolve_effective_path())
        .env("DEBIAN_FRONTEND", "noninteractive")
        .args([
            "-o",
            "Dir::Etc::sourcelist=/etc/apt/sources.list.d/koma.sources",
            "-o",
            sourceparts.as_str(),
            "-o",
            "APT::Get::List-Cleanup=0",
        ])
        .args(args)
        .output()
        .map_err(|error| format!("cannot execute apt-get {}: {error}", args.join(" ")))?;
    let stderr = String::from_utf8_lossy(&output.stderr);
    if stderr.contains("Unmerged usr") || stderr.contains("resolved to a different inode") {
        return Err(format!(
            "apt-get {} emitted an unmerged-/usr warning: {}",
            args.join(" "),
            stderr.trim()
        ));
    }
    if !output.status.success() {
        return Err(format!(
            "apt-get {} failed: {} {}",
            args.join(" "),
            String::from_utf8_lossy(&output.stdout).trim(),
            stderr.trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

fn expect_root_symlink(path: &str, target: &str) -> Result<(), String> {
    let link = fs::read_link(path).map_err(|error| format!("{path} is not a symlink: {error}"))?;
    if link != Path::new(target) {
        return Err(format!(
            "{path} points to {}, expected {target}",
            link.display()
        ));
    }
    Ok(())
}

fn expect_same_inode(left: &str, right: &str) -> Result<(), String> {
    let left_metadata =
        fs::metadata(left).map_err(|error| format!("cannot stat {left}: {error}"))?;
    let right_metadata =
        fs::metadata(right).map_err(|error| format!("cannot stat {right}: {error}"))?;
    if left_metadata.dev() != right_metadata.dev() || left_metadata.ino() != right_metadata.ino() {
        return Err(format!(
            "{left} and {right} resolve to different inodes ({}/{} vs {}/{})",
            left_metadata.dev(),
            left_metadata.ino(),
            right_metadata.dev(),
            right_metadata.ino()
        ));
    }
    Ok(())
}

fn run_apt_selftest(suite: &str) {
    println!("[INFO] running apt selftest {suite}");
    let result = (|| -> Result<(), String> {
        if !is_definitive_root() {
            return Err("apt selftest requires the definitive ext4 root".to_string());
        }
        let pid1 = fs::read_to_string("/proc/1/comm")
            .map_err(|error| format!("cannot read /proc/1/comm: {error}"))?;
        if pid1.trim() != "komad" {
            return Err(format!("PID 1 is {}, expected komad", pid1.trim()));
        }

        for (path, target) in [
            ("/usr", "/linux/resources"),
            ("/etc", "/system/config"),
            ("/var", "/system/data"),
            ("/bin", "/linux/resources/bin"),
            ("/sbin", "/linux/resources/sbin"),
            ("/lib", "/linux/resources/lib"),
            ("/lib64", "/linux/resources/lib64"),
            ("/boot", "/linux/boot"),
            ("/srv", "/system/data"),
            ("/tmp", "/system/temp"),
        ] {
            expect_root_symlink(path, target)?;
        }
        for (alias, canonical) in [
            ("/bin", "/usr/bin"),
            ("/sbin", "/usr/sbin"),
            ("/lib", "/usr/lib"),
            ("/lib64", "/usr/lib64"),
        ] {
            expect_same_inode(alias, canonical)?;
        }
        println!("[INFO] apt: canonical root symlinks preservados");
        println!("[INFO] apt: merged-usr alinhado (bin, sbin, lib e lib64)");

        for package in ["systemd", "systemd-sysv", "libpam-systemd"] {
            if dpkg_package_installed(package)? {
                return Err(format!("{package} must not be installed"));
            }
        }
        for package in ["koma-base", "koma", "komad", "komasys", "koma-tests"] {
            if !dpkg_package_installed(package)? {
                return Err(format!("{package} is not installed"));
            }
        }
        println!("[INFO] apt: pacotes Koma instalados e systemd ausente");

        for path in [
            "/usr/share/keyrings/koma-archive-keyring.gpg",
            "/linux/resources/share/keyrings/koma-archive-keyring.gpg",
            "/system/data/koma/repo/dists/koma/Release",
            "/system/data/koma/repo/dists/koma/InRelease",
            "/system/data/koma/repo/dists/koma/Release.gpg",
        ] {
            let metadata = fs::metadata(path)
                .map_err(|error| format!("required APT file {path} is missing: {error}"))?;
            if !metadata.is_file() {
                return Err(format!("{path} is not a regular file"));
            }
        }
        if Path::new("/system/config/apt/keyrings/koma.gpg").exists() {
            return Err("legacy /etc/apt/keyrings/koma.gpg must not exist".to_string());
        }
        let sources = fs::read_to_string("/system/config/apt/sources.list.d/koma.sources")
            .map_err(|error| format!("cannot read koma.sources: {error}"))?;
        if !sources.contains("file:///system/data/koma/repo") {
            return Err("koma.sources does not point to the local repository".to_string());
        }
        if !sources.contains("Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg") {
            return Err("koma.sources does not use the canonical archive keyring".to_string());
        }
        let os_release = fs::read_to_string("/etc/os-release")
            .map_err(|error| format!("cannot read /etc/os-release: {error}"))?;
        if !os_release.contains("ID=koma") {
            return Err("/etc/os-release does not identify Koma".to_string());
        }
        println!("[INFO] apt: repositório local, chave e identidade validados");

        run_apt_koma(&["update"])?;
        println!("[INFO] apt: apt-get update local concluído");

        run_apt_koma(&["install", "-y", "--no-install-recommends", "koma-tests"])?;
        run_tool("/usr/bin/apt-get", &["remove", "-y", "koma-tests"])?;
        if Path::new("/linux/resources/bin/koma-selftest").exists() {
            return Err("koma-selftest still exists after removing koma-tests".to_string());
        }
        run_apt_koma(&["install", "-y", "--no-install-recommends", "koma-tests"])?;
        if !Path::new("/linux/resources/bin/koma-selftest").exists() {
            return Err("koma-selftest was not restored by reinstalling koma-tests".to_string());
        }
        println!("[INFO] apt: install/remove/install de koma-tests validado");

        run_apt_koma(&["upgrade", "-y"])?;
        println!("[INFO] apt: apt-get upgrade local concluído");

        let verify = run_tool("/usr/bin/dpkg", &["--verify"])?;
        if !verify.is_empty() {
            println!("[INFO] dpkg --verify output:\n{verify}");
        }
        for (path, target) in [
            ("/usr", "/linux/resources"),
            ("/etc", "/system/config"),
            ("/var", "/system/data"),
            ("/bin", "/linux/resources/bin"),
            ("/sbin", "/linux/resources/sbin"),
            ("/lib", "/linux/resources/lib"),
            ("/lib64", "/linux/resources/lib64"),
        ] {
            expect_root_symlink(path, target)?;
        }
        for (alias, canonical) in [
            ("/bin", "/usr/bin"),
            ("/sbin", "/usr/sbin"),
            ("/lib", "/usr/lib"),
            ("/lib64", "/usr/lib64"),
        ] {
            expect_same_inode(alias, canonical)?;
        }
        if dpkg_package_installed("systemd")? {
            return Err("apt operations pulled systemd".to_string());
        }
        println!("[INFO] apt: dpkg --verify e symlinks preservados após as operações");
        Ok(())
    })();

    match result {
        Ok(()) => println!("[PASS] {suite}"),
        Err(error) => println!("[FAIL] {suite}: {error}"),
    }
    power_off();
}

const APT_REMOTE_SELFTEST_MARKER: &str = "/system/data/koma/apt-remote-selftest-state";

fn wait_for_apt_update_remote(timeout_ms: u64) -> Result<String, String> {
    let attempts = (timeout_ms / 2_000).max(1);
    let mut last_error = String::new();
    for _ in 0..attempts {
        match run_apt_koma(&["update"]) {
            Ok(output) => return Ok(output),
            Err(error) => last_error = error,
        }
        std::thread::sleep(Duration::from_millis(2_000));
    }
    Err(format!(
        "remote apt-get update did not succeed within {timeout_ms} ms: {last_error}"
    ))
}

fn check_retention_conf(active: &str) -> Result<(), String> {
    let conf = fs::read_to_string("/system/config/apt/apt.conf.d/01koma-kernel-retention")
        .map_err(|error| format!("cannot read kernel retention APT config: {error}"))?;
    let escaped = active.replace('.', "\\.");
    let pattern = format!("^koma-kernel-{escaped}$");
    if !conf.contains(&pattern) {
        return Err(format!(
            "kernel retention config does not protect the active build {active}"
        ));
    }
    Ok(())
}

fn run_apt_remote_selftest(suite: &str) {
    println!("[INFO] running remote apt selftest {suite}");
    let result = (|| -> Result<&'static str, String> {
        if !is_definitive_root() {
            return Err("remote apt selftest requires the definitive ext4 root".to_string());
        }
        let pid1 = fs::read_to_string("/proc/1/comm")
            .map_err(|error| format!("cannot read /proc/1/comm: {error}"))?;
        if pid1.trim() != "komad" {
            return Err(format!("PID 1 is {}, expected komad", pid1.trim()));
        }

        for (path, target) in [
            ("/usr", "/linux/resources"),
            ("/etc", "/system/config"),
            ("/var", "/system/data"),
            ("/bin", "/linux/resources/bin"),
            ("/sbin", "/linux/resources/sbin"),
            ("/lib", "/linux/resources/lib"),
            ("/lib64", "/linux/resources/lib64"),
            ("/boot", "/linux/boot"),
            ("/srv", "/system/data"),
            ("/tmp", "/system/temp"),
        ] {
            expect_root_symlink(path, target)?;
        }
        for (alias, canonical) in [
            ("/bin", "/usr/bin"),
            ("/sbin", "/usr/sbin"),
            ("/lib", "/usr/lib"),
            ("/lib64", "/usr/lib64"),
        ] {
            expect_same_inode(alias, canonical)?;
        }
        println!("[INFO] apt-remote: canonical root symlinks preservados");

        for package in ["systemd", "systemd-sysv", "libpam-systemd"] {
            if dpkg_package_installed(package)? {
                return Err(format!("{package} must not be installed"));
            }
        }
        for package in ["koma-base", "koma", "komad", "komasys", "koma-tests"] {
            if !dpkg_package_installed(package)? {
                return Err(format!("{package} is not installed"));
            }
        }
        println!("[INFO] apt-remote: pacotes Koma instalados e systemd ausente");

        for path in [
            "/usr/share/keyrings/koma-archive-keyring.gpg",
            "/linux/resources/share/keyrings/koma-archive-keyring.gpg",
        ] {
            let metadata = fs::metadata(path)
                .map_err(|error| format!("required APT keyring {path} is missing: {error}"))?;
            if !metadata.is_file() || metadata.len() == 0 {
                return Err(format!("{path} is not a non-empty regular file"));
            }
        }
        if Path::new("/system/data/koma/repo").exists() {
            return Err(
                "release production image must not contain /system/data/koma/repo".to_string(),
            );
        }
        if Path::new("/etc/apt/sources.list.d/koma-bootstrap.sources").exists() {
            return Err("temporary bootstrap source leaked into the image".to_string());
        }
        let sources = fs::read_to_string("/system/config/apt/sources.list.d/koma.sources")
            .map_err(|error| format!("cannot read koma.sources: {error}"))?;
        if !sources.contains("URIs: https://") || sources.contains("file://") {
            return Err("release koma.sources must use an HTTPS repository".to_string());
        }
        if !sources.contains("Signed-By: /usr/share/keyrings/koma-archive-keyring.gpg") {
            return Err("koma.sources does not use the canonical archive keyring".to_string());
        }
        let os_release = fs::read_to_string("/etc/os-release")
            .map_err(|error| format!("cannot read /etc/os-release: {error}"))?;
        if !os_release.contains("ID=koma") {
            return Err("/etc/os-release does not identify Koma".to_string());
        }
        println!("[INFO] apt-remote: repositório HTTPS, chave e identidade validados");

        let phase = match fs::read_to_string(APT_REMOTE_SELFTEST_MARKER) {
            Ok(value) if value.starts_with("boot1\n") => "boot2",
            Ok(value) => {
                return Err(format!(
                    "unexpected remote apt selftest marker contents: {value:?}"
                ));
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => "boot1",
            Err(error) => return Err(format!("cannot read remote apt selftest marker: {error}")),
        };

        match phase {
            "boot1" => {
                wait_for_nmcli(20_000)?;
                let interface = wired_interface()?;
                if wait_for_ipv4(&interface, 10_000).is_err() {
                    create_network_profile(&interface)?;
                }
                let _address = wait_for_ipv4(&interface, 60_000)?;
                let nameserver = wait_for_resolver_config(10_000)?;

                wait_for_apt_update_remote(120_000)?;
                println!("[INFO] apt-remote: apt-get update remoto concluído");

                let active_before = active_build_id()?;
                let _installed_before = check_installed_builds_and_menu()?;

                // Force a real download from the remote repository rather
                // than relying on the package cache.
                run_apt_koma(&["remove", "-y", "koma-tests"])?;
                if Path::new("/linux/resources/bin/koma-selftest").exists() {
                    return Err("koma-selftest still exists after removing koma-tests".to_string());
                }
                run_apt_koma(&["install", "-y", "--no-install-recommends", "koma-tests"])?;
                if !Path::new("/linux/resources/bin/koma-selftest").exists() {
                    return Err(
                        "koma-tests was not downloaded and reinstalled remotely".to_string()
                    );
                }
                run_apt_koma(&["install", "-y", "--reinstall", "komasys"])?;
                println!("[INFO] apt-remote: download/instalação remota validada");

                run_apt_koma(&["upgrade", "-y"])?;
                println!("[INFO] apt-remote: apt-get upgrade remoto concluído");

                let active_after = active_build_id()?;
                if active_after != active_before {
                    return Err(format!(
                        "active kernel changed across remote upgrade: {active_before} -> {active_after}"
                    ));
                }
                let active_package = format!("koma-kernel-{active_after}");
                if !dpkg_package_installed(&active_package)? {
                    return Err(format!(
                        "active kernel package {active_package} was removed by the upgrade"
                    ));
                }
                check_retention_conf(&active_after)?;
                let installed_after = check_installed_builds_and_menu()?;
                for build in &_installed_before {
                    if !installed_after.iter().any(|item| item == build) {
                        return Err(format!(
                            "build {build} disappeared from GRUB after the upgrade"
                        ));
                    }
                }
                println!(
                    "[INFO] apt-remote: kernel ativo preservado e builds antigas no GRUB ({})",
                    installed_after.join(", ")
                );

                write_atomic(
                    Path::new(APT_REMOTE_SELFTEST_MARKER),
                    format!("boot1\n{active_after}\n{}\n", installed_after.join(",")).as_bytes(),
                )?;
                unsafe {
                    libc::sync();
                }
                println!(
                    "[INFO] apt-remote: DNS {nameserver}, builds {installed_after:?}, marcador para boot2 gravado"
                );
                Ok("boot1")
            }
            "boot2" => {
                let marker = fs::read_to_string(APT_REMOTE_SELFTEST_MARKER)
                    .map_err(|error| format!("cannot read remote apt marker: {error}"))?;
                let mut lines = marker.lines();
                let _phase = lines.next();
                let expected_active = lines
                    .next()
                    .ok_or_else(|| "remote apt marker has no active build".to_string())?;
                let expected_installed = lines
                    .next()
                    .ok_or_else(|| "remote apt marker has no installed builds".to_string())?;

                let active = active_build_id()?;
                if active != expected_active {
                    return Err(format!(
                        "active kernel changed across reboot: {active} != {expected_active}"
                    ));
                }
                let active_package = format!("koma-kernel-{active}");
                if !dpkg_package_installed(&active_package)? {
                    return Err(format!(
                        "active kernel package {active_package} is missing after reboot"
                    ));
                }
                check_retention_conf(&active)?;
                let installed = check_installed_builds_and_menu()?;
                for build in expected_installed
                    .split(',')
                    .filter(|value| !value.is_empty())
                {
                    if !installed.iter().any(|item| item == build) {
                        return Err(format!("build {build} disappeared from GRUB after reboot"));
                    }
                }
                fs::remove_file(APT_REMOTE_SELFTEST_MARKER)
                    .map_err(|error| format!("cannot remove remote apt marker: {error}"))?;
                println!("[INFO] apt-remote: boot após upgrade validado com kernel ativo {active}");
                Ok("boot2")
            }
            _ => unreachable!(),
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

fn run_selftest(suite: &str) {
    println!("[INFO] running selftest {suite}");

    if suite.starts_with("qemu-apt-remote-") {
        run_apt_remote_selftest(suite);
        return;
    }

    if suite.starts_with("qemu-apt-") {
        run_apt_selftest(suite);
        return;
    }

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

const SELFTEST_SYSTEM_MARKER: &str = "/system/data/koma/selftest-disk-boot-system";
const SELFTEST_HOME_MARKER: &str = "/home/selftest-disk-boot-home";
const SELFTEST_MARKER_VALUE: &str = "koma-disk-boot-persistent-marker\n";

const COMPAT_SYMLINKS: &[(&str, &str)] = &[
    ("/usr", "/linux/resources"),
    ("/boot", "/linux/boot"),
    ("/etc", "/system/config"),
    ("/bin", "/linux/resources/bin"),
    ("/sbin", "/linux/resources/sbin"),
    ("/lib", "/linux/resources/lib"),
    ("/lib64", "/linux/resources/lib64"),
    ("/var", "/system/data"),
    ("/srv", "/system/data"),
    ("/tmp", "/system/temp"),
];

fn mount_has_option(entry: &MountEntry, option: &str) -> bool {
    entry.options.split(',').any(|value| value == option)
        || entry.super_options.split(',').any(|value| value == option)
}

fn mount_is_read_only(entry: &MountEntry) -> bool {
    entry.options.split(',').any(|value| value == "ro")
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

#[cfg(test)]
mod tests {
    use super::*;
    use koma_common::build::validate_build_id_format;
    use koma_common::mountinfo::parse_mountinfo;
    use koma_common::tool::parse_cmdline_selftest;

    #[test]
    fn build_id_format_is_validated() {
        assert!(validate_build_id_format("6.18.64-koma.1").is_ok());
        assert!(validate_build_id_format("6.19.0-koma.42").is_ok());
        assert!(validate_build_id_format("6.18.64-koma.0").is_err());
        assert!(validate_build_id_format("6.18.64").is_err());
    }

    #[test]
    fn selftest_suite_is_extracted_from_the_kernel_cmdline() {
        assert_eq!(
            parse_cmdline_selftest("console=ttyS0 koma.selftest=qemu-space-6.18.64-koma.1"),
            Some("qemu-space-6.18.64-koma.1".to_string())
        );
        assert_eq!(parse_cmdline_selftest("console=ttyS0"), None);
    }

    #[test]
    fn mountinfo_resolution_uses_the_deepest_mount() {
        let entries = parse_mountinfo(concat!(
            "36 25 0:32 / / rw shared:1 - ext4 /dev/vda2 rw\n",
            "37 36 0:33 / /linux rw shared:2 - ext4 /dev/vda2 rw\n",
            "38 36 0:34 / /system/temp rw shared:3 - tmpfs tmpfs rw\n"
        ));
        assert_eq!(
            resolve_mount_from(&entries, "/system/temp/child")
                .unwrap()
                .mount_point,
            "/system/temp"
        );
        assert_eq!(
            resolve_mount_from(&entries, "/linux/resources")
                .unwrap()
                .mount_point,
            "/linux"
        );
    }
}
