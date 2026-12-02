//! Local file service of an already provisioned REC-NOTE9.
use super::*;
use std::{
    collections::BTreeMap,
    path::Path,
    sync::atomic::{AtomicU32, Ordering},
};
use tokio::io::AsyncWriteExt;

static REQUEST_ID: AtomicU32 = AtomicU32::new(1);

impl Session {
    async fn write_frame(&self, data: &[u8]) -> Result<(), SdkError> {
        timeout(
            DEADLINE,
            self.p.write(&self.tx, data, WriteType::WithResponse),
        )
        .await
        .map_err(|_| SdkError::Timeout("RECPOINT write".into()))?
        .map_err(ble)
    }
    pub(super) async fn directory(&self) -> Result<Vec<SdkFileEntry>, SdkError> {
        let _guard = self.requests.lock().await;
        let status = self.exchange(3, &[]).await?;
        let recording = status.get(3..5).ok_or_else(|| invalid("录音状态"))?;
        if recording == [3, 16] {
            return Err(SdkError::Protocol("RECPOINT 正在录音，请用机身按键停录并保存后再同步".into()));
        }
        let id = REQUEST_ID.fetch_add(1, Ordering::Relaxed).to_le_bytes();
        let mut replies = self.frames.subscribe();
        let request = [&[1, 26, 0][..], &id, &2020u32.to_le_bytes(), &[0]].concat();
        self.write_frame(&request).await?;
        timeout(Duration::from_secs(20), async {
            let mut files = BTreeMap::new();
            let mut expected = None;
            loop {
                let f = replies
                    .recv()
                    .await
                    .map_err(|e| SdkError::Ble(e.to_string()))?;
                if !f.starts_with(&request[..7]) {
                    continue;
                }
                let total = u16::from_le_bytes(
                    f.get(7..9)
                        .ok_or_else(|| invalid("目录"))?
                        .try_into()
                        .unwrap(),
                ) as usize;
                if expected.replace(total).is_some_and(|n| n != total) {
                    return Err(invalid("目录变化"));
                }
                if total != 0 {
                    let rows = f.get(11..).ok_or_else(|| invalid("目录分页"))?;
                    if rows.is_empty() || rows.len() % 10 != 0 {
                        return Err(invalid("目录长度"));
                    }
                    for row in rows.chunks_exact(10) {
                        let session = u32::from_le_bytes(row[..4].try_into().unwrap());
                        let size = u32::from_le_bytes(row[4..8].try_into().unwrap());
                        if let Some(old) = files.insert(session, size) {
                            if old != size {
                                return Err(invalid("文件大小变化"));
                            }
                        }
                    }
                }
                if files.len() > total {
                    return Err(invalid("目录计数"));
                }
                if files.len() == total {
                    break;
                }
            }
            Ok(files
                .into_iter()
                .map(|(id, size)| SdkFileEntry {
                    name: format!("{id}.avo"),
                    size: size.into(),
                    index: None,
                    created_at: Some(id.into()),
                    session: Some(id.to_string()),
                    seq: None,
                    start_at: Some(id.into()),
                    synced: None,
                })
                .collect())
        })
        .await
        .map_err(|_| SdkError::Timeout("RECPOINT 文件目录".into()))?
    }
    pub(super) async fn fetch(&self, name: &str, dir: &str) -> Result<SdkSavedFile, SdkError> {
        let entry = self
            .directory()
            .await?
            .into_iter()
            .find(|f| f.name == name)
            .ok_or_else(|| invalid("目录中没有该录音"))?;
        let id: u32 = name
            .trim_end_matches(".avo")
            .parse()
            .map_err(|_| invalid("会话"))?;
        let length = entry.size as u32;
        if length == 0 || length % 160 != 0 {
            return Err(invalid("录音未完成"));
        }
        let _guard = self.requests.lock().await;
        let mut replies = self.frames.subscribe();
        let dir = Path::new(dir);
        tokio::fs::create_dir_all(dir).await?;
        let path = dir.join(name);
        let temp = dir.join(format!(".recpoint-{}.part", Uuid::new_v4()));
        let output = tokio::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temp)
            .await?;
        let mut output = tokio::io::BufWriter::new(output);
        let result = async {
            let session = id.to_le_bytes();
            let cmd = [
                &[1, 28, 0][..],
                &session,
                &0u32.to_le_bytes(),
                &length.to_le_bytes(),
            ]
            .concat();
            self.write_frame(&cmd).await?;
            let mut offset = 0u32;
            while offset < length {
                let f = timeout(DEADLINE, async {
                    loop {
                        let f = replies
                            .recv()
                            .await
                            .map_err(|e| SdkError::Ble(e.to_string()))?;
                        if f.first() == Some(&2) && f.get(1..5) == Some(&session) {
                            return Ok::<_, SdkError>(f);
                        }
                    }
                })
                .await
                .map_err(|_| SdkError::Timeout("RECPOINT 文件块".into()))??;
                let pos = u32::from_le_bytes(
                    f.get(5..9)
                        .ok_or_else(|| invalid("文件块"))?
                        .try_into()
                        .unwrap(),
                );
                let tail = f.get(9..).ok_or_else(|| invalid("文件块长度"))?;
                // Firmware variants encode the payload length as u8 or u16 LE.
                let data = match tail {
                    [lo, hi, data @ ..]
                        if u16::from_le_bytes([*lo, *hi]) as usize == data.len() =>
                    {
                        data
                    }
                    [n, data @ ..] if *n as usize == data.len() => data,
                    _ => return Err(invalid("文件块长度")),
                };
                let end = pos
                    .checked_add(data.len() as u32)
                    .ok_or_else(|| invalid("文件偏移"))?;
                if end <= offset {
                    continue;
                }
                if pos != offset || end > length || data.is_empty() {
                    return Err(invalid("文件偏移"));
                }
                output.write_all(data).await?;
                offset = end;
            }
            output.flush().await?;
            drop(output);
            tokio::fs::rename(&temp, &path).await?;
            Ok::<_, SdkError>(())
        }
        .await;
        if let Err(e) = result {
            let _ = tokio::fs::remove_file(temp).await;
            return Err(e);
        }
        Ok(SdkSavedFile {
            path,
            bytes_written: entry.size,
            original_name: name.into(),
            device_name: Some(self.name.clone()),
            start_at: entry.start_at,
            time_synced: None,
            parts: vec![],
        })
    }
}
