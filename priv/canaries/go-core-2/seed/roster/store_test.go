package roster

import (
	"path/filepath"
	"testing"
)

// rosterFile is where the tests keep their roster.
func rosterFile(t *testing.T) string {
	return filepath.Join(t.TempDir(), "shifts.csv")
}

func TestWriteRead(t *testing.T) {
	shifts := []Shift{{"rosa", "sorting", 4}}
	if err := WriteRoster(rosterFile(t), shifts); err != nil {
		t.Fatal(err)
	}
	got, err := ReadRoster(rosterFile(t))
	if err != nil || len(got) != 1 || got[0] != shifts[0] {
		t.Fatalf("got %v, %v", got, err)
	}
}
