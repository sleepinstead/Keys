//! One in-memory session holding the vault key (web/server/session.ts). Zeroed on lock or idle.

use crate::crypto::{random_token, safe_equal, Key};
use crate::util::now_ms;

#[derive(Default)]
pub struct Sessions {
    key: Option<Key>,
    token: Option<String>,
    last_activity: i64,
    last_tick: i64,
}

impl Sessions {
    /// Starts a new session, replacing any existing one.
    pub fn open(&mut self, key: Key) -> String {
        self.lock();
        self.key = Some(key);
        let token = random_token();
        self.token = Some(token.clone());
        self.last_activity = now_ms();
        token
    }

    pub fn rekey(&mut self, key: Key) {
        if self.key.is_some() {
            self.key = Some(key);
        }
    }

    pub fn unlocked(&mut self, idle_ms: i64) -> bool {
        self.expire_if_idle(idle_ms);
        self.key.is_some()
    }

    pub fn authorize(&mut self, token: Option<&str>, touch: bool, idle_ms: i64) -> Option<Key> {
        self.expire_if_idle(idle_ms);
        let (Some(key), Some(live), Some(token)) = (&self.key, &self.token, token) else { return None };
        if !safe_equal(token, live) {
            return None;
        }
        let key = key.clone();
        if touch {
            self.last_activity = now_ms();
        }
        Some(key)
    }

    /// The key while unlocked, for the browser extension (which has no session token).
    pub fn peek(&mut self, touch: bool, idle_ms: i64) -> Option<Key> {
        self.expire_if_idle(idle_ms);
        let key = self.key.clone()?;
        if touch {
            self.last_activity = now_ms();
        }
        Some(key)
    }

    pub fn expires_at(&self, idle_ms: i64) -> Option<i64> {
        self.key.as_ref().map(|_| self.last_activity + idle_ms)
    }

    pub fn lock(&mut self) {
        self.key = None; // Zeroizing wipes it
        self.token = None;
    }

    pub fn expire_if_idle(&mut self, idle_ms: i64) {
        if self.key.is_some() && now_ms() - self.last_activity >= idle_ms {
            self.lock();
        }
    }

    /// Called every second. A long gap means the computer slept: it wakes up locked, unless Settings says otherwise.
    pub fn tick(&mut self, now: i64, idle_ms: i64, lock_on_sleep: bool) {
        if lock_on_sleep && self.last_tick > 0 && now - self.last_tick > 30_000 {
            self.lock();
        }
        self.last_tick = now;
        self.expire_if_idle(idle_ms);
    }

    pub fn is_open(&self) -> bool {
        self.key.is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn waking_from_sleep_locks_unless_switched_off() {
        for (lock_on_sleep, open) in [(true, false), (false, true)] {
            let mut s = Sessions::default();
            s.open(Key::new(vec![1; 32]));
            let now = now_ms();
            s.tick(now, 3_600_000, lock_on_sleep);
            s.tick(now + 5_000, 3_600_000, lock_on_sleep);
            assert!(s.is_open(), "a short pause is fine");
            s.tick(now + 600_000, 3_600_000, lock_on_sleep);
            assert_eq!(s.is_open(), open);
        }
    }
}
