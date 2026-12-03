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
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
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
		got.Cpus.Boot != vm.VCPUs || got.Memory.Size != int64(cloudMemoryMiB(BootMiB(vm.MemoryMiB)))<<20 ||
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
	for _, want := range []string{"--slice=crew-jobs.slice", "RuntimeMaxSec=", "OOMScoreAdjust=500", "DeviceAllow=/dev/kvm rw", "ExecStopPost=" + p.Vmctl() + " exited " + vmID} {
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

// cloudBody is everything Cloud Hypervisor's vm.create is sent for the
// fixture VM (vmJSON: 4 vCPUs, 8 GiB, lease 3) with every limit a size
// can have: 800 Mbit/s and 3000 IOPS of disk, 1000 Mbit/s of network.
// Any change to what a VM gets shows here.
const cloudBody = `{
  "console": {
    "mode": "Off"
  },
  "cpus": {
    "boot_vcpus": 4,
    "max_vcpus": 4
  },
  "disks": [
    {
      "direct": true,
      "image_type": "Raw",
      "path": "/srv/crew/jail/firecracker/` + vmID + `/root/rootfs.ext4",
      "rate_limiter_config": {
        "bandwidth": {
          "size": 100000000,
          "refill_time": 1000
        },
        "ops": {
          "size": 3000,
          "refill_time": 1000
        }
      }
    }
  ],
  "landlock_enable": true,
  "landlock_rules": [
    {
      "access": "r",
      "path": "/sys/class/net/crewt3/tun_flags"
    }
  ],
  "memory": {
    "size": 8799649792,
    "thp": false
  },
  "net": [
    {
      "mac": "02:c2:0a:c8:00:0e",
      "offload_csum": true,
      "offload_tso": true,
      "offload_ufo": true,
      "rate_limiter_config": {
        "bandwidth": {
          "size": 125000000,
          "refill_time": 1000
        }
      },
      "tap": "crewt3"
    }
  ],
  "payload": {
    "cmdline": "console=ttyS0 panic=1 quiet loglevel=4 root=/dev/vda rw crew.vm=` + vmID + `",
    "kernel": "/srv/crew/jail/firecracker/` + vmID + `/root/kernel"
  },
  "serial": {
    "mode": "Tty"
  }
}`

func TestCloudConfigBody(t *testing.T) {
	vm, err := ParseVM(vmJSON(future()), vmID, testNet(t), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	fc := agentFC()
	drv(fc)["rate_limiter"] = map[string]any{
		"bandwidth": map[string]any{"size": 100000000, "refill_time": 1000},
		"ops":       map[string]any{"size": 3000, "refill_time": 1000},
	}
	checked, err := ChrootConfig(encode(t, fc), vm, paths)
	if err != nil {
		t.Fatal(err)
	}
	var c fcConfig
	if err = json.Unmarshal(checked, &c); err != nil {
		t.Fatal(err)
	}
	body, err := cloudConfig(c, paths.Chroot(vmID))
	if err != nil {
		t.Fatal(err)
	}
	var got bytes.Buffer
	if err = json.Indent(&got, body, "", "  "); err != nil {
		t.Fatal(err)
	}
	if got.String() != cloudBody {
		t.Fatalf("Cloud Hypervisor is sent:\n%s\nnot:\n%s", got.String(), cloudBody)
	}
	// 8391 MiB to boot, rounded up to 8392 (cloudMemoryMiB).
	if int64(cloudMemoryMiB(BootMiB(8192)))<<20 != 8799649792 {
		t.Fatal("the pinned memory isn't the size's boot memory rounded to 2 MiB")
	}

	// A size without limits: no rate limiters, and nothing else changes.
	fc = agentFC()
	delete(drv(fc), "rate_limiter")
	delete(nic(fc), "rx_rate_limiter")
	delete(nic(fc), "tx_rate_limiter")
	if checked, err = ChrootConfig(encode(t, fc), vm, paths); err != nil {
		t.Fatal(err)
	}
	c = fcConfig{}
	if err = json.Unmarshal(checked, &c); err != nil {
		t.Fatal(err)
	}
	if body, err = cloudConfig(c, paths.Chroot(vmID)); err != nil {
		t.Fatal(err)
	}
	var want, unlimited map[string]any
	if err = json.Unmarshal([]byte(cloudBody), &want); err != nil {
		t.Fatal(err)
	}
	want["disks"].([]any)[0].(map[string]any)["rate_limiter_config"] = nil
	want["net"].([]any)[0].(map[string]any)["rate_limiter_config"] = nil
	if err = json.Unmarshal(body, &unlimited); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(unlimited, want) {
		t.Fatalf("without limits Cloud Hypervisor is sent:\n%s", body)
	}
}

// The unit starts crew-vmctl as root with only what dropping to the lease
// takes, and crew-vmctl drops itself: Flatcar has no setpriv.
func TestCloudUnitDropsToTheLease(t *testing.T) {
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
	argv := cloudUnit(vm, p, now)
	i := slices.Index(argv, "--")
	if i < 0 {
		t.Fatalf("no command in %q", argv)
	}
	if got, want := argv[i+1:], []string{p.Vmctl(), "cloud-run-as", "200003", "200003", vmID}; !reflect.DeepEqual(got, want) {
		t.Fatalf("the unit runs %q, not %q", got, want)
	}
	for _, want := range []string{"NoNewPrivileges=yes", "CapabilityBoundingSet=CAP_SETUID CAP_SETGID CAP_SETPCAP"} {
		if !slices.Contains(argv[:i], want) {
			t.Errorf("missing %q in %q", want, argv[:i])
		}
	}
	if strings.Contains(strings.Join(argv, " "), "setpriv") {
		t.Errorf("the unit still needs setpriv: %q", argv)
	}
}

// On arm64 Cloud Hypervisor reads the host's CPU cache topology into the
// guest's device tree, and panics on a file there it can't read.
func TestCloudRulesReadTheCPUCachesOnArm64(t *testing.T) {
	p := Paths{Data: "/srv/crew"}
	dir := p.Chroot(vmID)
	defer func(path string) { cpuCaches = path }(cpuCaches)
	cpuCaches = t.TempDir()
	caches := pathRule{cpuCaches, fsRead}
	if !slices.Contains(cloudRules(p, dir, "crewt3", "arm64"), caches) {
		t.Error("an arm64 VMM can't read the CPU caches")
	}
	if slices.Contains(cloudRules(p, dir, "crewt3", "amd64"), caches) {
		t.Error("an x86-64 VMM can read the CPU caches, which it never does")
	}
	// A kernel without them leaves nothing to read, and a rule for a
	// missing path would refuse the start.
	cpuCaches = filepath.Join(cpuCaches, "missing")
	if got, want := cloudRules(p, dir, "crewt3", "arm64"), cloudRules(p, dir, "crewt3", "amd64"); !reflect.DeepEqual(got, want) {
		t.Errorf("without CPU caches an arm64 VMM gets %v, not %v", got, want)
	}
}

// cloud-run-as takes only a lease's ids, written as cloudUnit writes them.
func TestLeaseIDs(t *testing.T) {
	first, last := strconv.Itoa(UIDBase+1), strconv.Itoa(UIDBase+MaxLeases-1)
	for _, ok := range [][2]string{{"200003", "200003"}, {first, last}, {last, first}} {
		c, err := leaseIDs(ok[0], ok[1])
		if err != nil || strconv.Itoa(c.uid) != ok[0] || strconv.Itoa(c.gid) != ok[1] {
			t.Errorf("%q: %+v, %v", ok, c, err)
		}
	}
	for _, bad := range []string{"0", "-0", "1000", "-200003", strconv.Itoa(UIDBase), strconv.Itoa(UIDBase + MaxLeases),
		"4294967295", "+200003", "0200003", " 200003", "200003 ", "", "2e5", "0x30d43"} {
		for _, ids := range [][2]string{{bad, "200003"}, {"200003", bad}} {
			if c, err := leaseIDs(ids[0], ids[1]); err == nil {
				t.Errorf("%q: took %+v for a lease's ids", ids, c)
			}
		}
	}
}

func TestSharedHostForwarding(t *testing.T) {
	// crew-worker-enroll (packaging/debian/enroll.py) writes it.
	if SharedHostMarker != "/etc/crew-box/native-worker" {
		t.Fatalf("the marker moved: %s", SharedHostMarker)
	}
	sys := newFake()
	original, err := networkScript(sys, "eth0")
	if err != nil {
		t.Fatal(err)
	}
	sys.exists[SharedHostMarker] = true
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
	script := "#!/bin/sh\nCREW_TEST_VMM_ARGS=\"$*\" exec \"" + exe + "\" -test.run=TestInheritedCloudAPI\n"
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
	// The same rules on every host: no arm64 kernel's CPU caches.
	defer func(path string) { cpuCaches = path }(cpuCaches)
	cpuCaches = filepath.Join(folder, "no-caches")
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
	confine = func([]pathRule) error { return nil }

	// A guest that reboots or panics ends its VM.
	t.Setenv("CREW_TEST_VMM", "guest reset")
	began := time.Now()
	if err = RunCloud(p, vmID, sock.LocalAddr().String()); err != nil || time.Since(began) > 30*time.Second || !ready() {
		t.Fatalf("a guest reset must end the VM cleanly: %v after %v", err, time.Since(began))
	}
	// A VMM that fails by itself is still a failure.
	t.Setenv("CREW_TEST_VMM", "exit 3")
	var failed *exec.ExitError
	if err = RunCloud(p, vmID, sock.LocalAddr().String()); !errors.As(err, &failed) || ExitStatus(err) != 3 {
		t.Fatalf("lost the VMM's exit status: %v", err)
	}
}

// cloud-run ends as its VMM did, so the unit's exit record says how.
func TestExitStatus(t *testing.T) {
	killed := exec.Command("/bin/sh", "-c", "kill -KILL $$").Run()
	for _, c := range []struct {
		want int
		err  error
	}{
		{1, errors.New("ours")},
		{7, exec.Command("/bin/sh", "-c", "exit 7").Run()},
		{137, killed},
		// Wrapped, as a caller may return it.
		{137, fmt.Errorf("the VMM: %w", killed)},
	} {
		want, err := c.want, c.err
		if got := ExitStatus(err); got != want {
			t.Errorf("%v: %d, not %d", err, got, want)
		}
	}
}

func TestInheritedCloudAPI(t *testing.T) {
	if os.Getenv("CREW_TEST_INHERITED_SOCKET") != "1" {
		t.Skip("child process")
	}
	if args := os.Getenv("CREW_TEST_VMM_ARGS"); args != "--api-socket fd=3 --event-monitor fd=4" {
		t.Fatalf("started with %q", args)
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
	events := os.NewFile(4, "events")
	switch os.Getenv("CREW_TEST_VMM") {
	case "guest reset":
		// Cloud Hypervisor reboots the guest and stays up.
		fmt.Fprint(events, cloudEvents)
		time.Sleep(time.Minute)
	case "exit 3":
		fmt.Fprint(events, strings.Replace(cloudEvents, `"rebooting"`, `"shutdown"`, 1))
		os.Exit(3)
	}
}

// What Cloud Hypervisor 54.1 wrote to its event monitor when a guest ran reboot.
const cloudEvents = `{
  "timestamp": {
    "secs": 0,
    "nanos": 14890153
  },
  "source": "vm",
  "event": "booted",
  "properties": null
}

{
  "timestamp": {
    "secs": 1,
    "nanos": 559260293
  },
  "source": "virtio-device",
  "event": "reset",
  "properties": {
    "id": "_disk0"
  }
}

{
  "timestamp": {
    "secs": 1,
    "nanos": 563043338
  },
  "source": "vm",
  "event": "rebooting",
  "properties": null
}

`

func TestGuestReset(t *testing.T) {
	if !guestReset(strings.NewReader(cloudEvents)) {
		t.Fatal("missed the guest's reset")
	}
	shutdown := strings.Replace(cloudEvents, `"rebooting"`, `"shutdown"`, 1)
	for _, events := range []string{"", shutdown, shutdown[:len(shutdown)/2], "not json"} {
		if guestReset(strings.NewReader(events)) {
			t.Fatalf("took %q for a reset", events)
		}
	}
	// Whatever it can't read, it keeps reading: the VMM never finds the pipe closed or full.
	r, w := io.Pipe()
	wrote := make(chan error, 1)
	go func() {
		_, err := w.Write(append([]byte("not json"), make([]byte, 1<<20)...))
		w.Close()
		wrote <- err
	}()
	if guestReset(r) {
		t.Fatal("took garbage for a reset")
	}
	select {
	case err := <-wrote:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("stopped reading the VMM's events")
	}
}

// A guest whose memory isn't a multiple of 2 MiB ran seven times slower
// on arm64: first request after 14 s at 2133 MiB, 1.9 s at 2134.
func TestCloudConfigAlignsGuestMemory(t *testing.T) {
	for boot, want := range map[int]int{2133: 2134, 2134: 2134, 8391: 8392, 33422: 33422} {
		c := fcConfig{
			Drives:            []drive{{}},
			NetworkInterfaces: []netIface{{HostDevName: "crewt1"}},
			MachineConfig:     machineConf{VCPUCount: 2, MemSizeMiB: boot},
		}
		job, err := cloudConfig(c, "/jail")
		if err != nil {
			t.Fatal(err)
		}
		var got struct{ Memory struct{ Size int64 } }
		if err = json.Unmarshal(job, &got); err != nil {
			t.Fatal(err)
		}
		if got.Memory.Size != int64(want)<<20 {
			t.Errorf("a %d MiB boot size asks Cloud Hypervisor for %d bytes, not %d MiB", boot, got.Memory.Size, want)
		}
	}
}
