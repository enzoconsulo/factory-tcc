package roster

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
)

// WriteRoster writes the shifts, one line each, to path.
func WriteRoster(path string, shifts []Shift) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer f.Close()
	w := bufio.NewWriter(f)
	for _, s := range shifts {
		fmt.Fprintf(w, "%s,%s,%d\n", s.Volunteer, s.Post, s.Hours)
	}
	return w.Flush()
}

// ReadRoster reads the shifts written by WriteRoster.
func ReadRoster(path string) ([]Shift, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var out []Shift
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		s, err := ParseShift(sc.Text())
		if err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, sc.Err()
}

// StorePath is where the food bank keeps the roster: $ROSTER_HOME/shifts.csv, or ./shifts.csv.
func StorePath() string {
	if home := os.Getenv("ROSTER_HOME"); home != "" {
		return filepath.Join(home, "shifts.csv")
	}
	return "shifts.csv"
}
