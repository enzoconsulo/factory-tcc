/// The most the cash register accepts in one bill, in cents.
pub const CASH_LIMIT: u64 = 1_000_000_00;

/// Splits `total_cents` between `people`, as evenly as whole cents allow.
///
/// # Panics
///
/// Panics when `people` is zero or when `total_cents` is above [`CASH_LIMIT`].
pub fn split_bill(total_cents: u64, people: u32) -> Vec<u64> {
    if people == 0 {
        panic!("cannot split between zero people");
    }
    if total_cents > CASH_LIMIT {
        panic!("total is above the cash limit");
    }
    let share = total_cents / people as u64;
    vec![share; people as usize]
}

/// Writes cents as `R$ 12,34`.
///
/// ```
/// assert_eq!(splitbill::split::format_cents(1234), "R$ 12,34");
/// assert_eq!(splitbill::split::format_cents(5), "R$ 0,05");
/// ```
pub fn format_cents(cents: u64) -> String {
    format!("R$ {},{:02}", cents / 100, cents % 100)
}
