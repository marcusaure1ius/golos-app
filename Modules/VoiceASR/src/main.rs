//! Точка входа sidecar. Аргументы: `--audio-path <path>`. Читает stdin построчно,
//! audio-path — открывает путь как FIFO/файл и читает Int16 LE сэмплы.
//! Пишет в stdout JSON-lines.
//!
//! Почему path а не fd: macOS `Process` (NSTask) использует `posix_spawn` с
//! `POSIX_SPAWN_CLOEXEC_DEFAULT`, который закрывает все fd не из явного
//! `addinherit_np` списка — даже если родитель снял `FD_CLOEXEC`. Process не
//! даёт доступа к этому списку, поэтому fd 3 в child всегда оказывался невалидным.
//! Передача path обходит это: child открывает FIFO сам.

use anyhow::{Context, Result};
use clap::Parser;
use golos_asr::audio::read_samples_le;
use golos_asr::protocol::{Request, Response};
use golos_asr::session::Session;
use std::fs::File;
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{sync_channel, Receiver, SyncSender};
use std::time::{Duration, Instant};
use std::sync::{Arc, Mutex};
use std::thread;

#[derive(Parser, Debug)]
#[command(version, about = "GigaAM-v3 transcription sidecar for golos.app")]
struct Args {
    /// Путь к FIFO с бинарным потоком PCM (Int16 LE, 16kHz mono).
    #[arg(long)]
    audio_path: PathBuf,
}

const AUDIO_CHUNK_SAMPLES: usize = 1600; // ~100ms @16kHz
const _: () = assert!(AUDIO_CHUNK_SAMPLES > 0);

fn main() -> Result<()> {
    init_logging();
    let args = Args::parse();
    tracing::info!("golos-asr starting (audio_path={:?})", args.audio_path);

    // 1. Стандартный output — наш канал ответов. Заворачиваем в Mutex,
    //    чтобы оба треда (main и audio-reader) могли писать.
    let stdout = Arc::new(Mutex::new(std::io::stdout()));
    write_response(&stdout, &Response::Hello {
        version: env!("CARGO_PKG_VERSION").into(),
    })?;

    // 2. Сессия + общий ресурс между audio thread и control loop.
    let session = Arc::new(Mutex::new(Session::new()?));
    let samples_read = Arc::new(AtomicU64::new(0));

    // Канал, куда audio thread шлёт уведомление каждый раз, когда счётчик увеличился.
    let (samples_tx, samples_rx) = sync_channel::<()>(1);

    // 3. Отдельный тред читает audio-path (FIFO) и пушит сэмплы в Session::feed_samples.
    let audio_session = Arc::clone(&session);
    let audio_counter = Arc::clone(&samples_read);
    let audio_path = args.audio_path.clone();
    thread::spawn(move || {
        if let Err(e) = audio_reader_loop(&audio_path, audio_session, audio_counter, samples_tx) {
            tracing::error!("audio reader exited with error: {:#}", e);
        }
    });

    // 4. Основной цикл — читаем stdin построчно, обрабатываем control messages.
    let stdin = std::io::stdin();
    let reader = BufReader::new(stdin.lock());
    for line in reader.lines() {
        let line = line.context("read stdin line")?;
        if line.trim().is_empty() { continue; }

        let req: Request = match serde_json::from_str(&line) {
            Ok(r) => r,
            Err(e) => {
                write_response(&stdout, &Response::Error {
                    id: None,
                    kind: "bad_request".into(),
                    message: format!("invalid JSON: {}", e),
                })?;
                continue;
            }
        };

        let is_shutdown = matches!(req, Request::Shutdown { .. });

        // Если BeginSession — сбрасываем счётчик сэмплов перед новой сессией.
        if matches!(req, Request::BeginSession { .. }) {
            samples_read.store(0, Ordering::SeqCst);
        }

        // Both commands delimit utterances. Do not finalize a truncated tail,
        // and never acknowledge cancellation while PCM is still in flight.
        if let Request::EndSession { id, samples_total } | Request::Cancel { id, samples_total } = req {
            if !received_exactly(&samples_read, &samples_rx, samples_total, Duration::from_millis(1200)) {
                write_response(&stdout, &Response::Error {
                    id: Some(id),
                    kind: "incomplete_audio".to_string(),
                    message: "PCM boundary not confirmed".to_string(),
                })?;
                // A late FIFO read could otherwise contaminate the next session.
                break;
            }
        }

        let resp = {
            let mut s = session.lock().expect("session mutex poisoned");
            s.handle(req)
        };
        write_response(&stdout, &resp)?;
        if is_shutdown { break; }
    }

    tracing::info!("golos-asr exiting");
    Ok(())
}

fn received_exactly(
    counter: &AtomicU64,
    wake: &Receiver<()>,
    expected: u64,
    timeout: Duration,
) -> bool {
    let deadline = Instant::now() + timeout;
    loop {
        let read = counter.load(Ordering::SeqCst);
        if read >= expected {
            return read == expected;
        }
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() || wake.recv_timeout(left).is_err() {
            return counter.load(Ordering::SeqCst) == expected;
        }
    }
}

fn audio_reader_loop(
    path: &std::path::Path,
    session: Arc<Mutex<Session>>,
    counter: Arc<AtomicU64>,
    notify: SyncSender<()>,
) -> Result<()> {
    // open(2) на FIFO для чтения блокируется, пока writer (Swift) не откроет свой конец.
    // Swift открывает с O_RDWR, поэтому read-конец сразу становится доступен.
    let mut file = File::open(path)
        .with_context(|| format!("open audio fifo {:?}", path))?;
    tracing::info!("audio fifo opened: {:?}", path);
    let mut buf = vec![0i16; AUDIO_CHUNK_SAMPLES];
    loop {
        let n = read_samples_le(&mut file, &mut buf).context("read audio fifo")?;
        if n == 0 {
            tracing::info!("audio fifo EOF");
            return Ok(());
        }
        {
            let mut s = session.lock().expect("session mutex poisoned");
            s.feed_samples(&buf[..n]);
        }
        counter.fetch_add(n as u64, Ordering::SeqCst);
        let _ = notify.try_send(()); // Coalesce wake-ups. The counter is authoritative.
    }
}

fn write_response(
    stdout: &Arc<Mutex<std::io::Stdout>>,
    resp: &Response,
) -> Result<()> {
    let line = resp.to_line();
    let mut out = stdout.lock().expect("stdout mutex poisoned");
    out.write_all(line.as_bytes()).context("write stdout")?;
    out.flush().context("flush stdout")?;
    Ok(())
}

fn init_logging() {
    use tracing_subscriber::EnvFilter;
    tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_env_filter(EnvFilter::try_from_env("GOLOS_ASR_LOG")
            .unwrap_or_else(|_| EnvFilter::new("info")))
        .init();
}


#[cfg(test)]
mod boundary_tests {
    use super::*;

    #[test]
    fn a_stale_wakeup_does_not_acknowledge_missing_pcm() {
        let (signal, ready) = sync_channel(1);
        let counter = AtomicU64::new(0);
        signal.send(()).unwrap();
        assert!(!received_exactly(&counter, &ready, 2, Duration::from_millis(4)));
        counter.store(3, Ordering::SeqCst);
        assert!(!received_exactly(&counter, &ready, 2, Duration::from_millis(4)));
        assert!(received_exactly(&counter, &ready, 3, Duration::ZERO));
    }

    #[test]
    fn last_samples_may_arrive_after_the_control_command() {
        let (signal, ready) = sync_channel(1);
        let counter = Arc::new(AtomicU64::new(1600));
        let audio = counter.clone();
        let reader = thread::spawn(move || {
            thread::sleep(Duration::from_millis(5));
            audio.fetch_add(23, Ordering::SeqCst);
            signal.send(()).unwrap();
        });
        assert!(received_exactly(&counter, &ready, 1623, Duration::from_secs(1)));
        reader.join().unwrap();
    }

    #[test]
    fn an_interrupted_reader_must_not_approve_cancellation() {
        let (signal, ready) = sync_channel(1);
        let counter = AtomicU64::new(2);
        drop(signal);
        assert!(!received_exactly(&counter, &ready, 3, Duration::from_secs(1)));
    }
}
