/// Splits `seeds` into envelopes of at most `per_envelope` seeds each.
pub fn pack_envelopes(seeds: u32, per_envelope: u32) -> Vec<u32> {
    assert!(per_envelope > 0, "per_envelope must be positive");
    let full = seeds / per_envelope;
    vec![per_envelope; full as usize]
}

/// The label glued on a bag of envelopes.
///
/// ```
/// assert_eq!(seedswap::pack::label(&[25, 25, 10]), "3 envelopes (60 seeds)");
/// ```
pub fn label(envelopes: &[u32]) -> String {
    assert!(!envelopes.is_empty(), "nothing packed");
    let total: u32 = envelopes.iter().sum();
    format!("{} envelopes ({} seeds)", envelopes.len(), total)
}
