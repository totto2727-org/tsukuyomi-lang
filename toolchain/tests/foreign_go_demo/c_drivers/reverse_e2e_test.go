package tkyclient_test

import (
	"bytes"
	"errors"
	"testing"

	"example.com/tkyclient"
)

func TestReverseEmitGoClientAndErrors(t *testing.T) {
	tkyclient.MockResetCounters()

	sum, err := tkyclient.Add(15, 27)
	if err != nil || sum != 42 {
		t.Fatalf("Add(15, 27) = (%d, %v), want (42, nil)", sum, err)
	}

	msg, err := tkyclient.Greet("ヤッチョ")
	if err != nil || msg != "hello from tsukuyomi, ヤッチョ!" {
		t.Fatalf("Greet failed: (%q, %v)", msg, err)
	}

	_, err = tkyclient.Greet("")
	var tkyErr *tkyclient.TkyError
	if !errors.As(err, &tkyErr) || tkyErr.Code != "EMPTY_NAME" {
		t.Fatalf("expected EMPTY_NAME TkyError, got %v", err)
	}

	inBytes := []byte{0x00, 0x11, 0x22, 0x00, 0xFF}
	gotBytes, err := tkyclient.EchoBytes(inBytes)
	if err != nil || !bytes.Equal(gotBytes, inBytes) {
		t.Fatalf("EchoBytes mismatch: got %v err %v", gotBytes, err)
	}

	emptyOut, err := tkyclient.EchoBytes(nil)
	if err != nil || len(emptyOut) != 0 {
		t.Fatalf("EchoBytes(nil) mismatch: got %v err %v", emptyOut, err)
	}

	q, err := tkyclient.Div(90, 3)
	if err != nil || q != 30 {
		t.Fatalf("Div(90, 3) = (%d, %v), want (30, nil)", q, err)
	}

	_, err = tkyclient.Div(9, 0)
	if !errors.As(err, &tkyErr) || tkyErr.Code != "DIV_ZERO" {
		t.Fatalf("expected DIV_ZERO TkyError, got %v", err)
	}

	slabTotal, err := tkyclient.SumSlab([]int64{3, 7, -2, 12})
	if err != nil || slabTotal != 20 {
		t.Fatalf("SumSlab = (%d, %v), want (20, nil)", slabTotal, err)
	}

	allocs := tkyclient.MockAllocCount()
	frees := tkyclient.MockFreeCount()
	live := tkyclient.MockLiveAllocs()
	if allocs != frees || live != 0 {
		t.Fatalf("reverse E2E leak: allocs=%d frees=%d live=%d", allocs, frees, live)
	}
	t.Logf("REVERSE_E2E_OK allocs=%d frees=%d live=%d", allocs, frees, live)
}
