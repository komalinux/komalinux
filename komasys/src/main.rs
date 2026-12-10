use serde::{Deserialize, Serialize};
use std::io::{Read, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;

const SOCKET_PATH: &str = "/run/koma/komad.sock";

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "command", rename_all = "lowercase")]
pub enum Request {
    Status,
}

#[derive(Debug, Deserialize)]
pub struct Response {
    pub ok: bool,
    pub message: String,
    #[serde(default)]
    pub status: Option<StatusData>,
}

#[derive(Debug, Deserialize)]
pub struct StatusData {
    pub build_id: String,
    pub installed_builds: Vec<String>,
    pub modules: Vec<String>,
}

#[derive(Debug, PartialEq, Eq)]
enum Cli {
    Help,
    Usage,
    Status,
    Builds,
}

fn usage() -> ! {
    eprintln!("usage: komasys status | komasys builds");
    std::process::exit(2)
}

fn print_help() -> ! {
    println!("usage: komasys status | komasys builds");
    std::process::exit(0)
}

fn parse_cli(args: &[String]) -> Cli {
    if args.is_empty()
        || args
            .iter()
            .any(|argument| argument == "--help" || argument == "-h")
        || (args.len() == 1 && args[0] == "help")
    {
        return Cli::Help;
    }
    match args {
        [cmd] if cmd == "status" => Cli::Status,
        [cmd] if cmd == "builds" => Cli::Builds,
        _ => Cli::Usage,
    }
}

fn send_request(request: &Request) -> Response {
    let mut stream = None;
    let mut last_error = None;
    for _ in 0..30 {
        match UnixStream::connect(SOCKET_PATH) {
            Ok(connected) => {
                stream = Some(connected);
                break;
            }
            Err(error) => {
                last_error = Some(error);
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
        }
    }
    let mut stream = match stream {
        Some(stream) => stream,
        None => {
            eprintln!(
                "cannot connect to {SOCKET_PATH}: {}",
                last_error
                    .map(|e| e.to_string())
                    .unwrap_or_else(|| "unknown error".to_string())
            );
            std::process::exit(1);
        }
    };

    let mut payload = match serde_json::to_vec(request) {
        Ok(bytes) => bytes,
        Err(error) => {
            eprintln!("cannot encode request: {error}");
            std::process::exit(1);
        }
    };
    payload.push(b'\n');

    if let Err(error) = stream.write_all(&payload) {
        eprintln!("cannot send request: {error}");
        std::process::exit(1);
    }
    let _ = stream.shutdown(Shutdown::Write);

    let mut response_bytes = Vec::new();
    if let Err(error) = stream.read_to_end(&mut response_bytes) {
        eprintln!("cannot read response: {error}");
        std::process::exit(1);
    }

    match serde_json::from_slice::<Response>(&response_bytes) {
        Ok(response) => response,
        Err(error) => {
            eprintln!("cannot decode response: {error}");
            std::process::exit(1);
        }
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cli = parse_cli(&args);
    let list_builds = matches!(&cli, Cli::Builds);

    let request = match cli {
        Cli::Help => print_help(),
        Cli::Usage => usage(),
        Cli::Status | Cli::Builds => Request::Status,
    };

    let response = send_request(&request);
    if !response.ok {
        eprintln!("{}", response.message);
        std::process::exit(1);
    }

    if let Some(status) = response.status {
        if list_builds {
            for build in &status.installed_builds {
                println!("{build}");
            }
        } else {
            println!("build_id: {}", status.build_id);
            println!("installed_builds: {:?}", status.installed_builds);
            println!("modules: {:?}", status.modules);
        }
    } else {
        println!("{}", response.message);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn status_request_uses_the_protocol_shape() {
        let request = serde_json::to_value(Request::Status).unwrap();
        assert_eq!(request, serde_json::json!({"command": "status"}));
    }

    #[test]
    fn status_response_is_decoded() {
        let response: Response = serde_json::from_str(
            r#"{"ok":true,"message":"status","status":{"build_id":"6.18.64-koma.1","installed_builds":["6.18.64-koma.1"],"modules":["ext4"]}}"#,
        )
        .unwrap();
        assert!(response.ok);
        let status = response.status.expect("status payload");
        assert_eq!(status.build_id, "6.18.64-koma.1");
        assert_eq!(status.installed_builds, vec!["6.18.64-koma.1"]);
        assert_eq!(status.modules, vec!["ext4"]);
    }

    #[test]
    fn error_response_does_not_require_a_status_payload() {
        let response: Response =
            serde_json::from_str(r#"{"ok":false,"message":"unknown command"}"#).unwrap();
        assert!(!response.ok);
        assert!(response.status.is_none());
    }

    #[test]
    fn minimal_commands_are_parsed_and_removed_commands_are_rejected() {
        assert_eq!(parse_cli(&["status".to_string()]), Cli::Status);
        assert_eq!(parse_cli(&["builds".to_string()]), Cli::Builds);
        assert_eq!(parse_cli(&["probe".to_string()]), Cli::Usage);
        assert_eq!(parse_cli(&["unlock".to_string()]), Cli::Usage);
        assert_eq!(parse_cli(&["upgrade".to_string()]), Cli::Usage);
        assert_eq!(parse_cli(&["rollback".to_string()]), Cli::Usage);
        assert_eq!(
            parse_cli(&["rollback".to_string(), "--offline".to_string()]),
            Cli::Usage
        );
    }
}
