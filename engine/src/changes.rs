use nix::errno::Errno;
use nix::poll::{poll, PollFd, PollFlags, PollTimeout};
use nix::sys::inotify::{AddWatchFlags, InitFlags, Inotify};
use std::io::{Read, Write};
use std::os::fd::AsFd;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use crate::util::warn;

const SETTLE: Duration = Duration::from_millis(100);

pub fn changes(args: &[String]) -> i32 {
    let [beat, dir, command] = args else {
        warn("changes wants seconds, a directory and a command");
        return 2;
    };
    let Ok(beat) = beat.parse().map(Duration::from_secs) else {
        warn(format!("{beat} is not a number of seconds"));
        return 2;
    };
    match watch(beat, Path::new(dir), command) {
        Ok(()) => 0,
        Err(err) => {
            warn(format!("{dir} could not be watched: {err}"));
            1
        }
    }
}

fn watch(beat: Duration, dir: &Path, command: &str) -> std::io::Result<()> {
    let mut last = None;
    let mut spoke = Instant::now();
    loop {
        // Armed before the listing is read, so a change during the read still wakes the wait.
        let armed = arm(dir)?;
        let now = listing(command)?;
        if last.as_ref() != Some(&now) {
            if !send(&[now.as_slice(), b"\n.\n"].concat()) {
                return Ok(());
            }
            last = Some(now);
            spoke = Instant::now();
        }
        loop {
            match wait(&armed, beat.saturating_sub(spoke.elapsed()))? {
                Woke::Changed => break,
                Woke::Ended => return Ok(()),
                Woke::Quiet => {
                    if !send(b"~\n") {
                        return Ok(());
                    }
                    spoke = Instant::now();
                }
            }
        }
        std::thread::sleep(SETTLE);
    }
}

fn arm(dir: &Path) -> nix::Result<Inotify> {
    let inotify = Inotify::init(InitFlags::IN_CLOEXEC)?;
    let flags = AddWatchFlags::IN_CREATE
        | AddWatchFlags::IN_DELETE
        | AddWatchFlags::IN_MOVE
        | AddWatchFlags::IN_CLOSE_WRITE
        | AddWatchFlags::IN_DELETE_SELF
        | AddWatchFlags::IN_MOVE_SELF;
    for at in dir.ancestors() {
        match inotify.add_watch(at, flags) {
            Err(Errno::ENOENT) => {}
            added => return added.map(|_| inotify),
        }
    }
    Err(Errno::ENOENT)
}

fn listing(command: &str) -> std::io::Result<Vec<u8>> {
    let mut out = Command::new("sh")
        .args(["-c", command])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()?
        .stdout;
    while out.last() == Some(&b'\n') {
        out.pop();
    }
    Ok(out)
}

enum Woke {
    Changed,
    Ended,
    Quiet,
}

fn wait(armed: &Inotify, left: Duration) -> std::io::Result<Woke> {
    let until = Instant::now() + left;
    let mut stdin = std::io::stdin().lock();
    loop {
        let left = until.saturating_duration_since(Instant::now());
        // Rounded up, or the last fraction of a millisecond is spent spinning on zero.
        let millis = left.as_micros().div_ceil(1000);
        let timeout = PollTimeout::try_from(millis).unwrap_or(PollTimeout::MAX);
        let mut fds = [
            PollFd::new(armed.as_fd(), PollFlags::POLLIN),
            PollFd::new(stdin.as_fd(), PollFlags::POLLIN),
        ];
        match poll(&mut fds, timeout) {
            Err(Errno::EINTR) => continue,
            Err(err) => return Err(err.into()),
            Ok(0) if Instant::now() >= until => return Ok(Woke::Quiet),
            Ok(_) => {}
        }
        let [changed, input] = fds.map(|fd| fd.any().unwrap_or(true));
        if input && stdin.read(&mut [0; 256]).unwrap_or(0) == 0 {
            return Ok(Woke::Ended);
        }
        if changed {
            return Ok(Woke::Changed);
        }
    }
}

fn send(bytes: &[u8]) -> bool {
    let mut stdout = std::io::stdout().lock();
    stdout
        .write_all(bytes)
        .and_then(|()| stdout.flush())
        .is_ok()
}
