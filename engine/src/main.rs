#![deny(unsafe_code)]
#![deny(clippy::print_stdout, clippy::print_stderr)]

#[cfg(any(target_os = "linux", target_os = "android"))]
mod changes;
mod mic;
mod owner;
mod paths;
mod policy;
mod protocol;
mod services;
#[allow(unsafe_code)]
mod shell;
mod util;

use protocol::{EngineError, EngineResult, Request, Response};
use std::io::{Read, Write};
use std::path::Path;

const MAX_REQUEST_BYTES: u64 = 1024 * 1024;

const USAGE: &str = "\
upgraded — the host side of a Upgrade plugin.

It is exec'd per call: it reads one JSON request on stdin, writes one JSON
response on stdout, and exits. Two things stay: a shell/1 server listens on UDP
for its own tab until the shell ends or is stopped, and once daemon/1 start
asks for it, one QUIC daemon per user answers the same requests and carries
the tabs' packets on a single port until it is stopped.

    echo '{\"service\":\"lifecycle\",\"op\":\"probe\"}' | upgraded

  hook <agent>  report an agent's hook event (claude, codex, opencode); the
                agent runs this, not a person
  statusline [command]
                Claude Code's status line: keep its plan windows, then run
                the command, the status line the user had before, with
                sh -c; give it as one quoted argument
  mic         stand the phone's microphone in for this host's while a dictation
                runs: 16 kHz mono PCM on stdin, ready, heard and done on
                stdout; only Claude Code's recordings are moved onto it
  changes <seconds> <directory> <command>
                print what the command prints, then a line holding only a
                dot, now and whenever a change in the directory alters it;
                a ~ after that many seconds of nothing. It ends with stdin.
                Linux only
  --version   print the engine and protocol version as JSON
  --help      print this

Configuration is read from /etc/upgraded/config.json and the per-user file
beside it. Their denyCapabilities and denyExec lists are unioned, never replaced.
shellPorts {from, to} bounds the UDP ports shell/1 listens on; every file's
range is intersected, and the default is 60001-60999.
";

fn read_request() -> EngineResult<Request> {
    let mut raw = String::new();
    std::io::stdin()
        .lock()
        .take(MAX_REQUEST_BYTES)
        .read_to_string(&mut raw)
        .map_err(|err| EngineError::bad_request(format!("the request could not be read: {err}")))?;
    if raw.trim().is_empty() {
        return Err(EngineError::bad_request("no request was given on stdin"));
    }
    Ok(serde_json::from_str(&raw)?)
}

fn answer() -> EngineResult<serde_json::Value> {
    let request = read_request()?;
    let policy = policy::Policy::load()?;
    services::dispatch(&request, &policy)
}

type Internal = (&'static str, &'static str, fn(&str) -> i32);

const INTERNAL: [Internal; 4] = [
    ("__supervise", "a job directory", |dir| {
        services::run::supervise(Path::new(dir))
    }),
    ("__shell", "a tab directory", |dir| {
        shell::serve(Path::new(dir))
    }),
    ("__daemon", "its directory", |dir| {
        shell::daemon::serve(Path::new(dir))
    }),
    ("__tick", "a scope", services::schedule::tick),
];

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();

    let first = args.first().map(String::as_str);
    if let Some((mode, wants, run)) = INTERNAL.iter().find(|(mode, ..)| first == Some(mode)) {
        let Some(arg) = args.get(1) else {
            util::warn(format!("{mode} wants {wants}"));
            std::process::exit(2);
        };
        std::process::exit(run(arg));
    }

    match args.first().map(String::as_str) {
        Some("hook") => {
            let Some(agent) = args.get(1) else {
                util::warn("hook wants an agent kind");
                std::process::exit(0);
            };
            std::process::exit(services::agents::hook(agent));
        }
        Some("statusline") => {
            let command = args[1..].join(" ");
            let command = Some(command.as_str()).filter(|command| !command.trim().is_empty());
            std::process::exit(services::agents::statusline(command));
        }
        Some("mic") => std::process::exit(mic::mic()),
        #[cfg(any(target_os = "linux", target_os = "android"))]
        Some("changes") => std::process::exit(changes::changes(&args[1..])),
        Some("--help" | "-h") => {
            let _ = std::io::stdout().write_all(USAGE.as_bytes());
            return;
        }
        Some("--version" | "-V") => {
            util::say(services::lifecycle::version());
            return;
        }
        Some(other) => {
            util::warn(format!(
                "upgraded: unknown argument {other}; the request goes on stdin"
            ));
            std::process::exit(2);
        }
        None => {}
    }

    let response = Response::from_result(answer());
    let mut stdout = std::io::stdout().lock();
    // The response carries the verdict. The exit status is about whether one was
    // produced at all, so a caller never has two answers that can disagree.
    match serde_json::to_writer(&mut stdout, &response).and_then(|()| {
        stdout.write_all(b"\n").map_err(serde_json::Error::io)?;
        stdout.flush().map_err(serde_json::Error::io)
    }) {
        Ok(()) => {}
        Err(err) => {
            util::warn(format!(
                "upgraded: the response could not be written: {err}"
            ));
            std::process::exit(2);
        }
    }
}
