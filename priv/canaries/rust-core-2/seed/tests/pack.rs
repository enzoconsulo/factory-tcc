use seedswap::pack::pack_envelopes;

#[test]
fn exact_fit() {
    assert_eq!(pack_envelopes(100, 25), vec![25, 25, 25, 25]);
}
