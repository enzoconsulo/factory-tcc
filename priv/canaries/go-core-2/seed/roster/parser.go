// Package roster reads the food bank's shift lines and totals the hours of each post.
package roster

import (
	"errors"
	"strconv"
	"strings"
)

// Shift is one stretch of work a volunteer signed up for.
type Shift struct {
	Volunteer string
	Post      string
	Hours     int
}

// ErrFormat is returned for a line that is not "volunteer,post,hours".
var ErrFormat = errors.New("roster: want volunteer,post,hours")

// ParseShift reads one "volunteer,post,hours" line.
func ParseShift(line string) (Shift, error) {
	parts := strings.Split(strings.TrimSpace(line), ",")
	if len(parts) != 3 {
		return Shift{}, ErrFormat
	}
	hours, err := strconv.Atoi(strings.TrimSpace(parts[2]))
	if err != nil || hours < 1 {
		return Shift{}, ErrFormat
	}
	return Shift{
		Volunteer: strings.TrimSpace(parts[0]),
		Post:      strings.TrimSpace(parts[1]),
		Hours:     hours,
	}, nil
}
