package loanbook

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
)

// Save writes the loans, one line each, to path.
func Save(path string, loans []Loan) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer f.Close()
	w := bufio.NewWriter(f)
	for _, l := range loans {
		fmt.Fprintf(w, "%s,%s,%d\n", l.Borrower, l.Item, l.Days)
	}
	return w.Flush()
}

// Load reads the loans written by Save.
func Load(path string) ([]Loan, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var out []Loan
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		l, err := ParseLine(sc.Text())
		if err != nil {
			return nil, err
		}
		out = append(out, l)
	}
	return out, sc.Err()
}

// DefaultPath is where the desk keeps the book: $LOANBOOK_HOME/loans.csv, or ./loans.csv.
func DefaultPath() string {
	if home := os.Getenv("LOANBOOK_HOME"); home != "" {
		return filepath.Join(home, "loans.csv")
	}
	return "loans.csv"
}
