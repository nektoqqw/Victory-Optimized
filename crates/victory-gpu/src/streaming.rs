//! Admission of optional texture preparation, before allocation or detiling.
//! These are preparation bytes, not resident bytes or completed uploads.
//! Required binding bypasses this gate and keeps the existing synchronization.
use std::collections::HashMap;
use std::sync::Mutex;

#[derive(Default)]
struct State {
    requests: HashMap<[u64; 3], (u64, u64)>,
    cpu: u64,
    gpu: u64,
    peak_cpu: u64,
    peak_gpu: u64,
    admitted: u64,
    duplicate: u64,
    refused: u64,
}

impl State {
    fn reserve(&mut self, key: [u64; 3], cpu: u64, gpu: u64, cpu_room: u64, gpu_room: u64) -> bool {
        if self.requests.contains_key(&key) {
            self.duplicate += 1;
            return false;
        }
        if cpu > cpu_room.saturating_sub(self.cpu) || gpu > gpu_room.saturating_sub(self.gpu) {
            self.refused += 1;
            return false;
        }
        self.requests.insert(key, (cpu, gpu));
        self.cpu += cpu;
        self.gpu += gpu;
        self.peak_cpu = self.peak_cpu.max(self.cpu);
        self.peak_gpu = self.peak_gpu.max(self.gpu);
        self.admitted += 1;
        true
    }

    fn release(&mut self, key: [u64; 3]) {
        if let Some((cpu, gpu)) = self.requests.remove(&key) {
            self.cpu -= cpu;
            self.gpu -= gpu;
        }
    }
}

static STATE: Mutex<Option<State>> = Mutex::new(None);

pub(crate) struct Reservation([u64; 3]);
impl Drop for Reservation {
    fn drop(&mut self) {
        if let Some(state) = STATE.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
            state.release(self.0);
        }
    }
}

/// Key identifies a live descriptor heap, its slot and write generation.
/// No guest-address/content equivalence is inferred. The caller retains the
/// heap for this token's lifetime, preventing pointer reuse under a request.
pub(crate) fn reserve(key: [u64; 3], bytes: u64) -> Option<Reservation> {
    let figures = crate::memguard::figures_now()?;
    let memory = crate::host::host()?.video_memory()?;
    let [budget, used, ..] = memory;
    let floor = crate::memguard::floors().commit;
    // Reserve most available commit for guest work and critical PSOs. CPU
    // estimates cover conversion and upload storage, not guest backing.
    let cpu_room = figures.free_commit.saturating_sub(floor) / 4;
    let cpu_room = cpu_room.min(figures.free_physical / 4);
    let gpu_room = budget.saturating_sub(used).min(budget / 16);
    // No claim that fragmented/resting ranges are usable. The actual pool
    // still chooses an aligned range and enforces its retirement rules.
    let gpu = bytes.max(64 << 20);
    let cpu = bytes.checked_mul(2)?;
    crate::compilemem::with_preparation_budget(|compiling| {
        let mut state = STATE.lock().unwrap_or_else(|e| e.into_inner());
        state.get_or_insert_default().reserve(key, cpu, gpu,
            cpu_room.saturating_sub(compiling), gpu_room).then(|| Reservation(key))
    })
}

pub(crate) fn pending_cpu() -> u64 {
    STATE.lock().unwrap_or_else(|e| e.into_inner()).as_ref().map_or(0, |s| s.cpu)
}

pub(crate) fn log() {
    let state = STATE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(s) = state.as_ref() {
        tracing::info!(preparing=s.requests.len(), cpu_reserved_mib=s.cpu >> 20,
            gpu_reserved_mib=s.gpu >> 20, peak_cpu_reserved_mib=s.peak_cpu >> 20,
            peak_gpu_reserved_mib=s.peak_gpu >> 20, admitted=s.admitted,
            coalesced=s.duplicate, backpressure=s.refused,
            "optional texture preparation reservations (estimates, not residency)");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_scoped_claim_is_released_when_preparation_fails() {
        let key = [u64::MAX, 42, 17];
        {
            let mut state = STATE.lock().unwrap();
            assert!(state.get_or_insert_default().reserve(key, 1, 1, u64::MAX, u64::MAX));
        }
        let prepare = || -> Result<(), ()> {
            let _reservation = Reservation(key);
            Err(())
        };
        assert!(prepare().is_err());
        assert!(!STATE.lock().unwrap().as_ref().unwrap().requests.contains_key(&key));
    }

    #[test]
    fn duplicate_generations_cancellation_and_failure_release_budget() {
        let mut s = State::default();
        let key = [1, 2, 3];
        assert!(s.reserve(key, 10, 20, 100, 100));
        for _ in 0..10_000 { assert!(!s.reserve(key, 10, 20, 100, 100)); }
        assert_eq!((s.cpu, s.gpu, s.requests.len()), (10, 20, 1));
        assert!(s.reserve([1, 2, 4], 10, 20, 100, 100));
        s.release(key);
        s.release(key);
        s.release([1, 2, 4]);
        assert_eq!((s.cpu, s.gpu), (0, 0));
    }

    #[test]
    fn shrinking_budget_refuses_growth_and_recovery_makes_progress() {
        let mut s = State::default();
        assert!(s.reserve([1, 0, 0], 50, 50, 100, 100));
        assert!(!s.reserve([2, 0, 0], 1, 1, 25, 25));
        s.release([1, 0, 0]);
        assert!(s.reserve([2, 0, 0], 1, 1, 25, 25));
        s.release([2, 0, 0]);
        assert!(s.reserve([3, 0, 0], 100, 100, 100, 100));
    }

    #[test]
    fn unique_scene_bursts_stay_bounded_and_do_not_leak() {
        let mut s = State::default();
        for generation in 0..100 {
            let mut admitted = Vec::new();
            for slot in 0..4096 {
                let key = [1, slot, generation];
                if s.reserve(key, 8, 16, 64, 128) { admitted.push(key); }
            }
            assert_eq!(admitted.len(), 8);
            assert_eq!((s.cpu, s.gpu), (64, 128));
            for key in admitted { s.release(key); }
            assert!(s.requests.is_empty());
            assert_eq!((s.cpu, s.gpu), (0, 0));
        }
        assert_eq!((s.admitted, s.refused), (800, 408800));
    }

    #[test]
    fn concurrent_admission_never_exceeds_budget() {
        let state = Mutex::new(State::default());
        std::thread::scope(|scope| {
            for worker in 0..16 {
                let state = &state;
                scope.spawn(move || {
                    for turn in 0..1000 {
                        let key = [worker, turn, 0];
                        let mut s = state.lock().unwrap();
                        if s.reserve(key, 8, 8, 32, 32) {
                            drop(s);
                            std::thread::yield_now();
                            state.lock().unwrap().release(key);
                        }
                    }
                });
            }
        });
        let s = state.into_inner().unwrap();
        assert!(s.peak_cpu <= 32 && s.peak_gpu <= 32);
        assert_eq!((s.cpu, s.gpu, s.requests.len()), (0, 0, 0));
    }
}
