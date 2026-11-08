// Package loanbook reads the tool-lending desk's loan lines and counts what is out.
package loanbook

import (
	"errors"
	"strconv"
	"strings"
)

// Loan is one tool lent to one neighbour.
type Loan struct {
	Borrower string
	Item     string
	Days     int
}

// ErrFormat is returned for a line that is not "borrower,item,days".
var ErrFormat = errors.New("loanbook: want borrower,item,days")

// ParseLine reads one "borrower,item,days" line.
func ParseLine(line string) (Loan, error) {
	parts := strings.Split(strings.TrimSpace(line), ",")
	if len(parts) != 3 {
		return Loan{}, ErrFormat
	}
	days, err := strconv.Atoi(strings.TrimSpace(parts[2]))
	if err != nil || days < 1 {
		return Loan{}, ErrFormat
	}
	return Loan{
		Borrower: strings.TrimSpace(parts[0]),
		Item:     strings.TrimSpace(parts[1]),
		Days:     days,
	}, nil
}
