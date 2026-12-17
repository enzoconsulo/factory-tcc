mod helper;

use splitbill::split::split_bill;

#[test]
fn an_even_bill_is_split_evenly() {
    let (total, people) = helper::dinner();
    assert_eq!(split_bill(total, people), vec![2_500; 4]);
}
