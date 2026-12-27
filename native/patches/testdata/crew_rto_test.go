package tcp

import (
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// SACK recovery can leave Outstanding at 0 while bytes are still
// unacknowledged. If the tail of the data was lost, only a timer can get
// it resent: with none armed the peer waits for it forever.
func TestUnackedDataAlwaysArmsTheRetransmitTimer(t *testing.T) {
	st := stack.New(stack.Options{Clock: tcpip.NewStdClock()})
	defer st.Close()
	s := &sender{ep: &Endpoint{stack: st}}
	s.RTO = time.Hour
	s.resendTimer.init(st.Clock(), func() {})
	s.probeTimer.init(st.Clock(), func() {})
	defer s.resendTimer.cleanup()
	s.SndWnd = 1 << 16
	s.SndUna, s.SndNxt = 1000, 3000
	s.Outstanding = 0

	s.postXmit(false /* dataSent */, false /* shouldScheduleProbe */)
	if !s.resendTimer.enabled() {
		t.Fatal("2000 bytes are unacknowledged and no timer is armed to resend them")
	}
}
