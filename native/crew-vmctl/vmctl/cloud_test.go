package vmctl

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestCloudJobConfig(t *testing.T) {
	p := Paths{Data: "/srv/crew"}
	now := time.Now()
	n, err := ParseVMNet("10.200.0.0/16")
	if err != nil {
		t.Fatal(err)
	}
	vm, err := ParseVM(vmJSON(now.Unix()+3600), vmID, n, now)
	if err != nil {
		t.Fatal(err)
	}
	body, err := ChrootConfig(encode(t, agentFC()), vm, p)
	if err != nil {
		t.Fatal(err)
	}
	var checked fcConfig
	if err = json.Unmarshal(body, &checked); err != nil {
		t.Fatal(err)
	}
	job, err := cloudConfig(checked, p.Chroot(vmID))
	if err != nil {
		t.Fatal(err)
	}
	var got struct {
		Landlock bool `json:"landlock_enable"`
		Payload  struct{ Kernel, Cmdline string }
		Cpus     struct {
			Boot int `json:"boot_vcpus"`
		}
		Memory struct {
			Size int64
			THP  *bool `json:"thp"`
		}
		Disks []struct {
			Path    string
			Direct  bool
			Limiter *rateLimiter `json:"rate_limiter_config"`
		}
		Serial struct{ Mode, File string }
		Net    []struct {
			Tap, Mac string
			Limiter  *rateLimiter `json:"rate_limiter_config"`
			TSO      bool         `json:"offload_tso"`
			UFO      bool         `json:"offload_ufo"`
			Csum     bool         `json:"offload_csum"`
		}
	}
	if err = json.Unmarshal(job, &got); err != nil {
		t.Fatal(err)
	}
	if got.Memory.THP == nil || *got.Memory.THP {
		t.Fatal("expected explicit memory.thp=false in the Cloud Hypervisor request")
	}
	if got.Payload.Cmdline != checked.BootSource.BootArgs || got.Payload.Kernel != filepath.Join(p.Chroot(vmID), "kernel") ||
		got.Cpus.Boot != vm.VCPUs || got.Memory.Size != int64(BootMiB(vm.MemoryMiB))<<20 ||
		len(got.Disks) != 1 || got.Disks[0].Path != filepath.Join(p.Chroot(vmID), "rootfs.ext4") ||
		len(got.Net) != 1 || got.Net[0].Tap != vm.Lease.Tap || got.Net[0].Mac != vm.Lease.MAC {
		t.Fatalf("wrong Cloud Hypervisor request: %s", job)
	}
	if !got.Landlock || got.Disks[0].Limiter == nil || got.Disks[0].Limiter.Ops == nil ||
		got.Net[0].Limiter == nil || got.Net[0].Limiter.Bandwidth == nil || got.Disks[0].Limiter.Ops.Size != 3000 || got.Net[0].Limiter.Bandwidth.Size != 125000000 {
		t.Fatal("job must keep filesystem confinement and disk/network limits")
	}
	if !got.Net[0].TSO || !got.Net[0].UFO || !got.Net[0].Csum {
		t.Fatal("expected checksum and segmentation offloads on the job's network interface")
	}
	if !got.Disks[0].Direct {
		t.Fatal("expected direct I/O, so the clone's page cache isn't charged to the job")
	}
	argv := strings.Join(cloudUnit(vm, p, now), " ")
	// The agent caps console.log by rewriting its tail, which only an appending writer survives.
	if got.Serial.Mode != "Tty" || got.Serial.File != "" || !strings.Contains(argv, "StandardOutput=append:"+p.Console(vmID)) {
		t.Errorf("the serial console must reach console.log through the unit's appending stdout: %+v", got.Serial)
	}
	// What placement counts, and 64 MiB to spare. The control plane adds the
	// same numbers up: 48 from the agent and GuestMemory.page_tables_mib's
	// 10, 41, 83 and 167.
	for memory, want := range map[int]int{2048: 58, 8192: 89, 16384: 131, 32768: 215} {
		if got := CloudOverheadMiB(memory); got != want {
			t.Errorf("overhead of a %d MiB VM: %d, not %d", memory, got, want)
		}
	}
	if want := "MemoryMax=" + strconv.Itoa(BootMiB(vm.MemoryMiB)+CloudOverheadMiB(vm.MemoryMiB)+64) + "M"; !strings.Contains(argv, want) {
		t.Errorf("missing %q in %s", want, argv)
	}
	for _, want := range []string{"--reuid=200003", "--regid=200003", "--bounding-set=-all", "--groups=kvm", "--slice=crew-jobs.slice", "RuntimeMaxSec=", "OOMScoreAdjust=500", "DeviceAllow=/dev/kvm rw", "ExecStopPost=" + p.Vmctl() + " exited " + vmID, "cloud-run " + vmID} {
		if !strings.Contains(argv, want) {
			t.Errorf("missing %q in %s", want, argv)
		}
	}
	if strings.Contains(argv, got.Payload.Cmdline) {
		t.Error("kernel arguments exposed in unit")
	}
	checked.NetworkInterfaces[0].RxRateLimiter = nil
	if _, err := cloudConfig(checked, p.Chroot(vmID)); err == nil {
		t.Fatal("accepted unequal receive and transmit limits")
	}
}

func TestNativeForwarding(t *testing.T) {
	sys := newFake()
	original, err := networkScript(sys, "eth0")
	if err != nil {
		t.Fatal(err)
	}
	sys.exists["/etc/crew-box/native-worker"] = true
	shared, err := networkScript(sys, "eth0")
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(strings.TrimPrefix(shared, original)) != `add rule inet crew forward iifname != "crewt*" oifname != "crewt*" accept` {
		t.Fatal("unexpected change to shared-host firewall")
	}
}

// Exercise the socket inherited by the VMM, both HTTP operations, the
// systemd readiness signal, and propagation of the child's exit status.
func TestCloudLauncher(t *testing.T) {
	p := Paths{Data: t.TempDir()}
	dir := p.Chroot(vmID)
	if err := os.MkdirAll(dir, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(p.bin("cloud-hypervisor")), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "fc.json"), encode(t, agentFC()), 0400); err != nil {
		t.Fatal(err)
	}
	// Use a second invocation of this test executable as a local VMM API.
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	script := "#!/bin/sh\nexec \"" + exe + "\" -test.run=TestInheritedCloudAPI\n"
	if err = os.WriteFile(p.bin("cloud-hypervisor"), []byte(script), 0755); err != nil {
		t.Fatal(err)
	}
	// Short socket paths also work with Darwin's sockaddr_un.
	folder, err := os.MkdirTemp("/tmp", "crew-notify-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(folder)
	t.Setenv("TMPDIR", folder)
	sock, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: filepath.Join(folder, "notify"), Net: "unixgram"})
	if err != nil {
		t.Fatal(err)
	}
	defer sock.Close()
	t.Setenv("CREW_TEST_INHERITED_SOCKET", "1")
	// The guest's serial console is the VMM's stdout, which has to be ours:
	// the unit appends it to console.log.
	console, err := os.Create(filepath.Join(folder, "console"))
	if err != nil {
		t.Fatal(err)
	}
	defer console.Close()
	defer func(stdout *os.File) { os.Stdout = stdout }(os.Stdout)
	os.Stdout = console
	// The stand-in VMM is a shell script, which the job's rules would refuse.
	var rules []pathRule
	defer func(real func([]pathRule) error) { confine = real }(confine)
	confine = func(r []pathRule) error { rules = r; return nil }
	if err = RunCloud(p, vmID, sock.LocalAddr().String()); err != nil {
		t.Fatal(err)
	}
	if out, _ := os.ReadFile(console.Name()); !bytes.Contains(out, []byte("guest console\n")) {
		t.Fatalf("the VMM's stdout didn't reach ours: %q", out)
	}
	want := []pathRule{
		{p.bin("cloud-hypervisor"), fsRead | fsExecute},
		{filepath.Join(dir, "kernel"), fsRead},
		{filepath.Join(dir, "rootfs.ext4"), fsRead | fsWrite},
		{"/dev/kvm", fsRead | fsWrite | fsIoctlDev},
		{"/dev/net/tun", fsRead | fsWrite | fsIoctlDev},
		{"/dev/urandom", fsRead},
		{"/sys/class/net/crewt3/tun_flags", fsRead},
	}
	if !reflect.DeepEqual(rules, want) {
		t.Fatalf("the VMM must start confined to its own files:\n got %v\nwant %v", rules, want)
	}
	ready := func() bool {
		sock.SetReadDeadline(time.Now().Add(time.Second))
		data := make([]byte, 64)
		n, err := sock.Read(data)
		return err == nil && bytes.Equal(data[:n], []byte("READY=1"))
	}
	if !ready() {
		t.Fatal("the unit was never told the VM is ready")
	}
	// A VMM that can't be confined isn't started.
	refused := errors.New("no Landlock")
	confine = func([]pathRule) error { return refused }
	if err = RunCloud(p, vmID, sock.LocalAddr().String()); !errors.Is(err, refused) || ready() {
		t.Fatalf("started a VMM it couldn't confine: %v", err)
	}
}

func TestInheritedCloudAPI(t *testing.T) {
	if os.Getenv("CREW_TEST_INHERITED_SOCKET") != "1" {
		t.Skip("child process")
	}
	fmt.Println("guest console")
	fd := os.NewFile(3, "api")
	defer fd.Close()
	listener, err := net.FileListener(fd)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	for _, action := range []string{"vm.create", "vm.boot"} {
		conn, err := listener.Accept()
		if err != nil {
			t.Fatal(err)
		}
		request, err := http.ReadRequest(bufio.NewReader(conn))
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(request.Body)
		if err != nil {
			t.Fatal(err)
		}
		request.Body.Close()
		if request.Method != "PUT" || request.URL.Path != "/api/v1/"+action || (action == "vm.create" && !json.Valid(body)) {
			t.Fatal("invalid API request")
		}
		fmt.Fprint(conn, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
		conn.Close()
	}
}
