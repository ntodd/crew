package netstack

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/rand"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/ntodd/crew/native/crew-vz/netpolicy"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

// relay forwards datagrams a->b, dropping some and pausing sometimes.
func relay(a, b *net.UnixConn, loss, stallP float64, seed int64, drops *atomic.Int64) {
	r := rand.New(rand.NewSource(seed))
	buf := make([]byte, 65536)
	for {
		n, err := a.Read(buf)
		if err != nil {
			return
		}
		if stallP > 0 && r.Float64() < stallP {
			time.Sleep(time.Duration(r.Intn(8000)) * time.Microsecond)
		}
		if loss > 0 && r.Float64() < loss {
			// Losses come in bursts, as an overflowing buffer's do.
			// Bounded in time: a quiet flow's retransmissions, one per RTO,
			// must not all fall into one burst.
			drops.Add(1)
			until := time.Now().Add(time.Millisecond)
			a.SetReadDeadline(until)
			for k := r.Intn(12); k > 0 && time.Now().Before(until); k-- {
				if _, err := a.Read(buf); err != nil {
					break
				}
				drops.Add(1)
			}
			a.SetReadDeadline(time.Time{})
			continue
		}
		for {
			if _, err = b.Write(buf[:n]); err == nil {
				break
			}
			if !errors.Is(err, syscall.ENOBUFS) {
				return
			}
			time.Sleep(20 * time.Microsecond)
		}
	}
}

// Short downloads over a link that loses frames, looking for one that
// stops for good. It found gVisor leaving a lost tail with no timer to
// resend it (patches/gvisor-unacked-timer.patch), about once in 1,500
// downloads, so it runs only when asked: CREW_VZ_LOSS_SOAK_S=60.
func TestSoakLossyDownloads(t *testing.T) {
	secs, _ := strconv.Atoi(os.Getenv("CREW_VZ_LOSS_SOAK_S"))
	if secs <= 0 {
		t.Skip("set CREW_VZ_LOSS_SOAK_S to soak")
	}
	dur := time.Duration(secs) * time.Second
	// A unix socket: loopback TCP would run out of ports in seconds.
	dir, err := os.MkdirTemp("/tmp", "cvzsoak")
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("unix", filepath.Join(dir, "s"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close(); os.RemoveAll(dir) })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				var hdr [8]byte
				if _, err := io.ReadFull(c, hdr[:]); err != nil {
					return
				}
				n := 0
				for _, b := range hdr {
					n = n<<8 | int(b)
				}
				b := make([]byte, 256<<10)
				for n > 0 {
					k, err := c.Write(b[:min(n, len(b))])
					if err != nil {
						return
					}
					n -= k
				}
				if rand.Intn(2) == 0 { // keep-alive: no FIN until the guest goes
					io.Copy(io.Discard, c)
				}
			}()
		}
	}()
	type mode struct {
		name                 string
		loss, ackLoss, pause float64
		slow                 bool
	}
	for _, m := range []mode{
		{"loss1", 0.002, 0.0005, 0, false}, {"loss2", 0.005, 0.002, 0, false},
		{"clean", 0, 0, 0, false}, {"lossslow1", 0.002, 0.002, 0.001, true}, {"lossslow2", 0.005, 0.005, 0.001, true},
	} {
		t.Run(m.name, func(t *testing.T) {
			t.Parallel()
			lim := netpolicy.NewConnLimiter(2048)
			p := &netpolicy.Policy{Gateway: gwIP, Guest: guestIP, ServiceIP: svcIP}
			ns, err := New(Options{Policy: p, Limiter: lim, GuestMAC: guestMAC, MTU: 1500, Logger: slog.New(slog.DiscardHandler),
				DialDirect: func(ctx context.Context, _, _ string) (net.Conn, error) {
					var d net.Dialer
					return d.DialContext(ctx, "unix", ln.Addr().String())
				}})
			if err != nil {
				t.Fatal(err)
			}
			h1, r1 := socketpair(t)
			r2, g1 := socketpair(t)
			go ns.Run(h1)
			t.Cleanup(ns.Close)
			// Ports in order, as Linux hands them out: the helper ignores a
			// SYN from one it still holds in TIME_WAIT.
			var port atomic.Uint32
			var drops, done, bytes, wedged atomic.Int64
			go relay(r1, r2, m.loss, m.pause, 1, &drops)
			go relay(r2, r1, m.ackLoss, 0, 2, &drops)
			g := startGuest(t, g1)
			end := time.Now().Add(dur)
			var wg sync.WaitGroup
			for w := 0; w < 6; w++ {
				wg.Add(1)
				go func(w int) {
					defer wg.Done()
					r := rand.New(rand.NewSource(int64(w)*7919 + time.Now().UnixNano()))
					for time.Now().Before(end) && wedged.Load() == 0 {
						size := 20_000 + r.Intn(600_000)
						ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
						c, err := gonet.DialTCPWithBind(ctx, g.s,
							tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(guestIP.As4()), Port: uint16(1024 + port.Add(1)%64000)},
							tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{140, 82, 112, 3}), Port: 443}, ipv4.ProtocolNumber)
						cancel()
						if err != nil {
							t.Errorf("dial: %v", err)
							return
						}
						var hdr [8]byte
						for i := range hdr {
							hdr[i] = byte(size >> (8 * (7 - i)))
						}
						c.Write(hdr[:])
						got, b := 0, make([]byte, 64<<10)
						for got < size {
							if m.slow && r.Intn(40) == 0 {
								time.Sleep(time.Duration(r.Intn(30)) * time.Millisecond)
							}
							c.SetReadDeadline(time.Now().Add(15 * time.Second))
							k, err := c.Read(b)
							got += k
							if err != nil {
								if got < size {
									wedged.Add(1)
									msg := fmt.Sprintf("WEDGED at %d of %d: %v", got, size, err)
									for _, f := range ns.openFlows() {
										if time.Since(f.started) < 12*time.Second {
											continue
										}
										ep := f.ep.(*tcp.Endpoint)
										ep.LockUser()
										snd := reflect.ValueOf(ep).Elem().FieldByName("snd").Elem()
										msg += fmt.Sprintf("\n  SND %+v resend=%v probe=%v reorder=%v", snd.FieldByName("TCPSenderState"),
											snd.FieldByName("resendTimer").FieldByName("state"), snd.FieldByName("probeTimer").FieldByName("state"), snd.FieldByName("reorderTimer").FieldByName("state"))
										ep.UnlockUser()
										st := f.ep.Stats().(*tcp.Stats)
										msg += fmt.Sprintf("\n  flow %v %v timeouts=%d segs_in=%d", f.attrs(time.Now()), tcpAttrs(f.ep),
											st.SendErrors.Timeouts.Value(), st.SegmentsReceived.Value())
									}
									t.Error(msg)
								}
								break
							}
						}
						c.Close()
						done.Add(1)
						bytes.Add(int64(got))
					}
				}(w)
			}
			wg.Wait()
			if k := ns.Stats().StalledFlows; k != 0 {
				t.Errorf("%d healthy flows were reset", k)
			}
			t.Logf("%s: %d downloads, %d MB, %d dropped, %d wedged", m.name, done.Load(), bytes.Load()>>20, drops.Load(), wedged.Load())
		})
	}
}
