package netstack

import (
	"net"
	"net/netip"
	"sort"
	"sync/atomic"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

// A flow is one proxied TCP connection, tracked while it's open so the
// watchdog can find stalls, and so whatever is still open when the VM goes
// gets logged.
//
// Either end of the guest's side can stall, and each has its own check.
//
// The guest: it owes an answer and sends nothing at all on the
// flow for the stall timeout. It owes one once gVisor's retransmission
// timer fires after the guest's last segment: the timer runs only while
// bytes to the guest are unacknowledged or its window is closed. A live
// guest always answers: it acknowledges data, and when it isn't reading
// it still answers the window probes gVisor sends every guestMaxRTO at
// most. So a guest applying backpressure is never a stall, and neither is
// an idle flow, which arms no timer.
//
// The helper's sender (gVisor): bytes are queued for the guest and its
// window is open, and for the stall timeout none are acknowledged, none
// are added and no retransmission timer fires. A working sender would have
// sent them, and have the timer running until they're acknowledged, so one
// that hasn't has lost track of them and will never send them. What the
// guest sends meanwhile doesn't count: it's alive, waiting for the bytes,
// and its keepalives are answered. A closed window is backpressure, and
// the timer needn't fire during it: each segment from the guest, which
// carries its window, puts off the next probe.
//
// The remote side is the macOS kernel's: its retransmission timeout and
// keepalive end a dead peer, and a live one that stops reading is
// backpressure too.
//
// The reset aborts the guest's endpoint while it's still connected, so the
// guest is sent a RST. gVisor's own give-up (retransmissions past
// TCPMaxRetriesOption) sends nothing, so tuneTCP keeps it well past the
// stall timeout.
type flow struct {
	dst     netip.AddrPort
	started time.Time
	ep      tcpip.Endpoint // the guest's end
	guest   *gonet.TCPConn
	remote  net.Conn

	toGuest, toRemote flowDir
	stalled           atomic.Bool

	// The watchdog's alone.
	seen     bool
	segsIn   uint64    // the guest's segments when it was last heard from
	rto      uint64    // gVisor's retransmission timeouts then
	owedFrom time.Time // the guest has owed an answer since; zero if it doesn't
	owedSnap tcpSnap   // the counters then

	stuckFrom time.Time // the sender hasn't moved since; zero if it has nothing it could send
	stuckSnap tcpSnap   // the counters then
	stuckSent int64     // the bytes the guest's end had taken then
}

// flowDir is one direction of a flow.
type flowDir struct {
	bytes      atomic.Int64 // taken by the receiver
	lastRead   atomic.Int64 // unix ns of the last byte from the sender; 0 for none yet
	writeSince atomic.Int64 // unix ns the pending write began; 0 for none
}

func (n *Netstack) track(f *flow) *flow {
	n.fmu.Lock()
	n.flows[f] = struct{}{}
	n.fmu.Unlock()
	return f
}

func (n *Netstack) untrack(f *flow) {
	n.fmu.Lock()
	delete(n.flows, f)
	n.fmu.Unlock()
}

func (n *Netstack) openFlows() []*flow {
	n.fmu.Lock()
	defer n.fmu.Unlock()
	open := make([]*flow, 0, len(n.flows))
	for f := range n.flows {
		open = append(open, f)
	}
	return open
}

// flowReader reads one side of a flow, noting when bytes arrive.
type flowReader struct {
	conn net.Conn
	dir  *flowDir
}

func (r *flowReader) Read(p []byte) (int, error) {
	k, err := r.conn.Read(p)
	if k > 0 {
		r.dir.lastRead.Store(time.Now().UnixNano())
	}
	return k, err
}

// flowWriter writes one side of a flow, noting what was taken and how long
// the pending write has waited.
type flowWriter struct {
	conn net.Conn
	dir  *flowDir
}

func (w *flowWriter) Write(p []byte) (int, error) {
	w.dir.writeSince.Store(time.Now().UnixNano())
	defer w.dir.writeSince.Store(0)
	k, err := w.conn.Write(p)
	w.dir.bytes.Add(int64(k))
	return k, err
}

// watch checks every flow a few times per stall timeout until Close.
func (n *Netstack) watch() {
	t := time.NewTicker(max(n.stall/8, 10*time.Millisecond))
	defer t.Stop()
	for {
		select {
		case <-n.ctx.Done():
			return
		case <-t.C:
		}
		now := time.Now()
		for _, f := range n.openFlows() {
			n.check(f, now)
		}
	}
}

// check resets f if either check has found it stalled for its timeout.
func (n *Netstack) check(f *flow, now time.Time) {
	s := n.snap(f.ep)
	if then, ok := f.guestSilent(s, now, n.stall); ok {
		n.reset(f, now, s, then, "guest silent while owing an answer")
	} else if then, ok := f.senderStuck(s, now, max(n.stall, 3*guestMaxRTO(n.stall))); ok {
		n.reset(f, now, s, then, "bytes queued for the guest and no timer to send them")
	}
}

// guestSilent reports whether the guest has owed an answer, and said
// nothing, for limit, with the counters from when it started to.
func (f *flow) guestSilent(s tcpSnap, now time.Time, limit time.Duration) (tcpSnap, bool) {
	switch {
	case !f.seen || s.segsIn != f.segsIn: // heard from: it owes nothing
		f.seen, f.segsIn, f.rto, f.owedFrom = true, s.segsIn, s.rtoTimeouts, time.Time{}
	case f.owedFrom.IsZero():
		if s.rtoTimeouts != f.rto {
			f.owedFrom, f.owedSnap = now, s
		}
	default:
		return f.owedSnap, now.Sub(f.owedFrom) >= limit
	}
	return tcpSnap{}, false
}

// senderStuck reports whether gVisor has had bytes for the guest, and
// done nothing about them, for limit, with the counters from when it
// stopped. The limit has to be well past the longest retransmission
// timeout, which is how long a working sender can be this quiet.
func (f *flow) senderStuck(s tcpSnap, now time.Time, limit time.Duration) (tcpSnap, bool) {
	sent := f.toGuest.bytes.Load()
	if s.queued == 0 || s.sndWnd == 0 {
		f.stuckFrom = time.Time{}
		return tcpSnap{}, false
	}
	if f.stuckFrom.IsZero() || s.queued != f.stuckSnap.queued || sent != f.stuckSent ||
		s.rtoTimeouts != f.stuckSnap.rtoTimeouts {
		f.stuckFrom, f.stuckSnap, f.stuckSent = now, s, sent
		return tcpSnap{}, false
	}
	return f.stuckSnap, now.Sub(f.stuckFrom) >= limit
}

// reset ends f with a RST to the guest, once, logging why and what
// happened since then.
func (n *Netstack) reset(f *flow, now time.Time, s, then tcpSnap, why string) {
	if !f.stalled.CompareAndSwap(false, true) {
		return
	}
	n.stalledFlows.Add(1)
	attrs := append(f.attrs(now), "why", why, "stall_s", n.stall.Seconds())
	attrs = append(attrs, tcpAttrs(f.ep)...)
	attrs = append(attrs,
		"during_stall_s", s.at.Sub(then.at).Seconds(),
		"segs_in_during_stall", s.segsIn-then.segsIn,
		"segs_out_during_stall", s.segsOut-then.segsOut,
		"retransmits_during_stall", s.retransmits-then.retransmits,
		"rto_timeouts_during_stall", s.rtoTimeouts-then.rtoTimeouts,
		"link_frames_in_during_stall", s.framesIn-then.framesIn,
		"link_frames_out_during_stall", s.framesOut-then.framesOut,
		"link_frames_lost_during_stall", s.framesLost-then.framesLost,
	)
	n.log.Warn("tcp flow stalled; resetting it", attrs...)
	abort(f.guest, f.remote, f.ep)
}

// tcpSnap is the guest endpoint's counters, and the link's, at one time.
type tcpSnap struct {
	at                                        time.Time
	segsIn, segsOut, retransmits, rtoTimeouts uint64
	framesIn, framesOut, framesLost           uint64
	queued                                    int    // bytes for the guest, unsent or unacknowledged
	sndWnd                                    uint32 // the guest's receive window; 0 when it's closed
}

func (n *Netstack) snap(ep tcpip.Endpoint) tcpSnap {
	s := tcpSnap{
		at:         time.Now(),
		framesIn:   n.link.framesIn.Load(),
		framesOut:  n.link.framesOut.Load(),
		framesLost: n.link.framesLost.Load(),
	}
	s.queued = sendQueue(ep)
	var info tcpip.TCPInfoOption
	if err := ep.GetSockOpt(&info); err == nil {
		s.sndWnd = info.SndWnd
	}
	if st, ok := ep.Stats().(*tcp.Stats); ok {
		s.segsIn = st.SegmentsReceived.Value()
		s.segsOut = st.SegmentsSent.Value()
		s.retransmits = st.SendErrors.Retransmits.Value()
		s.rtoTimeouts = st.SendErrors.Timeouts.Value()
	}
	return s
}

// sendQueue is the bytes the endpoint holds for the guest. gVisor doesn't
// answer this for TCP; patches/gvisor-tcp-send-state.patch makes it.
func sendQueue(ep tcpip.Endpoint) int {
	q, err := ep.GetSockOptInt(tcpip.SendQueueSizeOption)
	if err != nil {
		return 0
	}
	// The ACK of a FIN is taken off the count too, leaving it at -1.
	return max(q, 0)
}

// attrs describes the flow for a log line.
func (f *flow) attrs(now time.Time) []any {
	a := []any{
		"dst", f.dst.String(),
		"age_s", now.Sub(f.started).Seconds(),
		"bytes_to_guest", f.toGuest.bytes.Load(),
		"bytes_to_remote", f.toRemote.bytes.Load(),
		"idle_from_remote_s", f.idle(&f.toGuest, now).Seconds(),
		"idle_from_guest_s", f.idle(&f.toRemote, now).Seconds(),
	}
	for _, d := range []struct {
		name string
		dir  *flowDir
	}{{"guest", &f.toGuest}, {"remote", &f.toRemote}} {
		if since := d.dir.writeSince.Load(); since != 0 {
			a = append(a, "write_pending_to_"+d.name+"_s", now.Sub(time.Unix(0, since)).Seconds())
		}
	}
	return a
}

// idle is how long since the sender of d last sent a byte (or since the
// flow began, if it never has).
func (f *flow) idle(d *flowDir, now time.Time) time.Duration {
	if last := d.lastRead.Load(); last != 0 {
		return now.Sub(time.Unix(0, last))
	}
	return now.Sub(f.started)
}

func tcpAttrs(ep tcpip.Endpoint) []any {
	var a []any
	var info tcpip.TCPInfoOption
	if err := ep.GetSockOpt(&info); err == nil {
		a = append(a,
			"guest_tcp_state", tcp.EndpointState(info.State).String(),
			"cc_state", ccStateName(info.CcState),
			"rtt_ms", info.RTT.Milliseconds(),
			"rto_ms", info.RTO.Milliseconds(),
			"cwnd", info.SndCwnd,
			"snd_wnd", info.SndWnd,
		)
	}
	if q, err := ep.GetSockOptInt(tcpip.ReceiveQueueSizeOption); err == nil {
		a = append(a, "recv_queue_bytes", q)
	}
	a = append(a, "send_queue_bytes", sendQueue(ep))
	return a
}

func ccStateName(s tcpip.CongestionControlState) string {
	switch s {
	case tcpip.Open:
		return "open"
	case tcpip.RTORecovery:
		return "rto_recovery"
	case tcpip.FastRecovery:
		return "fast_recovery"
	case tcpip.SACKRecovery:
		return "sack_recovery"
	case tcpip.Disorder:
		return "disorder"
	}
	return "unknown"
}

// logOpenFlows logs the flows still open, longest idle first: when a job
// hung, the flow it was waiting on is here, with how far it got.
func (n *Netstack) logOpenFlows() {
	open := n.openFlows()
	now := time.Now()
	quiet := func(f *flow) time.Duration { return min(f.idle(&f.toGuest, now), f.idle(&f.toRemote, now)) }
	sort.Slice(open, func(i, j int) bool { return quiet(open[i]) > quiet(open[j]) })
	for i, f := range open {
		if i == maxClosingFlowLogs {
			n.log.Info("more tcp flows open at close", "not_logged", len(open)-i)
			break
		}
		n.log.Info("tcp flow open at close", append(f.attrs(now), tcpAttrs(f.ep)...)...)
	}
}
