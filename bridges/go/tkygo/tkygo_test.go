package tkygo

import (
	"bytes"
	"errors"
	"testing"
)

type testCodedErr struct {
	code string
	msg  string
}

func (e testCodedErr) Code() string  { return e.code }
func (e testCodedErr) Error() string { return e.msg }

func TestOkPrimitiveEnvelopesAndIdempotentFree(t *testing.T) {
	u := OkUnit()
	if u.Status != StatusOK || u.PayloadKind != KindUnit {
		t.Fatalf("unexpected unit envelope: %+v", u)
	}
	FreeResult(&u)
	FreeResult(&u)
	if u.Status != StatusFreed {
		t.Fatalf("expected StatusFreed, got %d", u.Status)
	}

	i := FromResultInt64(42, nil)
	if i.Status != StatusOK || i.PayloadKind != KindInt64 || i.I64Val != 42 {
		t.Fatalf("unexpected int64 envelope: %+v", i)
	}
	FreeResult(&i)

	f := FromResultFloat64(3.5, nil)
	if f.Status != StatusOK || f.PayloadKind != KindFloat64 || f.F64Val != 3.5 {
		t.Fatalf("unexpected float64 envelope: %+v", f)
	}
	FreeResult(&f)

	b := FromResultBool(true, nil)
	if b.Status != StatusOK || b.PayloadKind != KindBool || b.I64Val != 1 {
		t.Fatalf("unexpected bool envelope: %+v", b)
	}
	FreeResult(&b)
}

func TestStringBytesAndEmptyGuards(t *testing.T) {
	emptyStr := OkString("")
	if emptyStr.DataPtr != nil || emptyStr.DataLen != 0 {
		t.Fatalf("expected nil/0 for empty string")
	}
	FreeResult(&emptyStr)

	utf8 := FromResultString("こんにちは Tsukuyomi", nil)
	got := CopyFromCString(utf8.DataPtr, utf8.DataLen)
	if got != "こんにちは Tsukuyomi" {
		t.Fatalf("utf8 mismatch: %q", got)
	}
	FreeResult(&utf8)
	FreeResult(&utf8)

	emptyBytes := OkBytes(nil)
	if emptyBytes.DataPtr != nil || emptyBytes.DataLen != 0 {
		t.Fatalf("expected nil/0 for empty bytes")
	}
	FreeResult(&emptyBytes)

	payload := []byte{0x00, 0x01, 0x7f, 0x80, 0xff}
	res := FromResultBytes(payload, nil)
	gotBytes := CopyFromCBytes(res.DataPtr, res.DataLen)
	if !bytes.Equal(gotBytes, payload) {
		t.Fatalf("bytes mismatch: got %v want %v", gotBytes, payload)
	}
	FreeResult(&res)
}

func TestSlabRoundTripAndErrorClassification(t *testing.T) {
	elems := []int64{-9, 0, 7, 1024, 999999999}
	slab := FromResultSlab(elems, nil)
	decoded, err := CopyFromCSlab(slab.DataPtr, slab.DataLen)
	if err != nil {
		t.Fatalf("CopyFromCSlab failed: %v", err)
	}
	if len(decoded) != len(elems) {
		t.Fatalf("slab len mismatch: got %d want %d", len(decoded), len(elems))
	}
	for i := range elems {
		if decoded[i] != elems[i] {
			t.Fatalf("slab[%d] mismatch: got %d want %d", i, decoded[i], elems[i])
		}
	}
	FreeResult(&slab)

	errRes := FromResultInt64(0, testCodedErr{code: "DIV_ZERO", msg: "denominator is zero"})
	if errRes.Status != StatusErr || errRes.ErrCode == nil || errRes.ErrMsg == nil {
		t.Fatalf("expected error envelope: %+v", errRes)
	}
	FreeResult(&errRes)

	if got := ClassifyError(errors.New("plain")); got != "GO_ERROR" {
		t.Fatalf("expected GO_ERROR default, got %q", got)
	}
}
