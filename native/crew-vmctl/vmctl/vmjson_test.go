package vmctl

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

var paths = Paths{Data: "/srv/crew"}

const imageID = "0195f3a2-0000-7000-8000-00000000beef"

// vm.json as CrewAgent.VM writes it (the fields crew-vmctl reads, and
// others it ignores).
func vmJSON(deadline int64) []byte {
	return []byte(`{"vm_id":"` + vmID + `","name":"crew-1-m-abc","image":{"id":"` + imageID + `",
	"version":"0.1.0","arch":"arm64","manifest_sha256":"00"},"size":{"vcpus":4,"memory_mib":8192,
	"disk_gib":60,"limits":{"net_bandwidth_mbps":1000}},"deadline":` + itoa(deadline) + `,
	"lease_index":3,"created_at":1,"log_limit_bytes":100,"policy":{"fork_prs":"refuse"},"labels":["crew-m"]}`)
}

func encode(t *testing.T, v any) []byte {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func future() int64 { return time.Now().Unix() + 3600 }

func itoa(n int64) string { return strings.TrimSpace(string(must(json.Marshal(n)))) }

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

func TestParseVM(t *testing.T) {
	vm, err := ParseVM(vmJSON(future()), vmID, testNet(t), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if vm.ImageID != imageID || vm.VCPUs != 4 || vm.MemoryMiB != 8192 || vm.Lease.Index != 3 || vm.Lease.Tap != "crewt3" {
		t.Fatalf("%+v", vm)
	}
}

func TestParseVMRefusesBadRecords(t *testing.T) {
	now := time.Now()
	good := string(vmJSON(future()))
	for name, body := range map[string]string{
		"another vm":      strings.Replace(good, vmID, "0195f3a2-7c4e-7b1a-9f00-0123456789ac", 1),
		"image not uuid":  strings.Replace(good, imageID, "../../etc", 1),
		"odd vcpus":       strings.Replace(good, `"vcpus":4`, `"vcpus":3`, 1),
		"too many vcpus":  strings.Replace(good, `"vcpus":4`, `"vcpus":34`, 1),
		"small memory":    strings.Replace(good, `"memory_mib":8192`, `"memory_mib":512`, 1),
		"huge memory":     strings.Replace(good, `"memory_mib":8192`, `"memory_mib":2097152`, 1),
		"lease 0":         strings.Replace(good, `"lease_index":3`, `"lease_index":0`, 1),
		"lease too big":   strings.Replace(good, `"lease_index":3`, `"lease_index":16384`, 1),
		"deadline passed": strings.Replace(good, itoa(future()), itoa(now.Unix()-1), 1),
		"deadline far":    strings.Replace(good, itoa(future()), itoa(now.Unix()+8*24*3600), 1),
		"not json":        "{",
		"too large":       `{"x":"` + strings.Repeat("a", MaxFile) + `"}`,
	} {
		if _, err := ParseVM([]byte(body), vmID, testNet(t), now); err == nil {
			t.Errorf("%s: accepted", name)
		} else if ErrorCode(err) != ErrInvalidConfig {
			t.Errorf("%s: code %s", name, ErrorCode(err))
		}
	}
}

// The same table as CrewProtocol.GuestMemoryTest.
func TestBootMiB(t *testing.T) {
	for size, want := range map[int]int{1024: 1090, 2048: 2133, 4096: 4219, 8192: 8391, 32768: 33422} {
		if got := BootMiB(size); got != want {
			t.Errorf("BootMiB(%d) = %d, want %d", size, got, want)
		}
	}
}
