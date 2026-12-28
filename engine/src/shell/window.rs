use super::wire::SERVER_MAX_DATA;

pub const MIN: u64 = 16 * 1024;
pub const INITIAL: u64 = 64 * 1024;
pub const MAX: u64 = 1024 * 1024;
const CONGESTED_ONE_IN: u64 = 20;

#[derive(Debug)]
pub struct Window {
    size: u64,
    threshold: u64,
    round_acked: u64,
    round_lost: u64,
}

impl Default for Window {
    fn default() -> Self {
        Self {
            size: INITIAL,
            threshold: MAX,
            round_acked: 0,
            round_lost: 0,
        }
    }
}

impl Window {
    pub fn admits(&self, in_flight: u64) -> bool {
        in_flight < self.size
    }

    pub fn acknowledged(&mut self, bytes: u64) {
        self.round_acked += bytes;
        if self.round_acked >= self.size {
            self.round_acked = 0;
            self.round_lost = 0;
        }
        let grown = if self.size < self.threshold {
            (self.size + bytes).min(self.threshold)
        } else {
            self.size + (SERVER_MAX_DATA as u64 * bytes / self.size).max(1)
        };
        self.size = grown.min(MAX);
    }

    /// Gives back what was lost and no more, so a stray loss costs a packet of room
    /// and an overrun queue costs what overran it.
    pub fn lost(&mut self, bytes: u64) {
        self.round_lost += bytes;
        if self.round_lost * CONGESTED_ONE_IN > self.size {
            self.threshold = self.size.saturating_sub(bytes).max(self.size / 2).max(MIN);
        }
        self.size = self.size.saturating_sub(bytes).max(MIN);
    }

    pub fn timed_out(&mut self) {
        self.threshold = (self.size / 2).max(MIN);
        self.size = MIN;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn it_grows_fast_then_slow_and_collapses_on_loss() {
        let mut window = Window::default();
        window.acknowledged(INITIAL);
        assert_eq!(window.size, 2 * INITIAL);
        window.timed_out();
        assert_eq!(window.size, MIN);
        window.acknowledged(INITIAL);
        assert_eq!(window.size, INITIAL, "slow start up to the threshold");
        window.acknowledged(INITIAL);
        assert!(window.size < INITIAL + 2 * SERVER_MAX_DATA as u64);
    }

    #[test]
    fn a_stray_loss_keeps_it_growing_and_a_heavy_one_stops_it() {
        let packet = SERVER_MAX_DATA as u64;
        let mut window = Window::default();
        window.lost(packet);
        assert_eq!(window.size, INITIAL - packet);
        window.acknowledged(INITIAL);
        assert_eq!(window.size, 2 * INITIAL - packet);
        window.lost(INITIAL);
        let kept = window.size;
        assert_eq!(kept, INITIAL - packet);
        window.acknowledged(kept);
        assert!(window.size <= kept + 2 * packet);
    }

    #[test]
    fn it_never_passes_the_ceiling() {
        let mut window = Window::default();
        window.acknowledged(100 * MAX);
        assert_eq!(window.size, MAX);
    }
}
