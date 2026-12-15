//! Scripted gamepad input, `LARP_INPUT_SCRIPT=<path>`: timed steps that
//! press host pad slot 0's buttons, sticks and triggers, for runs nobody
//! plays. Slot 0 is then always connected: the script's state on top of the
//! host pad there (buttons added, a stick or trigger the script sets taking
//! its value), or the script's alone with none there. The steps run in the
//! poll thread, so a reading is made per change of the merged state.
//!
//! One step a line, `#` starts a comment:
//!
//! ```text
//! <when> <what>
//! <when>: <seconds>s since the process started | f<frame> (frames begun)
//!         | i<seconds>s since the title got its input
//! <what>: press <button> [<ms>]   down, held <ms> (150), up
//!         down <button> | up <button>
//!         stick <l|r> <x> <y>     -1 to 1, up positive; held until the
//!                                 next; 0 0 hands it back to the host
//!         trigger <l|r> <v>       0 to 1; 0 hands it back to the host
//! ```
//!
//! Buttons: A, B, X, Y, MENU, VIEW, UP, DOWN, LEFT, RIGHT, LEFT_SHOULDER,
//! RIGHT_SHOULDER, LEFT_STICK, RIGHT_STICK (any case). Each step happens
//! once, at the first poll at or after its moment; steps due at the same
//! poll happen in file order. A bad line refuses the whole script.
//!
//! The title gets no input while its pipelines are made at its menu
//! (`larp_gpu::pipeline::holding_input`): a step due before then is played
//! into held input and lost, and how long that takes depends on the
//! caches. An `i` step counts from the end of that hold, so a script that
//! starts with `i5s press A` presses A five seconds after the menu takes
//! input, with warm caches or cold. The hold begins at the title's first
//! creation of a pipeline, so every run has one; the log says how many
//! steps wait for it, and when it ends.

use std::fmt;
use std::time::{Duration, Instant};

use super::{
    A, B, DOWN, LEFT, LEFT_SHOULDER, LEFT_STICK, MENU, PadState, RIGHT, RIGHT_SHOULDER,
    RIGHT_STICK, Source, UP, VIEW, X, Y,
};

const BUTTONS: [(&str, u32); 14] = [
    ("A", A),
    ("B", B),
    ("X", X),
    ("Y", Y),
    ("MENU", MENU),
    ("VIEW", VIEW),
    ("UP", UP),
    ("DOWN", DOWN),
    ("LEFT", LEFT),
    ("RIGHT", RIGHT),
    ("LEFT_SHOULDER", LEFT_SHOULDER),
    ("RIGHT_SHOULDER", RIGHT_SHOULDER),
    ("LEFT_STICK", LEFT_STICK),
    ("RIGHT_STICK", RIGHT_STICK),
];

const PRESS: Duration = Duration::from_millis(150);

#[derive(Clone, Copy, Debug, PartialEq)]
enum When {
    Seconds(Duration),
    Frame(u64),
    /// Since the title got its input (`larp_gpu::pipeline::input_given_at`).
    Input(Duration),
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum What {
    Press(u32, Duration),
    Down(u32),
    Up(u32),
    /// Left (0) or right (1), x, y.
    Stick(usize, f32, f32),
    Trigger(usize, f32),
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct Step {
    when: When,
    what: What,
}

fn button_name(bit: u32) -> &'static str {
    BUTTONS.iter().find(|b| b.1 == bit).map_or("?", |b| b.0)
}

fn side_name(side: usize) -> &'static str {
    if side == 0 { "l" } else { "r" }
}

impl fmt::Display for What {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match *self {
            What::Press(b, held) => write!(f, "press {} {} ms", button_name(b), held.as_millis()),
            What::Down(b) => write!(f, "down {}", button_name(b)),
            What::Up(b) => write!(f, "up {}", button_name(b)),
            What::Stick(s, x, y) => write!(f, "stick {} {x} {y}", side_name(s)),
            What::Trigger(s, v) => write!(f, "trigger {} {v}", side_name(s)),
        }
    }
}

fn when(word: &str) -> Result<When, String> {
    let seconds = |s: &str| {
        s.parse::<f64>()
            .ok()
            .filter(|s| *s >= 0.0)
            .and_then(|s| Duration::try_from_secs_f64(s).ok())
            .ok_or_else(|| format!("bad time `{word}`"))
    };
    if let Some(frame) = word.strip_prefix('f') {
        frame
            .parse()
            .map(When::Frame)
            .map_err(|_| format!("bad frame `{word}`"))
    } else if let Some(given) = word.strip_prefix('i').and_then(|w| w.strip_suffix('s')) {
        seconds(given).map(When::Input)
    } else if let Some(s) = word.strip_suffix('s') {
        seconds(s).map(When::Seconds)
    } else {
        Err(format!(
            "`{word}` is no time (`<seconds>s`, `i<seconds>s` or `f<frame>`)"
        ))
    }
}

/// Whether a step at `when` is due, `elapsed` since the process started,
/// `frame` frames begun and `given` since the title got its input (`None`
/// while it has not).
fn is_due(when: When, elapsed: Duration, frame: u64, given: Option<Duration>) -> bool {
    match when {
        When::Seconds(at) => elapsed >= at,
        When::Frame(at) => frame >= at,
        When::Input(at) => given.is_some_and(|given| given >= at),
    }
}

fn button(word: &str) -> Result<u32, String> {
    BUTTONS
        .iter()
        .find(|b| b.0.eq_ignore_ascii_case(word))
        .map(|b| b.1)
        .ok_or_else(|| format!("unknown button `{word}`"))
}

fn side(word: &str) -> Result<usize, String> {
    match word {
        "l" | "L" => Ok(0),
        "r" | "R" => Ok(1),
        _ => Err(format!("`{word}` is neither l nor r")),
    }
}

fn level(word: &str, low: f32) -> Result<f32, String> {
    word.parse::<f32>()
        .ok()
        .filter(|v| (low..=1.0).contains(v))
        .ok_or_else(|| format!("`{word}` is not a number from {low} to 1"))
}

fn what(words: &[&str]) -> Result<What, String> {
    Ok(match words {
        ["press", b] => What::Press(button(b)?, PRESS),
        ["press", b, ms] => {
            let ms = ms
                .parse::<u64>()
                .ok()
                .filter(|&ms| ms > 0)
                .ok_or_else(|| format!("`{ms}` is no hold in milliseconds"))?;
            What::Press(button(b)?, Duration::from_millis(ms))
        }
        ["down", b] => What::Down(button(b)?),
        ["up", b] => What::Up(button(b)?),
        ["stick", s, x, y] => What::Stick(side(s)?, level(x, -1.0)?, level(y, -1.0)?),
        ["trigger", s, v] => What::Trigger(side(s)?, level(v, 0.0)?),
        _ => return Err("not a step (press, down, up, stick, trigger)".into()),
    })
}

/// The steps of a script, or the first bad line (from 1) and what is wrong.
/// A UTF-8 byte order mark before the first line is skipped.
fn parse(text: &str) -> Result<Vec<Step>, (usize, String)> {
    let mut steps = Vec::new();
    for (i, line) in text.trim_start_matches('\u{FEFF}').lines().enumerate() {
        let line = line.split('#').next().unwrap_or_default();
        let words: Vec<&str> = line.split_whitespace().collect();
        let Some((first, rest)) = words.split_first() else {
            continue;
        };
        let step = when(first).and_then(|when| what(rest).map(|what| Step { when, what }));
        steps.push(step.map_err(|e| (i + 1, e))?);
    }
    Ok(steps)
}

#[cfg(test)]
mod parse_tests {
    use super::{A, What, When, X, is_due, parse};
    use std::time::Duration;

    #[test]
    fn an_i_step_counts_from_the_title_getting_its_input() {
        let steps = parse("i2.5s press A\ni0s down A\n").expect("the script is read");
        assert_eq!(steps[0].when, When::Input(Duration::from_millis(2500)));
        assert_eq!(steps[0].what, What::Press(A, Duration::from_millis(150)));
        assert_eq!(steps[1].when, When::Input(Duration::ZERO));
        for bad in ["i", "is", "i-1s", "ixs", "i5"] {
            assert!(
                parse(&format!("{bad} press A")).is_err(),
                "`{bad}` is refused"
            );
        }

        let at = When::Input(Duration::from_secs(5));
        let long = Duration::from_secs(600);
        // While the title is held at its menu nothing counts, however long.
        assert!(!is_due(at, long, 100_000, None));
        assert!(!is_due(at, long, 100_000, Some(Duration::from_secs(4))));
        assert!(is_due(at, long, 100_000, Some(Duration::from_secs(5))));
        // The other kinds do not look at the hold.
        assert!(is_due(When::Seconds(Duration::from_secs(1)), long, 0, None));
        assert!(is_due(When::Frame(10), Duration::ZERO, 10, None));
    }

    /// PowerShell 5's `-Encoding UTF8` and Notepad's "UTF-8 with BOM" start the file
    /// with a byte order mark; the first step is still read.
    #[test]
    fn a_byte_order_mark_does_not_refuse_the_script() {
        let steps = parse("\u{FEFF}1s press X\r\nf10 down X\r\n").expect("the script is read");
        assert_eq!(steps.len(), 2);
        assert_eq!(steps[0].when, When::Seconds(Duration::from_secs(1)));
        assert_eq!(steps[0].what, What::Press(X, Duration::from_millis(150)));
        assert_eq!(steps[1].when, When::Frame(10));
        // A bad line is still named by its number.
        assert_eq!(parse("\u{FEFF}1s press X\nnope\n").unwrap_err().0, 2);
    }
}

/// The host's input with the script's pad on host slot 0.
struct Scripted {
    host: Box<dyn Source>,
    started: Instant,
    /// Steps still to happen, in file order.
    pending: Vec<Step>,
    buttons: u32,
    /// A press's release: when, and the button.
    releases: Vec<(Instant, u32)>,
    sticks: [Option<(f32, f32)>; 2],
    triggers: [Option<f32>; 2],
    /// Whether the end of the hold has been logged for the `i` steps.
    input_told: bool,
}

impl Scripted {
    /// Brings the script up to now: releases first, so a press made in this
    /// poll is seen down by at least one reading.
    fn advance(&mut self) {
        let now = Instant::now();
        let buttons = &mut self.buttons;
        self.releases.retain(|&(at, bit)| {
            let due = at <= now;
            if due {
                *buttons &= !bit;
            }
            !due
        });
        if self.pending.is_empty() {
            return;
        }
        let elapsed = now.saturating_duration_since(self.started);
        let frame = larp_gpu::frame::current();
        let given =
            larp_gpu::pipeline::input_given_at().map(|at| now.saturating_duration_since(at));
        if given.is_some() && !self.input_told {
            self.input_told = true;
            let waiting = self
                .pending
                .iter()
                .filter(|s| matches!(s.when, When::Input(_)))
                .count();
            if waiting > 0 {
                tracing::info!(
                    waiting,
                    frame,
                    process_age_s = format_args!("{:.1}", elapsed.as_secs_f64()),
                    "input script: the title has its input, `i` steps count from now"
                );
            }
        }
        let due = |s: &Step| is_due(s.when, elapsed, frame, given);
        let (due, left): (Vec<Step>, Vec<Step>) =
            std::mem::take(&mut self.pending).into_iter().partition(due);
        self.pending = left;
        for step in due {
            tracing::debug!(
                "input script: frame {frame}, {:.1} s{}: {}",
                elapsed.as_secs_f64(),
                given.map_or(String::new(), |g| format!(
                    ", {:.1} s since input",
                    g.as_secs_f64()
                )),
                step.what
            );
            // A button's latest step decides when it goes up: a release an
            // earlier press left pending is dropped.
            match step.what {
                What::Press(bit, held) => {
                    self.buttons |= bit;
                    self.releases.retain(|&(_, b)| b != bit);
                    self.releases.push((now + held, bit));
                }
                What::Down(bit) => {
                    self.buttons |= bit;
                    self.releases.retain(|&(_, b)| b != bit);
                }
                What::Up(bit) => {
                    self.buttons &= !bit;
                    self.releases.retain(|&(_, b)| b != bit);
                }
                What::Stick(s, x, y) => self.sticks[s] = (x != 0.0 || y != 0.0).then_some((x, y)),
                What::Trigger(s, v) => self.triggers[s] = (v != 0.0).then_some(v),
            }
        }
    }

    /// The host pad with the script's state on top.
    fn over(&self, pad: PadState) -> PadState {
        let [(left_x, left_y), (right_x, right_y)] = [
            self.sticks[0].unwrap_or((pad.left_x, pad.left_y)),
            self.sticks[1].unwrap_or((pad.right_x, pad.right_y)),
        ];
        PadState {
            buttons: pad.buttons | self.buttons,
            left_trigger: self.triggers[0].unwrap_or(pad.left_trigger),
            right_trigger: self.triggers[1].unwrap_or(pad.right_trigger),
            left_x,
            left_y,
            right_x,
            right_y,
        }
    }
}

impl Source for Scripted {
    fn pad(&mut self, slot: usize) -> Option<PadState> {
        let host = self.host.pad(slot);
        if slot != 0 {
            return host;
        }
        self.advance();
        Some(self.over(host.unwrap_or_default()))
    }
    fn keys(&mut self) -> Vec<super::KeyState> {
        self.host.keys()
    }
    fn rumbler(&self) -> super::Rumbler {
        self.host.rumbler()
    }
}

/// When the process was created; the script's seconds count from it.
fn process_start() -> Instant {
    use std::time::{SystemTime, UNIX_EPOCH};
    use windows_sys::Win32::Foundation::FILETIME;
    use windows_sys::Win32::System::Threading::{GetCurrentProcess, GetProcessTimes};
    let zero = FILETIME {
        dwLowDateTime: 0,
        dwHighDateTime: 0,
    };
    let (mut created, mut exited, mut kernel, mut user) = (zero, zero, zero, zero);
    // SAFETY: our own process and four valid out pointers.
    let ok = unsafe {
        GetProcessTimes(
            GetCurrentProcess(),
            &mut created,
            &mut exited,
            &mut kernel,
            &mut user,
        )
    };
    let now = Instant::now();
    // FILETIME: 100 ns units since 1601, 11,644,473,600 s before 1970.
    let created = (u64::from(created.dwHighDateTime) << 32) | u64::from(created.dwLowDateTime);
    let created = Duration::from_nanos(created.saturating_mul(100));
    let since_1601 = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        + Duration::from_secs(11_644_473_600);
    let start = since_1601
        .checked_sub(created)
        .filter(|_| ok != 0 && created != Duration::ZERO)
        .and_then(|age| now.checked_sub(age));
    match start {
        Some(start) => start,
        None => {
            tracing::warn!("input script: no process start time; seconds count from now");
            now
        }
    }
}

/// The host's input, with the script `LARP_INPUT_SCRIPT` names played on
/// slot 0; the host's alone when it is unset, unreadable or has a bad line.
pub(super) fn wrap(host: Box<dyn Source>) -> Box<dyn Source> {
    let Some(path) = std::env::var_os("LARP_INPUT_SCRIPT").filter(|p| !p.is_empty()) else {
        return host;
    };
    let path = std::path::PathBuf::from(path);
    let text = match std::fs::read_to_string(&path) {
        Ok(text) => text,
        Err(e) => {
            tracing::warn!(path = %path.display(), %e, "input script: not read, none is played");
            return host;
        }
    };
    match parse(&text) {
        Ok(steps) => {
            let started = process_start();
            tracing::info!(
                path = %path.display(),
                steps = steps.len(),
                after_input = steps.iter().filter(|s| matches!(s.when, When::Input(_))).count(),
                process_age_s = format_args!("{:.1}", started.elapsed().as_secs_f64()),
                "input script: played on pad slot 0, which is connected from now on"
            );
            Box::new(Scripted {
                host,
                started,
                pending: steps,
                buttons: 0,
                releases: Vec::new(),
                sticks: [None; 2],
                triggers: [None; 2],
                input_told: false,
            })
        }
        Err((line, e)) => {
            tracing::warn!(path = %path.display(), line, "input script: refused, none is played: {e}");
            host
        }
    }
}

/// Pad slot 0 as a recording keeps it: buttons, then sticks (left x, y,
/// right x, y) and triggers (left, right) in twentieths, so a resting
/// stick's noise is no change.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct Kept {
    buttons: u32,
    axes: [i32; 6],
}

fn twentieths(v: f32) -> i32 {
    // Within -20..=20 after the clamp: the cast cannot truncate.
    (v.clamp(-1.0, 1.0) * 20.0).round() as i32
}

impl Kept {
    fn of(pad: PadState) -> Self {
        Self {
            buttons: pad.buttons,
            axes: [
                pad.left_x,
                pad.left_y,
                pad.right_x,
                pad.right_y,
                pad.left_trigger,
                pad.right_trigger,
            ]
            .map(twentieths),
        }
    }
}

/// The script steps, at `when`, that take a pad from `was` to `now`.
fn changes(when: &str, was: Kept, now: Kept) -> Vec<String> {
    let level = |v: i32| v as f32 / 20.0;
    let mut steps = Vec::new();
    for &(name, bit) in &BUTTONS {
        match (was.buttons & bit != 0, now.buttons & bit != 0) {
            (false, true) => steps.push(format!("{when} down {name}")),
            (true, false) => steps.push(format!("{when} up {name}")),
            _ => {}
        }
    }
    for side in 0..2 {
        let (x, y) = (2 * side, 2 * side + 1);
        if (was.axes[x], was.axes[y]) != (now.axes[x], now.axes[y]) {
            let (x, y) = (level(now.axes[x]), level(now.axes[y]));
            steps.push(format!("{when} stick {} {x} {y}", side_name(side)));
        }
        let t = 4 + side;
        if was.axes[t] != now.axes[t] {
            steps.push(format!("{when} trigger {} {}", side_name(side), level(now.axes[t])));
        }
    }
    steps
}

/// The host's input, with pad slot 0 written down as `LARP_INPUT_SCRIPT`
/// steps: `i` steps once the title has its input, process seconds before.
struct Recorded {
    host: Box<dyn Source>,
    started: Instant,
    out: std::io::BufWriter<std::fs::File>,
    last: Kept,
}

impl Recorded {
    fn note(&mut self, now: Kept) {
        if now == self.last {
            return;
        }
        let at = Instant::now();
        let when = match larp_gpu::pipeline::input_given_at() {
            Some(given) => format!("i{:.2}s", at.saturating_duration_since(given).as_secs_f64()),
            None => format!("{:.2}s", at.saturating_duration_since(self.started).as_secs_f64()),
        };
        let mut lines = changes(&when, self.last, now).join("\n");
        lines.push('\n');
        self.last = now;
        use std::io::Write;
        // Flushed at once: the recording must survive the process ending.
        if let Err(e) = self.out.write_all(lines.as_bytes()).and_then(|()| self.out.flush()) {
            tracing::warn!(%e, "input recording: a step was not written");
        }
    }
}

impl Source for Recorded {
    fn pad(&mut self, slot: usize) -> Option<PadState> {
        let pad = self.host.pad(slot);
        if slot == 0 {
            self.note(pad.map(Kept::of).unwrap_or_default());
        }
        pad
    }
    fn keys(&mut self) -> Vec<super::KeyState> {
        self.host.keys()
    }
    fn rumbler(&self) -> super::Rumbler {
        self.host.rumbler()
    }
}

/// The host's input, recorded to the file `LARP_LOG_INPUT` names as a
/// script `LARP_INPUT_SCRIPT` plays back; the host's alone when it is unset
/// or the file cannot be made.
pub(super) fn record(host: Box<dyn Source>) -> Box<dyn Source> {
    let Some(path) = std::env::var_os("LARP_LOG_INPUT").filter(|p| !p.is_empty()) else {
        return host;
    };
    let path = std::path::PathBuf::from(path);
    match std::fs::File::create(&path) {
        Ok(file) => {
            tracing::info!(path = %path.display(), "input recording: pad slot 0 is written down as script steps");
            let mut out = std::io::BufWriter::new(file);
            use std::io::Write;
            let _ = writeln!(out, "# Recorded pad slot 0: `i` steps count from when the title got its input.");
            Box::new(Recorded { host, started: process_start(), out, last: Kept::default() })
        }
        Err(e) => {
            tracing::warn!(path = %path.display(), %e, "input recording: file not made, nothing is recorded");
            host
        }
    }
}

#[cfg(test)]
mod record_tests {
    use super::{A, B, Kept, What, When, changes, parse};
    use std::time::Duration;

    /// What a recording writes is a script that plays the same changes back.
    #[test]
    fn a_recording_reads_back_as_the_same_steps() {
        let rest = Kept::default();
        let moved = Kept { buttons: A | B, axes: [20, -10, 0, 1, 20, 0] };
        let text = changes("i1.25s", rest, moved).join("\n");
        let steps = parse(&text).expect("a recording is a valid script");
        let at = When::Input(Duration::from_millis(1250));
        let whats: Vec<What> = steps.iter().inspect(|s| assert_eq!(s.when, at)).map(|s| s.what).collect();
        assert_eq!(
            whats,
            [
                What::Down(A),
                What::Down(B),
                What::Stick(0, 1.0, -0.5),
                What::Trigger(0, 1.0),
                What::Stick(1, 0.0, 0.05),
            ]
        );
        // Back at rest: the buttons go up and the sticks are handed back.
        let back = parse(&changes("2s", moved, rest).join("\n")).expect("valid");
        assert!(back.contains(&super::Step { when: When::Seconds(Duration::from_secs(2)), what: What::Up(A) }));
        assert!(back.contains(&super::Step { when: When::Seconds(Duration::from_secs(2)), what: What::Stick(0, 0.0, 0.0) }));
        // No change, no step.
        assert!(changes("3s", moved, moved).is_empty());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct NoPad;

    impl Source for NoPad {
        fn pad(&mut self, _: usize) -> Option<PadState> {
            None
        }
        fn keys(&mut self) -> Vec<super::super::KeyState> {
            Vec::new()
        }
        fn rumbler(&self) -> super::super::Rumbler {
            Box::new(|_, _, _| {})
        }
    }

    fn scripted(text: &str) -> Scripted {
        Scripted {
            host: Box::new(NoPad),
            started: Instant::now(),
            pending: parse(text).unwrap(),
            buttons: 0,
            releases: Vec::new(),
            sticks: [None; 2],
            triggers: [None; 2],
            input_told: false,
        }
    }

    #[test]
    fn a_held_button_outlasts_an_earlier_press_of_it() {
        // `down` holds the button until an `up`: the release a `press` of the
        // same button left pending must not let it go.
        let mut s = scripted("0s press A 1\n0s down A\n");
        s.advance();
        std::thread::sleep(Duration::from_millis(20));
        s.advance();
        assert_eq!(s.buttons & A, A);

        // A second press holds the button for its own time from when it is made.
        let mut s = scripted("0s press B 1\n0s press B 10000\n");
        s.advance();
        std::thread::sleep(Duration::from_millis(20));
        s.advance();
        assert_eq!(s.buttons & B, B);
    }
}
