//! Bench-раннер для моделей-кандидатов из фазы 1 (сравнение с baseline).
//!
//! Прогоняет ONNX-модель через `transcribe-rs` по нашему корпусу и пишет гипотезы
//! в формате `Hypothesis` из golos-bench — их считает тот же `Scorer`, значит цифры
//! сравнимы с baseline нашего GigaAM. Постобработки нет: это «сырой» выход модели
//! (аналог конфигурации `raw`).
//!
//! Запуск:
//!     bench_model --model parakeet --model-dir <dir> --manifest bench/manifest.jsonl \
//!                 --out bench/results/hypotheses-parakeet.jsonl

use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::time::Instant;

use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use transcribe_rs::onnx::gigaam::GigaAMModel;
use transcribe_rs::onnx::parakeet::ParakeetModel;
use transcribe_rs::onnx::Quantization;
use transcribe_rs::{SpeechModel, TranscribeOptions};

/// Запись манифеста. Читаем только то, что нужно раннеру.
#[derive(Deserialize)]
struct ManifestEntry {
    id: String,
    wav: String,
}

/// Формат гипотезы — ровно как у golos-bench, чтобы Scorer не различал источник.
#[derive(Serialize)]
struct Hypothesis {
    id: String,
    text: String,
    ms: u64,
    config: String,
    #[serde(rename = "audioMs")]
    audio_ms: u64,
}

/// Абстракция над разными архитектурами: грузим и транскрибируем единообразно.
enum Model {
    Parakeet(ParakeetModel),
    GigaAM(GigaAMModel),
}

impl Model {
    fn load(kind: &str, dir: &Path) -> Result<Self> {
        let q = Quantization::default();
        Ok(match kind {
            "parakeet" => Model::Parakeet(
                ParakeetModel::load(dir, &q).context("load Parakeet")?,
            ),
            "gigaam" => Model::GigaAM(GigaAMModel::load(dir, &q).context("load GigaAM")?),
            other => bail!("неизвестная модель: {other} (ожидалось parakeet|gigaam)"),
        })
    }

    fn transcribe(&mut self, samples: &[f32]) -> Result<String> {
        let opts = TranscribeOptions::default();
        let text = match self {
            Model::Parakeet(m) => m.transcribe(samples, &opts)?.text,
            Model::GigaAM(m) => m.transcribe(samples, &opts)?.text,
        };
        Ok(text)
    }
}

fn arg(flag: &str) -> Option<String> {
    let args: Vec<String> = std::env::args().collect();
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1).cloned())
}

fn main() -> Result<()> {
    let kind = arg("--model").context("нужен --model parakeet|gigaam")?;
    let model_dir = PathBuf::from(arg("--model-dir").context("нужен --model-dir")?);
    let manifest = PathBuf::from(arg("--manifest").context("нужен --manifest")?);
    let out = PathBuf::from(arg("--out").context("нужен --out")?);

    // Корень bench/ — от расположения манифеста, чтобы резолвить относительные wav-пути.
    let bench_dir = manifest.parent().unwrap_or(Path::new(".")).to_path_buf();

    eprintln!("загружаю модель {kind} из {}", model_dir.display());
    let mut model = Model::load(&kind, &model_dir)?;

    let entries: Vec<ManifestEntry> = {
        let file = std::fs::File::open(&manifest)
            .with_context(|| format!("не открыть манифест {}", manifest.display()))?;
        BufReader::new(file)
            .lines()
            .filter_map(|l| l.ok())
            .filter(|l| !l.trim().is_empty())
            .map(|l| serde_json::from_str(&l).context("парсинг строки манифеста"))
            .collect::<Result<_>>()?
    };

    eprintln!("транскрибирую {} записей …", entries.len());
    let mut hypotheses = Vec::with_capacity(entries.len());
    for (i, e) in entries.iter().enumerate() {
        let wav = bench_dir.join(&e.wav);
        let samples = transcribe_rs::audio::read_wav_samples(&wav)
            .with_context(|| format!("чтение {}", wav.display()))?;
        // 16 kHz mono f32: мс = число сэмплов / 16.
        let audio_ms = (samples.len() as u64) * 1000 / 16000;

        let started = Instant::now();
        let text = model.transcribe(&samples)?;
        let ms = started.elapsed().as_millis() as u64;

        hypotheses.push(Hypothesis {
            id: e.id.clone(),
            text,
            ms,
            config: kind.clone(),
            audio_ms,
        });
        eprint!("\r  {}/{}", i + 1, entries.len());
    }
    eprintln!();

    let mut f = std::fs::File::create(&out)
        .with_context(|| format!("создать {}", out.display()))?;
    for h in &hypotheses {
        writeln!(f, "{}", serde_json::to_string(h)?)?;
    }
    eprintln!("готово: {} гипотез → {}", hypotheses.len(), out.display());
    Ok(())
}
