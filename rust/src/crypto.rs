//! Shared block-cipher helpers.
//!
//! The Go implementation drives AES through `crypto/aes` + `crypto/cipher` in
//! CBC mode and always pads by hand (PKCS7 with an explicit block when the
//! input is already aligned). These helpers reproduce that exactly, for both
//! AES-128 (16-byte key) and AES-256 (32-byte key).

use aes::cipher::generic_array::GenericArray;
use aes::cipher::{BlockDecryptMut, BlockEncryptMut, KeyIvInit};
use aes::{Aes128, Aes256};

type Enc128 = cbc::Encryptor<Aes128>;
type Dec128 = cbc::Decryptor<Aes128>;
type Enc256 = cbc::Encryptor<Aes256>;
type Dec256 = cbc::Decryptor<Aes256>;

pub const BLOCK: usize = 16;

/// Overwrites a buffer with zeros using volatile writes, so the compiler
/// cannot elide the wipe as a dead store. For key material that must not
/// linger in memory after use (see P2-6). Prefer `Zeroize`/`Zeroizing`
/// for owned buffers; this is for transient stack/array buffers.
pub(crate) fn wipe(buf: &mut [u8]) {
    for b in buf.iter_mut() {
        // SAFETY: write_volatile on a valid &mut reference is always sound.
        unsafe { std::ptr::write_volatile(b, 0) };
    }
}

/// Go's `pkcs7Pad`: pad is always in `1..=block` and equals `block` when the
/// input is already aligned.
pub fn pkcs7_pad(data: &[u8], block: usize) -> Vec<u8> {
    let pad = block - (data.len() % block);
    let mut out = Vec::with_capacity(data.len() + pad);
    out.extend_from_slice(data);
    out.extend(std::iter::repeat_n(pad as u8, pad));
    out
}

/// Strict PKCS#7 unpad: the pad length must be in `1..=block`, the input
/// must be block-aligned, and *every* pad byte must equal the pad length.
/// Anything else is an error — never a silent pass-through.
///
/// A loose unpad lets a wrong key or tampered ciphertext "decrypt" to
/// attacker-influenced plaintext (garbage + a plausible-looking pad byte
/// is stripped and the rest is trusted).
pub fn pkcs7_unpad_strict(data: &[u8], block: usize) -> Result<&[u8], String> {
    if data.is_empty() {
        return Err("pkcs7: empty input".to_string());
    }
    if !data.len().is_multiple_of(block) {
        return Err(format!(
            "pkcs7: input length {} not a multiple of block {block}",
            data.len()
        ));
    }
    let pad = data[data.len() - 1] as usize;
    if pad == 0 || pad > block || pad > data.len() {
        return Err(format!("pkcs7: invalid pad length {pad}"));
    }
    if !data[data.len() - pad..].iter().all(|&b| b as usize == pad) {
        return Err("pkcs7: pad bytes disagree".to_string());
    }
    Ok(&data[..data.len() - pad])
}

/// AES-CBC encrypt. `data` must already be block aligned.
pub fn aes_cbc_encrypt(data: &[u8], key: &[u8], iv: &[u8]) -> Vec<u8> {
    assert!(
        data.len().is_multiple_of(BLOCK),
        "aes-cbc input not block aligned"
    );
    let mut out = data.to_vec();
    match key.len() {
        16 => {
            let mut enc = Enc128::new_from_slices(key, iv).expect("aes128 cbc");
            for chunk in out.chunks_mut(BLOCK) {
                enc.encrypt_block_mut(GenericArray::from_mut_slice(chunk));
            }
        }
        32 => {
            let mut enc = Enc256::new_from_slices(key, iv).expect("aes256 cbc");
            for chunk in out.chunks_mut(BLOCK) {
                enc.encrypt_block_mut(GenericArray::from_mut_slice(chunk));
            }
        }
        n => panic!("unsupported AES key length {n}"),
    }
    out
}

/// AES-CBC decrypt. `data` must already be block aligned.
pub fn aes_cbc_decrypt(data: &[u8], key: &[u8], iv: &[u8]) -> Vec<u8> {
    assert!(
        data.len().is_multiple_of(BLOCK),
        "aes-cbc input not block aligned"
    );
    let mut out = data.to_vec();
    match key.len() {
        16 => {
            let mut dec = Dec128::new_from_slices(key, iv).expect("aes128 cbc");
            for chunk in out.chunks_mut(BLOCK) {
                dec.decrypt_block_mut(GenericArray::from_mut_slice(chunk));
            }
        }
        32 => {
            let mut dec = Dec256::new_from_slices(key, iv).expect("aes256 cbc");
            for chunk in out.chunks_mut(BLOCK) {
                dec.decrypt_block_mut(GenericArray::from_mut_slice(chunk));
            }
        }
        n => panic!("unsupported AES key length {n}"),
    }
    out
}

