package vmctl

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
	"time"
)

const fixtureCmdline = "console=ttyS0 panic=1 quiet loglevel=4 root=/dev/vda rw crew.vm=" + vmID

// launch.json as the agent's driver writes it, with every limit a size
// can have.
func agentLaunch() map[string]any {
	return map[string]any{
		"cmdline": fixtureCmdline,
		"limits":  map[string]any{"disk_iops": 3000, "disk_bandwidth_mbps": 800, "net_bandwidth_mbps": 1000},
	}
}

func i64(n int64) *int64 { return &n }

func TestParseLaunch(t *testing.T) {
	l, err := ParseLaunch(encode(t, agentLaunch()))
	if err != nil {
		t.Fatal(err)
	}
	want := Launch{Cmdline: fixtureCmdline, Limits: Limits{DiskIOPS: i64(3000), DiskBandwidthMbps: i64(800), NetBandwidthMbps: i64(1000)}}
	if !reflect.DeepEqual(l, want) {
		t.Fatalf("%+v", l)
	}
	// Every limit is optional; a size may have none.
	for _, body := range []string{
		`{"cmdline":"console=ttyS0"}`,
		`{"cmdline":"console=ttyS0","limits":{}}`,
		`{"cmdline":"console=ttyS0","limits":null}`,
		`{"cmdline":"console=ttyS0","limits":{"disk_iops":null}}`,
		"{\"cmdline\":\"console=ttyS0\"}\n",
	} {
		l, err := ParseLaunch([]byte(body))
		if err != nil || l != (Launch{Cmdline: "console=ttyS0"}) {
			t.Errorf("%s: %+v, %v", body, l, err)
		}
	}
	// The bounds themselves are fine.
	longest := strings.Repeat("~", 2048)
	l, err = ParseLaunch(encode(t, map[string]any{"cmdline": longest,
		"limits": map[string]any{"disk_iops": 1_000_000, "disk_bandwidth_mbps": 100_000, "net_bandwidth_mbps": 1}}))
	if err != nil || l.Cmdline != longest {
		t.Fatalf("the longest command line and largest limits: %v", err)
	}
}

// Everything the agent could add or change beyond the command line and
// the size's limits is refused, and so is a command line that isn't
// one line of printable ASCII.
func TestParseLaunchRefuses(t *testing.T) {
	with := func(f func(l map[string]any)) string {
		l := agentLaunch()
		f(l)
		return string(encode(t, l))
	}
	limit := func(k string, v any) string {
		return with(func(l map[string]any) { l["limits"].(map[string]any)[k] = v })
	}
	cmdline := func(s string) string { return with(func(l map[string]any) { l["cmdline"] = s }) }
	for name, body := range map[string]string{
		"not json":     `{`,
		"two objects":  `{"cmdline":"x"}{"cmdline":"y"}`,
		"trailing":     `{"cmdline":"x"} }`,
		"an array":     `[{"cmdline":"x"}]`,
		"null":         `null`,
		"no cmdline":   `{"limits":{}}`,
		"a kernel":     with(func(l map[string]any) { l["kernel"] = "/etc/shadow" }),
		"a disk":       with(func(l map[string]any) { l["disks"] = []any{map[string]any{"path": "/dev/sda"}} }),
		"vcpus":        with(func(l map[string]any) { l["vcpus"] = 64 }),
		"memory":       with(func(l map[string]any) { l["memory"] = map[string]any{"size": 1 << 40} }),
		"a tap":        with(func(l map[string]any) { l["tap"] = "eth0" }),
		"a limit more": limit("entropy_ops", 1),
		"Firecracker's schema": `{"boot-source":{"kernel_image_path":"/srv/crew/vms/` + vmID + `/kernel","boot_args":"x"},
			"drives":[],"machine-config":{"vcpu_count":4,"mem_size_mib":8391,"smt":false},"network-interfaces":[],"entropy":{}}`,
		"cmdline a number":   `{"cmdline":5}`,
		"cmdline empty":      cmdline(""),
		"cmdline too long":   cmdline(strings.Repeat("a", 2049)),
		"cmdline newline":    cmdline("console=ttyS0\ninit=/bin/sh"),
		"cmdline tab":        cmdline("console=ttyS0\tinit=/bin/sh"),
		"cmdline NUL":        cmdline("console=ttyS0\x00init=/bin/sh"),
		"cmdline DEL":        cmdline("console=ttyS0\x7f"),
		"cmdline non-ascii":  cmdline("console=ttyS0 é"),
		"cmdline separator":  cmdline("console=ttyS0\u2028init=/bin/sh"),
		"disk_iops 0":        limit("disk_iops", 0),
		"disk_iops negative": limit("disk_iops", -1),
		"disk_iops huge":     limit("disk_iops", 1_000_001),
		"disk mbps 0":        limit("disk_bandwidth_mbps", 0),
		"disk mbps huge":     limit("disk_bandwidth_mbps", 100_001),
		"net mbps 0":         limit("net_bandwidth_mbps", 0),
		"net mbps huge":      limit("net_bandwidth_mbps", 100_001),
		"net mbps overflow":  limit("net_bandwidth_mbps", int64(1)<<62),
		"a fraction":         limit("disk_iops", 1.5),
		"a string":           limit("disk_iops", "3000"),
		"too large":          `{"cmdline":"x","limits":{}}` + strings.Repeat(" ", 8<<10),
	} {
		if _, err := ParseLaunch([]byte(body)); err == nil {
			t.Errorf("%s: accepted", name)
		} else if ErrorCode(err) != ErrInvalidConfig {
			t.Errorf("%s: code %s (%v)", name, ErrorCode(err), err)
		}
	}
}

// The command line is a JSON string in Cloud Hypervisor's configuration,
// so nothing in it can end the string and add to the configuration or
// change it: the kernel, disk, tap, MAC, vCPUs and memory are crew-vmctl's.
func TestCmdlineStaysInItsString(t *testing.T) {
	vm, err := ParseVM(vmJSON(future()), vmID, testNet(t), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	attack := `x" , "kernel": "/etc/shadow", "cmdline": "y"}, "disks": [{"path": "/dev/sda"}], "cpus": {"boot_vcpus": 32}, "a": {"b": "\c`
	l, err := ParseLaunch(encode(t, map[string]any{"cmdline": attack}))
	if err != nil {
		t.Fatal(err)
	}
	body, err := cloudConfig(vm, l, paths.Chroot(vmID))
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	if err = json.Unmarshal(body, &got); err != nil {
		t.Fatal(err)
	}
	var want map[string]any
	if err = json.Unmarshal([]byte(cloudBody), &want); err != nil {
		t.Fatal(err)
	}
	want["payload"].(map[string]any)["cmdline"] = attack
	want["disks"].([]any)[0].(map[string]any)["rate_limiter_config"] = nil
	want["net"].([]any)[0].(map[string]any)["rate_limiter_config"] = nil
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("the command line changed the configuration:\n%s", body)
	}
}
