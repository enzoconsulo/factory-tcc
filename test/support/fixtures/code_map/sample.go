package shop

// Price is an amount in cents.
type Price int64

type internalState struct{}

// Total sums the prices.
func Total(prices []Price) Price {
	return 0
}

func (c *Cart) Add(p Price) error {
	return nil
}

func helper() {}
