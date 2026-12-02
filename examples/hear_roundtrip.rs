//! Speaks a phrase with Kokoro and hears it again with Parakeet v3, both from
//! model folders given on the command line:
//! `hear_roundtrip <kokoro folder> <asr folder> <download: 0|1> <voice> <text>...`.

use fluidaudio_rs::{FluidAudio, KokoroComputeUnits, ASR_RATE_HZ, KOKORO_RATE_HZ};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().collect();
    let (voices, asr, download, voice) = (&args[1], &args[2], &args[3] == "1", &args[4]);
    println!(
        "asr models there before: {}",
        FluidAudio::asr_models_exist_in(asr)
    );
    let audio = FluidAudio::new()?;
    audio.init_kokoro_in(voices, voice, "en-us", KokoroComputeUnits::Default)?;
    let start = std::time::Instant::now();
    audio.init_asr_in(asr, download)?;
    println!("asr loaded in {:?}", start.elapsed());
    for text in &args[5..] {
        let spoken = audio.synthesize_kokoro_samples(text, voice, 1.0)?;
        // From 24 kHz to 16 kHz by linear interpolation.
        let ratio = f64::from(KOKORO_RATE_HZ) / f64::from(ASR_RATE_HZ);
        let out_len = (spoken.len() as f64 / ratio) as usize;
        let samples: Vec<f32> = (0..out_len)
            .map(|i| {
                let at = i as f64 * ratio;
                let (a, frac) = (at.floor() as usize, at.fract() as f32);
                let x = |k: usize| f32::from(*spoken.get(k).unwrap_or(&0)) / 32_768.0;
                x(a) * (1.0 - frac) + x(a + 1) * frac
            })
            .collect();
        let start = std::time::Instant::now();
        let heard = audio.transcribe_samples(&samples)?;
        println!(
            "{:>3} ms {:.3} | {} | {}",
            start.elapsed().as_millis(),
            heard.confidence,
            text,
            heard.text
        );
    }
    Ok(())
}
