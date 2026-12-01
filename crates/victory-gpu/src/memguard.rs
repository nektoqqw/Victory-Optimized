//! The floors the driver's shader compiles are held to, and what a refused
//! compile is told to its maker.
//!
//! It sits beside the pressure switch of `crate::residency`, which it does not
//! replace: that switch limits optional work (texture prefetch, idle upload
//! storage) from the same system figures; this is the admission of one thing
//! that cannot be undone half way, a compile inside the driver.
//!
//! Why: the card's shader compiler runs inside our process and takes
//! gigabytes for a big program. Where it finds no memory it ends the process
//! (`ptxas fatal: Memory allocation failure`), and an allocation that fails
//! in a driver library cannot be caught, so it has to be kept from
//! happening: before the driver is asked to compile, the commit the PC can
//! still promise is looked at (`crate::compilemem`).
//!
//! Commit is the hard limit: when it is exhausted allocations fail for the
//! whole process (`VICTORY_COMMIT_FLOOR_MB`, default 4096: commit that must
//! remain; `0` turns that check off). Free physical memory is not: Windows
//! trims working sets and pages to the pagefile, and the title itself commits
//! some 17 GB, so on a 31 GB PC what is free sits near 3 GB in every run. It
//! is a soft throttle (`VICTORY_MEMORY_FLOOR_MB`, default 1024; `0` off):
//! under it nothing is refused for that alone, compiles are let start one at
//! a time. A floor of 3072 refused 4,182 compiles in one run.
//!
//! shortcut: the figures are the system's, read when asked, with no
//! reservation: two threads that ask together can both be let through. The
//! floors are large against any one compile, which covers that.

use std::sync::atomic::{AtomicU64, Ordering};

const PHYSICAL_FLOOR_MB: u64 = 1024;
const COMMIT_FLOOR_MB: u64 = 4096;
const EMERGENCY_COMMIT_MB: u64 = 1024;
const EMERGENCY_EXIT: i32 = 75;

/// Opt-in process guard for the measured startup failure. The compile gate
/// cannot protect ordinary allocations, and the submit sweep stops sampling
/// when the title stops submitting. Keep this sampler independent of both.
pub(crate) fn start_watchdog() {
    static START: std::sync::Once = std::sync::Once::new();
    START.call_once(|| {
        let Some(path) = std::env::var_os("VICTORY_COMMIT_WATCHDOG_FILE").filter(|p| !p.is_empty()) else {
            return;
        };
        let file = match std::fs::OpenOptions::new().create_new(true).write(true).open(&path) {
            Ok(file) => file,
            Err(error) => {
                tracing::error!(?path, %error, "cannot open the commit watchdog log");
                std::process::exit(EMERGENCY_EXIT);
            }
        };
        if let Err(error) = std::thread::Builder::new().name("victory-commit-watchdog".into())
            .spawn(move || watch_commit(file))
        {
            tracing::error!(%error, "cannot start the commit watchdog");
            std::process::exit(EMERGENCY_EXIT);
        }
    });
}

fn emergency_sample(previous: bool, commit: Option<u64>) -> (bool, bool) {
    let low = commit.is_some_and(|bytes| bytes <= EMERGENCY_COMMIT_MB << 20);
    (low, low && previous)
}

fn watch_commit(mut file: std::fs::File) {
    use std::io::Write;
    use std::time::{Duration, Instant};
    use windows_sys::Win32::System::ProcessStatus::{K32GetPerformanceInfo, PERFORMANCE_INFORMATION};

    let began = Instant::now();
    let mut last_line = None;
    let mut previous_low = false;
    let mut peak_commit = 0;
    let _ = writeln!(file, "elapsed_ms,frame,commit_mib,limit_mib,peak_commit_mib,private_mib,working_mib,psos_outstanding,psos_active,psos_made,psos_loaded,compile_deferrals,card_mirror_span_mib,texture_staging_mib,upload_list_mib,scratch_mib,small_card_bypassed_mib,status");
    loop {
        let mut info = PERFORMANCE_INFORMATION { cb: size_of::<PERFORMANCE_INFORMATION>() as u32, ..Default::default() };
        // SAFETY: the OS writes to the sized structure on this thread.
        let sampled = unsafe { K32GetPerformanceInfo(&mut info, info.cb) } != 0;
        let available = sampled.then(|| (info.CommitLimit.saturating_sub(info.CommitTotal) as u64) * info.PageSize as u64);
        let (low, stop) = emergency_sample(previous_low, available);
        let mib = |pages: usize| (pages as u64 * info.PageSize as u64) >> 20;
        let commit = mib(info.CommitTotal);
        peak_commit = peak_commit.max(commit);
        let interval = if available.is_some_and(|bytes| bytes <= COMMIT_FLOOR_MB << 20) { 1 } else { 5 };
        if sampled && (low != previous_low || stop || last_line.is_none_or(|t: Instant| t.elapsed() >= Duration::from_secs(interval))) {
            last_line = Some(Instant::now());
            let p = crate::compilemem::process_memory();
            let status = if stop { "emergency_exit" } else if low { "low_commit" } else { "sample" };
            let [outstanding, active, made, loaded] = crate::pipeline::memory_sample();
            let _ = writeln!(file, "{},{},{},{},{},{},{},{outstanding},{active},{made},{loaded},{},{},{},{},{},{},{status}", began.elapsed().as_millis(),
                crate::frame::current(), commit, mib(info.CommitLimit), peak_commit,
                p.private >> 20, p.working >> 20, COMMIT_DEFERRALS.load(Ordering::Relaxed),
                crate::shadow::live_span_bytes() >> 20, crate::texture::live_staging_bytes() >> 20,
                crate::host::ALIVE[7].load(Ordering::Relaxed) >> 20,
                crate::host::ALIVE[2].load(Ordering::Relaxed) >> 20,
                crate::shadow::SMALL_CARD_BYPASSED.load(Ordering::Relaxed) >> 20);
            if stop {
                // This file is written directly, outside the async tracing
                // queue. Do not wait on DLL detach or GPU teardown when a
                // title thread may already be stuck under memory pressure.
                use windows_sys::Win32::System::Threading::{GetCurrentProcess, TerminateProcess};
                // SAFETY: terminate only this process with a conventional exit code.
                unsafe { TerminateProcess(GetCurrentProcess(), EMERGENCY_EXIT as u32) };
                std::process::abort();
            }
        }
        previous_low = low;
        std::thread::sleep(Duration::from_millis(250));
    }
}

/// What the system says is free.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Figures {
    /// The PC's physical memory.
    pub(crate) physical: u64,
    /// Physical memory available now.
    pub(crate) free_physical: u64,
    /// Commit that can still be promised (the commit limit less the commit).
    pub(crate) free_commit: u64,
}

/// What must remain free after a compile starts (0: not checked).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Floors {
    pub(crate) physical: u64,
    pub(crate) commit: u64,
}

/// The answer for one compile.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Verdict {
    Allow,
    /// Free physical memory would fall under its (soft) floor: nothing is
    /// refused for that alone ([`Verdict::refuses`]).
    Throttle,
    /// The commit left would fall under its floor.
    Commit,
}

impl Verdict {
    /// Whether the compile is turned down: only for commit.
    pub(crate) fn refuses(self) -> bool {
        self == Verdict::Commit
    }

    fn text(self) -> &'static str {
        match self {
            Verdict::Allow => "allowed",
            Verdict::Throttle => "free physical memory would fall under its soft floor",
            Verdict::Commit => "the commit left would fall under its floor",
        }
    }
}

/// The floors the switches name; a value that is not a number is the default.
pub(crate) fn floors_of(physical_mb: Option<&str>, commit_mb: Option<&str>) -> Floors {
    let mb = |v: Option<&str>, default: u64| {
        v.and_then(|v| v.trim().parse::<u64>().ok()).unwrap_or(default).saturating_mul(1 << 20)
    };
    Floors { physical: mb(physical_mb, PHYSICAL_FLOOR_MB), commit: mb(commit_mb, COMMIT_FLOOR_MB) }
}

/// Whether `size` more bytes may be taken. Unknown figures (the call failed)
/// let it through: nothing is known to be wrong.
pub(crate) fn decide(size: u64, figures: Option<Figures>, floors: Floors) -> Verdict {
    let Some(f) = figures else {
        return Verdict::Allow;
    };
    if floors.commit > 0 && f.free_commit.saturating_sub(size) < floors.commit {
        return Verdict::Commit;
    }
    if floors.physical > 0 && f.free_physical.saturating_sub(size) < floors.physical {
        return Verdict::Throttle;
    }
    Verdict::Allow
}

/// The system's figures now (`crate::residency`'s own query).
pub(crate) fn figures_now() -> Option<Figures> {
    let m = crate::residency::memory_status()?;
    Some(Figures { physical: m.ullTotalPhys, free_physical: m.ullAvailPhys, free_commit: m.ullAvailPageFile })
}

/// The floors of this run.
pub(crate) fn floors() -> Floors {
    static FLOORS: std::sync::OnceLock<Floors> = std::sync::OnceLock::new();
    *FLOORS.get_or_init(|| {
        let floors = floors_of(
            std::env::var("VICTORY_MEMORY_FLOOR_MB").ok().as_deref(),
            std::env::var("VICTORY_COMMIT_FLOOR_MB").ok().as_deref(),
        );
        tracing::info!(
            physical_mb = floors.physical >> 20,
            commit_mb = floors.commit >> 20,
            "memory guard: a driver compile starts one at a time while free physical memory is under the first floor, and is put off while it would leave commit under the second (VICTORY_MEMORY_FLOOR_MB, VICTORY_COMMIT_FLOOR_MB; 0 turns a check off)"
        );
        floors
    })
}

/// Compiles refused (put off), since the start.
static REFUSED: AtomicU64 = AtomicU64::new(0);
pub(crate) static COMMIT_DEFERRALS: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Copy)]
pub(crate) struct Deferral {
    pub(crate) verdict: Verdict,
    pub(crate) figures: Option<Figures>,
}

thread_local! {
    /// Set when a compile on this thread was refused for the PC's memory
    /// ([`take_deferred`]).
    static DEFERRED: std::cell::Cell<Option<Deferral>> = const { std::cell::Cell::new(None) };
}

/// A compile the gate (`crate::compilemem`) did not let start: counted, said
/// in the log (the first, and every power of two after), and told to the
/// pipeline's maker, which makes the pipeline again later.
pub(crate) fn refuse_compile(what: &str, verdict: Verdict, figures: Option<Figures>) {
    if verdict == Verdict::Commit {
        COMMIT_DEFERRALS.fetch_add(1, Ordering::Relaxed);
    }
    let n = REFUSED.fetch_add(1, Ordering::Relaxed) + 1;
    if n == 1 || n.is_power_of_two() {
        tracing::warn!(
            what,
            so_far = n,
            free_physical_mb = figures.map_or(0, |f| f.free_physical >> 20),
            free_commit_mb = figures.map_or(0, |f| f.free_commit >> 20),
            reason = verdict.text(),
            "memory guard: a compile is put off (it is made again later; the process goes on)"
        );
    }
    DEFERRED.set(Some(Deferral { verdict, figures }));
}

/// Whether a compile on this thread was refused by the guard since the last
/// call. A pipeline whose compile was refused so is not refused for good: it
/// is made again later (`pipeline::make`).
pub(crate) fn take_deferred() -> Option<Deferral> {
    DEFERRED.replace(None)
}

/// Whether a compile on this thread was refused since [`take_deferred`]
/// (looked at, not taken).
pub(crate) fn deferred() -> bool {
    DEFERRED.get().is_some()
}

/// The error a refused compile gives: what the driver itself gives when it
/// finds no memory.
pub(crate) fn refusal() -> windows::core::Error {
    windows::core::Error::from(windows::Win32::Foundation::E_OUTOFMEMORY)
}

#[cfg(test)]
mod tests {
    use super::{Figures, Floors, Verdict, decide, floors_of};

    #[test]
    fn watchdog_requires_two_consecutive_low_commit_samples() {
        let at_floor = Some(super::EMERGENCY_COMMIT_MB << 20);
        assert_eq!(super::emergency_sample(false, at_floor), (true, false));
        assert_eq!(super::emergency_sample(true, at_floor), (true, true));
        assert_eq!(super::emergency_sample(true, Some(at_floor.unwrap() + 1)), (false, false));
        assert_eq!(super::emergency_sample(true, None), (false, false));
    }

    const MB: u64 = 1 << 20;
    const GB: u64 = 1 << 30;

    fn figures(free_physical: u64, free_commit: u64) -> Option<Figures> {
        Some(Figures { physical: 31 * GB, free_physical, free_commit })
    }

    fn floors() -> Floors {
        floors_of(None, None)
    }

    #[test]
    fn the_defaults_are_one_gb_of_memory_and_four_of_commit() {
        assert_eq!(floors(), Floors { physical: GB, commit: 4 * GB });
        assert_eq!(floors_of(Some(" 1024 "), Some("0")), Floors { physical: GB, commit: 0 });
        assert_eq!(floors_of(Some("many"), Some("")), floors(), "what is not a number is the default");
    }

    #[test]
    fn plenty_of_room_lets_a_compile_through() {
        assert_eq!(decide(GB, figures(20 * GB, 40 * GB), floors()), Verdict::Allow);
        // Just on the floors: what remains is the floor, which is allowed.
        assert_eq!(decide(GB, figures(2 * GB, 5 * GB), floors()), Verdict::Allow);
    }

    #[test]
    fn free_memory_under_its_floor_throttles_and_refuses_nothing() {
        assert_eq!(decide(0, figures(GB - 1, 40 * GB), floors()), Verdict::Throttle);
        assert_eq!(decide(64 * MB, figures(GB + 63 * MB, 40 * GB), floors()), Verdict::Throttle);
        assert_eq!(decide(64 * MB, figures(GB + 64 * MB, 40 * GB), floors()), Verdict::Allow);
        // More than is free: throttled, not wrapped around, and not refused.
        let v = decide(40 * GB, figures(2 * GB, 400 * GB), floors());
        assert_eq!(v, Verdict::Throttle);
        assert!(!v.refuses());
        // Commit comes first: with both short the answer is the hard one.
        assert_eq!(decide(0, figures(0, 0), floors()), Verdict::Commit);
        assert!(Verdict::Commit.refuses() && !Verdict::Allow.refuses());
    }

    #[test]
    fn commit_under_its_floor_refuses_even_with_free_memory() {
        assert_eq!(decide(0, figures(20 * GB, 4 * GB - 1), floors()), Verdict::Commit);
        assert_eq!(decide(GB, figures(20 * GB, 4 * GB + GB - 1), floors()), Verdict::Commit);
        assert_eq!(decide(GB, figures(20 * GB, 5 * GB), floors()), Verdict::Allow);
    }

    #[test]
    fn a_floor_of_zero_is_not_checked_and_unknown_figures_let_it_through() {
        let off = floors_of(Some("0"), Some("0"));
        assert_eq!(decide(40 * GB, figures(0, 0), off), Verdict::Allow);
        assert_eq!(decide(40 * GB, None, floors()), Verdict::Allow);
        let commit_only = floors_of(Some("0"), None);
        assert_eq!(decide(0, figures(0, 40 * GB), commit_only), Verdict::Allow);
        assert_eq!(decide(0, figures(40 * GB, 0), commit_only), Verdict::Commit);
    }

    #[test]
    fn a_compile_refused_for_memory_is_told_to_its_maker_once() {
        let _ = super::take_deferred();
        assert!(!super::deferred());
        super::refuse_compile("a test", Verdict::Commit, figures(GB, 2 * GB));
        assert!(super::deferred(), "looking does not take it");
        assert!(super::take_deferred().is_some(), "refused: told");
        assert!(super::take_deferred().is_none(), "and taken");
    }
}
