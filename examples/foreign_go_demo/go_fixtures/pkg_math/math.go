package pkg_math

import "sync"

type CodedError struct {
	code string
	msg  string
}

func (e CodedError) Code() string  { return e.code }
func (e CodedError) Error() string { return e.msg }

func Add(a int64, b int64) int64 {
	return a + b
}

func SafeDiv(a int64, b int64) (int64, error) {
	if b == 0 {
		return 0, CodedError{code: "DIV_ZERO", msg: "denominator is zero"}
	}
	return a / b, nil
}

// ParallelSum splits elems across goroutines and reduces partial sums through a channel.
func ParallelSum(elems []int64) int64 {
	if len(elems) == 0 {
		return 0
	}
	workers := 4
	if len(elems) < workers {
		workers = len(elems)
	}
	chunk := (len(elems) + workers - 1) / workers
	partial := make(chan int64, workers)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		start := w * chunk
		if start >= len(elems) {
			break
		}
		end := start + chunk
		if end > len(elems) {
			end = len(elems)
		}
		sub := elems[start:end]
		wg.Add(1)
		go func(slice []int64) {
			defer wg.Done()
			var sum int64
			for _, v := range slice {
				sum += v
			}
			partial <- sum
		}(sub)
	}
	wg.Wait()
	close(partial)
	var total int64
	for p := range partial {
		total += p
	}
	return total
}

func ScaleFloat(x float64, factor float64) float64 {
	return x * factor
}

func IsEven(n int64) bool {
	return n%2 == 0
}

func Noop() {}
