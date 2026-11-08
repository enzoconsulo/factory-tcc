package loanbook

import "sync"

// Tally counts how many loans each item has.
type Tally struct {
	counts map[string]int
}

// NewTally returns an empty tally.
func NewTally() *Tally {
	return &Tally{counts: map[string]int{}}
}

// Add counts one more loan of item.
func (t *Tally) Add(item string) {
	t.counts[item]++
}

// Count says how many loans of item were added.
func (t *Tally) Count(item string) int {
	return t.counts[item]
}

// CountAll counts the loans with one goroutine per loan, as the import of a big book does.
func CountAll(loans []Loan) *Tally {
	t := NewTally()
	var wg sync.WaitGroup
	for _, l := range loans {
		wg.Add(1)
		go func(item string) {
			defer wg.Done()
			t.Add(item)
		}(l.Item)
	}
	wg.Wait()
	return t
}
