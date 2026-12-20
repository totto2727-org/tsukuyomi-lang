package tkyclient

/*
#cgo CFLAGS: -I${SRCDIR} -I${SRCDIR}/../include
#cgo LDFLAGS: -L${SRCDIR}/../mock_lib -lmock_tky_server
#include "mock_tky_server.h"
*/
import "C"

func MockLiveAllocs() int64 {
	return int64(C.tky_mock_live_allocs())
}

func MockAllocCount() uint64 {
	return uint64(C.tky_mock_alloc_count())
}

func MockFreeCount() uint64 {
	return uint64(C.tky_mock_free_count())
}

func MockResetCounters() {
	C.tky_mock_reset_counters()
}
