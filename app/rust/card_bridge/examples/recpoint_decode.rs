//! Exercise the production AVO decoder against a locally supplied recording.
use std::path::PathBuf;
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut paths = std::env::args_os().skip(1).map(PathBuf::from);
    let input = paths.next().ok_or("missing source AVO path")?;
    let output = paths.next().ok_or("missing destination WAV path")?;
    let result = reai_recpoint_sdk::audio::decode_avo(&input, &output)?;
    println!("{} samples, {:.3}s", result.samples, result.duration_secs);
    Ok(())
}
