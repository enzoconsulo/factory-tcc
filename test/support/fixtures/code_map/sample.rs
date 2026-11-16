/// An amount in cents.
#[derive(Debug, Clone)]
pub struct Price(i64);

pub enum Currency {
    Brl,
}

/// Sums the prices.
pub fn total<'a>(prices: &'a [Price]) -> Price {
    Price(0)
}

pub trait Priced {
    fn price(&self) -> Price;
}

fn helper() {}
