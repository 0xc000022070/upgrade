use nix::errno::Errno;
use nix::sys::signal::{SigSet, Signal};
use nix::sys::socket::{recv, MsgFlags};
use nix::sys::stat::Mode;
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::OpenOptions;
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use crate::util::{say, warn};

const SOURCE: &str = "upgrade_voice";

const FRAME: usize = 640;
const TICK: Duration = Duration::from_millis(20);
const SCAN: Duration = Duration::from_millis(100);
const BACKLOG: usize = 16_000 * 2 * 10;
const TAIL: Duration = Duration::from_millis(300);

/// Past this much backlog the relay skips quiet frames: the sound server plays the pipe in
/// real time, so audio queued while Claude Code was starting would otherwise lag every word.
const BEHIND: usize = FRAME * 10;
const QUIET: i16 = 800;

/// How long a stream moved back stays open, so the server records the move: long enough
/// for that, short enough that the host's microphone adds no word.
const SETTLE: Duration = Duration::from_millis(150);

const NO_SERVER: i32 = 3;

enum Input {
    Pcm(Vec<u8>),
    End,
}

#[derive(Debug, PartialEq)]
struct Capture {
    id: u32,
    source: u32,
    client: Option<u32>,
    pid: Option<u32>,
}

pub fn mic() -> i32 {
    if pactl(&["info"]).is_none() {
        warn("no PulseAudio or PipeWire server answers pactl");
        return NO_SERVER;
    }
    unload_stale();
    let fifo = std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(std::env::temp_dir)
        .join(format!("upgrade-mic-{}", std::process::id()));
    let _ = std::fs::remove_file(&fifo);
    if let Err(err) = nix::unistd::mkfifo(&fifo, Mode::S_IRUSR | Mode::S_IWUSR) {
        warn(format!("the pipe could not be made: {err}"));
        return 1;
    }
    let loaded = pactl(&[
        "load-module",
        "module-pipe-source",
        &format!("source_name={SOURCE}"),
        &format!("file={}", fifo.display()),
        "format=s16le",
        "rate=16000",
        "channels=1",
    ]);
    let Some(module) = loaded.map(|out| out.trim().to_owned()) else {
        let _ = std::fs::remove_file(&fifo);
        warn("the sound server refused a pipe source");
        return NO_SERVER;
    };
    let code = match OpenOptions::new().write(true).open(&fifo) {
        Ok(pipe) => relay(pipe),
        Err(err) => {
            warn(format!("the pipe could not be opened: {err}"));
            1
        }
    };
    let _ = pactl(&["unload-module", &module]);
    let _ = std::fs::remove_file(&fifo);
    code
}

fn relay(mut pipe: std::fs::File) -> i32 {
    let input = spawn_input();
    say("ready");

    let ours = source_index();
    let mut moved = HashSet::new();
    let mut kennels = Kennels::default();
    let mut backlog = VecDeque::new();
    let mut ended = false;
    let mut heard = false;
    let mut next_scan = Instant::now();
    let mut next_tick = Instant::now();
    loop {
        drain(&input, &mut backlog, &mut ended);
        if Instant::now() >= next_scan {
            next_scan += SCAN;
            scan(ours, &mut moved);
            kennels.scan();
        }
        kennels.poll();
        let listening = !moved.is_empty() || kennels.listening();
        if listening && !heard {
            heard = true;
            say("heard");
        }
        let frame = listening.then(|| pace(&mut backlog, ended)).flatten();
        if !feed(frame, !moved.is_empty(), &mut pipe, &mut kennels) {
            break;
        }
        if ended && (backlog.is_empty() || !listening) {
            break;
        }
        next_tick += TICK;
        std::thread::sleep(next_tick.saturating_duration_since(Instant::now()));
    }
    if !moved.is_empty() || kennels.listening() {
        std::thread::sleep(TAIL);
    }
    restore(&moved);
    say("done");
    0
}

fn feed(
    frame: Option<Vec<u8>>,
    host: bool,
    pipe: &mut std::fs::File,
    kennels: &mut Kennels,
) -> bool {
    let Some(frame) = frame else {
        return true;
    };
    if host && pipe.write_all(&frame).is_err() {
        return false;
    }
    kennels.feed(&frame);
    true
}

fn spawn_input() -> mpsc::Receiver<Input> {
    let (sender, input) = mpsc::channel();
    let mut stopping = SigSet::empty();
    for signal in [Signal::SIGTERM, Signal::SIGINT, Signal::SIGHUP] {
        stopping.add(signal);
    }
    let _ = stopping.thread_block();
    let stopped = sender.clone();
    std::thread::spawn(move || {
        if stopping.wait().is_ok() {
            let _ = stopped.send(Input::End);
        }
    });
    std::thread::spawn(move || {
        let mut stdin = std::io::stdin().lock();
        let mut chunk = [0u8; 4096];
        while let Ok(read @ 1..) = stdin.read(&mut chunk) {
            if sender.send(Input::Pcm(chunk[..read].to_vec())).is_err() {
                return;
            }
        }
        let _ = sender.send(Input::End);
    });
    input
}

fn drain(input: &mpsc::Receiver<Input>, backlog: &mut VecDeque<u8>, ended: &mut bool) {
    while let Ok(message) = input.try_recv() {
        match message {
            Input::Pcm(bytes) => backlog.extend(bytes),
            Input::End => *ended = true,
        }
    }
    let excess = backlog.len().saturating_sub(BACKLOG);
    backlog.drain(..excess);
}

fn pace(backlog: &mut VecDeque<u8>, ended: bool) -> Option<Vec<u8>> {
    let take = if ended {
        backlog.len().min(FRAME)
    } else {
        FRAME
    };
    if take == 0 || backlog.len() < take {
        return None;
    }
    skip_quiet(backlog);
    let take = take.min(backlog.len());
    (take > 0).then(|| backlog.drain(..take).collect())
}

fn skip_quiet(backlog: &mut VecDeque<u8>) {
    while backlog.len() > BEHIND && quiet(backlog.range(..FRAME)) {
        backlog.drain(..FRAME);
    }
}

fn quiet<'a>(frame: impl Iterator<Item = &'a u8>) -> bool {
    let bytes: Vec<u8> = frame.copied().collect();
    bytes
        .as_chunks::<2>()
        .0
        .iter()
        .all(|pair| i16::from_le_bytes(*pair).saturating_abs() < QUIET)
}

fn scan(ours: Option<u32>, moved: &mut HashSet<u32>) {
    let found = captures();
    let clients = client_blocks(&found);
    for capture in found {
        let pid = capture.pid.or_else(|| {
            let client = capture.client?;
            clients.iter().find(|block| block.id == client)?.pid
        });
        if !pid.is_some_and(|pid| under_claude(pid, &proc_lookup)) {
            continue;
        }
        if Some(capture.source) == ours
            || pactl(&["move-source-output", &capture.id.to_string(), SOURCE]).is_some()
        {
            moved.insert(capture.id);
        }
    }
}

/// A kennel box records from $XDG_RUNTIME_DIR/kennel/<box>.mic: kennel sends b'1' while the
/// box records, b'0' when it stops, and plays the 16 kHz mono s16le it gets meanwhile.
struct Kennel {
    stream: UnixStream,
    listening: bool,
}

impl Kennel {
    fn poll(&mut self) -> bool {
        let mut state = [0u8; 16];
        loop {
            match recv(self.stream.as_raw_fd(), &mut state, MsgFlags::MSG_DONTWAIT) {
                Ok(0) => return false,
                Ok(read) => self.listening = state[..read].last() == Some(&b'1'),
                Err(Errno::EAGAIN) => return true,
                Err(Errno::EINTR) => continue,
                Err(_) => return false,
            }
        }
    }
}

#[derive(Default)]
struct Kennels(HashMap<PathBuf, Kennel>);

impl Kennels {
    fn scan(&mut self) {
        let Some(dir) = std::env::var_os("XDG_RUNTIME_DIR") else {
            return;
        };
        let Ok(entries) = std::fs::read_dir(PathBuf::from(dir).join("kennel")) else {
            return;
        };
        for path in entries.flatten().map(|entry| entry.path()) {
            if path.extension().is_none_or(|ext| ext != "mic") || self.0.contains_key(&path) {
                continue;
            }
            if let Ok(stream) = UnixStream::connect(&path) {
                let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
                self.0.insert(
                    path,
                    Kennel {
                        stream,
                        listening: false,
                    },
                );
            }
        }
    }

    fn poll(&mut self) {
        self.0.retain(|_, kennel| kennel.poll());
    }

    fn listening(&self) -> bool {
        self.0.values().any(|kennel| kennel.listening)
    }

    fn feed(&mut self, frame: &[u8]) {
        self.0
            .retain(|_, kennel| !kennel.listening || kennel.stream.write_all(frame).is_ok());
    }
}

fn client_blocks(found: &[Capture]) -> Vec<Capture> {
    found
        .iter()
        .any(|capture| capture.pid.is_none())
        .then(|| pactl(&["list", "clients"]))
        .flatten()
        .map(|listing| parse_blocks(&listing, "Client #"))
        .unwrap_or_default()
}

fn restore(moved: &HashSet<u32>) {
    let Some(default) = default_source() else {
        return;
    };
    let live: HashSet<u32> = captures().into_iter().map(|capture| capture.id).collect();
    let mut back = false;
    for id in moved.intersection(&live) {
        back |= pactl(&["move-source-output", &id.to_string(), &default]).is_some();
    }
    if back {
        std::thread::sleep(SETTLE);
    }
}

fn pactl(args: &[&str]) -> Option<String> {
    let out = Command::new("pactl")
        .args(args)
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

fn unload_stale() {
    let Some(modules) = pactl(&["list", "short", "modules"]) else {
        return;
    };
    for line in modules.lines() {
        let mut fields = line.split('\t');
        let (Some(id), Some("module-pipe-source"), Some(args)) =
            (fields.next(), fields.next(), fields.next())
        else {
            continue;
        };
        if args.contains(&format!("source_name={SOURCE}")) {
            let _ = pactl(&["unload-module", id]);
        }
    }
}

fn source_index() -> Option<u32> {
    pactl(&["list", "short", "sources"])?
        .lines()
        .find_map(|line| {
            let mut fields = line.split('\t');
            let id = fields.next()?;
            (fields.next()? == SOURCE)
                .then(|| id.parse().ok())
                .flatten()
        })
}

fn default_source() -> Option<String> {
    pactl(&["info"])?
        .lines()
        .find_map(|line| line.strip_prefix("Default Source: "))
        .map(str::to_owned)
}

fn captures() -> Vec<Capture> {
    pactl(&["list", "source-outputs"])
        .map(|listing| parse_blocks(&listing, "Source Output #"))
        .unwrap_or_default()
}

fn parse_blocks(listing: &str, header: &str) -> Vec<Capture> {
    let mut found = Vec::new();
    for block in listing.split(header).skip(1) {
        let mut lines = block.lines();
        let Some(id) = lines.next().and_then(|id| id.trim().parse().ok()) else {
            continue;
        };
        let mut capture = Capture {
            id,
            source: 0,
            client: None,
            pid: None,
        };
        for line in lines {
            let line = line.trim();
            if let Some(index) = line.strip_prefix("Source: ") {
                capture.source = index.trim().parse().unwrap_or(0);
            } else if let Some(index) = line.strip_prefix("Client: ") {
                capture.client = index.trim().parse().ok();
            } else if let Some(value) = line.strip_prefix("application.process.id = ") {
                capture.pid = value.trim_matches('"').parse().ok();
            }
        }
        found.push(capture);
    }
    found
}

struct Process {
    parent: u32,
    names: Vec<String>,
}

fn proc_lookup(pid: u32) -> Option<Process> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let parent = stat
        .rsplit_once(')')?
        .1
        .split_whitespace()
        .nth(1)?
        .parse()
        .ok()?;
    let comm = std::fs::read_to_string(format!("/proc/{pid}/comm")).unwrap_or_default();
    let cmdline = std::fs::read(format!("/proc/{pid}/cmdline")).unwrap_or_default();
    let mut names = vec![comm.trim().to_owned()];
    names.extend(
        cmdline
            .split(|byte| *byte == 0)
            .take(2)
            .map(|arg| String::from_utf8_lossy(arg).into_owned()),
    );
    Some(Process { parent, names })
}

fn under_claude(pid: u32, lookup: &impl Fn(u32) -> Option<Process>) -> bool {
    let mut current = pid;
    for _ in 0..32 {
        let Some(process) = lookup(current) else {
            return false;
        };
        let claude = process.names.iter().any(|name| {
            name.rsplit('/')
                .next()
                .is_some_and(|base| base.contains("claude"))
                || name.contains("/claude-code/")
        });
        if claude {
            return true;
        }
        if process.parent <= 1 {
            return false;
        }
        current = process.parent;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    const LISTING: &str = "Source Output #3598
\tDriver: PipeWire
\tOwner Module: n/a
\tClient: 3597
\tSource: 54
\tSample Specification: s16le 1ch 16000Hz
\tProperties:
\t\tapplication.name = \"PipeWire ALSA [.aplay-wrapped]\"
\t\tapplication.process.id = \"4242\"

Source Output #3601
\tDriver: PipeWire
\tOwner Module: n/a
\tClient: 3600
\tSource: 3571
\tProperties:
\t\tmedia.name = \"no process\"
";

    const CLIENTS: &str = "Client #3600
\tDriver: PipeWire
\tProperties:
\t\tapplication.process.binary = \".aplay-wrapped\"
\t\tapplication.process.id = \"3404156\"
";

    #[test]
    fn a_listing_names_each_stream_its_source_client_and_process() {
        assert_eq!(
            parse_blocks(LISTING, "Source Output #"),
            vec![
                Capture {
                    id: 3598,
                    source: 54,
                    client: Some(3597),
                    pid: Some(4242)
                },
                Capture {
                    id: 3601,
                    source: 3571,
                    client: Some(3600),
                    pid: None
                },
            ]
        );
        assert_eq!(
            parse_blocks(CLIENTS, "Client #"),
            vec![Capture {
                id: 3600,
                source: 0,
                client: None,
                pid: Some(3404156)
            }]
        );
    }

    fn tree(pid: u32) -> Option<Process> {
        let (parent, names): (u32, &[&str]) = match pid {
            10 => (9, &["arecord", "arecord", "-f"]),
            9 => (
                8,
                &[
                    ".claude-wrappe",
                    "/nix/store/x-claude-code/bin/.claude-wrapped",
                ],
            ),
            8 => (1, &["zsh", "-zsh"]),
            20 => (19, &["arecord"]),
            19 => (
                8,
                &[
                    "node",
                    "/usr/bin/node",
                    "/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js",
                ],
            ),
            30 => (8, &["arecord"]),
            _ => return None,
        };
        Some(Process {
            parent,
            names: names.iter().map(|name| (*name).to_owned()).collect(),
        })
    }

    #[test]
    fn a_relay_behind_skips_quiet_frames_and_keeps_speech() {
        let loud: Vec<u8> = std::iter::repeat_n(4000i16.to_le_bytes(), FRAME / 2)
            .flatten()
            .collect();
        let mut backlog: VecDeque<u8> = std::iter::repeat_n(0u8, BEHIND * 2).collect();
        backlog.extend(&loud);
        skip_quiet(&mut backlog);
        assert_eq!(backlog.len(), BEHIND);
        let mut short: VecDeque<u8> = std::iter::repeat_n(0u8, FRAME * 3).collect();
        skip_quiet(&mut short);
        assert_eq!(short.len(), FRAME * 3);
        let mut speech: VecDeque<u8> = loud.iter().copied().cycle().take(BEHIND * 2).collect();
        skip_quiet(&mut speech);
        assert_eq!(speech.len(), BEHIND * 2);
    }

    #[test]
    fn a_kennel_gets_frames_only_while_its_box_records() {
        let (stream, mut server) = UnixStream::pair().expect("socket pair");
        let mut kennels = Kennels::default();
        kennels.0.insert(
            PathBuf::from("box.mic"),
            Kennel {
                stream,
                listening: false,
            },
        );
        server.write_all(b"0").expect("state");
        kennels.poll();
        kennels.feed(&[1; FRAME]);
        assert!(!kennels.listening());
        server.write_all(b"01").expect("state");
        kennels.poll();
        assert!(kennels.listening());
        kennels.feed(&[7; FRAME]);
        let mut heard = [0u8; FRAME];
        server.read_exact(&mut heard).expect("frame");
        assert_eq!(heard, [7; FRAME]);
        drop(server);
        kennels.poll();
        assert!(kennels.0.is_empty());
    }

    #[test]
    fn a_recorder_under_claude_is_claudes_and_any_other_is_not() {
        assert!(under_claude(10, &tree));
        assert!(under_claude(20, &tree));
        assert!(!under_claude(30, &tree));
        assert!(!under_claude(99, &tree));
    }
}
