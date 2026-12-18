//! PIN quick unlock (web/server/pin.ts): the PIN-wrapped vault key lives only in memory.

use crate::crypto::{new_kdf_params, KdfKind, KdfParams};

pub const MAX_PIN_ATTEMPTS: i64 = 5;
pub const WRAP_AAD: &str = "keys:pin-unlock:v1";

#[derive(Default)]
pub struct QuickUnlock {
    pub wrapped: Option<Vec<u8>>,
    pub kdf: Option<KdfParams>,
    pub busy: bool,
    pub generation: u64,
    pub length: usize,
    pub attempts_left: i64,
}

impl QuickUnlock {
    pub fn armed(&self) -> bool {
        self.wrapped.is_some()
    }

    pub fn disarm(&mut self) {
        self.generation += 1;
        self.wrapped = None;
        self.kdf = None;
        self.length = 0;
        self.attempts_left = 0;
    }

    pub fn fresh_kdf() -> KdfParams {
        new_kdf_params(KdfKind::Password)
    }
}
