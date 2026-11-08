package roster

import "testing"

func mustParse(t *testing.T, line string) Shift {
	s, err := ParseShift(line)
	if err != nil {
		t.Fatalf("ParseShift(%q): %v", line, err)
	}
	return s
}

func TestParseShift(t *testing.T) {
	tests := []struct {
		name string
		line string
		want Shift
	}{
		{"plain", "rosa,sorting,4", Shift{"rosa", "sorting", 4}},
		{"spaces", " omar , fridge , 2 ", Shift{"omar", "fridge", 2}},
	}
	for _, tt := range tests {
		tt := tt
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()
			if got := mustParse(t, tt.line); got != tt.want {
				t.Errorf("got %+v, want %+v", got, tt.want)
			}
		})
	}
}
