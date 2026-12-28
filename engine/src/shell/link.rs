use super::rtt::{Clock, Rtt};
use super::stream::Stream;
use super::window::{self, Window};
use super::wire::{ClientPacket, ServerPacket, NO_TIMESTAMP, SERVER_MAX_DATA};
use std::collections::VecDeque;
use std::time::{Duration, Instant};

pub const HEARTBEAT: Duration = Duration::from_secs(3);
pub const SILENCE: Duration = Duration::from_secs(60);
pub const RECENT: Duration = Duration::from_secs(8);
pub const ACK_DELAY: Duration = Duration::from_millis(20);
const PHONE_ACK_DELAY: Duration = Duration::from_millis(10);
const MAX_BACKOFF: u32 = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Fate {
    Flying,
    Held,
    Lost,
}

#[derive(Debug)]
struct Sent {
    start: u64,
    end: u64,
    serial: u64,
    at: Instant,
    fate: Fate,
}

impl Sent {
    fn len(&self) -> u64 {
        self.end - self.start
    }

    fn is(&self, fate: Fate) -> bool {
        self.fate == fate
    }

    fn overtaken(&self, newest_delivered: u64) -> bool {
        self.is(Fate::Flying) && self.serial < newest_delivered
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Header {
    pub input_ack: u64,
    pub size_gen: u32,
}

pub struct Link {
    clock: Clock,
    rtt: Rtt,
    window: Window,
    ack: u64,
    cursor: u64,
    sent: VecDeque<Sent>,
    serial: u64,
    newest_delivered: u64,
    last_send: Option<Instant>,
    last_heard: Option<Instant>,
    quiet_since: Option<Instant>,
    retransmit_at: Option<Instant>,
    owed_since: Option<Instant>,
    backoff: u32,
}

impl Link {
    pub fn new(now: Instant) -> Self {
        Self {
            clock: Clock::new(now),
            rtt: Rtt::default(),
            window: Window::default(),
            ack: 0,
            cursor: 0,
            sent: VecDeque::new(),
            serial: 0,
            newest_delivered: 0,
            last_send: None,
            last_heard: None,
            quiet_since: None,
            retransmit_at: None,
            owed_since: None,
            backoff: 0,
        }
    }

    pub fn ack(&self) -> u64 {
        self.ack
    }

    pub fn is_live(&self, now: Instant) -> bool {
        self.heard_within(now, SILENCE)
    }

    pub fn is_recent(&self, now: Instant) -> bool {
        self.heard_within(now, RECENT)
    }

    fn heard_within(&self, now: Instant, span: Duration) -> bool {
        self.last_heard
            .is_some_and(|at| now.duration_since(at) < span)
    }

    pub fn rekeyed(&mut self, now: Instant) {
        *self = Self {
            ack: self.ack,
            cursor: self.ack,
            quiet_since: self.last_heard.or(self.quiet_since),
            ..Self::new(now)
        };
    }

    pub fn heard(&mut self, packet: &ClientPacket, now: Instant) -> Option<Duration> {
        let quiet = self
            .last_heard
            .or(self.quiet_since.take())
            .map(|at| now.duration_since(at));
        self.rtt.observe(
            self.clock.stamp(now),
            packet.timestamp,
            packet.timestamp_reply,
            now,
        );
        self.last_heard = Some(now);
        let backed_off = std::mem::take(&mut self.backoff) > 0;
        let delivered = self.deliver(packet);
        self.window.acknowledged(delivered);
        self.ack = self.ack.max(packet.ack);
        self.cursor = self.cursor.max(self.ack);
        if delivered > 0 || backed_off {
            self.retransmit_at = (!self.sent.is_empty()).then(|| now + self.rto());
        }
        if packet.input.is_some() || packet.timestamp != NO_TIMESTAMP {
            self.owed_since.get_or_insert(now);
        }
        quiet
    }

    fn deliver(&mut self, packet: &ClientPacket) -> u64 {
        let mut delivered = 0;
        let mut held = packet.held.iter().peekable();
        for sent in &mut self.sent {
            while held.next_if(|(_, end)| *end <= sent.start).is_some() {}
            let has = sent.end <= packet.ack
                || held
                    .peek()
                    .is_some_and(|(start, end)| *start <= sent.start && sent.end <= *end);
            if has && !sent.is(Fate::Held) {
                sent.fate = Fate::Held;
                delivered += sent.len();
                self.newest_delivered = self.newest_delivered.max(sent.serial);
            }
        }
        self.forget(packet.ack);
        delivered
    }

    fn forget(&mut self, floor: u64) {
        while self.sent.front().is_some_and(|sent| sent.end <= floor) {
            self.sent.pop_front();
        }
        if let Some(first) = self.sent.front_mut() {
            first.start = first.start.max(floor);
        }
    }

    fn give_up(&mut self, lost: impl Fn(usize, &Sent) -> bool) -> u64 {
        let mut bytes = 0;
        for (place, sent) in self.sent.iter_mut().enumerate() {
            if !sent.is(Fate::Lost) && lost(place, sent) {
                sent.fate = Fate::Lost;
                bytes += sent.len();
            }
        }
        bytes
    }

    fn find_lost(&mut self, now: Instant) {
        let (newest, overdue) = (self.newest_delivered, self.rtt.overdue());
        let lost = self.give_up(|_, sent| sent.overtaken(newest) && now >= sent.at + overdue);
        if lost > 0 {
            self.window.lost(lost);
        }
        if self.sent.is_empty() || self.retransmit_at.is_none_or(|at| now < at) {
            return;
        }
        // The first is sent again even if the phone once held it: it is asking for it.
        let lost = self.give_up(|place, sent| place == 0 || sent.is(Fate::Flying));
        if self.backoff > 0 {
            self.window.timed_out();
        } else {
            self.window.lost(lost);
        }
        self.retransmit_at = None;
        self.backoff = (self.backoff + 1).min(MAX_BACKOFF);
    }

    fn flying(&self) -> u64 {
        self.sent
            .iter()
            .filter(|sent| sent.is(Fate::Flying))
            .map(Sent::len)
            .sum()
    }

    fn has_room_for_new(&self, stream: &Stream, flying: u64) -> bool {
        let floor = self.ack.max(stream.base());
        let cursor = self.cursor.max(stream.base());
        cursor < stream.end() && cursor - floor < window::MAX && self.window.admits(flying)
    }

    pub fn transmit(&mut self, now: Instant, stream: &Stream, header: Header) -> Vec<ServerPacket> {
        if !self.is_live(now) {
            return Vec::new();
        }
        self.forget(self.ack.max(stream.base()));
        self.find_lost(now);
        self.cursor = self.cursor.max(stream.base());

        let mut packets = Vec::new();
        let mut flying = self.flying();
        for place in 0..self.sent.len() {
            if !self.sent[place].is(Fate::Lost) {
                continue;
            }
            if !self.window.admits(flying) {
                break;
            }
            let (offset, len) = (self.sent[place].start, self.sent[place].len());
            let Some((bytes, jump)) = stream.read(offset, len as usize) else {
                break;
            };
            flying += len;
            self.serial += 1;
            let sent = &mut self.sent[place];
            (sent.serial, sent.at, sent.fate) = (self.serial, now, Fate::Flying);
            packets.push(self.packet(now, stream, header, jump, Some((offset, bytes))));
        }
        while self.has_room_for_new(stream, flying) {
            let Some((bytes, jump)) = stream.read(self.cursor, SERVER_MAX_DATA) else {
                break;
            };
            let offset = self.cursor;
            self.cursor += bytes.len() as u64;
            flying += bytes.len() as u64;
            self.serial += 1;
            self.sent.push_back(Sent {
                start: offset,
                end: self.cursor,
                serial: self.serial,
                at: now,
                fate: Fate::Flying,
            });
            packets.push(self.packet(now, stream, header, jump, Some((offset, bytes))));
        }
        if !packets.is_empty() {
            self.retransmit_at.get_or_insert(now + self.rto());
        } else if self
            .owed_since
            .is_some_and(|at| now.duration_since(at) >= ACK_DELAY)
            || self
                .last_send
                .is_none_or(|at| now.duration_since(at) >= HEARTBEAT)
        {
            packets.push(self.packet(now, stream, header, false, None));
        }
        if !packets.is_empty() {
            self.last_send = Some(now);
            self.owed_since = None;
        }
        packets
    }

    fn rto(&self) -> Duration {
        (self.rtt.rto() + PHONE_ACK_DELAY) * (1 << self.backoff)
    }

    fn packet(
        &mut self,
        now: Instant,
        stream: &Stream,
        header: Header,
        jump: bool,
        data: Option<(u64, Vec<u8>)>,
    ) -> ServerPacket {
        ServerPacket {
            jump,
            timestamp: self.clock.stamp(now),
            timestamp_reply: self.rtt.take_reply(now),
            input_ack: header.input_ack,
            size_gen: header.size_gen,
            stream_end: stream.end(),
            data,
        }
    }

    pub fn deadline(&self, now: Instant, stream: &Stream) -> Option<Instant> {
        if !self.is_live(now) {
            return None;
        }
        let flying = self.flying();
        let lost = self.sent.iter().any(|sent| sent.is(Fate::Lost));
        if (lost && self.window.admits(flying)) || self.has_room_for_new(stream, flying) {
            return Some(now);
        }
        [
            self.retransmit_at.filter(|_| !self.sent.is_empty()),
            self.sent
                .iter()
                .filter(|sent| sent.overtaken(self.newest_delivered))
                .map(|sent| sent.at + self.rtt.overdue())
                .min(),
            self.owed_since.map(|at| at + ACK_DELAY),
            self.last_send.map(|at| at + HEARTBEAT),
            self.last_heard.map(|at| at + SILENCE),
        ]
        .into_iter()
        .flatten()
        .min()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::shell::testing::client_packet;

    const HEADER: Header = Header {
        input_ack: 0,
        size_gen: 0,
    };

    fn offsets(packets: &[ServerPacket]) -> Vec<u64> {
        packets
            .iter()
            .filter_map(|p| p.data.as_ref().map(|d| d.0))
            .collect()
    }

    #[test]
    fn nothing_goes_to_a_phone_never_heard() {
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(b"hi");
        assert!(link.transmit(now, &stream, HEADER).is_empty());
        assert_eq!(link.deadline(now, &stream), None);
    }

    #[test]
    fn data_goes_out_once_then_again_after_the_timeout() {
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(&[1; SERVER_MAX_DATA + 10]);
        link.heard(&client_packet(0), now);
        assert_eq!(
            offsets(&link.transmit(now, &stream, HEADER)),
            vec![0, SERVER_MAX_DATA as u64]
        );
        assert!(link.transmit(now, &stream, HEADER).is_empty());
        let later = now + Duration::from_secs(2);
        link.heard(&client_packet(0), later);
        assert_eq!(
            offsets(&link.transmit(later, &stream, HEADER)),
            vec![0, SERVER_MAX_DATA as u64]
        );
    }

    #[test]
    fn an_ack_moves_the_window_and_stops_the_resend() {
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(b"abcdef");
        link.heard(&client_packet(0), now);
        link.transmit(now, &stream, HEADER);
        link.heard(&client_packet(6), now);
        stream.release(6);
        assert_eq!(link.deadline(now, &stream), Some(now + HEARTBEAT));
    }

    #[test]
    fn the_window_bounds_what_is_in_flight() {
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(&vec![0; 10 * 1024 * 1024]);
        link.heard(&client_packet(0), now);
        let sent: usize = link
            .transmit(now, &stream, HEADER)
            .iter()
            .map(|p| p.data.as_ref().unwrap().1.len())
            .sum();
        assert!(sent as u64 <= crate::shell::window::INITIAL + SERVER_MAX_DATA as u64);
        assert!(sent as u64 >= crate::shell::window::INITIAL);
    }

    #[test]
    fn a_keyframe_is_sent_as_a_jump_to_a_phone_behind_it() {
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(b"lost");
        stream.go_stale();
        stream.append_keyframe(b"KF");
        link.heard(&client_packet(0), now);
        let packets = link.transmit(now, &stream, HEADER);
        assert_eq!(packets.len(), 1);
        assert!(packets[0].jump);
        assert_eq!(packets[0].data, Some((4, b"KF".to_vec())));
    }

    #[test]
    fn input_is_acknowledged_after_the_delay_even_with_nothing_to_send() {
        let now = Instant::now();
        let mut link = Link::new(now);
        let stream = Stream::default();
        link.heard(&client_packet(0), now);
        link.transmit(now, &stream, HEADER);
        let mut typed = client_packet(0);
        typed.input = Some((0, b"x".to_vec()));
        link.heard(&typed, now);
        assert_eq!(link.deadline(now, &stream), Some(now + ACK_DELAY));
        let header = Header {
            input_ack: 1,
            size_gen: 0,
        };
        let packets = link.transmit(now + ACK_DELAY, &stream, header);
        assert_eq!(packets.len(), 1);
        assert_eq!(packets[0].input_ack, 1);
    }

    #[test]
    fn a_silent_phone_is_left_alone() {
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        link.heard(&client_packet(0), now);
        stream.append(b"x");
        let asleep = now + SILENCE;
        assert!(link.transmit(asleep, &stream, HEADER).is_empty());
        assert_eq!(link.deadline(asleep, &stream), None);
    }

    #[test]
    fn the_resend_backs_off_while_the_phone_is_quiet_and_not_once_it_speaks() {
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(b"abc");
        link.heard(&client_packet(0), now);
        let rto = link.rto();
        link.transmit(now, &stream, HEADER);
        let mut at = now;
        for doubling in 0..=MAX_BACKOFF + 1 {
            at += rto * (1 << doubling.min(MAX_BACKOFF));
            let early = link.transmit(at - Duration::from_millis(1), &stream, HEADER);
            assert!(offsets(&early).is_empty());
            assert_eq!(offsets(&link.transmit(at, &stream, HEADER)), vec![0]);
        }
        link.heard(&client_packet(0), at);
        assert_eq!(link.rto(), rto);
        assert_eq!(link.retransmit_at, Some(at + rto));
    }

    fn holding(ack: u64, held: &[(u64, u64)]) -> ClientPacket {
        ClientPacket {
            held: held.to_vec(),
            ..client_packet(ack)
        }
    }

    #[test]
    fn a_hole_is_filled_alone_without_waiting_for_the_timeout() {
        const LEN: u64 = SERVER_MAX_DATA as u64;
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(&[1; 4 * SERVER_MAX_DATA]);
        let mut hello = client_packet(0);
        hello.timestamp_reply = link.clock.stamp(now);
        link.heard(&hello, now);
        assert_eq!(link.transmit(now, &stream, HEADER).len(), 4);

        link.heard(&holding(LEN, &[(2 * LEN, 4 * LEN)]), now);
        assert!(offsets(&link.transmit(now, &stream, HEADER)).is_empty());
        let late = link.deadline(now, &stream).unwrap();
        assert!(late < now + link.rtt.rto());
        assert_eq!(offsets(&link.transmit(late, &stream, HEADER)), vec![LEN]);
        assert!(offsets(&link.transmit(late, &stream, HEADER)).is_empty());

        link.heard(&client_packet(4 * LEN), late);
        assert!(link.sent.is_empty());
    }

    #[test]
    fn a_packet_the_phone_asks_for_again_is_sent_again() {
        const LEN: u64 = SERVER_MAX_DATA as u64;
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(&[1; 2 * SERVER_MAX_DATA]);
        link.heard(&client_packet(0), now);
        link.transmit(now, &stream, HEADER);
        link.heard(&holding(0, &[(LEN, 2 * LEN)]), now);
        link.heard(&client_packet(LEN), now);
        let at = now + link.rto();
        assert_eq!(offsets(&link.transmit(at, &stream, HEADER)), vec![LEN]);
    }

    #[test]
    fn a_rekey_keeps_the_place_and_remembers_the_quiet() {
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(&[0; 100]);
        link.heard(&client_packet(0), now);
        link.transmit(now, &stream, HEADER);
        link.heard(&client_packet(40), now);
        let later = now + Duration::from_secs(45);
        link.rekeyed(later);
        assert_eq!(link.ack(), 40);
        assert!(link.transmit(later, &stream, HEADER).is_empty());
        assert_eq!(
            link.heard(&client_packet(40), later),
            Some(Duration::from_secs(45))
        );
        assert_eq!(offsets(&link.transmit(later, &stream, HEADER)), vec![40]);
    }

    #[test]
    fn an_ack_the_lost_path_earned_does_not_open_the_new_window() {
        use super::super::window::INITIAL;
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(&vec![0; 4 * INITIAL as usize]);
        link.heard(&client_packet(0), now);
        link.rekeyed(now);
        link.heard(&client_packet(INITIAL), now);
        let sent: usize = link
            .transmit(now, &stream, HEADER)
            .iter()
            .map(|packet| packet.data.as_ref().map_or(0, |(_, data)| data.len()))
            .sum();
        assert!((sent as u64) < INITIAL + SERVER_MAX_DATA as u64);
    }

    #[test]
    fn the_first_packet_echoes_the_timestamp_and_the_rest_do_not() {
        let now = Instant::now();
        let mut link = Link::new(now);
        let mut stream = Stream::default();
        stream.append(&[0; 2 * SERVER_MAX_DATA]);
        let mut stamped = client_packet(0);
        stamped.timestamp = 1234;
        link.heard(&stamped, now);
        let packets = link.transmit(now, &stream, HEADER);
        assert_eq!(packets[0].timestamp_reply, 1234);
        assert_eq!(packets[1].timestamp_reply, NO_TIMESTAMP);
    }
}
