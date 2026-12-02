package tcp

import (
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

type fixedMonotonicClock struct{ tcpip.Clock }

func (fixedMonotonicClock) NowMonotonic() tcpip.MonotonicTime { return tcpip.MonotonicTime{} }

func TestHyStartAckKeepsCongestionWindow(t *testing.T) {
	st := stack.New(stack.Options{Clock: fixedMonotonicClock{tcpip.NewStdClock()}})
	defer st.Close()
	s := &sender{ep: &Endpoint{stack: st}}
	s.SndCwnd = InitialCwnd
	s.Ssthresh = InitialSsthresh
	s.rtt.SRTT = 3 * time.Millisecond
	c := newCubicCC(s)
	c.T = st.Clock().NowMonotonic().Add(-15 * time.Millisecond)

	// This ACK covers a window of data as a rise in RTT makes HyStart
	// leave slow start. A zero sender window would strand queued bytes.
	c.LastRTT = time.Millisecond
	c.CurrRTT = 8 * time.Millisecond
	c.SampleCount = nRTTSample - 1
	c.Update(InitialCwnd, 8*time.Millisecond)
	if s.Ssthresh != InitialCwnd {
		t.Fatalf("HyStart did not exit at %d: ssthresh = %d", InitialCwnd, s.Ssthresh)
	}
	if s.SndCwnd < InitialCwnd {
		t.Fatalf("ACK reduced the sender window from %d to %d", InitialCwnd, s.SndCwnd)
	}
}
