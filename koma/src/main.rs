use serde::{Deserialize, Serialize};
use std::ffi::{CStr, CString, OsStr, OsString};
use std::fs;
use std::io::{self, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

const DEFAULT_PATH: &str =
    "/linux/resources/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

#[derive(Debug, Serialize, Deserialize)]
pub struct SpaceMetadata {
    pub name: String,
    pub created_at: String,
    #[serde(default)]
    pub layers: Vec<String>,
}

impl SpaceMetadata {
    fn new(name: &str) -> Self {
        Self {
            name: name.to_string(),
            created_at: chrono_like_now(),
            layers: Vec::new(),
        }
    }
}

fn spaces_base_dir() -> PathBuf {
    spaces_base_dir_from_override(std::env::var_os("KOMA_SPACES_DIR"))
}

fn spaces_base_dir_from_override(override_dir: Option<OsString>) -> PathBuf {
    override_dir.map_or_else(|| PathBuf::from("/system/spaces"), PathBuf::from)
}

fn space_dir(name: &str) -> PathBuf {
    spaces_base_dir().join(name)
}

fn unescape_mountinfo(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'\\'
            && index + 4 <= bytes.len()
            && bytes[index + 1..index + 4]
                .iter()
                .all(|byte| (b'0'..=b'7').contains(byte))
        {
            let octal = (bytes[index + 1] - b'0') as u32 * 64
                + (bytes[index + 2] - b'0') as u32 * 8
                + (bytes[index + 3] - b'0') as u32;
            decoded.push(octal as u8);
            index += 4;
        } else {
            decoded.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8_lossy(&decoded).into_owned()
}

fn is_inside_any_root(path: &Path, roots: &[&Path]) -> bool {
    roots.iter().any(|root| path.starts_with(root))
}

/// Inspects `/proc/self/mountinfo` contents and reports why the current process
/// is already inside a `koma space`. The check is deliberately independent of
/// the existence of `/system/spaces`: the path only needs to appear in the
/// kernel mount table.
fn mountinfo_active_space_reason(mountinfo: &str, spaces_roots: &[&Path]) -> Option<String> {
    for line in mountinfo.lines() {
        let fields: Vec<&str> = line.split_whitespace().collect();
        let Some(separator) = fields.iter().position(|field| *field == "-") else {
            continue;
        };
        if separator < 5 || fields.len() < separator + 4 {
            continue;
        }
        let mount_point = unescape_mountinfo(fields[4]);
        let filesystem = fields[separator + 1];
        let super_options = fields[separator + 3];

        if mount_point == "/system/data" && filesystem == "overlay" {
            return Some("overlay montado em /system/data".to_string());
        }

        for option in super_options.split(',') {
            for prefix in ["upperdir=", "workdir="] {
                let Some(value) = option.strip_prefix(prefix) else {
                    continue;
                };
                let directory = PathBuf::from(unescape_mountinfo(value));
                if is_inside_any_root(&directory, spaces_roots) {
                    return Some(format!(
                        "{prefix}{} está dentro da árvore de spaces",
                        directory.display()
                    ));
                }
            }
        }
    }
    None
}

fn detect_active_space() -> Option<String> {
    let configured = spaces_base_dir();
    let canonical = PathBuf::from("/system/spaces");
    let mut roots: Vec<&Path> = vec![canonical.as_path()];
    if configured != canonical {
        roots.push(configured.as_path());
    }

    if let Ok(mountinfo) = fs::read_to_string("/proc/self/mountinfo") {
        if let Some(reason) = mountinfo_active_space_reason(&mountinfo, &roots) {
            return Some(reason);
        }
    }

    match std::env::var("KOMA_SPACE") {
        Ok(name) if !name.trim().is_empty() => Some(format!("KOMA_SPACE={name}")),
        _ => None,
    }
}

fn space_subcommand_requires_guard(subcommand: &str) -> bool {
    GUARDED_SPACE_SUBCOMMANDS.contains(&subcommand)
}

fn ensure_not_inside_space(subcommand: &str) -> Result<(), String> {
    if let Some(reason) = detect_active_space() {
        return Err(format!(
            "koma space {subcommand} não pode ser executado dentro de um space ativo ({reason}); saia do space atual antes de tentar novamente"
        ));
    }
    Ok(())
}

fn create_space(name: &str) -> Result<PathBuf, String> {
    validate_space_name(name)?;
    let target = space_dir(name);
    if target.exists() {
        return Err(format!("space '{name}' já existe em {}", target.display()));
    }

    let upper = target.join("upper");
    let work = target.join("work");
    fs::create_dir_all(&upper).map_err(|e| format!("falha ao criar upperdir: {e}"))?;
    fs::create_dir_all(&work).map_err(|e| format!("falha ao criar workdir: {e}"))?;

    let meta = SpaceMetadata::new(name);
    let meta_json = serde_json::to_string_pretty(&meta)
        .map_err(|e| format!("falha ao serializar metadata: {e}"))?;
    fs::write(target.join("metadata.json"), meta_json)
        .map_err(|e| format!("falha ao gravar metadata.json: {e}"))?;

    Ok(target)
}

fn chrono_like_now() -> String {
    // Basic RFC3339-like timestamp without external heavy crate
    let now = unsafe { libc::time(std::ptr::null_mut()) };
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::gmtime_r(&now, &mut tm) };
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec
    )
}

fn remove_space(name: &str) -> Result<(), String> {
    validate_space_name(name)?;
    let target = space_dir(name);
    if !target.exists() {
        return Err(format!("space '{name}' não encontrado"));
    }
    fs::remove_dir_all(&target)
        .map_err(|e| format!("falha ao remover space em {}: {e}", target.display()))?;
    Ok(())
}

fn dir_size(path: &Path) -> u64 {
    let mut total = 0;
    if let Ok(entries) = fs::read_dir(path) {
        for entry in entries.flatten() {
            let meta = match entry.metadata() {
                Ok(m) => m,
                Err(_) => continue,
            };
            if meta.is_dir() {
                total += dir_size(&entry.path());
            } else {
                total += meta.len();
            }
        }
    }
    total
}

fn format_bytes(bytes: u64) -> String {
    if bytes < 1024 {
        format!("{bytes} B")
    } else if bytes < 1024 * 1024 {
        format!("{:.1} KB", bytes as f64 / 1024.0)
    } else if bytes < 1024 * 1024 * 1024 {
        format!("{:.1} MB", bytes as f64 / (1024.0 * 1024.0))
    } else {
        format!("{:.2} GB", bytes as f64 / (1024.0 * 1024.0 * 1024.0))
    }
}

fn list_spaces() -> Result<Vec<(String, String, u64)>, String> {
    let base = spaces_base_dir();
    if !base.exists() {
        return Ok(Vec::new());
    }
    let mut result = Vec::new();
    let entries = fs::read_dir(&base)
        .map_err(|e| format!("falha ao ler diretório de spaces {}: {e}", base.display()))?;

    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_dir() || !path.join("metadata.json").is_file() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        let meta_file = path.join("metadata.json");
        let created_at = if let Ok(content) = fs::read_to_string(&meta_file) {
            serde_json::from_str::<SpaceMetadata>(&content)
                .map(|m| m.created_at)
                .unwrap_or_else(|_| "-".to_string())
        } else {
            "-".to_string()
        };
        let size = dir_size(&path.join("upper"));
        result.push((name, created_at, size));
    }
    result.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(result)
}

fn add_layer_to_space(name: &str, layer_path: &str) -> Result<(), String> {
    validate_space_name(name)?;
    let path = Path::new(layer_path);
    if !path.exists() {
        return Err(format!("caminho local não existe: '{layer_path}'"));
    }
    let abs_path =
        fs::canonicalize(path).map_err(|e| format!("falha ao resolver caminho absoluto: {e}"))?;
    let layer_text = abs_path.to_string_lossy();
    if layer_text.contains(':') || layer_text.contains(',') {
        return Err("layer paths cannot contain ':' or ','".to_string());
    }
    let target = space_dir(name);
    if !target.exists() {
        return Err(format!("space '{name}' não existe"));
    }
    let meta_file = target.join("metadata.json");
    let mut meta = fs::read_to_string(&meta_file)
        .ok()
        .and_then(|content| serde_json::from_str::<SpaceMetadata>(&content).ok())
        .unwrap_or_else(|| SpaceMetadata::new(name));
    let layer_str = abs_path.to_string_lossy().to_string();
    if !meta.layers.contains(&layer_str) {
        meta.layers.push(layer_str);
    }
    let meta_json = serde_json::to_string_pretty(&meta)
        .map_err(|e| format!("falha ao serializar metadata: {e}"))?;
    fs::write(&meta_file, meta_json)
        .map_err(|e| format!("falha ao atualizar metadata.json: {e}"))?;
    Ok(())
}

const OVERLAY_SYSTEM_DIRS: [&str; 5] = [
    "linux/resources",
    "linux/config",
    "system/config",
    "system/data",
    "system/temp",
];

// Nested overlay mounts (for example system/data/koma) cannot keep their
// upper/work trees inside the upper/work tree of the parent overlay. OverlayFS
// walks the ancestors of every upperdir/workdir and warns (and with index=on
// refuses the mount) when an ancestor is already in use by another mount.
// Nested mounts therefore use this reserved sibling prefix.
const NESTED_OVERLAY_STORAGE_PREFIX: &str = ".nested";

// Subcommands that must not run while another space is active. The internal
// helper (--internal-space-child) is intentionally not part of this list.
const GUARDED_SPACE_SUBCOMMANDS: [&str; 6] = ["create", "shell", "run", "rm", "add", "list"];

const COMPATIBILITY_SYMLINKS: [(&str, &str); 10] = [
    ("usr", "/linux/resources"),
    ("boot", "/linux/boot"),
    ("etc", "/system/config"),
    ("bin", "/linux/resources/bin"),
    ("sbin", "/linux/resources/sbin"),
    ("lib", "/linux/resources/lib"),
    ("lib64", "/linux/resources/lib64"),
    ("var", "/system/data"),
    ("srv", "/system/data"),
    ("tmp", "/system/temp"),
];

fn validate_space_name(name: &str) -> Result<(), String> {
    if name.is_empty()
        || name == "."
        || name == ".."
        || !name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"._-".contains(&byte))
    {
        return Err(format!("nome de space inválido: '{name}'"));
    }
    Ok(())
}

fn ensure_real_directory(path: &Path) -> Result<(), String> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() && !metadata.file_type().is_symlink() => Ok(()),
        Ok(_) => Err(format!("expected a real directory at {}", path.display())),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            fs::create_dir_all(path)
                .map_err(|error| format!("cannot create directory {}: {error}", path.display()))?;
            let metadata = fs::symlink_metadata(path)
                .map_err(|error| format!("cannot inspect {}: {error}", path.display()))?;
            if metadata.is_dir() && !metadata.file_type().is_symlink() {
                Ok(())
            } else {
                Err(format!("expected a real directory at {}", path.display()))
            }
        }
        Err(error) => Err(format!("cannot inspect {}: {error}", path.display())),
    }
}

fn ensure_space_storage(space: &Path, area: &str, relative: &Path) -> Result<PathBuf, String> {
    let root = space.join(area);
    ensure_real_directory(&root)?;
    let mut path = root;
    for component in relative.components() {
        path.push(component.as_os_str());
        ensure_real_directory(&path)?;
    }
    Ok(path)
}

fn overlay_storage_relative(relative: &str) -> PathBuf {
    let relative_path = Path::new(relative);
    let nested = OVERLAY_SYSTEM_DIRS
        .iter()
        .any(|parent| relative_path != Path::new(parent) && relative_path.starts_with(parent));
    if nested {
        Path::new(NESTED_OVERLAY_STORAGE_PREFIX).join(relative_path)
    } else {
        relative_path.to_path_buf()
    }
}

fn overlay_options(lowerdirs: &[PathBuf], upper: &Path, work: &Path) -> String {
    format!(
        "lowerdir={},upperdir={},workdir={}",
        lowerdirs
            .iter()
            .map(|path| path.to_string_lossy())
            .collect::<Vec<_>>()
            .join(":"),
        upper.display(),
        work.display()
    )
}

fn mount_call(
    source: Option<&Path>,
    target: &Path,
    fstype: Option<&str>,
    flags: libc::c_ulong,
    data: Option<&str>,
) -> io::Result<()> {
    let source = source
        .map(|path| CString::new(path.as_os_str().as_bytes()))
        .transpose()
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let target = CString::new(target.as_os_str().as_bytes())
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let fstype = fstype
        .map(CString::new)
        .transpose()
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let data = data
        .map(CString::new)
        .transpose()
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))?;
    let result = unsafe {
        libc::mount(
            source
                .as_ref()
                .map_or(std::ptr::null(), |value| value.as_ptr()),
            target.as_ptr(),
            fstype
                .as_ref()
                .map_or(std::ptr::null(), |value| value.as_ptr()),
            flags,
            data.as_ref()
                .map_or(std::ptr::null(), |value| value.as_ptr().cast()),
        )
    };
    if result == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

fn mount_overlay(
    target: &Path,
    lowerdirs: &[PathBuf],
    upper: &Path,
    work: &Path,
) -> Result<(), String> {
    let options = overlay_options(lowerdirs, upper, work);
    mount_call(
        Some(Path::new("overlay")),
        target,
        Some("overlay"),
        0,
        Some(&options),
    )
    .map_err(|error| format!("OverlayFS mount failed at {}: {error}", target.display()))
}

fn resolve_effective_path() -> String {
    match std::env::var("PATH") {
        Ok(val) if !val.trim().is_empty() => val,
        _ => DEFAULT_PATH.to_string(),
    }
}

fn find_executable(name: &str, path_var: &str) -> Option<PathBuf> {
    if name.contains('/') {
        let p = PathBuf::from(name);
        if is_executable(&p) {
            return Some(p);
        }
        return None;
    }
    for dir in path_var.split(':') {
        if dir.is_empty() {
            continue;
        }
        let candidate = Path::new(dir).join(name);
        if is_executable(&candidate) {
            return Some(candidate);
        }
    }
    None
}

fn is_executable(path: &Path) -> bool {
    let Ok(metadata) = fs::metadata(path) else {
        return false;
    };
    if !metadata.is_file() {
        return false;
    }
    let Ok(path) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    unsafe { libc::faccessat(libc::AT_FDCWD, path.as_ptr(), libc::X_OK, libc::AT_EACCESS) == 0 }
}

fn resolve_shell(shell: Option<&str>, effective_path: &str) -> PathBuf {
    if let Some(shell) = shell.filter(|shell| !shell.trim().is_empty()) {
        if let Some(executable) = find_executable(shell, effective_path) {
            return executable;
        }
    }
    PathBuf::from("/bin/sh")
}

fn build_command_for_space(
    cmd: Option<&[&str]>,
    effective_path: &str,
    shell: Option<&str>,
) -> (String, Vec<String>) {
    if let Some(command_parts) = cmd {
        if command_parts.is_empty() {
            (
                resolve_shell(shell, effective_path)
                    .to_string_lossy()
                    .to_string(),
                vec![],
            )
        } else {
            let program = command_parts[0];
            let args: Vec<String> = command_parts[1..].iter().map(|s| s.to_string()).collect();

            if let Some(found) = find_executable(program, effective_path) {
                (found.to_string_lossy().to_string(), args)
            } else if Path::new("/bin/busybox").exists() {
                // If the applet isn't a direct standalone binary but busybox is available,
                // invoke busybox <program> <args...>
                let mut bb_args = vec![program.to_string()];
                bb_args.extend(args);
                ("/bin/busybox".to_string(), bb_args)
            } else {
                (program.to_string(), args)
            }
        }
    } else {
        (
            resolve_shell(shell, effective_path)
                .to_string_lossy()
                .to_string(),
            vec![],
        )
    }
}

fn shell_argv0(program: &Path) -> OsString {
    program
        .file_name()
        .map(OsStr::to_os_string)
        .unwrap_or_else(|| OsString::from("sh"))
}

fn format_ps1(username: &str, hostname: &str, space_name: &str, is_root: bool) -> String {
    let prompt_char = if is_root { "#" } else { "$" };
    format!("{username}@{hostname}[space:{space_name}]{prompt_char} ")
}

fn current_username() -> String {
    unsafe {
        let entry = libc::getpwuid(libc::geteuid());
        if entry.is_null() || (*entry).pw_name.is_null() {
            return "root".to_string();
        }
        let username = CStr::from_ptr((*entry).pw_name).to_string_lossy();
        if username.is_empty() {
            "root".to_string()
        } else {
            username.into_owned()
        }
    }
}

fn current_hostname() -> String {
    let mut hostname = [0u8; 256];
    if unsafe { libc::gethostname(hostname.as_mut_ptr().cast(), hostname.len()) } != 0 {
        return "koma".to_string();
    }
    let length = hostname
        .iter()
        .position(|byte| *byte == 0)
        .unwrap_or(hostname.len());
    if length == 0 {
        "koma".to_string()
    } else {
        String::from_utf8_lossy(&hostname[..length]).into_owned()
    }
}

fn space_prompt(name: &str) -> String {
    format_ps1(&current_username(), &current_hostname(), name, unsafe {
        libc::geteuid() == 0
    })
}

/// Quote a value for a POSIX shell single-quoted string.
fn shell_single_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', r"'\''"))
}

/// Reapply the Koma prompt before every bash prompt. Debian's
/// /etc/bash.bashrc and the user's ~/.bashrc both overwrite PS1 during startup,
/// so a plain PS1 environment variable would lose both the serial-console
/// prompt and the [space:<name>] marker. PROMPT_COMMAND is not touched by
/// those files and keeps interactive history/completion/aliases intact.
fn prompt_command(prompt: &str) -> String {
    format!("PS1={}", shell_single_quote(prompt))
}

fn space_child_environment(name: &str, interactive_shell: bool) -> Vec<(OsString, OsString)> {
    let mut environment = vec![(OsString::from("KOMA_SPACE"), OsString::from(name))];
    if interactive_shell {
        let prompt = space_prompt(name);
        environment.push((
            OsString::from("PROMPT_COMMAND"),
            OsString::from(prompt_command(&prompt)),
        ));
        environment.push((OsString::from("PS1"), OsString::from(prompt)));
    }
    environment
}

#[derive(Debug)]
struct OverlayPlan {
    relative: &'static str,
    lower: PathBuf,
}

fn build_overlay_plan(host_root: &Path, new_root: &Path) -> Result<Vec<OverlayPlan>, String> {
    let mut plans = Vec::new();
    for relative in OVERLAY_SYSTEM_DIRS {
        let source = host_root.join(relative);
        let destination = new_root.join(relative);
        match fs::symlink_metadata(&source) {
            Ok(metadata) if metadata.is_dir() && !metadata.file_type().is_symlink() => {
                fs::create_dir_all(&destination)
                    .map_err(|error| format!("cannot create /{relative} in space root: {error}"))?;
                plans.push(OverlayPlan {
                    relative,
                    lower: source,
                });
            }
            Ok(_) => {
                return Err(format!("/{relative} exists but is not a directory"));
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                return Err(format!("required system directory /{relative} is missing"));
            }
            Err(error) => return Err(format!("cannot inspect /{relative}: {error}")),
        }
    }
    fs::create_dir_all(new_root.join("linux/boot"))
        .map_err(|error| format!("cannot create /linux/boot in space root: {error}"))?;
    for (relative, target) in COMPATIBILITY_SYMLINKS {
        std::os::unix::fs::symlink(target, new_root.join(relative))
            .map_err(|error| format!("cannot create /{relative} compatibility symlink: {error}"))?;
    }
    Ok(plans)
}

fn load_space_layers(space: &Path) -> Result<Vec<String>, String> {
    let metadata_path = space.join("metadata.json");
    let contents = fs::read_to_string(&metadata_path)
        .map_err(|error| format!("cannot read {}: {error}", metadata_path.display()))?;
    let metadata: SpaceMetadata = serde_json::from_str(&contents)
        .map_err(|error| format!("invalid {}: {error}", metadata_path.display()))?;
    for layer in &metadata.layers {
        let path = Path::new(layer);
        let file_type = fs::symlink_metadata(path)
            .map_err(|error| format!("cannot inspect space layer {layer}: {error}"))?;
        if !file_type.is_dir() || file_type.file_type().is_symlink() {
            return Err(format!("space layer is not a directory: {layer}"));
        }
        if layer.contains(':') || layer.contains(',') {
            return Err(format!(
                "space layer path contains invalid OverlayFS syntax: {layer}"
            ));
        }
    }
    Ok(metadata.layers)
}

fn mount_space_root(space: &Path, new_root: &Path) -> Result<(), String> {
    let unshare_result = unsafe { libc::unshare(libc::CLONE_NEWNS) };
    if unshare_result != 0 {
        return Err(format!(
            "unshare(CLONE_NEWNS) failed: {}",
            io::Error::last_os_error()
        ));
    }
    mount_call(
        None,
        Path::new("/"),
        None,
        libc::MS_REC | libc::MS_PRIVATE,
        None,
    )
    .map_err(|error| format!("cannot make mount tree private: {error}"))?;
    mount_call(
        Some(Path::new("tmpfs")),
        new_root,
        Some("tmpfs"),
        0,
        Some("mode=0755"),
    )
    .map_err(|error| format!("cannot mount temporary space root: {error}"))?;

    let plans = build_overlay_plan(Path::new("/"), new_root)?;
    let layers = load_space_layers(space)?;
    let data_lower = if plans.iter().any(|plan| plan.relative == "system/data") {
        let lower = new_root.join(".lower-system-data");
        fs::create_dir(&lower)
            .map_err(|error| format!("cannot create sanitized /system/data lowerdir: {error}"))?;
        mount_call(
            Some(Path::new("/system/data")),
            &lower,
            None,
            libc::MS_BIND | libc::MS_REC,
            None,
        )
        .map_err(|error| format!("cannot bind /system/data for sanitization: {error}"))?;
        let hidden = lower.join("koma");
        let metadata = fs::symlink_metadata(&hidden)
            .map_err(|error| format!("cannot inspect /system/data/koma in lowerdir: {error}"))?;
        if !metadata.is_dir() || metadata.file_type().is_symlink() {
            return Err("/system/data/koma must be a real directory".to_string());
        }
        mount_call(
            Some(Path::new("tmpfs")),
            &hidden,
            Some("tmpfs"),
            libc::MS_NOSUID | libc::MS_NODEV,
            Some("mode=0755"),
        )
        .map_err(|error| format!("cannot hide host /system/data/koma in lowerdir: {error}"))?;
        Some((lower, hidden))
    } else {
        None
    };

    for plan in plans {
        let lower = if plan.relative == "system/data" {
            data_lower
                .as_ref()
                .map(|(lower, _)| lower.clone())
                .ok_or_else(|| "sanitized /system/data lowerdir is missing".to_string())?
        } else {
            plan.lower.clone()
        };
        let mut lowerdirs = if plan.relative == "linux/resources" {
            layers.iter().rev().map(PathBuf::from).collect::<Vec<_>>()
        } else {
            Vec::new()
        };
        lowerdirs.push(lower.clone());
        let relative = Path::new(plan.relative);
        let storage = overlay_storage_relative(plan.relative);
        let upper = ensure_space_storage(space, "upper", &storage)?;
        let work = ensure_space_storage(space, "work", &storage)?;
        let target = new_root.join(relative);
        mount_overlay(&target, &lowerdirs, &upper, &work)?;
        if plan.relative == "system/data" {
            let (lower, hidden) = data_lower
                .as_ref()
                .ok_or_else(|| "sanitized /system/data lowerdir is missing".to_string())?;
            for mountpoint in [hidden, lower] {
                let mountpoint = CString::new(mountpoint.as_os_str().as_bytes())
                    .map_err(|error| format!("invalid sanitized mountpoint: {error}"))?;
                if unsafe { libc::umount2(mountpoint.as_ptr(), libc::MNT_DETACH) } != 0 {
                    return Err(format!(
                        "cannot detach sanitized /system/data lower mount: {}",
                        io::Error::last_os_error()
                    ));
                }
            }
            fs::remove_dir(lower).map_err(|error| {
                format!("cannot remove sanitized /system/data lowerdir: {error}")
            })?;
        }
    }

    let system_data_koma = new_root.join("system/data/koma");
    fs::create_dir_all(&system_data_koma)
        .map_err(|error| format!("cannot create isolated /system/data/koma: {error}"))?;
    let isolated_lower = new_root.join(".lower-system-data-koma");
    fs::create_dir(&isolated_lower)
        .map_err(|error| format!("cannot create isolated lower directory: {error}"))?;
    let nested_storage = overlay_storage_relative("system/data/koma");
    let upper = ensure_space_storage(space, "upper", &nested_storage)?;
    let work = ensure_space_storage(space, "work", &nested_storage)?;
    mount_overlay(
        &system_data_koma,
        std::slice::from_ref(&isolated_lower),
        &upper,
        &work,
    )?;
    fs::remove_dir(&isolated_lower)
        .map_err(|error| format!("cannot hide isolated lower directory: {error}"))?;

    let proc_target = new_root.join("proc");
    fs::create_dir_all(&proc_target)
        .map_err(|error| format!("cannot create isolated /proc mount point: {error}"))?;

    for mountpoint in ["/sys", "/dev", "/run"] {
        let target = new_root.join(mountpoint.trim_start_matches('/'));
        fs::create_dir_all(&target)
            .map_err(|error| format!("cannot create bind mount point {mountpoint}: {error}"))?;
        mount_call(
            Some(Path::new(mountpoint)),
            &target,
            None,
            libc::MS_BIND | libc::MS_REC,
            None,
        )
        .map_err(|error| format!("cannot bind mount {mountpoint}: {error}"))?;
    }
    let boot_target = new_root.join("linux/boot");
    mount_call(
        Some(Path::new("/linux/boot")),
        &boot_target,
        None,
        libc::MS_BIND | libc::MS_REC,
        None,
    )
    .map_err(|error| format!("cannot bind mount /linux/boot: {error}"))?;
    mount_call(
        None,
        &boot_target,
        None,
        libc::MS_REMOUNT | libc::MS_BIND | libc::MS_RDONLY,
        None,
    )
    .map_err(|error| format!("cannot make /linux/boot read-only: {error}"))?;
    if Path::new("/home").is_dir() {
        let target = new_root.join("home");
        fs::create_dir_all(&target)
            .map_err(|error| format!("cannot create bind mount point /home: {error}"))?;
        mount_call(
            Some(Path::new("/home")),
            &target,
            None,
            libc::MS_BIND | libc::MS_REC,
            None,
        )
        .map_err(|error| format!("cannot bind mount /home: {error}"))?;
    }

    let tmp = new_root.join("system/temp");
    fs::create_dir_all(&tmp)
        .map_err(|error| format!("cannot create isolated /system/temp: {error}"))?;
    mount_call(
        Some(Path::new("tmpfs")),
        &tmp,
        Some("tmpfs"),
        libc::MS_NOSUID | libc::MS_NODEV,
        Some("mode=1777"),
    )
    .map_err(|error| format!("cannot mount isolated /system/temp: {error}"))?;
    Ok(())
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum SpaceRootTransition {
    Pivoted,
    NeedsChrootFallback,
}

fn enter_space_root(new_root: &Path) -> Result<SpaceRootTransition, String> {
    let old_root = new_root.join(".old_root");
    fs::create_dir(&old_root)
        .map_err(|error| format!("cannot create pivot_root target: {error}"))?;
    let new_root_c = CString::new(new_root.as_os_str().as_bytes())
        .map_err(|error| format!("invalid new root path: {error}"))?;
    let dot = b".\0";
    let old_root_relative = b".old_root\0";
    let new_root_path = b"/\0";
    let old_root_path = b"/.old_root\0";
    if unsafe { libc::chdir(new_root_c.as_ptr()) } != 0 {
        return Err(format!(
            "cannot enter space root: {}",
            io::Error::last_os_error()
        ));
    }
    if unsafe {
        libc::syscall(
            libc::SYS_pivot_root,
            dot.as_ptr().cast::<libc::c_char>(),
            old_root_relative.as_ptr().cast::<libc::c_char>(),
        )
    } != 0
    {
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::EINVAL) {
            return Err(format!("pivot_root failed: {error}"));
        }
        fs::remove_dir(&old_root)
            .map_err(|remove_error| format!("cannot remove unused pivot target: {remove_error}"))?;
        return Ok(SpaceRootTransition::NeedsChrootFallback);
    }
    if unsafe { libc::chdir(new_root_path.as_ptr().cast()) } != 0 {
        return Err(format!(
            "cannot enter new root: {}",
            io::Error::last_os_error()
        ));
    }
    if unsafe {
        libc::umount2(
            old_root_path.as_ptr().cast::<libc::c_char>(),
            libc::MNT_DETACH,
        )
    } != 0
    {
        return Err(format!(
            "cannot detach old root: {}",
            io::Error::last_os_error()
        ));
    }
    if unsafe { libc::rmdir(old_root_path.as_ptr().cast()) } != 0 {
        return Err(format!(
            "cannot remove old root mountpoint: {}",
            io::Error::last_os_error()
        ));
    }
    Ok(SpaceRootTransition::Pivoted)
}

fn create_space_staging_directory(new_root: &Path) -> Result<(), String> {
    let staging_parent = new_root
        .parent()
        .ok_or_else(|| "space root staging directory has no parent".to_string())?;
    fs::create_dir_all(staging_parent).map_err(|error| {
        format!(
            "cannot create space root staging parent {}: {error}",
            staging_parent.display()
        )
    })?;
    fs::create_dir(new_root)
        .map_err(|error| format!("cannot create space root staging directory: {error}"))
}

fn run_space_command(name: &str, cmd: Option<&[&str]>) -> Result<i32, String> {
    let effective_path = resolve_effective_path();
    std::env::set_var("PATH", &effective_path);

    let is_interactive_shell = cmd.is_none() || cmd == Some(&[]);
    let shell = std::env::var("SHELL").ok();
    let (program, args) = build_command_for_space(cmd, &effective_path, shell.as_deref());

    let mut child = Command::new(&program);
    child.env("PATH", &effective_path);
    child.envs(space_child_environment(name, is_interactive_shell));
    child.args(&args);

    if is_interactive_shell {
        child.arg0(shell_argv0(Path::new(&program)));
        if std::env::var_os("TERM").is_none() {
            child.env("TERM", "linux");
        }
    }
    let status = child
        .status()
        .map_err(|error| format!("failed to execute '{program}' in space: {error}"))?;
    Ok(status.code().unwrap_or(1))
}

fn wait_for_space_init(child: libc::pid_t) -> Result<i32, String> {
    let mut status = 0;
    loop {
        let result = unsafe { libc::waitpid(child, &mut status, 0) };
        if result == child {
            break;
        }
        if result < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(format!("cannot wait for space process: {error}"));
        }
    }
    if libc::WIFEXITED(status) {
        Ok(libc::WEXITSTATUS(status))
    } else if libc::WIFSIGNALED(status) {
        Ok(128 + libc::WTERMSIG(status))
    } else {
        Ok(1)
    }
}

fn proc_mount_target(new_root: &Path, transition: SpaceRootTransition) -> PathBuf {
    match transition {
        SpaceRootTransition::Pivoted => PathBuf::from("/proc"),
        SpaceRootTransition::NeedsChrootFallback => new_root.join("proc"),
    }
}

fn enter_space_pid_namespace(
    name: &str,
    new_root: &Path,
    transition: SpaceRootTransition,
    cmd: Option<&[&str]>,
) -> Result<i32, String> {
    if unsafe { libc::unshare(libc::CLONE_NEWPID) } != 0 {
        let context = if transition == SpaceRootTransition::NeedsChrootFallback {
            "pivot_root returned EINVAL and "
        } else {
            ""
        };
        return Err(format!(
            "{context}unshare(CLONE_NEWPID) failed: {}",
            io::Error::last_os_error()
        ));
    }
    let child = unsafe { libc::fork() };
    if child < 0 {
        let context = if transition == SpaceRootTransition::NeedsChrootFallback {
            "pivot_root returned EINVAL and "
        } else {
            ""
        };
        return Err(format!(
            "{context}cannot fork PID namespace init: {}",
            io::Error::last_os_error()
        ));
    }
    if child > 0 {
        return wait_for_space_init(child);
    }

    let child_result = (|| {
        let proc = proc_mount_target(new_root, transition);
        mount_call(
            Some(Path::new("proc")),
            &proc,
            Some("proc"),
            libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC,
            None,
        )
        .map_err(|error| format!("cannot mount isolated /proc: {error}"))?;
        if transition == SpaceRootTransition::NeedsChrootFallback {
            let root = CString::new(new_root.as_os_str().as_bytes())
                .map_err(|error| format!("invalid space root path: {error}"))?;
            if unsafe { libc::chroot(root.as_ptr()) } != 0 {
                return Err(format!(
                    "chroot to space root failed: {}",
                    io::Error::last_os_error()
                ));
            }
            let slash = b"/\0";
            if unsafe { libc::chdir(slash.as_ptr().cast()) } != 0 {
                return Err(format!(
                    "cannot enter chroot root: {}",
                    io::Error::last_os_error()
                ));
            }
        }
        run_space_command(name, cmd)
    })();

    let code = match child_result {
        Ok(code) => code,
        Err(error) => {
            eprintln!("Erro fatal ao entrar no space: {error}");
            1
        }
    };
    unsafe { libc::_exit(code.clamp(0, 255)) };
}

fn enter_space_child(name: &str, new_root: &Path, cmd: Option<&[&str]>) -> Result<i32, String> {
    let space = space_dir(name);
    mount_space_root(&space, new_root)?;
    let transition = enter_space_root(new_root)?;
    enter_space_pid_namespace(name, new_root, transition, cmd)
}

fn enter_space(name: &str, cmd: Option<&[&str]>) -> Result<i32, String> {
    validate_space_name(name)?;
    let target = space_dir(name);
    let metadata = fs::symlink_metadata(&target)
        .map_err(|error| format!("space '{name}' is unavailable: {error}"))?;
    if !metadata.is_dir() || metadata.file_type().is_symlink() {
        return Err(format!("space '{name}' is not a real directory"));
    }
    let executable = std::env::current_exe()
        .map_err(|error| format!("cannot resolve koma executable: {error}"))?;
    let stage_name = format!("koma-space-{}-{name}", std::process::id());
    let new_root = std::env::temp_dir().join(stage_name);
    create_space_staging_directory(&new_root)?;
    let mut helper = Command::new(executable);
    helper
        .arg("--internal-space-child")
        .arg(name)
        .arg(&new_root);
    if let Some(command) = cmd {
        helper.arg("run").args(command);
    } else {
        helper.arg("shell");
    }
    let result = helper
        .status()
        .map_err(|error| format!("cannot launch isolated space helper: {error}"));
    let cleanup = fs::remove_dir(&new_root)
        .map_err(|error| format!("cannot remove space staging directory: {error}"));
    match (result, cleanup) {
        (Ok(status), Ok(())) => Ok(status.code().unwrap_or(1)),
        (Err(error), Ok(())) => Err(error),
        (Ok(_), Err(error)) | (Err(_), Err(error)) => Err(error),
    }
}

fn run_internal_space_child(args: &[String]) -> i32 {
    if args.len() < 4 {
        eprintln!("invalid internal space invocation");
        return 2;
    }
    let name = &args[1];
    let new_root = Path::new(&args[2]);
    let result = match args[3].as_str() {
        "shell" if args.len() == 4 => enter_space_child(name, new_root, None),
        "run" if args.len() > 4 => {
            let command: Vec<&str> = args[4..].iter().map(String::as_str).collect();
            enter_space_child(name, new_root, Some(&command))
        }
        _ => {
            eprintln!("invalid internal space invocation mode");
            return 2;
        }
    };
    match result {
        Ok(code) => code,
        Err(error) => {
            eprintln!("Erro fatal ao entrar no space: {error}");
            1
        }
    }
}

fn print_usage() {
    eprintln!("Uso:");
    eprintln!("  koma space create <nome>");
    eprintln!("  koma space shell <nome> [--create]");
    eprintln!("  koma space add <caminho-local>");
    eprintln!("  koma space run <nome> <comando> [argumentos...]");
    eprintln!("  koma space list");
    eprintln!("  koma space rm <nome>");
}

fn main() {
    let effective_path = resolve_effective_path();
    std::env::set_var("PATH", effective_path);

    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(String::as_str) == Some("--internal-space-child") {
        std::process::exit(run_internal_space_child(&args));
    }
    if args.is_empty() || args[0] == "--help" || args[0] == "-h" || args[0] == "help" {
        print_usage();
        std::process::exit(0);
    }

    if args[0] != "space" {
        eprintln!("Comando desconhecido: '{}'", args[0]);
        print_usage();
        std::process::exit(2);
    }

    let subargs = &args[1..];
    if subargs.is_empty() {
        print_usage();
        std::process::exit(2);
    }

    if space_subcommand_requires_guard(&subargs[0]) {
        if let Err(error) = ensure_not_inside_space(&subargs[0]) {
            eprintln!("Erro: {error}");
            std::process::exit(1);
        }
    }

    match subargs[0].as_str() {
        "create" => {
            if subargs.len() < 2 {
                eprintln!("Uso: koma space create <nome>");
                std::process::exit(2);
            }
            let name = &subargs[1];
            match create_space(name) {
                Ok(path) => {
                    println!("Space '{name}' criado com sucesso em {}", path.display());
                }
                Err(e) => {
                    eprintln!("Erro: {e}");
                    std::process::exit(1);
                }
            }
        }
        "shell" => {
            if subargs.len() < 2 {
                eprintln!("Uso: koma space shell <nome> [--create]");
                std::process::exit(2);
            }
            let name = &subargs[1];
            let auto_create = subargs.get(2).map(|s| s.as_str()) == Some("--create");
            let target = space_dir(name);

            if !target.exists() {
                if auto_create {
                    if let Err(e) = create_space(name) {
                        eprintln!("Erro ao criar space: {e}");
                        std::process::exit(1);
                    }
                    println!("Space '{name}' criado automaticamente.");
                } else {
                    print!("Space '{name}' não existe. Deseja criá-lo agora? [S/n] ");
                    let _ = io::stdout().flush();
                    let mut line = String::new();
                    let _ = io::stdin().read_line(&mut line);
                    let ans = line.trim().to_lowercase();
                    if ans.is_empty() || ans == "s" || ans == "sim" || ans == "y" || ans == "yes" {
                        if let Err(e) = create_space(name) {
                            eprintln!("Erro ao criar space: {e}");
                            std::process::exit(1);
                        }
                        println!("Space '{name}' criado com sucesso.");
                    } else {
                        eprintln!("Operação cancelada.");
                        std::process::exit(1);
                    }
                }
            }

            match enter_space(name, None) {
                Ok(code) => std::process::exit(code),
                Err(e) => {
                    eprintln!("Erro fatal ao entrar no space: {e}");
                    std::process::exit(1);
                }
            }
        }
        "run" => {
            if subargs.len() < 3 {
                eprintln!("Uso: koma space run <nome> <comando> [argumentos...]");
                std::process::exit(2);
            }
            let name = &subargs[1];
            let cmd_parts: Vec<&str> = subargs[2..].iter().map(|s| s.as_str()).collect();
            let target = space_dir(name);
            if !target.exists() {
                eprintln!("Erro: space '{name}' não encontrado");
                std::process::exit(1);
            }
            match enter_space(name, Some(&cmd_parts)) {
                Ok(code) => std::process::exit(code),
                Err(e) => {
                    eprintln!("Erro fatal: {e}");
                    std::process::exit(1);
                }
            }
        }
        "add" => {
            if subargs.len() < 2 {
                eprintln!("Uso: koma space add <caminho-local> [nome-space]");
                std::process::exit(2);
            }
            let layer_path = &subargs[1];
            let space_name = if subargs.len() >= 3 {
                subargs[2].clone()
            } else if let Ok(active) = std::env::var("KOMA_SPACE") {
                active
            } else {
                eprintln!("Erro: nenhum space ativo ou especificado. Uso: koma space add <caminho-local> <nome-space>");
                std::process::exit(1);
            };

            match add_layer_to_space(&space_name, layer_path) {
                Ok(()) => {
                    println!(
                        "Camada '{layer_path}' adicionada com sucesso ao space '{space_name}'."
                    );
                }
                Err(e) => {
                    eprintln!("Erro: {e}");
                    std::process::exit(1);
                }
            }
        }
        "list" => match list_spaces() {
            Ok(spaces) => {
                if spaces.is_empty() {
                    println!("Nenhum space criado ainda. Crie um com: koma space create <nome>");
                } else {
                    println!("{:<20} {:<25} {:<10}", "SPACE", "CRIADO EM", "TAMANHO");
                    println!("{:-<20} {:-<25} {:-<10}", "", "", "");
                    for (name, created, size) in spaces {
                        println!("{:<20} {:<25} {:<10}", name, created, format_bytes(size));
                    }
                }
            }
            Err(e) => {
                eprintln!("Erro: {e}");
                std::process::exit(1);
            }
        },
        "rm" => {
            if subargs.len() < 2 {
                eprintln!("Uso: koma space rm <nome>");
                std::process::exit(2);
            }
            let name = &subargs[1];
            match remove_space(name) {
                Ok(()) => {
                    println!("Space '{name}' removido com sucesso.");
                }
                Err(e) => {
                    eprintln!("Erro: {e}");
                    std::process::exit(1);
                }
            }
        }
        other => {
            eprintln!("Subcomando desconhecido: '{other}'");
            print_usage();
            std::process::exit(2);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn test_temp_spaces_dir() -> PathBuf {
        let temp = std::env::temp_dir().join(format!("koma-spaces-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&temp);
        fs::create_dir_all(&temp).unwrap();
        temp
    }

    #[test]
    fn test_spaces_default_to_canonical_system_storage() {
        assert_eq!(
            spaces_base_dir_from_override(None),
            PathBuf::from("/system/spaces")
        );
        assert_eq!(
            spaces_base_dir_from_override(Some(OsString::from("/tmp/test-spaces"))),
            PathBuf::from("/tmp/test-spaces")
        );
    }

    #[test]
    fn test_space_lifecycle() {
        let temp_dir = test_temp_spaces_dir();
        std::env::set_var("KOMA_SPACES_DIR", &temp_dir);

        // 1. Create space
        let res = create_space("devbox");
        assert!(res.is_ok());
        let path = res.unwrap();
        assert!(path.join("upper").is_dir());
        assert!(path.join("work").is_dir());
        assert!(path.join("metadata.json").is_file());

        // 2. Reject duplicate creation
        assert!(create_space("devbox").is_err());

        // 3. List spaces
        let list = list_spaces().unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].0, "devbox");

        // 4. Add layer
        let layer_dir = temp_dir.join("extra-layer");
        fs::create_dir_all(&layer_dir).unwrap();
        let add_res = add_layer_to_space("devbox", layer_dir.to_str().unwrap());
        assert!(add_res.is_ok());

        // 5. Remove space
        let rm_res = remove_space("devbox");
        assert!(rm_res.is_ok());
        assert!(!path.exists());

        let list_after = list_spaces().unwrap();
        assert!(list_after.is_empty());

        let _ = fs::remove_dir_all(&temp_dir);
    }

    #[test]
    fn test_enter_nonexistent_space_fails() {
        let res = enter_space("does-not-exist", None);
        assert!(res.is_err());
    }

    #[test]
    fn test_build_overlay_options_precedence() {
        let upper = Path::new("/system/spaces/dev/upper");
        let work = Path::new("/system/spaces/dev/work");

        let with_layers = overlay_options(
            &[
                PathBuf::from("/home/layer2"),
                PathBuf::from("/home/layer1"),
                PathBuf::from("/linux/resources"),
            ],
            upper,
            work,
        );
        assert_eq!(
            with_layers,
            "lowerdir=/home/layer2:/home/layer1:/linux/resources,upperdir=/system/spaces/dev/upper,workdir=/system/spaces/dev/work"
        );
    }

    #[test]
    fn test_overlay_plan_uses_canonical_dirs_once_and_recreates_compatibility_links() {
        let base =
            std::env::temp_dir().join(format!("koma-overlay-plan-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let host = base.join("host");
        let root = base.join("root");
        for dir in OVERLAY_SYSTEM_DIRS {
            fs::create_dir_all(host.join(dir)).unwrap();
        }
        fs::create_dir_all(host.join("linux/boot")).unwrap();
        fs::create_dir_all(host.join("linux/resources/bin")).unwrap();
        fs::create_dir_all(host.join("linux/resources/lib")).unwrap();
        fs::create_dir_all(host.join("system/data/koma")).unwrap();
        fs::create_dir_all(host.join("system/data/lib")).unwrap();
        fs::create_dir_all(&root).unwrap();

        let plan = build_overlay_plan(&host, &root).unwrap();
        let names: Vec<_> = plan.iter().map(|entry| entry.relative).collect();
        assert_eq!(names, OVERLAY_SYSTEM_DIRS);

        for (alias, target) in COMPATIBILITY_SYMLINKS {
            assert_eq!(fs::read_link(root.join(alias)).unwrap(), Path::new(target));
        }
        assert_eq!(
            fs::read_link(root.join("etc")).unwrap(),
            Path::new("/system/config")
        );
        assert!(names.contains(&"system/config"));
        assert!(!root.join("opt").exists());
        assert!(!root.join("system/spaces").exists());
        assert_eq!(
            plan.iter()
                .filter(|entry| entry.relative == "linux/resources")
                .count(),
            1
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn test_overlay_storage_rejects_symlinked_upper_directories() {
        let base =
            std::env::temp_dir().join(format!("koma-overlay-storage-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let space = base.join("space");
        let outside = base.join("outside");
        fs::create_dir_all(space.join("upper")).unwrap();
        fs::create_dir_all(&outside).unwrap();
        std::os::unix::fs::symlink(&outside, space.join("upper/linux")).unwrap();

        assert!(ensure_space_storage(&space, "upper", Path::new("linux/resources")).is_err());
        assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn test_overlay_storage_creates_missing_upper_and_work_hierarchies() {
        let base =
            std::env::temp_dir().join(format!("koma-overlay-create-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        let upper = ensure_space_storage(&base, "upper", Path::new("linux/resources/lib")).unwrap();
        let work = ensure_space_storage(&base, "work", Path::new("linux/resources/lib")).unwrap();

        assert!(upper.is_dir());
        assert!(work.is_dir());
        assert!(base.join("upper/linux/resources").is_dir());
        assert!(base.join("work/linux/resources").is_dir());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn test_staging_root_creates_missing_parent_hierarchy() {
        let base =
            std::env::temp_dir().join(format!("koma-staging-create-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let staging = base.join("missing/parents/staging");

        create_space_staging_directory(&staging).unwrap();

        assert!(staging.is_dir());
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn test_proc_mount_target_matches_space_root_transition() {
        let new_root = Path::new("/tmp/koma-space-root");
        assert_eq!(
            proc_mount_target(new_root, SpaceRootTransition::Pivoted),
            PathBuf::from("/proc")
        );
        assert_eq!(
            proc_mount_target(new_root, SpaceRootTransition::NeedsChrootFallback),
            new_root.join("proc")
        );
    }

    #[test]
    fn test_mount_call_rejects_nul_byte_in_paths() {
        let result = mount_call(None, Path::new("/invalid\0path"), None, 0, None);
        assert!(result.is_err());
    }

    #[test]
    fn test_resolve_effective_path() {
        std::env::remove_var("PATH");
        assert_eq!(resolve_effective_path(), DEFAULT_PATH);

        std::env::set_var("PATH", "/custom/bin");
        assert_eq!(resolve_effective_path(), "/custom/bin");

        std::env::set_var("PATH", "   ");
        assert_eq!(resolve_effective_path(), DEFAULT_PATH);
    }

    #[test]
    fn test_build_command_for_space_resolves_path_or_busybox() {
        let temp_bin = std::env::temp_dir().join(format!("test-bin-{}", std::process::id()));
        let _ = fs::remove_dir_all(&temp_bin);
        fs::create_dir_all(&temp_bin).unwrap();
        let fake_touch = temp_bin.join("touch");
        fs::write(&fake_touch, "#!/bin/sh\n").unwrap();

        let path_str = format!("{}:/bin:/usr/bin", temp_bin.display());

        // 1. When binary exists in PATH, resolves directly
        fs::set_permissions(&fake_touch, fs::Permissions::from_mode(0o755)).unwrap();
        let (prog, args) = build_command_for_space(Some(&["touch", "/tmp/foo"]), &path_str, None);
        assert_eq!(prog, fake_touch.to_string_lossy().to_string());
        assert_eq!(args, vec!["/tmp/foo".to_string()]);

        // 2. When binary does not exist in empty PATH, returns fallback or busybox wrapper
        let (prog_missing, args_missing) =
            build_command_for_space(Some(&["customapplet", "arg1"]), "/nonexistent", None);
        if Path::new("/bin/busybox").exists() {
            assert_eq!(prog_missing, "/bin/busybox");
            assert_eq!(args_missing, vec!["customapplet", "arg1"]);
        } else {
            assert_eq!(prog_missing, "customapplet");
            assert_eq!(args_missing, vec!["arg1"]);
        }

        let _ = fs::remove_dir_all(&temp_bin);
    }

    #[test]
    fn test_shell_resolution_requires_an_executable_and_falls_back_to_bin_sh() {
        let base = std::env::temp_dir().join(format!(
            "koma-shell-resolution-{}-{}",
            std::process::id(),
            std::thread::current()
                .name()
                .unwrap_or("test")
                .replace("::", "-")
        ));
        let bin = base.join("bin");
        fs::create_dir_all(&bin).unwrap();
        let fish = bin.join("fish");
        fs::write(&fish, "#!/bin/sh\n").unwrap();
        fs::set_permissions(&fish, fs::Permissions::from_mode(0o755)).unwrap();

        assert_eq!(resolve_shell(Some("fish"), &bin.to_string_lossy()), fish);
        assert_eq!(
            resolve_shell(None, "/nonexistent"),
            PathBuf::from("/bin/sh")
        );

        fs::set_permissions(&fish, fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(
            resolve_shell(Some("fish"), &bin.to_string_lossy()),
            PathBuf::from("/bin/sh")
        );
        assert_eq!(
            resolve_shell(Some("/missing/shell"), &bin.to_string_lossy()),
            PathBuf::from("/bin/sh")
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn test_shell_argv0_preserves_invoked_basename_without_canonicalizing() {
        let base = std::env::temp_dir().join(format!(
            "koma-shell-argv0-{}-{}",
            std::process::id(),
            std::thread::current()
                .name()
                .unwrap_or("test")
                .replace("::", "-")
        ));
        fs::create_dir_all(&base).unwrap();
        let implementation = base.join("fish-real");
        let link = base.join("fish");
        fs::write(&implementation, "#!/bin/sh\n").unwrap();
        fs::set_permissions(&implementation, fs::Permissions::from_mode(0o755)).unwrap();
        std::os::unix::fs::symlink(&implementation, &link).unwrap();

        let resolved = resolve_shell(Some(link.to_str().unwrap()), "/nonexistent");
        assert_eq!(resolved, link);
        assert_eq!(shell_argv0(&resolved), OsString::from("fish"));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn test_child_environment_exports_space_for_run_and_shell() {
        for interactive_shell in [false, true] {
            let environment = space_child_environment("dev", interactive_shell);
            assert!(environment
                .iter()
                .any(|(key, value)| { key == "KOMA_SPACE" && value == "dev" }));
        }
        assert!(!space_child_environment("dev", false)
            .iter()
            .any(|(key, _)| key == "PS1"));
        let interactive = space_child_environment("dev", true);
        assert!(interactive
            .iter()
            .any(|(key, value)| key == "PS1" && value.to_string_lossy().contains("[space:dev]")));
        assert!(interactive.iter().any(|(key, value)| {
            key == "PROMPT_COMMAND" && value.to_string_lossy().starts_with("PS1=")
        }));
    }

    #[test]
    fn test_prompt_command_quotes_single_quotes() {
        assert_eq!(shell_single_quote("koma"), "'koma'");
        assert_eq!(shell_single_quote("a'b"), r"'a'\''b'");
        assert_eq!(prompt_command("a'b"), r"PS1='a'\''b'");
    }

    #[test]
    fn test_ps1_formats_user_hostname_space_and_privilege() {
        assert_eq!(
            format_ps1("root", "koma", "dev", true),
            "root@koma[space:dev]# "
        );
        assert_eq!(
            format_ps1("rafael", "workstation", "dev", false),
            "rafael@workstation[space:dev]$ "
        );
    }

    #[test]
    fn test_nested_overlay_storage_is_not_inside_parent_upper_or_work() {
        assert_eq!(
            overlay_storage_relative("system/data"),
            PathBuf::from("system/data")
        );
        assert_eq!(
            overlay_storage_relative("linux/resources"),
            PathBuf::from("linux/resources")
        );

        let nested = overlay_storage_relative("system/data/koma");
        assert_eq!(nested, PathBuf::from(".nested/system/data/koma"));
        assert!(!nested.starts_with("system/data"));

        for top_level in OVERLAY_SYSTEM_DIRS {
            assert_eq!(
                overlay_storage_relative(top_level),
                PathBuf::from(top_level)
            );
        }
    }

    #[test]
    fn test_mountinfo_detects_overlay_on_system_data() {
        let mountinfo = concat!(
            "589 1 0:50 / /system/data rw,relatime shared:240 - overlay overlay ",
            "rw,lowerdir=/system/data,upperdir=/system/spaces/dev/upper/system/data,",
            "workdir=/system/spaces/dev/work/system/data\n"
        );
        let roots = [Path::new("/system/spaces")];
        assert_eq!(
            mountinfo_active_space_reason(mountinfo, &roots).as_deref(),
            Some("overlay montado em /system/data")
        );
    }

    #[test]
    fn test_mountinfo_detects_upperdir_inside_spaces_tree() {
        let mountinfo = concat!(
            "590 1 0:51 / /somewhere rw,relatime - ext4 /dev/vda2 rw,",
            "upperdir=/system/spaces/dev/upper/system/data,workdir=/tmp/work\n"
        );
        let roots = [Path::new("/system/spaces")];
        let reason = mountinfo_active_space_reason(mountinfo, &roots).unwrap_or_default();
        assert!(reason.contains("upperdir=/system/spaces/dev/upper/system/data"));
    }

    #[test]
    fn test_mountinfo_ignores_similarly_named_directories() {
        let mountinfo = concat!(
            "591 1 0:52 / /somewhere rw,relatime - ext4 /dev/vda2 rw,",
            "upperdir=/system/spaces-other/dev/upper,workdir=/tmp/work\n"
        );
        let roots = [Path::new("/system/spaces")];
        assert!(mountinfo_active_space_reason(mountinfo, &roots).is_none());
    }

    #[test]
    fn test_mountinfo_unescapes_octal_sequences_before_matching() {
        let mountinfo = concat!(
            "592 1 0:53 / /somewhere rw,relatime - ext4 /dev/vda2 rw,",
            "upperdir=/system/spaces/my\\040space/upper,workdir=/tmp/work\n"
        );
        let roots = [Path::new("/system/spaces")];
        let reason = mountinfo_active_space_reason(mountinfo, &roots).unwrap_or_default();
        assert!(reason.contains("my space"));
    }

    #[test]
    fn test_nested_space_guard_covers_every_public_subcommand() {
        for subcommand in ["create", "shell", "run", "rm", "add", "list"] {
            assert!(space_subcommand_requires_guard(subcommand));
        }
        for subcommand in ["help", "--help", "status", ""] {
            assert!(!space_subcommand_requires_guard(subcommand));
        }
    }
}
