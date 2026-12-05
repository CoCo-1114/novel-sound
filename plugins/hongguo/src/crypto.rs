use std::collections::BTreeMap;
use std::sync::{Mutex, OnceLock};

use aes::Aes128;
use base64::engine::general_purpose::{STANDARD as B64, URL_SAFE_NO_PAD as B64_URL};
use base64::Engine;
use cbc::{Decryptor, Encryptor};
use cipher::block_padding::Pkcs7;
use cipher::{BlockDecryptMut, BlockEncryptMut, KeyIvInit};
use md5::{Digest as Md5Digest, Md5};
use serde_json::{json, Value};
use sha2::{Sha256, Sha512};

use crate::host;

pub const APP_UA: &str =
    "com.phoenix.read/72232 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3)";
pub const PLAYER_UA: &str =
    "com.phoenix.read/71532 (Linux; U; Android 9; SM-N9860; Build/PQ3A.190705.10241111;tt-ok/3.12.13.20)";
pub const VIDEO_TAB_UA: &str =
    "com.phoenix.read/73932 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)";
pub const COMMENT_UA: &str =
    "com.phoenix.read/73532 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)";

const KDF_SALT_HEX: &str =
    "4dd4c2e6b83162090e52b3c7a6733ba41cb2462b829ab58a196b39db57177524f49baf7f08e8d68d26a72e37c1a95a2f1f05a51892aef2949732b62a38aadd58";
const V5_MAGIC_HEX: &str = "2d4b4fca49750d433fb5ae2c226dcc56";
const V5_SIGN_KEY_HEX: &str = "b23c2a470a20d105dc3f8c4438f8272ed46d6c89ffdcdedd5108698d26e9489d";
const V5_LICENSE: &str = "646637794";
const V5_FIELD21: i64 = 369;

const V5_SBOX_HEX: &str = concat!(
    "53290fe9e51f316f90f74a7e034d367784ab49237cd0135cdc632c322fd3be0e2624a417ecd9151a7ff64f60730a87f9445ec6ada2f865d22b696c4188f24c0d",
    "f37b75510b939f6bc2fe6883e68bc8c722181ba0bdb08c9871b50c9a16b46eea8eed20ba4b8a14e0fcf1468dbbef05a93e5a9d7dcf06898635c1fd99f5de287a",
    "80c594daaab19b6279fbd75070cb52eb2555c456e39e7839853874e2f0013ac0b64742d8ca10e4b79c955de8b843ce4ed464a6a72ed508091c92e7b3eedd1e1d",
    "d12afac321618fa3d65f9167c982f43d66a53c6a1997585b346dbf9672ff37cdbc073b2dae11453304df00815476b2a13fccdb30b957a8acafe1274002485912",
    "38922563e36406d37a24100b7902a028044e218453c2a399199c9d13dc40c55ba67e502273850ebdc1a2e2188b8f2d9e3cb909b8c46a2a9f4a6dd93007eafa65",
    "b7b3a881aa908cc74f0ad76bbbb58617c37012ca05a469fd44e62eecf1e4272ce860c0ae5eadf99b20d8f0234174006f3f110d7657d01645d4eff8f71471cbfe",
    "1cb2f52648727bf3c9de55153e031b4d61757db63dbf7782eeafe9018a8891362fb14759ac32bab03b349aeb5a377c5156be4c8dfbe13a684bda39cf836697c8",
    "94545fe0f2491acea9fc6252f4ff1e0fe72bd2df6e67a7f635e5bcc6d1a5dd951d89960887a18eb40c785cdb1f80ed42299333ab98cdd67f316cd54346585dcc",
    "d759fb722789b08807cc0fda293f7e5e1819bb0353517020b31d3d00374952bea2c421e862040a9ec892a05b266b7a0d0cc316f483b81af39715657ffe32ad8d",
    "e0c13077646035236ee5363e5f900e9a7cf850a81cd9960b6df73317226f99eaa6fff15cec34acb98246639b918ab2851466a7cdfc4ad1b52c2ae95a58d3734e",
    "47ddd5b7560193f644ef9c408b7dee39b4d6aabf4de761e3252d4c7ba3843187745d55e6a5db05d42b45caed43c0c5d0b64bfa9d94a4a9d8f2f0e1a108dcfd28",
    "8fd2bc1fc7bd675412138169cb09249875ba3b68cfb11180afae104fc9789571c6dfce02413886796ae21e3c488cc21b9f423a066c2eabf98e2fdeeb5776e4f5",
    "d09a515ba58cbbab3e37b09fd4f6d9244df80512e84cd7956be301cf64f1429d58577cc241f3a2c655144f81aaf95a4e108da894b38970561ae9002619fbbac9",
    "1fa922ed202bfc62cb08e0de2a7f3631435f8b47c8a3c563b4db4071ce74c46da6fa696a9e282d1e825d663b93bfd56c48dce1884bb10fccea063929f746443f",
    "d830a4232e53da21a1f2d1bdfebc3a02c10a1b8ad31d04fd616590d272ac737e98eb33af60528716bee78ec0ee8699031177277d9cff32542c67caf5f4459168",
    "1335ae0e178f3409a7803db83892dde5b9b7f0c750e24aef077badd678a09b850b84ec1597e4963cb5e675df1c0d6fb618496ecd76c35c798325590c2fb27a5e"
);

const VENDOR_SBOX_B64: &str = "+n0Ia5xZs0sEXznQOEqRmQBnpiCf9U2Ccybu3xhmgzOAAxn72f6uqqmwUsYL83klTni0NqxdGieeiNu9PGPsSRXBMB/cuFbUbM3KCUPINaPvHvSW0vwOcnuUhNHqRVpiAj/TEoE0K91+5ijypUYTATsh9mE3KSoN7Yyvv51cuyR2D3XkU4nhmI2xmmVwT1RMWKtub4sjxAcRDLrPoKSO2AU9FLLadMPX577Wf95IFj6FkKFVt3dCIsmGUC4X+WQxLJvxbRxEaOPpqJOXyzJX6+Vxaq3AzMfF/WAdoi1Hp+JRaV56zgpBtpWP97mH4DoGEIq1+FvV8LyS/3wvwugbQOwb2r26mJEMsiuDQTRn+wrYdrVGBVlhI3WQhyrjUBVMrLF5667llUcEaPCGPVGLD8qO5LlO8hKCvA7V9+8oJc9bXelqVQLhM76T5/WtnT45JKji+hdX0HoNCDDWuKON/QeaxB5uImSX0h2wv0VmP2zd2yeApxHcpsVS+MC2yFwAc2B7oBkTqsk1SEvTpM2fmfMQREBUfin0Bh+iq6EvPPavhWI2IX9e3yAas7Tm/3KEj2UmlFp36kN4x0rMLBRrxuh0U/zUHM4xcAMYjJY4MonxOl/X+alpt2M3WMI7w3HLnpIBigtNiJu7T21v4P6lSd5WFgntnMEt7oF92XzRLkJbTcGmXepE/UVOG6E/0YnhfS+q26utWcuxzpooyeD2cDlK1/8w9d28VzsRjbLuALbmGlp8+d7EzS6Au7lMpZ+ECMZvQmzwJ+eLOpxR+2chdUExp8ogQyq3v9l68rX4jCwjg0+PYKAEEzcU4wHFY2ZcdIHfWL1okD3SszT0GZMyKdZJrg1L2AeerB4tC0C4crp2EHGo5FYdSP7lwkeR2ocmnR+Ia8CYviUJlzOjhRZef9xuVOn3qcjow3fQgivsAmKKkg4+sA8F8/GWeDiGNhg8JM8KtFPMYWWkx5TVFX5t73kiNRJqjlIGVXtGZFCV4gzt0xcDopuZ6xz8r9Rzafpf9ywev8jh8592gHFIqpStZPuJxmDDMrNN0uBE3V+oscdoIzTJbRJ/t+sVvqnReJOgDJKk10fjisJwqyZBmnmn2BSFj8BvVtCMEbkuPOKdzw7eA11GPs04Qw8zWtkaZWwiO/wwpojqN6K0jY5RnNZA7vn4hPSul+nKCkVnVwQvg1zVxcSCtqORmB9KrJaBbssbCQivGJVJfVTt+hYxOtq4ZvWl8f4QAQZ0zGPffCgl9s6yT4vlvIdpu4YhBwA25wtQWZsc6GJYGWHyvSdeuh3mmUI9DSq13Fsp8C1MU3tqc04/df9LoTUXVXI5INOw/e8C7Hd+5CvbkMEFnnrUUmskEw==";

const HASH_TABLE: [i32; 64] = [
    0xebb64faf_u32 as i32, 0x07aadcc2, 0xcf3187bf_u32 as i32, 0xe01138ff_u32 as i32,
    0x6d0bfcff, 0x5a30a3be, 0xb41ad638_u32 as i32, 0x34180eb8,
    0xf233eb6f_u32 as i32, 0xb1a584cc_u32 as i32, 0xccc30dc7_u32 as i32, 0x47d1db51,
    0xd55653de_u32 as i32, 0x70a84fa1, 0x57473c12, 0xf76f0288_u32 as i32,
    0x2c077f0a, 0xda0dcad0_u32 as i32, 0xfbb86f6c_u32 as i32, 0xfdc4cf00_u32 as i32,
    0x688a020d, 0xe676c6a6_u32 as i32, 0x8cd6338b_u32 as i32, 0x1a3c8d0e,
    0xcce8b06b_u32 as i32, 0x6ad0ed0b, 0xa0522717_u32 as i32, 0xdc71ac83_u32 as i32,
    0x2285db71, 0xd5b4dda6_u32 as i32, 0x736f8650, 0x6560306c,
    0x617ce2a6, 0xe423417e_u32 as i32, 0x0a40e143, 0x544e4032,
    0x88dffb2a_u32 as i32, 0x716c1ae0, 0x4c467a88, 0x05b23bb3,
    0xe1d0b866_u32 as i32, 0xbaa3dcb8_u32 as i32, 0xae3374d3_u32 as i32, 0xc3381a50_u32 as i32,
    0x1702f75b, 0xfe6da368_u32 as i32, 0xf0b4cf48_u32 as i32, 0x4e0ffbb8,
    0x72aad10d, 0x26c53a3d, 0xf2bce0f6_u32 as i32, 0xb4557581_u32 as i32,
    0x4a257fdd, 0x8c3182a2_u32 as i32, 0xab0b3b86_u32 as i32, 0x3d5dfb14,
    0x4f103634, 0xd37b52d7_u32 as i32, 0x444eff16, 0xeb0a33d1_u32 as i32,
    0x6ca86f6e, 0x00284ba7, 0x08387cfa, 0x5fb37586,
];

const DEVICE_STORAGE_KEY: &str = "hg_device_v1";

pub fn md5(data: &[u8]) -> [u8; 16] {
    let mut h = Md5::new();
    h.update(data);
    h.finalize().into()
}

#[allow(dead_code)]
pub fn sha256(data: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(data);
    h.finalize().into()
}

pub fn sha512(data: &[u8]) -> [u8; 64] {
    let mut h = Sha512::new();
    h.update(data);
    h.finalize().into()
}

/// Pure-Rust GM/T 0004-2012 SM3 hash.
pub fn sm3(data: &[u8]) -> [u8; 32] {
    let mut state: [u32; 8] = [
        0x7380166f, 0x4914b2b9, 0x172442d7, 0xda8a0600,
        0xa96f30bc, 0x163138aa, 0xe38dee4d, 0xb0fb0e4e,
    ];
    let bit_len = (data.len() as u64) * 8;
    let mut padded = data.to_vec();
    padded.push(0x80);
    while padded.len() % 64 != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    let p0 = |x: u32| -> u32 { x ^ x.rotate_left(9) ^ x.rotate_left(17) };
    let p1 = |x: u32| -> u32 { x ^ x.rotate_left(15) ^ x.rotate_left(23) };

    for block in padded.chunks_exact(64) {
        let mut w = [0u32; 68];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                block[i * 4],
                block[i * 4 + 1],
                block[i * 4 + 2],
                block[i * 4 + 3],
            ]);
        }
        for j in 16..68 {
            let x = w[j - 16] ^ w[j - 9] ^ w[j - 3].rotate_left(15);
            w[j] = p1(x) ^ w[j - 13].rotate_left(7) ^ w[j - 6];
        }
        let mut w1 = [0u32; 64];
        for j in 0..64 {
            w1[j] = w[j] ^ w[j + 4];
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = state;
        for j in 0..64 {
            let tj: u32 = if j < 16 { 0x79cc4519 } else { 0x7a879d8a };
            let ss1 = (a
                .rotate_left(12)
                .wrapping_add(e)
                .wrapping_add(tj.rotate_left((j as u32) % 32)))
            .rotate_left(7);
            let ss2 = ss1 ^ a.rotate_left(12);
            let (ff, gg) = if j < 16 {
                (a ^ b ^ c, e ^ f ^ g)
            } else {
                ((a & b) | (a & c) | (b & c), (e & f) | ((!e) & g))
            };
            let tt1 = ff
                .wrapping_add(d)
                .wrapping_add(ss2)
                .wrapping_add(w1[j]);
            let tt2 = gg
                .wrapping_add(h)
                .wrapping_add(ss1)
                .wrapping_add(w[j]);
            d = c;
            c = b.rotate_left(9);
            b = a;
            a = tt1;
            h = g;
            g = f.rotate_left(19);
            f = e;
            e = p0(tt2);
        }
        state[0] ^= a;
        state[1] ^= b;
        state[2] ^= c;
        state[3] ^= d;
        state[4] ^= e;
        state[5] ^= f;
        state[6] ^= g;
        state[7] ^= h;
    }

    let mut out = [0u8; 32];
    for (i, word) in state.iter().enumerate() {
        out[i * 4..i * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

pub fn gzip_compress(data: &[u8]) -> Result<Vec<u8>, String> {
    let deflated = miniz_oxide::deflate::compress_to_vec(data, 6);
    let mut crc = 0xffff_ffffu32;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xedb8_8320u32 & mask);
        }
    }
    crc = !crc;
    let mut out = Vec::with_capacity(10 + deflated.len() + 8);
    // RFC 1952 GZIP header: ID1, ID2, CM=8 (deflate), FLG=0, MTIME=0, XFL=0, OS=3 (Unix)
    out.extend_from_slice(&[0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]);
    out.extend_from_slice(&deflated);
    out.extend_from_slice(&crc.to_le_bytes());
    out.extend_from_slice(&(data.len() as u32).to_le_bytes());
    Ok(out)
}

fn aes128_cbc_encrypt_pkcs7(key: &[u8], iv: &[u8], data: &[u8]) -> Result<Vec<u8>, String> {
    if key.len() != 16 || iv.len() != 16 {
        return Err("invalid AES-128-CBC key or iv length".to_string());
    }
    let encryptor =
        Encryptor::<Aes128>::new_from_slices(key, iv).map_err(|e| format!("aes init: {e}"))?;
    let mut buf = vec![0u8; data.len() + 16];
    buf[..data.len()].copy_from_slice(data);
    let out = encryptor
        .encrypt_padded_mut::<Pkcs7>(&mut buf, data.len())
        .map_err(|e| format!("aes encrypt: {e}"))?;
    Ok(out.to_vec())
}

fn aes128_cbc_decrypt_raw(key: &[u8], iv: &[u8], data: &[u8]) -> Result<Vec<u8>, String> {
    if key.len() != 16 || iv.len() != 16 || data.len() % 16 != 0 || data.is_empty() {
        return Err("invalid AES-128-CBC decrypt input".to_string());
    }
    let decryptor =
        Decryptor::<Aes128>::new_from_slices(key, iv).map_err(|e| format!("aes init: {e}"))?;
    let mut buf = data.to_vec();
    decryptor
        .decrypt_padded_mut::<cipher::block_padding::NoPadding>(&mut buf)
        .map_err(|e| format!("aes decrypt: {e}"))?;
    Ok(buf)
}

pub fn encode_component(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for &b in value.as_bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'*' | b'~' => {
                out.push(b as char);
            }
            b' ' => out.push_str("%20"),
            _ => {
                out.push('%');
                out.push(hex_upper((b >> 4) & 0xf));
                out.push(hex_upper(b & 0xf));
            }
        }
    }
    out
}

fn hex_upper(nibble: u8) -> char {
    match nibble {
        0..=9 => (b'0' + nibble) as char,
        _ => (b'A' + (nibble - 10)) as char,
    }
}

pub fn encode_query(pairs: &[(&str, &str)]) -> String {
    pairs
        .iter()
        .map(|(k, v)| format!("{}={}", encode_component(k), encode_component(v)))
        .collect::<Vec<_>>()
        .join("&")
}

// ---------- MediaCrypto: spade_a key derivation & spade URL decryption ----------

pub fn derive_key(spade_a: &str) -> Result<[u8; 16], String> {
    let raw = B64
        .decode(spade_a.trim().as_bytes())
        .map_err(|_| "spade_a base64 decode failed".to_string())?;
    if raw.len() < 3 {
        return Err("spade_a too short".to_string());
    }
    let xor_val = (raw[0] ^ raw[1] ^ raw[2]) as usize;
    let length = (raw.len() + 47)
        .saturating_sub(xor_val)
        .min(raw.len() - 1);
    if length < 33 {
        return Err("spade_a derived length too short".to_string());
    }
    let mut work = raw[1..1 + length].to_vec();
    let mut a: u8 = 85;
    let mut b: u8 = 246;
    for i in 0..work.len() {
        let old = work[i];
        let previous = if (i & 1) != 0 { a } else { b };
        if (i & 1) != 0 {
            a = old;
        } else {
            b = old;
        }
        let val = (-21i32)
            .wrapping_sub(i.count_ones() as i32)
            .wrapping_add((previous ^ old) as i32);
        work[i] = val as u8;
    }
    let hex_str = std::str::from_utf8(&work[1..33])
        .map_err(|_| "spade_a key hex not utf8".to_string())?;
    let bytes = hex::decode(hex_str).map_err(|_| "spade_a key hex invalid".to_string())?;
    let arr: [u8; 16] = bytes
        .try_into()
        .map_err(|_| "spade_a key not 16 bytes".to_string())?;
    Ok(arr)
}

pub fn decrypt_spade_url(value: &str, seed: &[u8]) -> Result<String, String> {
    let raw = lenient_b64(value).ok_or_else(|| "url base64 invalid".to_string())?;
    if raw.len() < 20 || raw[0] != 0xa8 || raw[2] != 1 || raw[3] != 0 {
        return Err("not spade-framed url".to_string());
    }
    let constants = hex::decode(KDF_SALT_HEX).unwrap();
    let mut inner = sha512(seed).to_vec();
    inner.extend_from_slice(&constants);
    let h = sha512(&inner);
    let cipher_len = ((raw.len() - 4) / 16) * 16;
    if cipher_len == 0 {
        return Err("spade url ciphertext empty".to_string());
    }
    let decrypted = aes128_cbc_decrypt_raw(&h[..16], &h[16..32], &raw[4..4 + cipher_len])?;
    let mut end = decrypted.len();
    let padding = *decrypted.last().unwrap_or(&0) as usize;
    if (1..=16).contains(&padding) && padding <= end {
        end -= padding;
    }
    while end > 0 && decrypted[end - 1] == 0 {
        end -= 1;
    }
    String::from_utf8(decrypted[..end].to_vec()).map_err(|_| "spade url not utf8".to_string())
}

pub fn lenient_b64(value: &str) -> Option<Vec<u8>> {
    let cleaned: String = value
        .trim()
        .chars()
        .filter(|&c| c != '\r' && c != '\n')
        .collect();
    if cleaned.is_empty() {
        return None;
    }
    let pad = (4 - (cleaned.len() % 4)) % 4;
    let padded = format!("{cleaned}{}", "=".repeat(pad));
    B64.decode(padded.as_bytes()).ok()
}

// ---------- Device Registration ----------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceIdentity {
    pub device_id: String,
    pub install_id: String,
    pub cdid: String,
    pub openudid: String,
    pub cookies: BTreeMap<String, String>,
    pub created_ms: u64,
}

impl DeviceIdentity {
    pub fn to_json_string(&self) -> String {
        json!({
            "device_id": self.device_id,
            "install_id": self.install_id,
            "cdid": self.cdid,
            "openudid": self.openudid,
            "cookies": self.cookies,
            "created_ms": self.created_ms,
        })
        .to_string()
    }

    pub fn from_json_str(raw: &str) -> Option<Self> {
        let v: Value = serde_json::from_str(raw).ok()?;
        let cookies = v
            .get("cookies")
            .and_then(|c| c.as_object())
            .map(|m| {
                m.iter()
                    .filter_map(|(k, val)| Some((k.clone(), val.as_str()?.to_string())))
                    .collect()
            })
            .unwrap_or_default();
        Some(Self {
            device_id: v.get("device_id")?.as_str()?.to_string(),
            install_id: v.get("install_id")?.as_str()?.to_string(),
            cdid: v.get("cdid")?.as_str()?.to_string(),
            openudid: v.get("openudid").and_then(|x| x.as_str()).unwrap_or("").to_string(),
            cookies,
            created_ms: v.get("created_ms").and_then(|x| x.as_u64()).unwrap_or(0),
        })
    }

    pub fn cookie_header(&self) -> String {
        let mut parts = Vec::new();
        for (k, v) in &self.cookies {
            parts.push(format!("{k}={v}"));
        }
        if !self.cookies.contains_key("install_id") && !self.install_id.is_empty() {
            parts.push(format!("install_id={}", self.install_id));
        }
        parts.join("; ")
    }
}

pub fn tt_encrypt_with_rng(data: &[u8], rnd: &[u8; 32]) -> Result<Vec<u8>, String> {
    let constants = hex::decode(KDF_SALT_HEX).unwrap();
    let mut inner = sha512(rnd).to_vec();
    inner.extend_from_slice(&constants);
    let derived = sha512(&inner);
    let mut body = sha512(data).to_vec();
    body.extend_from_slice(data);
    let encrypted = aes128_cbc_encrypt_pkcs7(&derived[..16], &derived[16..32], &body)?;
    let mut out = Vec::with_capacity(6 + 32 + encrypted.len());
    out.extend_from_slice(&[0x74, 0x63, 0x05, 0x10, 0x00, 0x00]);
    out.extend_from_slice(rnd);
    out.extend_from_slice(&encrypted);
    Ok(out)
}

pub fn tt_encrypt(data: &[u8]) -> Result<Vec<u8>, String> {
    let mut rnd = [0u8; 32];
    host::random_bytes(&mut rnd);
    tt_encrypt_with_rng(data, &rnd)
}

static SESSION_DEVICE: OnceLock<Mutex<Option<DeviceIdentity>>> = OnceLock::new();

fn device_slot() -> &'static Mutex<Option<DeviceIdentity>> {
    SESSION_DEVICE.get_or_init(|| Mutex::new(None))
}

pub fn obtain_device() -> Result<DeviceIdentity, String> {
    if let Ok(guard) = device_slot().lock() {
        if let Some(id) = guard.as_ref() {
            return Ok(id.clone());
        }
    }
    if let Some(raw) = host::storage_get(DEVICE_STORAGE_KEY) {
        if let Some(parsed) = DeviceIdentity::from_json_str(&raw) {
            if is_valid_id(&parsed.device_id) && is_valid_id(&parsed.install_id) {
                if let Ok(mut guard) = device_slot().lock() {
                    *guard = Some(parsed.clone());
                }
                return Ok(parsed);
            }
        }
    }
    register_fresh_device()
}

pub fn rotate_device() -> Result<DeviceIdentity, String> {
    register_fresh_device()
}

fn is_valid_id(s: &str) -> bool {
    !s.is_empty() && s != "0" && s.bytes().all(|b| b.is_ascii_digit())
}

fn register_fresh_device() -> Result<DeviceIdentity, String> {
    let cdid = host::random_uuid();
    let mut oudid_bytes = [0u8; 8];
    host::random_bytes(&mut oudid_bytes);
    let openudid = hex::encode(oudid_bytes);
    let clientudid = host::random_uuid();
    let req_id = host::random_uuid();
    let now = host::now_ms();

    let mut hdr = serde_json::Map::new();
    hdr.insert("display_name".into(), json!("红果免费短剧"));
    hdr.insert("update_version_code".into(), json!(73932));
    hdr.insert("manifest_version_code".into(), json!(73932));
    hdr.insert("app_version_minor".into(), json!("7.3.9.32"));
    hdr.insert("aid".into(), json!(8662));
    hdr.insert("channel".into(), json!("update_64"));
    hdr.insert("package".into(), json!("com.phoenix.read"));
    hdr.insert("app_version".into(), json!("7.3.9.32"));
    hdr.insert("version_code".into(), json!(73932));
    hdr.insert("sdk_version".into(), json!("3.7.0-rc.34-fanqie-xiaoshuo"));
    hdr.insert("sdk_target_version".into(), json!(29));
    hdr.insert("git_hash".into(), json!("3a88f4e"));
    hdr.insert("os".into(), json!("Android"));
    hdr.insert("os_version".into(), json!("16"));
    hdr.insert("os_api".into(), json!(36));
    hdr.insert("device_model".into(), json!("25053RT47C"));
    hdr.insert("device_brand".into(), json!("Redmi"));
    hdr.insert("device_manufacturer".into(), json!("Xiaomi"));
    hdr.insert("cpu_abi".into(), json!("arm64-v8a"));
    hdr.insert("release_build".into(), json!("b5e187f"));
    hdr.insert("density_dpi".into(), json!(520));
    hdr.insert("display_density".into(), json!("mdpi"));
    hdr.insert("resolution".into(), json!("1280x2772"));
    hdr.insert("language".into(), json!("zh"));
    hdr.insert("timezone".into(), json!(8));
    hdr.insert("access".into(), json!("wifi"));
    hdr.insert("not_request_sender".into(), json!(0));
    hdr.insert("carrier".into(), json!("CHINA MOBILE"));
    hdr.insert("mcc_mnc".into(), json!("46000"));
    hdr.insert("rom".into(), json!("eng.root.20231116.160340"));
    hdr.insert("rom_version".into(), json!("W528JS release-keys"));
    hdr.insert("cdid".into(), json!(cdid));
    hdr.insert("sig_hash".into(), json!("56a962410c494bbaf0b58dba20cae56f"));
    hdr.insert("openudid".into(), json!(openudid));
    hdr.insert("clientudid".into(), json!(clientudid));
    hdr.insert("ipv6_list".into(), json!([]));
    hdr.insert("region".into(), json!("CN"));
    hdr.insert("tz_name".into(), json!("Asia/Shanghai"));
    hdr.insert("tz_offset".into(), json!(28800));
    hdr.insert("sim_region".into(), json!("cn"));
    hdr.insert("sim_serial_number".into(), json!([]));
    hdr.insert("oaid_may_support".into(), json!(false));
    hdr.insert("req_id".into(), json!(req_id));
    hdr.insert("device_platform".into(), json!("android"));
    hdr.insert("custom".into(), json!({
        "account_region_src": "fallback",
        "host_bit": 64,
        "account_region": "cn",
        "dragon_device_type": "phone",
    }));
    hdr.insert("pre_installed_channel".into(), json!(""));
    hdr.insert("apk_first_install_time".into(), json!(now));
    hdr.insert("is_system_app".into(), json!(0));
    hdr.insert("sdk_flavor".into(), json!("china"));
    hdr.insert("guest_mode".into(), json!(0));
    let payload_json = json!({
        "magic_tag": "ss_app_log",
        "header": Value::Object(hdr),
        "_gen_time": now,
    });

    let gz = gzip_compress(payload_json.to_string().as_bytes())?;
    let body = tt_encrypt(&gz)?;
    let stub = hex::encode_upper(md5(&body));
    let url = "https://log5-applog-lf.fqnovel.com/service/2/device_register/?tt_data=a&cronet_version=8d40f833_2026-03-03&ttnet_version=4.2.243.31-douyin&use_store_region_cookie=1";
    let headers = vec![
        ("User-Agent".to_string(), APP_UA.to_string()),
        ("Content-Type".to_string(), "application/octet-stream;tt-data=a".to_string()),
        ("log-encode-type".to_string(), "gzip".to_string()),
        ("x-ss-dp".to_string(), "8662".to_string()),
        ("x-ss-req-ticket".to_string(), now.to_string()),
        ("x-vc-bdturing-sdk-version".to_string(), "4.0.3.cn".to_string()),
        ("lc".to_string(), "101".to_string()),
        ("sdk-version".to_string(), "2".to_string()),
        ("passport-sdk-version".to_string(), "5051452".to_string()),
        ("x-neptune".to_string(), "-8|50:51:59:30:40:47:49:39".to_string()),
        ("x-ss-stub".to_string(), stub),
    ];

    let resp = host::https_request("POST", url, &headers, Some(&body))?;
    if !(200..300).contains(&resp.status) {
        return Err(format!("device_register HTTP {}", resp.status));
    }
    let parsed: serde_json::Value =
        serde_json::from_slice(&resp.body).map_err(|_| "device_register invalid JSON".to_string())?;
    let extract_id = |k1: &str, k2: &str| -> String {
        for k in [k1, k2] {
            if let Some(v) = parsed.get(k) {
                if let Some(s) = v.as_str() {
                    if is_valid_id(s) {
                        return s.to_string();
                    }
                } else if let Some(n) = v.as_i64() {
                    let s = n.to_string();
                    if is_valid_id(&s) {
                        return s;
                    }
                }
            }
        }
        String::new()
    };
    let device_id = extract_id("device_id_str", "device_id");
    let install_id = extract_id("install_id_str", "install_id");
    if device_id.is_empty() || install_id.is_empty() {
        return Err("device_register rejected (device_id=0)".to_string());
    }
    let mut cookies = BTreeMap::new();
    for (k, v) in &resp.headers {
        if k.eq_ignore_ascii_case("set-cookie") {
            if let Some(first) = v.split(';').next() {
                if let Some((name, val)) = first.split_once('=') {
                    let n = name.trim();
                    let val = val.trim();
                    if !n.is_empty() && !val.is_empty() {
                        cookies.insert(n.to_string(), val.to_string());
                    }
                }
            }
        }
    }
    let identity = DeviceIdentity {
        device_id,
        install_id,
        cdid,
        openudid,
        cookies,
        created_ms: now,
    };
    let _ = host::storage_put(DEVICE_STORAGE_KEY, &identity.to_json_string());
    if let Ok(mut guard) = device_slot().lock() {
        *guard = Some(identity.clone());
    }
    Ok(identity)
}

// ---------- Signer (v5 & v4) ----------

fn le32(v: i32) -> [u8; 4] {
    v.to_le_bytes()
}

fn be32(v: i32) -> [u8; 4] {
    v.to_be_bytes()
}

fn le64(v: i64) -> [u8; 8] {
    v.to_le_bytes()
}

fn i32_le(b: &[u8], at: usize) -> i32 {
    i32::from_le_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]])
}

fn i32_be(b: &[u8], at: usize) -> i32 {
    i32::from_be_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]])
}

fn i64_le(b: &[u8], at: usize) -> i64 {
    i64::from_le_bytes([
        b[at], b[at + 1], b[at + 2], b[at + 3], b[at + 4], b[at + 5], b[at + 6], b[at + 7],
    ])
}

fn xor_bytes(a: &[u8], b: &[u8]) -> Vec<u8> {
    a.iter().zip(b.iter()).map(|(x, y)| x ^ y).collect()
}

fn write_varint(out: &mut Vec<u8>, mut n: u64) {
    while n > 127 {
        out.push(((n & 127) | 128) as u8);
        n >>= 7;
    }
    out.push(n as u8);
}

pub enum ProtoVal<'a> {
    Sint(i64),
    Float(f32),
    Bytes(&'a [u8]),
    Str(&'a str),
}

fn encode_proto(fields: &[(u32, ProtoVal<'_>)]) -> Vec<u8> {
    let mut out = Vec::with_capacity(256);
    for (tag, val) in fields {
        match val {
            ProtoVal::Sint(n) => {
                write_varint(&mut out, (*tag as u64) << 3);
                let zz = if *n < 0 {
                    ((*n as i128).wrapping_neg() * 2 - 1) as u64
                } else {
                    (*n as u64).wrapping_mul(2)
                };
                write_varint(&mut out, zz);
            }
            ProtoVal::Float(f) => {
                write_varint(&mut out, ((*tag as u64) << 3) | 5);
                out.extend_from_slice(&f.to_le_bytes());
            }
            ProtoVal::Bytes(bytes) => {
                if !bytes.is_empty() {
                    write_varint(&mut out, ((*tag as u64) << 3) | 2);
                    write_varint(&mut out, bytes.len() as u64);
                    out.extend_from_slice(bytes);
                }
            }
            ProtoVal::Str(s) => {
                if !s.is_empty() {
                    write_varint(&mut out, ((*tag as u64) << 3) | 2);
                    write_varint(&mut out, s.len() as u64);
                    out.extend_from_slice(s.as_bytes());
                }
            }
        }
    }
    out
}

pub struct AesV3 {
    v5: bool,
    box_: [u8; 256],
    con: [usize; 4],
    order: [usize; 16],
    keys: [[i32; 4]; 12],
}

impl AesV3 {
    pub fn new(key: &[u8], ts: i32, v5: bool) -> Self {
        let word = (ts & 3) as usize;
        let full_sbox = if v5 {
            hex::decode(V5_SBOX_HEX).unwrap()
        } else {
            B64.decode(VENDOR_SBOX_B64.as_bytes()).unwrap()
        };
        let mut box_ = [0u8; 256];
        box_.copy_from_slice(&full_sbox[word * 256..(word + 1) * 256]);
        let con = if v5 {
            [[2, 0, 3, 1], [1, 3, 2, 0], [3, 2, 1, 0], [2, 3, 1, 0]][word]
        } else {
            [[1, 0, 2, 3], [2, 0, 3, 1], [0, 1, 3, 2], [1, 0, 2, 3]][word]
        };
        let order = if v5 {
            [
                [0, 9, 14, 15, 4, 13, 2, 7, 8, 1, 6, 3, 12, 5, 10, 11],
                [0, 9, 14, 11, 4, 13, 2, 3, 8, 1, 6, 15, 12, 5, 10, 7],
                [0, 9, 14, 3, 4, 13, 2, 15, 8, 1, 6, 11, 12, 5, 10, 7],
                [0, 9, 14, 15, 4, 13, 2, 3, 8, 1, 6, 11, 12, 5, 10, 7],
            ][word]
        } else {
            [
                [0, 9, 14, 11, 4, 13, 2, 7, 8, 1, 6, 15, 12, 5, 10, 3],
                [0, 9, 14, 15, 4, 13, 2, 7, 8, 1, 6, 3, 12, 5, 10, 11],
                [0, 9, 14, 7, 4, 13, 2, 11, 8, 1, 6, 3, 12, 5, 10, 15],
                [0, 9, 14, 11, 4, 13, 2, 7, 8, 1, 6, 15, 12, 5, 10, 3],
            ][word]
        };
        let initial = if v5 {
            [
                0xbbb5de72_u32 as i32,
                0xd4638d5b_u32 as i32,
                0x92a5f73b_u32 as i32,
                0x89f8a1c9_u32 as i32,
            ][word]
        } else {
            [
                0xca025ddc_u32 as i32,
                0x823dc546_u32 as i32,
                0xc9420583_u32 as i32,
                0xc298225f_u32 as i32,
            ][word]
        };
        let init_le = le32(initial);
        let mut expanded = [0i32; 48];
        for i in 0..16 {
            expanded[i] = (init_le[i % 4] ^ key[i]) as i32;
        }
        let mut rounds = 8i32;
        for i in 4..12 {
            let at = 4 * (i - 1);
            let mut a = expanded[at];
            let mut b = expanded[at + 1];
            let mut c = expanded[at + 2];
            let mut d = expanded[at + 3];
            if (i & 3) == 0 {
                let shift = (rounds & 24) as u32;
                let t = ((initial >> shift) ^ (box_[b as usize] as i32)) & 255;
                b = box_[c as usize] as i32;
                c = box_[d as usize] as i32;
                d = box_[a as usize] as i32;
                a = t;
            }
            rounds += 2;
            expanded[at + 4] = a ^ expanded[at - 12];
            expanded[at + 5] = b ^ expanded[at - 11];
            expanded[at + 6] = c ^ expanded[at - 10];
            expanded[at + 7] = d ^ expanded[at - 9];
        }
        let mut keys = [[0i32; 4]; 12];
        for i in 0..12 {
            keys[i].copy_from_slice(&expanded[i * 4..i * 4 + 4]);
        }
        Self {
            v5,
            box_,
            con,
            order,
            keys,
        }
    }

    fn block(&self, value: &[u8]) -> [u8; 16] {
        let mut rows = [[0i32; 4]; 4];
        for i in 0..4 {
            for j in 0..4 {
                rows[i][j] = value[i * 4 + j] as i32;
            }
        }
        let add_con = |rows: &mut [[i32; 4]; 4], offset: usize, keys: &[[i32; 4]; 12], con: &[usize; 4]| {
            for i in 0..4 {
                for j in 0..4 {
                    rows[i][j] ^= keys[offset + i][con[j]];
                }
            }
        };
        add_con(&mut rows, 0, &self.keys, &self.con);
        for round in 1..=2 {
            for i in 0..4 {
                for j in 0..4 {
                    rows[i][j] = self.box_[rows[i][j] as usize] as i32;
                }
            }
            let before = rows;
            for i in 0..4 {
                rows[i] = before[self.con[i]];
            }
            let mut flat = [0i32; 16];
            for i in 0..4 {
                for j in 0..4 {
                    flat[i * 4 + j] = rows[i][j];
                }
            }
            for i in 0..16 {
                rows[i / 4][i % 4] = flat[self.order[i]];
            }
            if round == 1 {
                for i in 0..4 {
                    let old = rows[i];
                    for j in 0..4 {
                        rows[i][j] = old[self.con[j]];
                    }
                }
                let xt = |x: i32| -> i32 {
                    ((x << 1) ^ if (x & 128) != 0 { 0x1b } else { 0 }) & 255
                };
                for i in 0..4 {
                    let t = rows[0][i] ^ rows[1][i] ^ rows[2][i] ^ rows[3][i];
                    let u = rows[0][i];
                    rows[0][i] = rows[0][i] ^ t ^ xt(rows[0][i] ^ rows[1][i]);
                    rows[1][i] = rows[1][i] ^ t ^ xt(rows[1][i] ^ rows[2][i]);
                    rows[2][i] = rows[2][i] ^ t ^ xt(rows[2][i] ^ rows[3][i]);
                    rows[3][i] = rows[3][i] ^ t ^ xt(rows[3][i] ^ u);
                }
            }
            add_con(&mut rows, round * 4, &self.keys, &self.con);
        }
        for i in 0..4 {
            for j in 0..4 {
                rows[i][j] ^= self.keys[4 + i][j];
            }
        }
        let mut out = [0u8; 16];
        for i in 0..4 {
            for j in 0..4 {
                out[i * 4 + j] = rows[i][j] as u8;
            }
        }
        out
    }

    pub fn encrypt(&self, source: &[u8], iv: &[u8]) -> Result<Vec<u8>, String> {
        if source.len() < 248 {
            return Err("medusa packed payload < 248 bytes".to_string());
        }
        let mut plaintext = [0u8; 32];
        let wire = if self.v5 {
            [6usize, 5, 3, 4, 2, 7, 1, 0]
        } else {
            [5usize, 6, 2, 4, 3, 1, 0, 7]
        };
        let compact = if self.v5 {
            [1usize, 7, 3, 6, 2, 0, 4, 5]
        } else {
            [1usize, 6, 0, 7, 2, 4, 5, 3]
        };
        for i in 0..31 {
            for j in 0..8 {
                let bit = (source[i * 8 + j] >> wire[j]) & 1;
                plaintext[i] |= bit << compact[j];
            }
        }
        plaintext[31] = 1;
        let first = self.block(&xor_bytes(&plaintext[..16], iv));
        let second = self.block(&xor_bytes(&plaintext[16..32], &first));
        let mut key = [0u8; 32];
        key[..16].copy_from_slice(&first);
        key[16..].copy_from_slice(&second);

        let mut out = Vec::with_capacity(1 + source.len());
        out.push(key[31]);
        out.extend_from_slice(source);
        for i in 0..31 {
            for j in 0..8 {
                let at = 1 + i * 8 + j;
                out[at] = (out[at] & !(1u8 << wire[j]))
                    | (((key[i] >> compact[j]) & 1) << wire[j]);
            }
        }
        Ok(out)
    }
}

pub struct Signer {
    pub mobile_v5: bool,
    #[allow(dead_code)]
    pub process_nonce: String,
    pub device_token: String,
    pub process_started: i64,
}

impl Signer {
    pub fn new(mobile_v5: bool) -> Self {
        let mut nonce_bytes = [0u8; 18];
        host::random_bytes(&mut nonce_bytes);
        let nonce = B64_URL.encode(nonce_bytes);
        Self::with_state(mobile_v5, nonce, host::now_ms() as i64)
    }

    pub fn with_state(mobile_v5: bool, process_nonce: String, process_started: i64) -> Self {
        let device_token = if process_nonce.len() == 25 && process_nonce.starts_with('A') {
            process_nonce.clone()
        } else {
            let padded = format!("{process_nonce}AAAAAAAAAAAAAAAAAAAAAAAA");
            format!("A{}", &padded[..24])
        };
        Self {
            mobile_v5,
            process_nonce,
            device_token,
            process_started,
        }
    }

    fn get_iv(initial: i32, data: &[u8]) -> i32 {
        let mut value = initial;
        for (i, &b) in data.iter().enumerate() {
            let u = b as i32;
            value = if (i & 1) == 0 {
                ((value as u32 >> 4) as i32) ^ value ^ (value << 6) ^ u
            } else {
                !(((value as u32 >> 7) as i32) ^ value ^ (u | (value << 12)))
            };
        }
        value
    }

    fn iv(query: &[u8], body: &[u8], ts: i32) -> i32 {
        let s1 = Self::get_iv(0x20230928, query);
        let s2 = Self::get_iv(s1, body);
        Self::get_iv(s2, &le32(ts))
    }

    pub fn branch(&self, query: &str, body: Option<&[u8]>, ts: i32) -> i32 {
        let q_sm3 = sm3(query.as_bytes());
        let b_md5 = body.map(md5).unwrap_or([0u8; 16]);
        let nibble = Self::iv(&q_sm3, &b_md5, ts) & 15;
        if self.mobile_v5 {
            if nibble == 12 {
                0
            } else {
                1
            }
        } else {
            nibble % 3
        }
    }

    fn sum_md5(data: &[u8]) -> i32 {
        let mut check: i32 = 0x20220420;
        for i in 0..12 {
            let temp = ((check as u32 >> if (i & 1) == 0 { 3 } else { 5 }) as i32) ^ check;
            check = if (i & 1) == 0 {
                (data[i] as i32) ^ (check << 7)
            } else {
                !((data[i] as i32) | (check << 11))
            };
            check ^= temp;
        }
        (check | 4) ^ 0x1000000
    }

    pub fn hash_f13(&self, query: &[u8], body: &[u8], ts: i32) -> Result<[u8; 20], String> {
        let nibble = Self::iv(query, body, ts) & 15;
        if self.mobile_v5 {
            if nibble != 12 {
                return Err("unsupported v5 hash branch".to_string());
            }
        } else if nibble % 3 != 0 {
            return Err("unsupported v4 hash branch".to_string());
        }
        let index = (nibble / 3) as usize;
        let iv_v1: i32 = if self.mobile_v5 {
            0x9d4a97c2_u32 as i32
        } else {
            [
                0xc4a78580_u32 as i32,
                0xb3c0fd39_u32 as i32,
                0xc58c5686_u32 as i32,
                0xc9aa3ba7_u32 as i32,
                0xf5a7adf2_u32 as i32,
                0x963c2ed1_u32 as i32,
            ][index]
        };
        let count = iv_v1.wrapping_add(ts);
        let tt: Vec<i32> = HASH_TABLE
            .iter()
            .map(|&v| (v as u32).rotate_right((count.wrapping_add(1) & 255) as u32) as i32)
            .collect();
        let shift = (count.wrapping_add(2) & 7) as u32;
        let pad: [u8; 4] = [0xfa, 0x45, 0x61, 0xd7]
            .map(|it: i32| ((it | (it << 8)) >> shift) as u8);
        let mut data = Vec::with_capacity(query.len() + body.len() + 16);
        data.extend_from_slice(query);
        data.extend_from_slice(body);
        data.extend_from_slice(&le32(ts));
        data.extend_from_slice(&pad);
        data.extend_from_slice(&hex::decode("00000000000001a0").unwrap());

        let mut di: Vec<i32> = (0..data.len())
            .step_by(4)
            .map(|i| i32_be(&data, i))
            .collect();
        for i in 0..112 {
            let x = di[i + 1] as u32;
            let y = di[i + 14] as u32;
            let v = (di[i] as u32)
                .wrapping_add(di[i + 9] as u32)
                .wrapping_add(x.rotate_left(14) ^ x.rotate_left(25) ^ (x >> 3))
                .wrapping_add(y.rotate_left(13) ^ y.rotate_left(15) ^ (y >> 10));
            di.push(v as i32);
        }

        let initial: [i32; 8] = [
            0x7aba4fc8,
            0x67166507,
            0x6403fa00,
            0x340f512f,
            984304912,
            3005047866u32 as i32,
            2874125293u32 as i32,
            2152413264u32 as i32,
        ]
        .map(|v| (v as u32).rotate_right(count as u32) as i32);

        let chosen: [usize; 11] = if self.mobile_v5 {
            [96, 1, 3, 4, 0, 6, 5, 2, 0, 7, 7]
        } else {
            [
                [101, 5, 7, 6, 3, 2, 1, 0, 5, 4, 3],
                [96, 0, 6, 7, 5, 3, 2, 1, 5, 4, 4],
                [96, 7, 6, 2, 1, 4, 0, 5, 4, 3, 5],
                [99, 3, 6, 2, 4, 5, 1, 0, 0, 7, 6],
                [96, 0, 5, 6, 7, 3, 1, 2, 5, 4, 4],
                [100, 2, 0, 3, 5, 4, 6, 7, 2, 1, 5],
            ][index]
        };

        let mut d = initial;
        for i in 0..chosen[0] {
            let base = iv_v1.wrapping_add(i as i32);
            let n1 = ((d[chosen[3]] ^ d[chosen[4]]) & d[chosen[1]]) ^ d[chosen[3]];
            let n2 = ((d[chosen[1]] as u32).rotate_left(26)
                ^ (d[chosen[1]] as u32).rotate_left(21)
                ^ (d[chosen[1]] as u32).rotate_left(7)) as i32;
            let n4 = (di[(base & 127) as usize] as u32)
                .wrapping_add(n1 as u32)
                .wrapping_add(n2 as u32)
                .wrapping_add(tt[(base & 63) as usize] as u32)
                .wrapping_add(d[chosen[5]] as u32) as i32;
            let n5 = ((d[chosen[2]] as u32).rotate_left(30)
                ^ (d[chosen[2]] as u32).rotate_left(19)
                ^ (d[chosen[2]] as u32).rotate_left(10)) as i32;
            let n6 = (d[chosen[2]] & d[chosen[6]])
                | ((d[chosen[2]] | d[chosen[6]]) & d[chosen[7]]);
            let old = d[chosen[9]];
            d.rotate_right(1);
            d[chosen[10]] = n5.wrapping_add(n6).wrapping_add(n4);
            d[chosen[8]] = old.wrapping_add(n4);
        }

        let mut ret = [0u8; 32];
        for i in 0..8 {
            ret[i * 4..i * 4 + 4].copy_from_slice(&be32(d[i].wrapping_add(initial[i])));
        }
        let folded = xor_bytes(&ret[..16], &ret[16..32]);
        let check = Self::sum_md5(&folded) | if self.mobile_v5 { 0x20 } else { 0 };
        let mut out = [0u8; 20];
        out[..16].copy_from_slice(&folded);
        out[16..].copy_from_slice(&le32(check));
        Ok(out)
    }

    fn xmxor(data: &[u8], key: &[u8]) -> Vec<u8> {
        let len = data.len();
        let mut encoded = vec![0i32; len];
        for i in 0..len {
            let at = (i * 4) & 28;
            let d0 = key[at] as i32;
            let d1 = key[at + 1] as i32;
            let v = data[i] as i32;
            let mut d2 = (((v << 4) | (v >> 4)) & 255) + d0;
            d2 = (!d2) ^ d1;
            d2 = (((d2 & 255) << 3) | ((d2 & 255) >> 5)) & 255;
            d2 = (d2 + d1) & 255;
            d2 = (d2 ^ d0) & 255;
            encoded[len - i - 1] = (!d2) & 255;
        }
        let last = encoded[len - 1] ^ encoded[len - 2];
        let first = encoded[0];
        encoded[0] = ((!last).wrapping_add(first)) & 255;
        encoded[1] = ((encoded[0] ^ encoded[len - 1] ^ 254).wrapping_add(encoded[1])) & 255;
        encoded[2] = (encoded[2]
            .wrapping_add(
                (last.wrapping_sub(first))
                    ^ (((encoded[1] << 3) | (encoded[1] >> 5)) & 255)
                    ^ 2,
            ))
            & 255;
        for i in 0..len.saturating_sub(4) {
            let temp = (((encoded[i + 2] << 3) | (encoded[i + 2] >> 5)) & 255)
                ^ encoded[i + 1]
                ^ ((i + 3) as i32);
            encoded[i + 3] = ((!temp).wrapping_add(encoded[i + 3])) & 255;
        }
        encoded[len - 1] = encoded[len - 1] ^ encoded[len - 2];
        let tail_sum: i32 = encoded[1..].iter().sum();
        encoded[0] = ((encoded[0] ^ encoded[1]).wrapping_add(tail_sum)) & 255;
        encoded.into_iter().map(|v| v as u8).collect()
    }

    pub fn gorgon(query: &str, body: Option<&[u8]>, ts: i32, random: i32) -> String {
        let mut input = Vec::with_capacity(20);
        input.extend_from_slice(&md5(query.as_bytes())[..4]);
        if let Some(b) = body {
            input.extend_from_slice(&md5(b)[..4]);
        } else {
            input.extend_from_slice(&[0u8; 4]);
        }
        input.extend_from_slice(&[0u8; 4]);
        input.extend_from_slice(&le32(67503104));
        input.extend_from_slice(&be32(ts));

        let key = [
            0x4ai32,
            0x40,
            0x16,
            (random >> 8) & 255,
            0x47,
            0x6c,
            1,
            random & 255,
        ];
        let mut s = [0i32; 256];
        for i in 0..256 {
            s[i] = i as i32;
        }
        let mut j = 0i32;
        for i in 0..256 {
            j = (j + s[i] + key[i % 8]) & 255;
            s[i] = s[j as usize];
        }
        j = 0;
        let mut out = vec![0u8; 20];
        for n in 0..20 {
            let i = n + 1;
            j += s[i];
            let y = s[(j & 255) as usize];
            s[i] = y;
            out[n] = ((input[n] as i32) ^ s[((y + y) & 255) as usize]) as u8;
        }
        let orig = out.clone();
        // Wait: Kotlin updates `out[i]` in-place! Check lines 205-210 of Signer.kt:
        // val next = out[if (i + 1 < out.size) i + 1 else 0].u()
        // Note: when i == out.size - 1, out[0] has ALREADY been overwritten on iteration 0!
        // Updating `out` in-place matches Signer.kt line 209 bit-for-bit.
        drop(orig);
        for i in 0..20 {
            let v = out[i] as u32;
            let value = ((v >> 4) | (v << 4)) & 255;
            let next = out[if i + 1 < 20 { i + 1 } else { 0 }] as u32;
            let reversed = ((next ^ value) as u8).reverse_bits();
            out[i] = !(reversed ^ 20);
        }
        let mut res = Vec::with_capacity(26);
        res.extend_from_slice(&[0x84, 0x04, random as u8, (random >> 8) as u8, 0x40, 0x01]);
        res.extend_from_slice(&out);
        hex::encode(res)
    }

    pub fn helios(&self, ts: i32, rand_override: Option<i32>) -> String {
        let random = rand_override.unwrap_or_else(|| host::random_u32() as i32);
        let mut md5_in = le32(random).to_vec();
        md5_in.extend_from_slice(b"8662");
        let ascii = hex::encode(md5(&md5_in));
        let ascii_bytes = ascii.as_bytes();
        let mut words: Vec<i64> = (0..4).map(|i| i64_le(ascii_bytes, i * 8)).collect();
        let mut table = Vec::with_capacity(35);
        table.push(words[0]);
        let mut b0 = words.remove(0);
        let mut b8 = words.remove(0);
        for i in 0..34i64 {
            let mut x8 = ((b8 as u64).rotate_right(8) as i64).wrapping_add(b0) ^ i;
            words.push(x8);
            x8 ^= (b0 as u64).rotate_right(61) as i64;
            table.push(x8);
            b0 = x8;
            b8 = words.remove(0);
        }
        let license = if self.mobile_v5 {
            V5_LICENSE
        } else {
            "1588093228"
        };
        let text = format!("{ts}-{license}-8662");
        let pad_len = 16 - (text.len() % 16);
        let mut data = text.into_bytes();
        data.resize(data.len() + pad_len, pad_len as u8);
        let mut output = le32(random).to_vec();
        for at in (0..data.len()).step_by(16) {
            let mut a = i64_le(&data, at);
            let mut b = i64_le(&data, at + 8);
            for i in 0..34 {
                b = table[i] ^ (a.wrapping_add((b as u64).rotate_right(8) as i64));
                a = b ^ ((a as u64).rotate_right(61) as i64);
            }
            output.extend_from_slice(&le64(a));
            output.extend_from_slice(&le64(b));
        }
        B64.encode(output)
    }

    pub fn medusa_v5(
        &self,
        url: &str,
        body: Option<&[u8]>,
        ts: i32,
        who: &BTreeMap<String, String>,
        rand_override: Option<(u32, i32, i32, i32, i32)>,
    ) -> Result<String, String> {
        let query_str = url.split_once('?').map(|(_, q)| q).unwrap_or("");
        let query = sm3(query_str.as_bytes());
        let body_md5 = body.map(md5).unwrap_or([0u8; 16]);
        let f13 = self.hash_f13(&query, &body_md5, ts)?;
        let flags = [0u8; 8];
        let version = who.get("version_name").map(|s| s.as_str()).unwrap_or("7.4.7.32");
        let brand = who
            .get("device_brand")
            .filter(|s| !s.is_empty())
            .map(|s| s.as_str())
            .unwrap_or("HONOR");
        let dtype = who
            .get("device_type")
            .map(|s| s.as_str())
            .unwrap_or("25053RT47C");
        let device_id = who
            .get("device_id")
            .map(|s| s.as_str())
            .unwrap_or("0");
        let os_version = who.get("os_version").map(|s| s.as_str()).unwrap_or("16");
        let channel = who.get("channel").map(|s| s.as_str()).unwrap_or("update_64");

        let (msg_rand, env_launch, env_pid, nonce, inner_rand) = rand_override.unwrap_or_else(|| {
            (
                host::random_u32(),
                (host::random_f64() * 21.0) as i32 + 100,
                (host::random_f64() * 2000.0) as i32 + 10001,
                host::random_u32() as i32,
                host::random_u32() as i32,
            )
        });
        let now = host::now_ms() as i64;

        let device_info = encode_proto(&[
            (1, ProtoVal::Sint(1)),
            (2, ProtoVal::Sint(2)),
            (3, ProtoVal::Str("8662")),
            (4, ProtoVal::Str(device_id)),
            (5, ProtoVal::Str(&self.device_token)),
            (6, ProtoVal::Str("!noperm!")),
            (7, ProtoVal::Sint(-888888)),
            (8, ProtoVal::Sint(-888888)),
            (9, ProtoVal::Sint(3)),
            (10, ProtoVal::Sint(-888888)),
            (11, ProtoVal::Str("!notset!")),
            (12, ProtoVal::Str("Asia/Shanghai,8")),
            (13, ProtoVal::Str("zh_CN")),
            (14, ProtoVal::Sint(4)),
            (16, ProtoVal::Float(0.0)),
            (17, ProtoVal::Float(0.0)),
            (18, ProtoVal::Float(0.0)),
            (19, ProtoVal::Float(0.0)),
            (20, ProtoVal::Float(0.0)),
            (21, ProtoVal::Float(0.0)),
            (22, ProtoVal::Str(os_version)),
            (23, ProtoVal::Sint(41)),
            (24, ProtoVal::Sint(36)),
            (25, ProtoVal::Sint(self.process_started)),
            (26, ProtoVal::Sint(self.process_started)),
            (27, ProtoVal::Sint(self.process_started)),
            (28, ProtoVal::Sint(now)),
            (29, ProtoVal::Sint(-1)),
            (30, ProtoVal::Str(dtype)),
            (31, ProtoVal::Str(brand)),
            (32, ProtoVal::Str(dtype)),
            (33, ProtoVal::Str(dtype)),
            (34, ProtoVal::Str(brand)),
            (35, ProtoVal::Str(brand)),
            (36, ProtoVal::Str(brand)),
            (38, ProtoVal::Sint(31)),
        ]);

        let ts_nested = encode_proto(&[
            (1, ProtoVal::Sint(ts as i64)),
            (2, ProtoVal::Sint(-2)),
            (4, ProtoVal::Sint(200)),
        ]);
        let env = encode_proto(&[
            (1, ProtoVal::Sint(env_launch as i64)),
            (2, ProtoVal::Sint(247235599)),
            (3, ProtoVal::Sint(247235596)),
            (5, ProtoVal::Sint(7)),
            (6, ProtoVal::Str("v04.10.03.04-bugfix")),
            (7, ProtoVal::Sint(env_pid as i64)),
            (8, ProtoVal::Str(channel)),
            (12, ProtoVal::Bytes(&device_info)),
            (13, ProtoVal::Bytes(&ts_nested)),
            (14, ProtoVal::Str(version)),
        ]);

        let magic = hex::decode(V5_MAGIC_HEX).unwrap();
        let f15 = encode_proto(&[
            (1, ProtoVal::Sint(305)),
            (2, ProtoVal::Sint(4)),
            (3, ProtoVal::Sint(694367)),
            (5, ProtoVal::Sint(1621072674)),
        ]);
        let f24 = r#"{"cmr":16777216,"cmr2":16777216,"un_h":11,"vpn":0,"kd":0,"dyn":"","do":1,"tk":true}"#;

        let message = encode_proto(&[
            (1, ProtoVal::Bytes(&magic)),
            (2, ProtoVal::Sint(5)),
            (3, ProtoVal::Sint(msg_rand as i64)),
            (4, ProtoVal::Str("8662")),
            (5, ProtoVal::Str(device_id)),
            (6, ProtoVal::Str(V5_LICENSE)),
            (7, ProtoVal::Str(version)),
            (8, ProtoVal::Str("v04.10.03-ml-android")),
            (9, ProtoVal::Sint(0x040a0300)),
            (10, ProtoVal::Bytes(&flags)),
            (12, ProtoVal::Sint(ts as i64)),
            (13, ProtoVal::Bytes(&f13)),
            (14, ProtoVal::Bytes(&query[..6])),
            (15, ProtoVal::Bytes(&f15)),
            (16, ProtoVal::Str(&self.device_token)),
            (17, ProtoVal::Sint(ts as i64)),
            (20, ProtoVal::Str("none")),
            (21, ProtoVal::Sint(V5_FIELD21)),
            (23, ProtoVal::Bytes(&env)),
            (24, ProtoVal::Str(f24)),
        ]);

        let key = hex::decode(V5_SIGN_KEY_HEX).unwrap();
        let mut sm3_in = Vec::with_capacity(key.len() * 2 + 4);
        sm3_in.extend_from_slice(&key);
        sm3_in.extend_from_slice(&le32(nonce));
        sm3_in.extend_from_slice(&key);
        let hash = sm3(&sm3_in);

        let nonce_u = nonce as u32;
        let high = (nonce_u >> 16) & 255;
        let seed = le32(!((((high << 11) | (nonce_u >> 24)) ^ (high >> 5) ^ high) as i32));
        let xm = Self::xmxor(&message, &hash);
        let mut transformed = Vec::with_capacity(8 + xm.len());
        transformed.extend_from_slice(&flags);
        transformed.extend_from_slice(&xm);
        transformed.reverse();
        for (i, b) in transformed.iter_mut().enumerate() {
            *b ^= seed[(!i) & 3];
        }

        let check = 0x18000001u32
            | (((query[0] as u32) & 63) << 14)
            | (((f13[0] as u32) & 63) << 8);
        let mut packed = Vec::with_capacity(9 + transformed.len() + 2);
        packed.push(0xca);
        packed.extend_from_slice(&le32(inner_rand));
        packed.extend_from_slice(&le32(check as i32));
        packed.extend_from_slice(&transformed);
        packed.push((nonce_u >> 16) as u8);
        packed.push((nonce_u >> 24) as u8);

        let aes_v3 = AesV3::new(&md5(&key[..16]), ts, true);
        let encrypted = aes_v3.encrypt(&packed, &md5(&key[16..32]))?;

        let mut prefix = Vec::with_capacity(4 + magic.len());
        prefix.extend_from_slice(&le32(5));
        prefix.extend_from_slice(&magic);
        let ts_le = le32(ts);
        for (i, b) in prefix.iter_mut().enumerate() {
            *b ^= ts_le[i & 3];
        }

        let mut final_bytes = Vec::with_capacity(prefix.len() + 4 + encrypted.len());
        final_bytes.extend_from_slice(&prefix);
        final_bytes.push(nonce_u as u8);
        final_bytes.push((nonce_u >> 8) as u8);
        final_bytes.push(0);
        final_bytes.push(1);
        final_bytes.extend_from_slice(&encrypted);
        Ok(B64.encode(final_bytes))
    }

    pub fn sign_v5(
        &self,
        base: &str,
        params: &[(&str, &str)],
        body: Option<&[u8]>,
        identity_map: &BTreeMap<String, String>,
        include_extra_headers: bool,
    ) -> Result<(String, Vec<(String, String)>), String> {
        let now = host::now_ms();
        let ts = (now / 1000) as i32;
        for offset in 0..1024u64 {
            let ticket = now + offset;
            let ticket_str = ticket.to_string();
            let mut full_params: Vec<(&str, &str)> = params.to_vec();
            full_params.push(("_rticket", &ticket_str));
            let query = encode_query(&full_params);
            if self.branch(&query, body, ts) != 0 {
                continue;
            }
            let url = format!("{base}?{query}");
            let medusa = self.medusa_v5(&url, body, ts, identity_map, None)?;
            let helios = self.helios(ts, None);
            let mut headers = Vec::new();
            headers.push(("x-khronos".to_string(), ts.to_string()));
            headers.push(("x-helios".to_string(), helios));
            headers.push(("x-medusa".to_string(), medusa));
            if include_extra_headers {
                headers.push(("Accept".to_string(), "application/json; charset=utf-8,application/x-protobuf".to_string()));
                headers.push(("x-ss-req-ticket".to_string(), ticket_str));
                headers.push(("sdk-version".to_string(), "2".to_string()));
                headers.push(("x-xs-from-web".to_string(), "0".to_string()));
                headers.push(("x-ladon".to_string(), B64.encode(be32(ts))));
                headers.push(("x-argus".to_string(), B64.encode(le32(ts))));
                let r = (host::random_u32() & 0xffff) as i32;
                headers.push(("x-gorgon".to_string(), Self::gorgon(&query, body, ts, r)));
            }
            if let Some(b) = body {
                headers.push(("Content-Type".to_string(), "application/json; charset=utf-8".to_string()));
                headers.push(("x-ss-stub".to_string(), hex::encode_upper(md5(b))));
            }
            return Ok((url, headers));
        }
        Err("failed to find branch-0 signing ticket".to_string())
    }
}

pub fn default_device_params(identity: &DeviceIdentity) -> Vec<(&'static str, String)> {
    vec![
        ("aid", "8662".to_string()),
        ("app_name", "novelread".to_string()),
        ("version_code", "74732".to_string()),
        ("version_name", "7.4.7.32".to_string()),
        ("update_version_code", "74732".to_string()),
        ("manifest_version_code", "74732".to_string()),
        ("os", "android".to_string()),
        ("ssmix", "a".to_string()),
        ("channel", "update_64".to_string()),
        ("device_platform", "android".to_string()),
        ("device_type", "25053RT47C".to_string()),
        ("device_brand", "Redmi".to_string()),
        ("os_version", "16".to_string()),
        ("os_api", "36".to_string()),
        ("ac", "wifi".to_string()),
        ("language", "zh".to_string()),
        ("host_abi", "arm64-v8a".to_string()),
        ("resolution", "1280*2772".to_string()),
        ("dpi", "520".to_string()),
        ("dragon_device_type", "phone".to_string()),
        ("pv_player", "74732".to_string()),
        ("compliance_status", "0".to_string()),
        ("need_personal_recommend", "1".to_string()),
        ("player_so_load", "1".to_string()),
        ("is_android_pad_screen", "0".to_string()),
        ("iid", identity.install_id.clone()),
        ("cdid", identity.cdid.clone()),
        ("device_id", identity.device_id.clone()),
    ]
}

pub fn identity_map(identity: &DeviceIdentity, version_name: &str) -> BTreeMap<String, String> {
    let mut m = BTreeMap::new();
    m.insert("device_id".to_string(), identity.device_id.clone());
    m.insert("iid".to_string(), identity.install_id.clone());
    m.insert("cdid".to_string(), identity.cdid.clone());
    m.insert("version_name".to_string(), version_name.to_string());
    m.insert("channel".to_string(), "update_64".to_string());
    m.insert("os_version".to_string(), "16".to_string());
    m.insert("device_type".to_string(), "25053RT47C".to_string());
    m.insert("device_brand".to_string(), "Redmi".to_string());
    m
}

// ---------- CommentSignature (Argus/Ladon/Gorgon) for novel/commentapi ----------

pub struct CommentSignature;

impl CommentSignature {
    pub fn headers(query: &str, now_ms: u64) -> Result<Vec<(String, String)>, String> {
        let mut nonce = [0u8; 11];
        host::random_bytes(&mut nonce);
        Self::headers_with_nonce(query, now_ms, &nonce)
    }

    pub fn headers_with_nonce(
        query: &str,
        now_ms: u64,
        nonce: &[u8; 11],
    ) -> Result<Vec<(String, String)>, String> {
        let ts = (now_ms / 1000) as i64;
        let first = (((nonce[0] as u16) % 7 + 1) << 5) as u8;
        let second = 0xe0u8 | (nonce[1] & 15);
        let mut input = [0u8; 20];
        input[..4].copy_from_slice(&md5(query.as_bytes())[..4]);
        input[12..16].copy_from_slice(&[0x00, 0x01, 0x07, 0x04]);
        input[16..20].copy_from_slice(&(ts as i32).to_be_bytes());

        let key = [0x4au32, 0, 0x16, second as u32, 0x47, 0x6c, 0, first as u32];
        let mut s = [0u32; 256];
        for i in 0..256 {
            s[i] = i as u32;
        }
        let mut j = 0u32;
        for i in 0..256 {
            j = (j + s[i] + key[i % 8]) & 255;
            s[i] = s[j as usize];
        }
        j = 0;
        for n in 0..20 {
            let i = n + 1;
            j = (j + s[i]) & 255;
            s[i] = s[j as usize];
            input[n] ^= s[((s[i] + s[j as usize]) & 255) as usize] as u8;
        }
        for i in 0..20 {
            let v = input[i];
            let swapped = v.rotate_left(4);
            let next = input[(i + 1) % 20];
            input[i] = (swapped ^ next).reverse_bits() ^ 0xeb;
        }
        let mut gorgon = vec![0x84u8, 4, first, second, 0, 0];
        gorgon.extend_from_slice(&input);

        let ladon = Self::ladon(ts, &nonce[2..6]);
        let argus = Self::argus(query, ts, nonce)?;

        Ok(vec![
            ("X-Gorgon".to_string(), hex::encode(gorgon)),
            ("X-Khronos".to_string(), ts.to_string()),
            ("X-SS-Req-Ticket".to_string(), now_ms.to_string()),
            ("X-SS-STUB".to_string(), String::new()),
            ("X-Argus".to_string(), argus),
            ("X-Ladon".to_string(), ladon),
        ])
    }

    fn ladon(ts: i64, salt: &[u8]) -> String {
        let mut md5_in = salt.to_vec();
        md5_in.extend_from_slice(b"8662");
        let ascii = hex::encode(md5(&md5_in));
        let ab = ascii.as_bytes();
        let mut q = vec![i64_le(ab, 16), i64_le(ab, 24)];
        let mut left = i64_le(ab, 0);
        let mut right = i64_le(ab, 8);
        let mut keys = [0i64; 34];
        for i in 0..34 {
            keys[i] = left;
            let next = ((right as u64).rotate_right(8) as i64).wrapping_add(left) ^ (i as i64);
            q.push(next);
            left = next ^ ((left as u64).rotate_left(3) as i64);
            right = q.remove(0);
        }
        let raw = format!("{ts}-1611921764-3019");
        let pad_len = 16 - (raw.len() % 16);
        let mut data = raw.into_bytes();
        data.resize(data.len() + pad_len, pad_len as u8);
        let mut out = salt.to_vec();
        for at in (0..data.len()).step_by(16) {
            let mut a = i64_le(&data, at);
            let mut b = i64_le(&data, at + 8);
            for &k in &keys {
                b = k ^ a.wrapping_add((b as u64).rotate_right(8) as i64);
                a = b ^ ((a as u64).rotate_left(3) as i64);
            }
            out.extend_from_slice(&le64(a));
            out.extend_from_slice(&le64(b));
        }
        B64.encode(out)
    }

    fn argus(query: &str, ts: i64, nonce: &[u8; 11]) -> Result<String, String> {
        let rand_val = i32_le(nonce, 6) as u32 as u64;
        let mut nested = Vec::new();
        let mut push_var = |tag: u32, v: u64| {
            write_varint(&mut nested, (tag as u64) << 3);
            write_varint(&mut nested, v);
        };
        push_var(1, 2 + ((nonce[10] as u64) % 49) * 2);
        push_var(2, 1388734);
        push_var(3, 1388734);
        push_var(4, 1388734);

        let zero_sm3 = sm3(&[0u8; 16]);
        let query_sm3 = sm3(query.as_bytes());
        let flags = [0u8; 8];
        let mut msg = Vec::new();
        let write_int = |out: &mut Vec<u8>, tag: u32, v: u64| {
            write_varint(out, (tag as u64) << 3);
            write_varint(out, v);
        };
        let write_bytes = |out: &mut Vec<u8>, tag: u32, b: &[u8]| {
            write_varint(out, ((tag as u64) << 3) | 2);
            write_varint(out, b.len() as u64);
            out.extend_from_slice(b);
        };
        write_int(&mut msg, 1, 0x40401252);
        write_int(&mut msg, 2, 2);
        write_int(&mut msg, 3, rand_val);
        write_bytes(&mut msg, 4, b"3019");
        write_bytes(&mut msg, 6, b"1611921764");
        write_bytes(&mut msg, 7, b"6.8.1.32");
        write_bytes(&mut msg, 8, b"v04.07.01-ml-android");
        write_int(&mut msg, 9, 135135744);
        write_bytes(&mut msg, 10, &flags);
        write_int(&mut msg, 12, (ts * 2) as u64);
        write_bytes(&mut msg, 13, &zero_sm3[..6]);
        write_bytes(&mut msg, 14, &query_sm3[..6]);
        write_bytes(&mut msg, 15, &nested);
        write_bytes(&mut msg, 20, b"none");
        write_int(&mut msg, 21, 738);

        let secret = hex::decode("ac1adaae95a7af94a5114ab3b3a97dd80050aa0a39314c40528caec95256c28c").unwrap();
        let mut sm3_in = Vec::with_capacity(secret.len() * 2 + 4);
        sm3_in.extend_from_slice(&secret);
        sm3_in.extend_from_slice(&[0x3c, 0xcc, 0x56, 0x7b]);
        sm3_in.extend_from_slice(&secret);
        let derived = sm3(&sm3_in);

        let mut keys = [0i64; 72];
        for i in 0..4 {
            keys[i] = i64_le(&derived, i * 8);
        }
        for i in 4..72 {
            let x = ((keys[i - 1] as u64).rotate_right(3) as i64) ^ keys[i - 3];
            let bit = ((0x3dc94c3a046d678bu64 >> ((i - 4) % 62)) & 1) as i64;
            keys[i] = (!keys[i - 4]) ^ x ^ ((x as u64).rotate_right(1) as i64) ^ bit ^ 3;
        }
        let pad_len = 16 - (msg.len() % 16);
        let mut blocks = msg;
        blocks.resize(blocks.len() + pad_len, pad_len as u8);
        let mut encrypted = Vec::with_capacity(blocks.len());
        for at in (0..blocks.len()).step_by(16) {
            let mut a = i64_le(&blocks, at);
            let mut b = i64_le(&blocks, at + 8);
            for &k in &keys {
                let bu = b as u64;
                let next = a
                    ^ ((bu.rotate_left(1) & bu.rotate_left(8)) as i64)
                    ^ (bu.rotate_left(2) as i64)
                    ^ k;
                a = b;
                b = next;
            }
            encrypted.extend_from_slice(&le64(a));
            encrypted.extend_from_slice(&le64(b));
        }
        let mask = [0xd0u8, 0x4f, 0xfd, 0xff, 0xd0, 0x4f, 0xfd, 0xff];
        let mut mid = Vec::with_capacity(8 + encrypted.len());
        mid.extend_from_slice(&mask);
        for (i, b) in encrypted.iter().enumerate() {
            mid.push(b ^ mask[i % 8]);
        }
        mid.reverse();
        let mut container = Vec::with_capacity(9 + mid.len() + 2);
        container.extend_from_slice(&hex::decode("a6e783ee7001100918").unwrap());
        container.extend_from_slice(&mid);
        container.extend_from_slice(&[0x56, 0x7b]);

        let aes_key = md5(&secret[..16]);
        let aes_iv = md5(&secret[16..32]);
        let ct = aes128_cbc_encrypt_pkcs7(&aes_key, &aes_iv, &container)?;
        let mut out = Vec::with_capacity(2 + ct.len());
        out.extend_from_slice(&[0x3c, 0xcc]);
        out.extend_from_slice(&ct);
        Ok(B64.encode(out))
    }
}
