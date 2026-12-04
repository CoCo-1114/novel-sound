//! Toutiao/Full DH key-exchange decryption.

use base64::Engine as _;
#[cfg(any(test, legacy_catalog_handlers))]
use num_bigint::BigUint;
#[cfg(any(test, legacy_catalog_handlers))]
use num_traits::Zero;
#[cfg(any(test, legacy_catalog_handlers))]
use once_cell::sync::OnceCell;
#[cfg(any(test, legacy_catalog_handlers))]
use rand::Rng;
#[cfg(any(test, legacy_catalog_handlers))]
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

// RFC 3526 §2, the 1536-bit MODP group prime.
#[cfg(any(test, legacy_catalog_handlers))]
const DH_PRIME_DEC: &str = "2410312426921032588552076022197566074856950548502459942654116941958108831682612228890093858261341614673227141477904012196503648957050582631942730706805009223062734745341073406696246014589361659774041027169249453200378729434170325843778659198143763193776859869524088940195577346119843545301547043747207749969763750084308926339295559968882457872412993810129130294592999947926365264059284647209730384947211681434464714438488520940127459844288859336526896320919633919";

#[cfg(any(test, legacy_catalog_handlers))]
fn dh_prime() -> &'static BigUint {
    static P: OnceCell<BigUint> = OnceCell::new();
    P.get_or_init(|| BigUint::parse_bytes(DH_PRIME_DEC.as_bytes(), 10).expect("dh prime"))
}

/// Subgroup order `q = (p - 1) / 2`.
///
/// Not secret and identical for every handshake, so it is derived once: the
/// peer-key subgroup check exponentiates with it on every decrypt.
#[cfg(all(not(target_os = "wasi"), any(test, legacy_catalog_handlers)))]
fn dh_prime_order() -> &'static BigUint {
    static Q: OnceCell<BigUint> = OnceCell::new();
    Q.get_or_init(|| (dh_prime() - BigUint::from(1u32)) / BigUint::from(2u32))
}

/// Validate the public peer value in the fixed safe-prime group. For this
/// prime, Jacobi +1 is equivalent to y^((p-1)/2) == 1 mod p. Computing it by
/// quadratic reciprocity avoids the full-size public exponentiation in WASM.
/// See Handbook of Applied Cryptography, Algorithm 2.149.
#[cfg(any(test, all(target_os = "wasi", legacy_catalog_handlers)))]
fn validate_dh_peer_jacobi(peer: &BigUint) -> Result<(), String> {
    let prime = dh_prime();
    super::validate_peer_pubkey_range(peer, prime)?;

    let mut numerator = peer.clone();
    let mut modulus = prime.clone();
    let mut positive = true;
    while let Some(twos) = numerator.trailing_zeros() {
        numerator >>= twos;
        // (2/n) is -1 for n = 3 or 5 mod 8.
        if twos % 2 != 0 && modulus.bit(1) != modulus.bit(2) {
            positive = !positive;
        }
        // Swapping odd operands flips the sign when both are 3 mod 4.
        if numerator.bit(1) && modulus.bit(1) {
            positive = !positive;
        }
        let remainder = modulus % &numerator;
        modulus = numerator;
        numerator = remainder;
    }
    if positive && modulus == BigUint::from(1u32) {
        Ok(())
    } else {
        Err("peer public key is not in the prime-order subgroup".to_string())
    }
}

#[cfg(any(test, legacy_catalog_handlers))]
fn dh_g() -> BigUint {
    BigUint::from(2u32)
}

/// Client private key for the follow-up decrypt.
///
/// Stored as big-endian bytes in a `Zeroizing` wrapper so the exponent is
/// wiped when the handshake state drops (a `BigUint` has no `Zeroize`
/// impl). Read it back with `BigUint::from_bytes_be(&state.a)`.
#[cfg(any(test, legacy_catalog_handlers))]
#[derive(Debug, Clone, Zeroize, ZeroizeOnDrop)]
pub struct DHState {
    pub a: Zeroizing<Vec<u8>>,
}

/// Java `BigInteger.toByteArray`: big-endian, leading 0x00 when the top bit is
/// set so the value stays positive.
#[cfg(any(test, legacy_catalog_handlers))]
pub fn java_big_int_bytes(n: &BigUint) -> Vec<u8> {
    if n.is_zero() {
        return Vec::new();
    }
    let b = n.to_bytes_be();
    if b[0] & 0x80 != 0 {
        let mut out = Vec::with_capacity(b.len() + 1);
        out.push(0);
        out.extend_from_slice(&b);
        out
    } else {
        b
    }
}

#[cfg(any(test, legacy_catalog_handlers))]
pub fn pkcs7_pad_to(data: &[u8], block: usize) -> Vec<u8> {
    crate::crypto::pkcs7_pad(data, block)
}

/// base64 "rCXGfd2POMGzeiNIgo4iLg=="
pub fn dh_req_key() -> Vec<u8> {
    base64::engine::general_purpose::STANDARD
        .decode("rCXGfd2POMGzeiNIgo4iLg==")
        .expect("dh request key")
}

/// Builds the "y" request header plus the DH state for the decrypt step.
#[cfg(any(test, legacy_catalog_handlers))]
pub fn generate_y() -> Result<(String, DHState), String> {
    let mut rng = rand::thread_rng();
    let priv_bytes: [u8; 32] = rng.gen();
    let a = BigUint::from_bytes_be(&priv_bytes);
    let big_a = dh_g().modpow(&a, dh_prime());
    let a_bytes = java_big_int_bytes(&big_a);

    let iv: [u8; 16] = rand::Rng::gen(&mut rng);
    let padded = pkcs7_pad_to(&a_bytes, 16);
    let key = dh_req_key();
    let ct = crate::crypto::aes_cbc_encrypt(&padded, &key, &iv);

    let mut blob = iv.to_vec();
    blob.extend_from_slice(&ct);
    Ok((
        base64::engine::general_purpose::STANDARD.encode(blob),
        DHState {
            a: Zeroizing::new(priv_bytes.to_vec()),
        },
    ))
}

/// Computes the shared secret from the server `y` header and decrypts the
/// AES-256-CBC content.
///
/// Synchronous because it is also the fixture-test entry point; the shipping
/// API path uses [decrypt_dh_content_off_thread], which runs this on the
/// blocking pool: the peer-subgroup check and the shared-secret
/// exponentiation are CPU work that must not occupy an async worker.
#[cfg(any(test, legacy_catalog_handlers))]
pub fn decrypt_dh_content(
    server_y_b64: &str,
    content_b64: &str,
    st: &DHState,
) -> Result<Vec<u8>, String> {
    let b_bytes = base64::engine::general_purpose::STANDARD
        .decode(server_y_b64)
        .map_err(|e| format!("decode server y: {e}"))?;
    let b = BigUint::from_bytes_be(&b_bytes);
    // P2-10: never derive a shared secret from an unvalidated peer
    // value — a degenerate y collapses the secret to a known value.
    #[cfg(target_os = "wasi")]
    validate_dh_peer_jacobi(&b)?;
    #[cfg(not(target_os = "wasi"))]
    crate::upstream::validate_peer_pubkey(&b, dh_prime(), dh_prime_order())?;
    let a = BigUint::from_bytes_be(&st.a);
    let s = b.modpow(&a, dh_prime());
    let s_bytes = if s.is_zero() {
        Vec::new()
    } else {
        s.to_bytes_be()
    };

    if s_bytes.len() < 32 {
        return Err(format!("shared secret too short: {}", s_bytes.len()));
    }
    // The FIRST 32 bytes of the big-endian shared secret.
    let key = &s_bytes[..32];

    let content = base64::engine::general_purpose::STANDARD
        .decode(content_b64)
        .map_err(|e| format!("decode content: {e}"))?;
    if content.len() < 16 {
        return Err(format!("content too short: {}", content.len()));
    }
    let iv = &content[..16];
    let ct = &content[16..];
    if ct.len() % 16 != 0 {
        return Err(format!("content not block-aligned: {}", ct.len()));
    }
    let pt = crate::crypto::aes_cbc_decrypt(ct, key, iv);
    Ok(crate::crypto::pkcs7_unpad_strict(&pt, 16)?.to_vec())
}

/// [decrypt_dh_content] on the blocking pool.
///
/// The state is cloned into the blocking task (a per-request value, zeroized
/// when that task drops it); the caller's copy is untouched.
#[cfg(all(not(target_os = "wasi"), any(test, legacy_catalog_handlers)))]
pub async fn decrypt_dh_content_off_thread(
    server_y_b64: &str,
    content_b64: &str,
    st: &DHState,
) -> Result<Vec<u8>, String> {
    let server_y_b64 = server_y_b64.to_owned();
    let content_b64 = content_b64.to_owned();
    let state = st.clone();
    match tokio::task::spawn_blocking(move || {
        decrypt_dh_content(&server_y_b64, &content_b64, &state)
    })
    .await
    {
        Ok(result) => result,
        Err(error) => Err(format!("dh decrypt task failed: {error}")),
    }
}

#[cfg(all(target_os = "wasi", any(test, legacy_catalog_handlers)))]
pub async fn decrypt_dh_content_off_thread(
    server_y_b64: &str,
    content_b64: &str,
    st: &DHState,
) -> Result<Vec<u8>, String> {
    decrypt_dh_content(server_y_b64, content_b64, st)
}

#[cfg(all(test, not(target_os = "wasi")))]
mod tests {
    use super::*;
    use num_bigint::RandBigInt;
    use rand::{rngs::StdRng, SeedableRng};

    #[test]
    fn dh_peer_validation_matches_subgroup_exponentiation() {
        let prime = dh_prime();
        let one = BigUint::from(1u32);
        let two = BigUint::from(2u32);
        let mut rng = StdRng::seed_from_u64(3526);
        let peers = [
            BigUint::ZERO,
            one.clone(),
            two.clone(),
            prime - two,
            prime - &one,
            prime.clone(),
            prime + one,
        ];
        for peer in peers
            .into_iter()
            .chain((0..24).map(|_| rng.gen_biguint_below(prime)))
        {
            assert_eq!(
                validate_dh_peer_jacobi(&peer),
                crate::upstream::validate_peer_pubkey(&peer, prime, dh_prime_order()),
            );
        }
    }
}
