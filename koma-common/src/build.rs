use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone)]
pub struct StatePaths {
    builds: PathBuf,
}

impl Default for StatePaths {
    fn default() -> Self {
        Self {
            builds: PathBuf::from("/system/data/koma/builds"),
        }
    }
}

pub fn build_dir(paths: &StatePaths, build_id: &str) -> PathBuf {
    paths.builds.join(build_id)
}

pub fn validate_build_id_format(build_id: &str) -> Result<(), String> {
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

pub fn active_build_id() -> Result<String, String> {
    let release = fs::read_to_string("/proc/sys/kernel/osrelease")
        .map_err(|error| format!("cannot read /proc/sys/kernel/osrelease: {error}"))?;
    let release = release.trim().to_string();
    if release.is_empty() {
        return Err("active build id is empty".to_string());
    }
    validate_build_id_format(&release)?;
    Ok(release)
}

pub fn build_sort_key(build_id: &str) -> Option<(Vec<u64>, u64)> {
    let (kernel_version, counter) = build_id.rsplit_once("-koma.")?;
    let version = kernel_version
        .split('.')
        .map(str::parse::<u64>)
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    let counter = counter.parse::<u64>().ok()?;
    Some((version, counter))
}

pub fn sort_installed_builds(builds: &mut [String]) {
    builds.sort_by(
        |left, right| match (build_sort_key(left), build_sort_key(right)) {
            (Some(left_key), Some(right_key)) => {
                right_key.cmp(&left_key).then_with(|| right.cmp(left))
            }
            _ => right.cmp(left),
        },
    );
}

pub fn build_module_catalog_dir(build_path: &Path, build_id: &str) -> Option<PathBuf> {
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

pub fn is_installed_build_dir(path: &Path) -> bool {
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
        "initramfs.cpio.zst",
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

pub fn discover_installed_builds(paths: &StatePaths) -> Result<Vec<String>, String> {
    let entries = match fs::read_dir(&paths.builds) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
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

pub fn read_loaded_modules() -> Vec<String> {
    if let Ok(content) = fs::read_to_string("/proc/modules") {
        content
            .lines()
            .filter_map(|line| line.split_whitespace().next().map(str::to_string))
            .collect()
    } else {
        Vec::new()
    }
}
