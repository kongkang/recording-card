//! Limitless Pendant (`LSPT01`) ECDH P-256 + HKDF-SHA256 + AES-128-GCM 音频加解密工具。

use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes128Gcm, Nonce};
use hkdf::Hkdf;
use p256::ecdh::diffie_hellman;
use p256::elliptic_curve::sec1::ToEncodedPoint;
use p256::{PublicKey, SecretKey};
use rand_core::OsRng;
use reai_ext_sdk::SdkError;
use sha2::Sha256;

#[derive(Clone)]
pub struct AudioKeySet {
    pub server_pub_sec1: Vec<u8>,
    pub aes_key: [u8; 16],
}

/// 生成新的服务端 P-256 密钥对并通过 Pendant 公钥（未压缩 SEC1 65B）派生 16 字节 AES-128-GCM 密钥。
pub fn derive_keyset_from_pendant_pubkey(pendant_pub_sec1: &[u8]) -> Result<AudioKeySet, SdkError> {
    let pendant_pub = PublicKey::from_sec1_bytes(pendant_pub_sec1)
        .map_err(|e| SdkError::Protocol(format!("解析 Pendant 公钥失败: {e}")))?;
    let server_priv = SecretKey::random(&mut OsRng);
    let server_pub_sec1 = server_priv
        .public_key()
        .to_encoded_point(false)
        .as_bytes()
        .to_vec();
    let shared = diffie_hellman(server_priv.to_nonzero_scalar(), pendant_pub.as_affine());
    let hk = Hkdf::<Sha256>::new(None, shared.raw_secret_bytes());
    let mut aes_key = [0u8; 16];
    hk.expand(&[], &mut aes_key)
        .map_err(|_| SdkError::Protocol("HKDF 派生 Pendant AES 密钥失败".into()))?;
    Ok(AudioKeySet {
        server_pub_sec1,
        aes_key,
    })
}

/// 解密 `EncryptedBytes`（12B nonce + ciphertext + 16B GCM tag），返回拼接好的裸 Opus 字节及按 `packet_offsets` 切分后的单帧列表。
pub fn decrypt_opus_chunk(
    aes_key: &[u8; 16],
    nonce: &[u8],
    ciphertext: &[u8],
    tag: &[u8],
    packet_offsets: &[i32],
) -> Result<Vec<Vec<u8>>, SdkError> {
    if nonce.len() != 12 {
        return Err(SdkError::Protocol(format!(
            "Pendant AES-GCM nonce 长度非法: {}",
            nonce.len()
        )));
    }
    if tag.len() != 16 {
        return Err(SdkError::Protocol(format!(
            "Pendant AES-GCM tag 长度非法: {}",
            tag.len()
        )));
    }
    let cipher = Aes128Gcm::new_from_slice(aes_key)
        .map_err(|e| SdkError::Protocol(format!("初始化 AES-128-GCM 失败: {e}")))?;
    let mut combined = Vec::with_capacity(ciphertext.len() + tag.len());
    combined.extend_from_slice(ciphertext);
    combined.extend_from_slice(tag);

    let mut nonce_arr = [0u8; 12];
    nonce_arr.copy_from_slice(nonce);
    let plaintext = cipher
        .decrypt(&Nonce::from(nonce_arr), combined.as_ref())
        .map_err(|_| SdkError::Protocol("Pendant 加密音频解密失败（请确认已用当前客户端推送公钥或重置设备）".into()))?;

    Ok(slice_opus_packets_by_offsets(&plaintext, packet_offsets))
}

/// 按 `packet_offsets` 将单个 Chunk 的 Opus 字节切分为独立 Opus 包。
pub fn slice_opus_packets_by_offsets(raw: &[u8], offsets: &[i32]) -> Vec<Vec<u8>> {
    if raw.is_empty() {
        return Vec::new();
    }
    if offsets.is_empty() {
        return vec![raw.to_vec()];
    }
    let mut valid_offsets: Vec<usize> = offsets
        .iter()
        .filter_map(|&v| usize::try_from(v).ok())
        .filter(|&v| v < raw.len())
        .collect();
    valid_offsets.sort_unstable();
    valid_offsets.dedup();
    if valid_offsets.is_empty() {
        return vec![raw.to_vec()];
    }
    let mut out = Vec::with_capacity(valid_offsets.len());
    for (i, &start) in valid_offsets.iter().enumerate() {
        let end = valid_offsets.get(i + 1).copied().unwrap_or(raw.len());
        if start < end {
            out.push(raw[start..end].to_vec());
        }
    }
    if out.is_empty() {
        vec![raw.to_vec()]
    } else {
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use aes_gcm::aead::Aead;

    #[test]
    fn ecdh_hkdf_and_aes_gcm_roundtrip_splits_packets() {
        let pendant_priv = SecretKey::random(&mut OsRng);
        let pendant_pub_sec1 = pendant_priv
            .public_key()
            .to_encoded_point(false)
            .as_bytes()
            .to_vec();

        let keyset = derive_keyset_from_pendant_pubkey(&pendant_pub_sec1).unwrap();

        // Pendant side derives the exact same AES-128 key
        let server_pub = PublicKey::from_sec1_bytes(&keyset.server_pub_sec1).unwrap();
        let pendant_shared =
            diffie_hellman(pendant_priv.to_nonzero_scalar(), server_pub.as_affine());
        let mut pendant_aes = [0u8; 16];
        Hkdf::<Sha256>::new(None, pendant_shared.raw_secret_bytes())
            .expand(&[], &mut pendant_aes)
            .unwrap();
        assert_eq!(pendant_aes, keyset.aes_key);

        // Encrypt two fake Opus packets [AA BB CC] + [DD EE]
        let plain = vec![0xAA, 0xBB, 0xCC, 0xDD, 0xEE];
        let nonce_bytes = [7u8; 12];
        let cipher = Aes128Gcm::new_from_slice(&pendant_aes).unwrap();
        let sealed = cipher
            .encrypt(&Nonce::from(nonce_bytes), plain.as_ref())
            .unwrap();
        let (ct, tag) = sealed.split_at(sealed.len() - 16);

        let pkts = decrypt_opus_chunk(&keyset.aes_key, &nonce_bytes, ct, tag, &[0, 3]).unwrap();
        assert_eq!(pkts, vec![vec![0xAA, 0xBB, 0xCC], vec![0xDD, 0xEE]]);
    }
}
