package roster

import "sync"

// Headcount totals the volunteer hours of each post.
type Headcount struct {
	hours map[string]int
}

// NewHeadcount returns an empty headcount.
func NewHeadcount() *Headcount {
	return &Headcount{hours: map[string]int{}}
}

// Add puts n more hours on post.
func (h Headcount) Add(post string, n int) {
	h.hours[post] += n
}

// Hours says how many hours were added to post.
func (h Headcount) Hours(post string) int {
	return h.hours[post]
}

// HoursPerPost totals the shifts with one goroutine per shift, as the monthly import does.
func HoursPerPost(shifts []Shift) *Headcount {
	h := NewHeadcount()
	var wg sync.WaitGroup
	for _, s := range shifts {
		wg.Add(1)
		go func(post string, n int) {
			defer wg.Done()
			h.Add(post, n)
		}(s.Post, s.Hours)
	}
	wg.Wait()
	return h
}
