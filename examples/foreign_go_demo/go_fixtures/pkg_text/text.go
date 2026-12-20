package pkg_text

import (
	"strings"
	"sync"
)

type CodedError struct {
	code string
	msg  string
}

func (e CodedError) Code() string  { return e.code }
func (e CodedError) Error() string { return e.msg }

func FormatGreeting(name string) (string, error) {
	if strings.TrimSpace(name) == "" {
		return "", CodedError{code: "EMPTY_NAME", msg: "name must not be blank"}
	}
	return "こんにちは, " + name + "!", nil
}

func ReverseBytes(data []byte) []byte {
	out := make([]byte, len(data))
	for i := range data {
		out[len(data)-1-i] = data[i]
	}
	return out
}

// ParallelTransform uppercases rune chunks concurrently using goroutines.
func ParallelTransform(input string) (string, error) {
	if input == "" {
		return "", CodedError{code: "EMPTY_INPUT", msg: "input must not be empty"}
	}
	runes := []rune(input)
	workers := 3
	if len(runes) < workers {
		workers = len(runes)
	}
	chunk := (len(runes) + workers - 1) / workers
	parts := make([]string, workers)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		start := w * chunk
		if start >= len(runes) {
			break
		}
		end := start + chunk
		if end > len(runes) {
			end = len(runes)
		}
		wg.Add(1)
		go func(idx int, sub []rune) {
			defer wg.Done()
			parts[idx] = strings.ToUpper(string(sub))
		}(w, runes[start:end])
	}
	wg.Wait()
	return strings.Join(parts, ""), nil
}
