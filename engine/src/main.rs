//! maprisma-chords-engine: audio engine of Maprisma Chords.
//!
//! A long-running child process speaking JSON lines on stdin/stdout
//! (see README.md). It exits when stdin closes, on `quit`, or when the
//! parent process dies (PR_SET_PDEATHSIG).

mod analysis;
mod capture;
mod decode;
mod engine;
mod fsutil;
mod mixer;
mod player;
mod protocol;
mod rhythm;
mod tone;
mod tuner;
mod wsola;
mod youtube;

use protocol::{EngineError, ErrorCode, Line, MAX_LINE, Out, error_reply, read_bounded_line};
use serde_json::Value;
use std::io::BufReader;

/// Ask the kernel to kill us when the parent dies; exit at once if the
/// parent is already gone.
fn die_with_parent() {
    #[cfg(target_os = "linux")]
    // SAFETY: plain prctl/getppid syscalls without pointers.
    unsafe {
        let parent = libc::getppid();
        libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM as libc::c_ulong, 0, 0, 0);
        if libc::getppid() != parent {
            std::process::exit(0);
        }
    }
}

fn main() {
    if std::env::args().any(|a| a == "--version" || a == "-V") {
        println!("maprisma-chords-engine {}", engine::VERSION);
        return;
    }
    die_with_parent();
    let out = Out::stdout();
    let engine = engine::Engine::new(out.clone());
    let mut stdin = BufReader::new(std::io::stdin().lock());
    loop {
        match read_bounded_line(&mut stdin, MAX_LINE) {
            Ok(Line::Text(line)) => {
                if let engine::Control::Quit = engine.handle_line(&line) {
                    break;
                }
            }
            Ok(Line::TooLong) => out.send(error_reply(
                &Value::Null,
                &EngineError::new(ErrorCode::BadRequest, format!("line longer than {MAX_LINE} bytes")),
            )),
            Ok(Line::Eof) | Err(_) => break,
        }
    }
    // Release the microphone (tuner), the reference-tone and rhythm outputs.
    engine.shutdown();
    // Remove half-written downloads / recordings before leaving.
    fsutil::cleanup_all();
    std::process::exit(0);
}
