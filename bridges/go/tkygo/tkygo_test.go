package tkygo

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"testing"
	"unsafe"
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
	got, err := CopyFromCString(utf8.DataPtr, utf8.DataLen)
	if err != nil || got != "こんにちは Tsukuyomi" {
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
	gotBytes, err := CopyFromCBytes(res.DataPtr, res.DataLen)
	if err != nil || !bytes.Equal(gotBytes, payload) {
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

func TestOwnershipPlan(t *testing.T) {
	data, err := os.ReadFile("../../ownership/plan.json")
	if err != nil {
		t.Fatal(err)
	}
	var plan struct {
		Cases []struct {
			ID    string
			Steps []struct{ Action string }
		}
	}
	if err := json.Unmarshal(data, &plan); err != nil {
		t.Fatal(err)
	}
	if len(plan.Cases) != 2 {
		t.Fatal("missing ownership cases")
	}
	for _, scenario := range plan.Cases {
		t.Run(scenario.ID, func(t *testing.T) {
			var result Result
			defer FreeResult(&result)
			for _, step := range scenario.Steps {
				switch step.Action {
				case "acquire":
					result = OkString("owned")
					if result.Status != StatusOK || result.DataPtr == nil {
						t.Fatal("expected a live C buffer")
					}
				case "release", "repeat_release":
					if (result.Status == StatusFreed) != (step.Action == "repeat_release") {
						t.Fatal("unexpected state before", step.Action)
					}
					FreeResult(&result)
					if result.Status != StatusFreed || result.DataPtr != nil || result.DataLen != 0 {
						t.Fatal("result still owns its payload after", step.Action)
					}
				default:
					t.Fatal("unknown ownership action", step.Action)
				}
			}
			if result.Status != StatusFreed {
				t.Fatal("incomplete ownership case")
			}
		})
	}
}

func TestCopyFromCLength(t *testing.T) {
	data := []byte("a\x00b")
	ptr := unsafe.Pointer(&data[0])
	if str, err := CopyFromCString(nil, 0); err != nil || str != "" {
		t.Fatal("empty string rejected")
	}
	if buf, err := CopyFromCBytes(nil, 0); err != nil || buf == nil || len(buf) != 0 {
		t.Fatal("empty bytes rejected")
	}
	if _, err := CopyFromCString(nil, 1); err == nil {
		t.Fatal("missing buffer accepted")
	}
	str, strErr := CopyFromCString(ptr, 3)
	buf, bufErr := CopyFromCBytes(ptr, 3)
	if strErr != nil || bufErr != nil || str != string(data) || !bytes.Equal(buf, data) {
		t.Fatal("embedded NUL lost")
	}
	for _, size := range []uint64{1 << 31, 1<<32 + 3} {
		n := uintptr(size)
		if uint64(n) != size {
			continue
		}
		_, bufErr := CopyFromCBytes(ptr, n)
		_, strErr := CopyFromCString(ptr, n)
		if bufErr == nil || strErr == nil {
			t.Fatal("oversized input accepted")
		}
	}
}
