// Package tkygo provides GODEBUG=cgocheck=2 compliant helpers for constructing
// and copying C-heap TkyGoResult envelopes without leaking Go GC pointers.
package tkygo

/*
#cgo CFLAGS: -I${SRCDIR}/../include
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include "tky_go_bridge.h"
#if __has_include("../../../crates/tky-runtime/csrc/tky_ibsl.h")
#include "../../../crates/tky-runtime/csrc/tky_ibsl.h"

static inline int64_t slabCount(const uint8_t *ptr, size_t size) {
    uint64_t count;
    return tky_ibsl_bytes(ptr, size, &count) ? (int64_t)count : -1;
}
#else
// Installed compiler distributions contain the Go bridge object, but
// omit runtime sources. Resolve this symbol at the final C archive link.
static inline int64_t slabCount(const uint8_t *ptr, size_t size) {
    TkyGoSlabView view;
    return tky_go_slab_inspect(ptr, size, &view) ? (int64_t)view.len : -1;
}
#endif
*/
import "C"

import (
	"encoding/binary"
	"errors"
	"math"
	"unsafe"
)

const (
	StatusOK    uint32 = C.TKY_GO_STATUS_OK
	StatusErr   uint32 = C.TKY_GO_STATUS_ERR
	StatusFreed uint32 = C.TKY_GO_STATUS_FREED

	KindUnit    uint32 = C.TKY_GO_KIND_UNIT
	KindInt64   uint32 = C.TKY_GO_KIND_INT64
	KindFloat64 uint32 = C.TKY_GO_KIND_FLOAT64
	KindBool    uint32 = C.TKY_GO_KIND_BOOL
	KindUTF8    uint32 = C.TKY_GO_KIND_UTF8
	KindBytes   uint32 = C.TKY_GO_KIND_BYTES
	KindSlab    uint32 = C.TKY_GO_KIND_SLAB

	SlabHeaderBytes int    = C.TKY_GO_SLAB_HEADER_BYTES
	SlabVersion     uint32 = C.TKY_GO_SLAB_VERSION
	SlabElemSize    uint64 = C.TKY_GO_SLAB_ELEM_SIZE
)

// Result mirrors C.TkyGoResult using package-exported Go types so generated
// package main wrappers can exchange envelopes across Go package boundaries.
// All non-nil pointers are strictly C-heap allocated (never Go GC pointers).
type Result struct {
	Status      uint32
	PayloadKind uint32
	I64Val      int64
	F64Val      float64
	DataPtr     unsafe.Pointer
	DataLen     uintptr
	ErrCode     unsafe.Pointer
	ErrMsg      unsafe.Pointer
}

// IntoC writes this Result into a *C.TkyGoResult passed as unsafe.Pointer.
func (r Result) IntoC(dst unsafe.Pointer) {
	out := (*C.TkyGoResult)(dst)
	out.status = C.uint32_t(r.Status)
	out.payload_kind = C.uint32_t(r.PayloadKind)
	out.i64_val = C.int64_t(r.I64Val)
	out.f64_val = C.double(r.F64Val)
	out.data_ptr = (*C.uint8_t)(r.DataPtr)
	out.data_len = C.size_t(r.DataLen)
	out.err_code = (*C.char)(r.ErrCode)
	out.err_msg = (*C.char)(r.ErrMsg)
}

// FreeResult idempotently releases any C-heap buffers owned by r.
// Intended for Go-side unit tests; C callers use tky_go_result_free.
func FreeResult(r *Result) {
	if r == nil || r.Status == StatusFreed {
		return
	}
	if r.DataPtr != nil {
		C.free(r.DataPtr)
		r.DataPtr = nil
	}
	r.DataLen = 0
	if r.ErrCode != nil {
		C.free(r.ErrCode)
		r.ErrCode = nil
	}
	if r.ErrMsg != nil {
		C.free(r.ErrMsg)
		r.ErrMsg = nil
	}
	r.I64Val = 0
	r.F64Val = 0
	r.Status = StatusFreed
}

// CodedError may be implemented by Go errors to report a stable machine code
// mapped into Tsukuyomi GoError { code, message }.
type CodedError interface {
	error
	Code() string
}

// ClassifyError returns the error code for err, defaulting to "GO_ERROR".
func ClassifyError(err error) string {
	var ce CodedError
	if errors.As(err, &ce) && ce.Code() != "" {
		return ce.Code()
	}
	return "GO_ERROR"
}

// OkUnit constructs a successful UNIT envelope with zero heap allocations.
func OkUnit() Result {
	return Result{
		Status:      StatusOK,
		PayloadKind: KindUnit,
	}
}

// OkInt64 constructs a successful INT64 envelope with zero heap allocations.
func OkInt64(v int64) Result {
	return Result{
		Status:      StatusOK,
		PayloadKind: KindInt64,
		I64Val:      v,
	}
}

// OkFloat64 constructs a successful FLOAT64 envelope with zero heap allocations.
func OkFloat64(v float64) Result {
	return Result{
		Status:      StatusOK,
		PayloadKind: KindFloat64,
		F64Val:      v,
	}
}

// OkBool constructs a successful BOOL envelope with zero heap allocations.
func OkBool(v bool) Result {
	var iv int64
	if v {
		iv = 1
	}
	return Result{
		Status:      StatusOK,
		PayloadKind: KindBool,
		I64Val:      iv,
	}
}

// OkString copies UTF-8 bytes into the C heap (never exposing Go string memory).
func OkString(s string) Result {
	if len(s) == 0 {
		return Result{
			Status:      StatusOK,
			PayloadKind: KindUTF8,
		}
	}
	raw := []byte(s)
	ptr := C.CBytes(raw)
	return Result{
		Status:      StatusOK,
		PayloadKind: KindUTF8,
		DataPtr:     ptr,
		DataLen:     uintptr(len(raw)),
	}
}

// OkBytes copies raw bytes into the C heap (never exposing Go slice memory).
func OkBytes(b []byte) Result {
	if len(b) == 0 {
		return Result{
			Status:      StatusOK,
			PayloadKind: KindBytes,
		}
	}
	ptr := C.CBytes(b)
	return Result{
		Status:      StatusOK,
		PayloadKind: KindBytes,
		DataPtr:     ptr,
		DataLen:     uintptr(len(b)),
	}
}

// OkSlab copies int64 elements into a C-heap IBSL v1 buffer (64-byte header + LE payload).
func OkSlab(elems []int64) Result {
	total := SlabHeaderBytes + len(elems)*int(SlabElemSize)
	buf := make([]byte, total)
	copy(buf[24:28], "IBSL")
	binary.LittleEndian.PutUint32(buf[28:32], SlabVersion)
	binary.LittleEndian.PutUint64(buf[32:40], uint64(len(elems)))
	binary.LittleEndian.PutUint64(buf[40:48], SlabElemSize)
	for i, elem := range elems {
		off := SlabHeaderBytes + i*int(SlabElemSize)
		binary.LittleEndian.PutUint64(buf[off:off+8], uint64(elem))
	}
	ptr := C.CBytes(buf)
	return Result{
		Status:      StatusOK,
		PayloadKind: KindSlab,
		DataPtr:     ptr,
		DataLen:     uintptr(total),
	}
}

// ErrCode constructs an ERR envelope with C-heap copied code and message strings.
func ErrCode(code string, msg string) Result {
	effCode := code
	if effCode == "" {
		effCode = "GO_ERROR"
	}
	return Result{
		Status:      StatusErr,
		PayloadKind: KindUnit,
		ErrCode:     unsafe.Pointer(C.CString(effCode)),
		ErrMsg:      unsafe.Pointer(C.CString(msg)),
	}
}

// FromResultUnit converts a Go error into an OkUnit or ErrCode envelope.
func FromResultUnit(err error) Result {
	if err != nil {
		return ErrCode(ClassifyError(err), err.Error())
	}
	return OkUnit()
}

// FromResultInt64 converts a Go (int64, error) pair into a TkyGoResult envelope.
func FromResultInt64(v int64, err error) Result {
	if err != nil {
		return ErrCode(ClassifyError(err), err.Error())
	}
	return OkInt64(v)
}

// FromResultFloat64 converts a Go (float64, error) pair into a TkyGoResult envelope.
func FromResultFloat64(v float64, err error) Result {
	if err != nil {
		return ErrCode(ClassifyError(err), err.Error())
	}
	return OkFloat64(v)
}

// FromResultBool converts a Go (bool, error) pair into a TkyGoResult envelope.
func FromResultBool(v bool, err error) Result {
	if err != nil {
		return ErrCode(ClassifyError(err), err.Error())
	}
	return OkBool(v)
}

// FromResultString converts a Go (string, error) pair into a TkyGoResult envelope.
func FromResultString(v string, err error) Result {
	if err != nil {
		return ErrCode(ClassifyError(err), err.Error())
	}
	return OkString(v)
}

// FromResultBytes converts a Go ([]byte, error) pair into a TkyGoResult envelope.
func FromResultBytes(v []byte, err error) Result {
	if err != nil {
		return ErrCode(ClassifyError(err), err.Error())
	}
	return OkBytes(v)
}

// FromResultSlab converts a Go ([]int64, error) pair into a TkyGoResult envelope.
func FromResultSlab(elems []int64, err error) Result {
	if err != nil {
		return ErrCode(ClassifyError(err), err.Error())
	}
	return OkSlab(elems)
}

// CopyFromCBytes copies n bytes from C memory into a freshly allocated Go slice.
// A size outside the C.int range is rejected before accessing ptr.
func CopyFromCBytes(ptr unsafe.Pointer, n uintptr) ([]byte, error) {
	if n > math.MaxInt32 {
		return nil, errors.New("buffer exceeds GoBytes limit")
	}
	if n == 0 {
		return []byte{}, nil
	}
	if ptr == nil {
		return nil, errors.New("missing nonempty buffer")
	}
	return C.GoBytes(ptr, C.int(n)), nil
}

// CopyFromCString copies n UTF-8 bytes from C memory into a Go string.
func CopyFromCString(ptr unsafe.Pointer, n uintptr) (string, error) {
	data, err := CopyFromCBytes(ptr, n)
	return string(data), err
}

// CopyFromCSlab validates an IBSL v1 buffer in C memory and copies its int64
// elements into a freshly allocated Go slice.
func CopyFromCSlab(ptr unsafe.Pointer, n uintptr) ([]int64, error) {
	if ptr == nil || n < uintptr(SlabHeaderBytes) {
		return nil, errors.New("invalid IBSL slab: buffer too short")
	}
	if n > uintptr(math.MaxInt32) {
		return nil, errors.New("invalid IBSL slab: buffer exceeds bridge size limit")
	}
	raw := unsafe.Slice((*byte)(ptr), n)
	count := C.slabCount((*C.uint8_t)(ptr), C.size_t(n))
	if count < 0 {
		return nil, errors.New("invalid IBSL slab: header or payload length mismatch")
	}
	out := make([]int64, int(count))
	for i := 0; i < int(count); i++ {
		off := SlabHeaderBytes + i*int(SlabElemSize)
		out[i] = int64(binary.LittleEndian.Uint64(raw[off : off+8]))
	}
	return out, nil
}
