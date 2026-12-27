package vmctl

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
)

// LaunchFile is the agent's part of a VM's configuration, in
// vms/<vm_id>/: what crew-vmctl can't know itself, the kernel command
// line and the size's limits (§7.1).
//
//	{"cmdline": "console=ttyS0 … crew.token=…",
//	 "limits": {"disk_iops": 3000, "disk_bandwidth_mbps": 800, "net_bandwidth_mbps": 1000}}
//
// Everything else the VM is given comes from vm.json (its size), its
// lease and the paths crew-vmctl builds (cloudConfig). The command line
// holds the guest's token, so it travels in a file of the agent's (0640)
// and the jail's copy is the VM's alone, rather than in the request,
// argv or the unit's properties.
const LaunchFile = "launch.json"

// Launch is a checked launch.json.
type Launch struct {
	Cmdline string `json:"cmdline"`
	Limits  Limits `json:"limits"`
}

// Limits are the size's, each optional: per second, bandwidths in
// Mbit/s.
type Limits struct {
	DiskIOPS          *int64 `json:"disk_iops"`
	DiskBandwidthMbps *int64 `json:"disk_bandwidth_mbps"`
	NetBandwidthMbps  *int64 `json:"net_bandwidth_mbps"`
}

// Bounds on what the agent hands over. The limits' are the protocol's
// (CrewProtocol.Command's vm.start); like vm.json's, they hold even if
// the control plane and the agent are both wrong.
const (
	maxLaunch  = 8 << 10 // a command line of escaped characters, and the limits
	maxCmdline = 2048    // the kernel's COMMAND_LINE_SIZE on arm64 and x86
	maxIOPS    = 1_000_000
	maxMbps    = 100_000
)

// ParseLaunch decodes the agent's launch.json strictly (unknown fields,
// and anything after the object, are refused) and checks every value.
func ParseLaunch(body []byte) (Launch, error) {
	if len(body) > maxLaunch {
		return Launch{}, fail(ErrInvalidConfig, "%s is over %d bytes", LaunchFile, maxLaunch)
	}
	bad := func(format string, a ...any) error {
		return fail(ErrInvalidConfig, LaunchFile+": "+format, a...)
	}
	var l Launch
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&l); err != nil {
		return Launch{}, bad("%v", err)
	}
	if err := dec.Decode(&json.RawMessage{}); !errors.Is(err, io.EOF) {
		return Launch{}, bad("trailing data")
	}
	if len(l.Cmdline) == 0 || len(l.Cmdline) > maxCmdline {
		return Launch{}, bad("cmdline must be 1 to %d bytes", maxCmdline)
	}
	for i := 0; i < len(l.Cmdline); i++ {
		if l.Cmdline[i] < 0x20 || l.Cmdline[i] > 0x7e {
			return Launch{}, bad("cmdline must be printable ASCII")
		}
	}
	for _, c := range []struct {
		name string
		n    *int64
		max  int64
	}{
		{"disk_iops", l.Limits.DiskIOPS, maxIOPS},
		{"disk_bandwidth_mbps", l.Limits.DiskBandwidthMbps, maxMbps},
		{"net_bandwidth_mbps", l.Limits.NetBandwidthMbps, maxMbps},
	} {
		if c.n != nil && (*c.n < 1 || *c.n > c.max) {
			return Launch{}, bad("%s must be 1 to %d", c.name, c.max)
		}
	}
	return l, nil
}

// bytesPerMbit is a megabit a second in the bytes a bucket counts.
const bytesPerMbit = 1_000_000 / 8

// disk and net are Cloud Hypervisor's rate limiters for the limits: a
// bucket of a second's worth, refilled every second. No limit, no
// limiter.
func (l Limits) disk() *rateLimiter {
	return limiter(bucket(l.DiskBandwidthMbps, bytesPerMbit), bucket(l.DiskIOPS, 1))
}

func (l Limits) net() *rateLimiter { return limiter(bucket(l.NetBandwidthMbps, bytesPerMbit), nil) }

func bucket(n *int64, unit int64) *tokenBucket {
	if n == nil {
		return nil
	}
	return &tokenBucket{Size: *n * unit, RefillTime: 1000}
}

func limiter(bandwidth, ops *tokenBucket) *rateLimiter {
	if bandwidth == nil && ops == nil {
		return nil
	}
	return &rateLimiter{Bandwidth: bandwidth, Ops: ops}
}
