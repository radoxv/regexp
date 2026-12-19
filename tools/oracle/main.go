package main

import (
	"bufio"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"strings"
	"unicode/utf8"
)

type request struct {
	Pattern string `json:"pattern"`
	Text    string `json:"text"`
	Domain  string `json:"domain"`
	Policy  string `json:"policy"`
	Start   int    `json:"start"`
}

type response struct {
	OK       bool    `json:"ok"`
	Code     int     `json:"code"`
	Captures []int   `json:"captures"`
	Both     []int   `json:"both"`
	Anchored []int   `json:"anchored"`
	All      [][]int `json:"all"`
}

func convert(input []byte, raw bool) (string, []int) {
	if !raw {
		return string(input), nil
	}
	var b strings.Builder
	toByte := make([]int, 2*len(input)+1)
	for i, x := range input {
		toByte[b.Len()] = i
		b.WriteRune(rune(x))
	}
	toByte[b.Len()] = len(input)
	return b.String(), toByte[:b.Len()+1]
}

func offsets(indices, mapping []int) []int {
	if indices == nil {
		return []int{}
	}
	if mapping != nil {
		for i, x := range indices {
			if x >= 0 {
				indices[i] = mapping[x]
			}
		}
	}
	return indices
}

func prefix(runes int) string {
	var p strings.Builder
	p.WriteString(`\A`)
	for runes > 0 {
		n := min(runes, 1000)
		fmt.Fprintf(&p, "(?s:.{%d})", n)
		runes -= n
	}
	return p.String()
}

func captureWrapper(pattern, text, before, after string, mapping []int) ([]int, error) {
	r, err := regexp.Compile(before + "(" + pattern + ")" + after)
	if err != nil {
		return nil, fmt.Errorf("compile oracle wrapper: %w", err)
	}
	span := r.FindStringSubmatchIndex(text)
	if span != nil {
		span = span[2:]
	}
	return offsets(span, mapping), nil
}

func compare(q request) (response, error) {
	out := response{Captures: []int{}, Both: []int{}, Anchored: []int{}, All: [][]int{}}
	p, err := hex.DecodeString(q.Pattern)
	if err != nil {
		return out, err
	}
	data, err := hex.DecodeString(q.Text)
	if err != nil {
		return out, err
	}
	if q.Start < 0 || q.Start > len(data) {
		return out, fmt.Errorf("invalid oracle start: %d", q.Start)
	}
	if q.Domain != "A" && q.Domain != "B" && q.Domain != "C" && q.Domain != "B-neg" {
		return out, fmt.Errorf("unknown Go oracle domain: %s", q.Domain)
	}
	if q.Domain == "B" {
		for _, b := range append(append([]byte{}, p...), data...) {
			if b >= 128 {
				return out, fmt.Errorf("non-ASCII data in domain B")
			}
		}
	}
	if q.Domain != "C" && (!utf8.Valid(data) || !utf8.Valid(data[:q.Start])) {
		return out, fmt.Errorf("invalid UTF-8 input in Go oracle domain %s", q.Domain)
	}
	pattern := string(p)
	if q.Policy == "insensitive" {
		pattern = "(?i)" + pattern
	}
	r, err := regexp.Compile(pattern)
	if err != nil {
		return out, nil
	}
	out.OK = true
	text, mapping := convert(data, q.Domain == "C")
	runes := q.Start
	if mapping == nil {
		runes = utf8.RuneCount(data[:q.Start])
	}
	before := prefix(runes)
	if q.Start == 0 {
		out.Captures = offsets(r.FindStringSubmatchIndex(text), mapping)
	} else {
		out.Captures, err = captureWrapper(pattern, text, before+`(?s:.*?)`, "", mapping)
		if err != nil {
			return out, err
		}
	}
	out.Both, err = captureWrapper(pattern, text, before, `\z`, mapping)
	if err != nil {
		return out, err
	}
	out.Anchored, err = captureWrapper(pattern, text, before, "", mapping)
	if err != nil {
		return out, err
	}
	for _, match := range r.FindAllStringSubmatchIndex(text, -1) {
		out.All = append(out.All, offsets(match[:2], mapping))
	}
	return out, nil
}

func run() error {
	lines := bufio.NewScanner(os.Stdin)
	lines.Buffer(make([]byte, 4096), 16<<20)
	enc := json.NewEncoder(os.Stdout)
	for lines.Scan() {
		var q request
		if err := json.Unmarshal(lines.Bytes(), &q); err != nil {
			return err
		}
		out, err := compare(q)
		if err != nil {
			return err
		}
		if err := enc.Encode(out); err != nil {
			return err
		}
	}
	return lines.Err()
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
