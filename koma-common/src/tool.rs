use crate::resolve_effective_path;
use std::fs;

pub fn run_tool(path: &str, args: &[&str]) -> Result<String, String> {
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

pub fn cmdline_selftest() -> Option<String> {
    let cmdline = fs::read_to_string("/proc/cmdline").unwrap_or_default();
    parse_cmdline_selftest(&cmdline)
}

pub fn parse_cmdline_selftest(cmdline: &str) -> Option<String> {
    cmdline
        .split_whitespace()
        .find_map(|argument| argument.strip_prefix("koma.selftest="))
        .map(str::to_string)
}
