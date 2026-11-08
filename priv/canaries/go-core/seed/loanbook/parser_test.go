package loanbook

import "testing"

func mustParse(t *testing.T, line string) Loan {
	l, err := ParseLine(line)
	if err != nil {
		t.Fatalf("ParseLine(%q): %v", line, err)
	}
	return l
}

func TestParseLine(t *testing.T) {
	tests := []struct {
		name string
		line string
		want Loan
	}{
		{"plain", "ana,drill,3", Loan{"ana", "drill", 3}},
		{"spaces", " bruno , ladder , 7 ", Loan{"bruno", "ladder", 7}},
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
