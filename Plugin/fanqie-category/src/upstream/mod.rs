//! Signed upstream HTTP access, device rotation, DH/CM key exchange.

pub(crate) mod budget;
pub mod client;
pub mod cm;
pub mod dh;
#[cfg_attr(target_os = "wasi", path = "../novel_guest/http.rs")]
pub mod http;
mod playback_identity;
pub(crate) mod playback_routes;
pub(crate) mod playback_trace;

/// Test seam: clears the process-wide playback door health so one scenario
/// cannot inherit another's cooldowns. Production never calls it.
#[doc(hidden)]
pub fn reset_playback_route_state_for_tests() {
    playback_routes::reset_state_for_tests();
}
#[cfg(any(
    all(target_os = "wasi", feature = "novel-wasm-shuqi"),
    test,
    feature = "source-tests",
    feature = "novel-android-shuqi"
))]
pub mod shuqi;

pub use client::{ClientError, PinnedDevice, UpstreamClient, UpstreamRequest};
pub use http::{HttpTransport, RawResponse, TransportError};

use num_bigint::BigUint;
use num_traits::One;

/// Validates a peer's DH/CM public value `y` against the group prime `p`
/// before any shared secret is derived from it.
///
/// `q` is the prime-order subgroup order `(p - 1) / 2`. Callers cache it per
/// group (see `cm.rs` / `dh.rs`): it is fixed for a prime and involves no
/// per-session secret, so no handshake needs to derive it again.
///
/// Rejects degenerate values without changing the wire format:
/// - out of range (`2 <= y <= p - 2`): excludes 0, 1, p-1, p and anything
///   above the field (this already covers the identity and the order-2
///   element);
/// - small-subgroup values: for the safe primes used here (`p = 2q + 1`),
///   a legitimate peer value lies in the prime-order subgroup, i.e.
///   `y^q == 1 (mod p)`. Anything else would pull the shared secret into
///   a tiny subgroup an attacker can enumerate.
///
/// Native callers run this full-size exponentiation on the blocking pool.
pub fn validate_peer_pubkey(y: &BigUint, p: &BigUint, q: &BigUint) -> Result<(), String> {
    validate_peer_pubkey_range(y, p)?;
    // Small-subgroup check: require y^q == 1 mod p.
    if y.modpow(q, p) != BigUint::one() {
        return Err("peer public key is not in the prime-order subgroup".to_string());
    }
    Ok(())
}

/// In a fixed safe-prime group, a Jacobi symbol of +1 is equivalent to
/// y^((p-1)/2) == 1 mod p. Quadratic reciprocity avoids a full-size public
/// exponentiation in the WASM interpreter.
/// See Handbook of Applied Cryptography, Algorithm 2.149.
#[cfg(any(test, target_os = "wasi"))]
fn validate_peer_pubkey_jacobi(peer: &BigUint, prime: &BigUint) -> Result<(), String> {
    validate_peer_pubkey_range(peer, prime)?;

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

fn validate_peer_pubkey_range(y: &BigUint, p: &BigUint) -> Result<(), String> {
    let two = BigUint::from(2u32);
    let p_minus_2 = p - &two;
    // Excludes 0, 1, p - 1, p and anything above the field.
    if y < &two || y > &p_minus_2 {
        return Err("peer public key out of range".to_string());
    }
    Ok(())
}

#[cfg(test)]
mod peer_pubkey_tests {
    use super::*;

    // Small safe prime for tests: p = 2*11 + 1 = 23, q = 11.
    fn p() -> BigUint {
        BigUint::from(23u32)
    }

    fn q() -> BigUint {
        BigUint::from(11u32)
    }

    #[test]
    fn accepts_subgroup_members() {
        // 2 is a generator of the order-11 subgroup mod 23 (2^11 == 1).
        assert!(validate_peer_pubkey(&BigUint::from(2u32), &p(), &q()).is_ok());
        assert!(validate_peer_pubkey(&BigUint::from(4u32), &p(), &q()).is_ok());
    }

    #[test]
    fn rejects_degenerate_and_out_of_range_values() {
        for bad in [0u32, 1, 22, 23, 24, 100] {
            assert!(
                validate_peer_pubkey(&BigUint::from(bad), &p(), &q()).is_err(),
                "{bad} must be rejected"
            );
        }
    }

    #[test]
    fn rejects_small_subgroup_values() {
        // 5 is in range [2, p-2] but is a quadratic non-residue mod 23,
        // so 5^11 == 22 != 1: only the subgroup check rejects it.
        assert!(validate_peer_pubkey(&BigUint::from(5u32), &p(), &q()).is_err());
    }
}
