package loanbook

import (
	"path/filepath"
	"testing"
)

// bookPath is where the tests keep their book.
func bookPath(t *testing.T) string {
	return filepath.Join(t.TempDir(), "loans.csv")
}

func TestSaveLoad(t *testing.T) {
	loans := []Loan{{"ana", "drill", 3}}
	if err := Save(bookPath(t), loans); err != nil {
		t.Fatal(err)
	}
	got, err := Load(bookPath(t))
	if err != nil || len(got) != 1 || got[0] != loans[0] {
		t.Fatalf("got %v, %v", got, err)
	}
}
