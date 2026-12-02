//! REC-NOTE9 .AVO files contain fixed 160-byte, 20 ms Opus packets.
use reai_ext_sdk::{
    audio::{AudioTranscodeReport, OpusLiveDecoder},
    SdkError,
};
use std::{
    fs::{self, File, OpenOptions},
    io::{BufReader, BufWriter, Read, Write},
    path::Path,
};
use uuid::Uuid;

pub fn decode_avo(source: &Path, output: &Path) -> Result<AudioTranscodeReport, SdkError> {
    let source = File::open(source)?;
    let bytes = source.metadata()?.len();
    if bytes == 0 || bytes % 160 != 0 {
        return Err(SdkError::Protocol("RECPOINT 文件为空或末包不完整".into()));
    }
    let pcm_bytes = u32::try_from(bytes / 160 * 640)
        .ok()
        .filter(|n| *n <= u32::MAX - 36)
        .ok_or_else(|| SdkError::Protocol("录音超过 WAV 长度上限".into()))?;
    let parent = output
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    fs::create_dir_all(parent)?;
    let temp = parent.join(format!(".recpoint-{}.part", Uuid::new_v4()));
    let file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&temp)?;
    let result = (|| -> Result<(), SdkError> {
        let mut writer = BufWriter::new(file);
        writer.write_all(b"RIFF")?;
        writer.write_all(&(pcm_bytes + 36).to_le_bytes())?;
        writer
            .write_all(b"WAVEfmt \x10\0\0\0\x01\0\x01\0\x80\x3e\0\0\0\x7d\0\0\x02\0\x10\0data")?;
        writer.write_all(&pcm_bytes.to_le_bytes())?;
        let mut decoder = OpusLiveDecoder::new_16k_mono()?;
        let mut reader = BufReader::new(source);
        let mut packet = [0; 160];
        for _ in 0..bytes / 160 {
            reader.read_exact(&mut packet)?;
            let pcm = decoder.decode_packet(&packet)?;
            if pcm.len() != 320 {
                return Err(SdkError::Protocol("RECPOINT 音频包时长异常".into()));
            }
            for value in pcm {
                writer.write_all(&value.to_le_bytes())?;
            }
        }
        if reader.read(&mut packet)? != 0 {
            return Err(SdkError::Protocol("录音文件仍在变化".into()));
        }
        writer.flush()?;
        drop(writer);
        fs::rename(&temp, output)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result?;
    Ok(AudioTranscodeReport {
        sample_rate: 16_000,
        channels: 1,
        samples: pcm_bytes as usize / 2,
        duration_secs: f64::from(pcm_bytes) / 32_000.0,
    })
}
