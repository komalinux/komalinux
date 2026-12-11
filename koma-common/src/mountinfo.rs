use std::fs;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MountEntry {
    pub root: String,
    pub mount_point: String,
    pub options: String,
    pub fs_type: String,
    pub source: String,
    pub super_options: String,
}

pub fn parse_mountinfo_line(line: &str) -> Option<MountEntry> {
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

pub fn parse_mountinfo(contents: &str) -> Vec<MountEntry> {
    contents.lines().filter_map(parse_mountinfo_line).collect()
}

pub fn resolve_mount_from(entries: &[MountEntry], path: &str) -> Option<MountEntry> {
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

pub fn find_exact_mount_from(entries: &[MountEntry], path: &str) -> Option<MountEntry> {
    entries
        .iter()
        .rfind(|entry| entry.mount_point == path)
        .cloned()
}

pub fn read_mount_entries() -> std::io::Result<Vec<MountEntry>> {
    fs::read_to_string("/proc/self/mountinfo").map(|contents| parse_mountinfo(&contents))
}

pub fn resolve_mount(path: &str) -> Option<MountEntry> {
    read_mount_entries()
        .ok()
        .and_then(|entries| resolve_mount_from(&entries, path))
}
