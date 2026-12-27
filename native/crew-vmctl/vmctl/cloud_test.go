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

func TestCloudUnit(t *testing.T) {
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
	argv := strings.Join(cloudUnit(vm, p, now), " ")
	// The agent caps console.log by rewriting its tail, which only an
	// appending writer survives: the serial port is the VMM's stdout
	// (cloudBody's "Tty"), which the unit appends there.
	if !strings.Contains(argv, "StandardOutput=append:"+p.Console(vmID)) {
		t.Errorf("the serial console must reach console.log through the unit's appending stdout: %s", argv)
	}
	if !strings.Contains(argv, "StandardError=append:"+p.JailDir(vmID)+"/vmm.stderr") {
		t.Errorf("the VMM's stderr must go to vmm.stderr in the jail: %s", argv)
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
	// A CPU over the size's 4, for the VMM's disk and network threads.
	for _, want := range []string{"CPUQuota=500%", "--slice=crew-jobs.slice", "RuntimeMaxSec=", "OOMScoreAdjust=500", "DeviceAllow=/dev/kvm rw", "ExecStopPost=" + p.Vmctl() + " exited " + vmID} {
		if !strings.Contains(argv, want) {
			t.Errorf("missing %q in %s", want, argv)
		}
	}
	// The guest's command line, with its token, can't reach the unit:
	// cloudUnit is never given it. It goes only in the API body, and
	// TestInheritedCloudAPI pins the VMM's own arguments.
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
	l, err := ParseLaunch(encode(t, agentLaunch()))
	if err != nil {
		t.Fatal(err)
	}
	body, err := cloudConfig(vm, l, paths.Chroot(vmID))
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
	if body, err = cloudConfig(vm, Launch{Cmdline: fixtureCmdline}, paths.Chroot(vmID)); err != nil {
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

	// Each limit is its own bucket, refilled every second.
	l = Launch{Cmdline: fixtureCmdline, Limits: Limits{DiskIOPS: i64(3000)}}
	if body, err = cloudConfig(vm, l, paths.Chroot(vmID)); err != nil {
		t.Fatal(err)
	}
	var limited struct {
		Disks []struct {
			Limiter json.RawMessage `json:"rate_limiter_config"`
		}
		Net []struct {
			Limiter json.RawMessage `json:"rate_limiter_config"`
		}
	}
	if err = json.Unmarshal(body, &limited); err != nil {
		t.Fatal(err)
	}
	if string(limited.Disks[0].Limiter) != `{"ops":{"size":3000,"refill_time":1000}}` || string(limited.Net[0].Limiter) != "null" {
		t.Fatalf("IOPS alone: %s", body)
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

// The lease start recorded in the jail names the VMM's tap; anything else
// there stops cloud-run before it starts a VMM.
func TestJailTap(t *testing.T) {
	p := Paths{Data: t.TempDir()}
	if _, err := jailTap(p, vmID); err == nil {
		t.Error("took a tap without a lease file")
	}
	if err := os.MkdirAll(p.JailDir(vmID), 0755); err != nil {
		t.Fatal(err)
	}
	writeLease := func(body string) {
		if err := os.WriteFile(leaseFile(p, vmID), []byte(body), 0644); err != nil {
			t.Fatal(err)
		}
	}
	for _, good := range []struct{ body, tap string }{{"3\n", "crewt3"}, {"1", "crewt1"}, {"16383\n", "crewt16383"}} {
		writeLease(good.body)
		if tap, err := jailTap(p, vmID); err != nil || tap != good.tap {
			t.Errorf("%q: %q, %v", good.body, tap, err)
		}
	}
	for _, bad := range []string{"", "\n", "0\n", "-3\n", "16384\n", "3 4\n", "crewt3\n", "0x3\n", "3.0\n"} {
		writeLease(bad)
		if tap, err := jailTap(p, vmID); err == nil {
			t.Errorf("%q: took tap %s", bad, tap)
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
	// What start left in the jail: the body it built, and the lease.
	var body bytes.Buffer
	if err := json.Compact(&body, []byte(cloudBody)); err != nil {
		t.Fatal(err)
	}
	config := filepath.Join(dir, VMConfigFile)
	if err := os.WriteFile(config, body.Bytes(), 0400); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(leaseFile(p, vmID), []byte("3\n"), 0644); err != nil {
		t.Fatal(err)
	}
	// The stand-in VMM checks it's sent exactly that.
	t.Setenv("CREW_TEST_VMM_BODY", config)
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
		if request.Method != "PUT" || request.URL.Path != "/api/v1/"+action {
			t.Fatal("invalid API request")
		}
		// vm.create gets the jail's configuration as start wrote it, byte
		// for byte; vm.boot, nothing.
		want := []byte{}
		if action == "vm.create" {
			want, err = os.ReadFile(os.Getenv("CREW_TEST_VMM_BODY"))
			if err != nil {
				t.Fatal(err)
			}
		}
		if !bytes.Equal(body, want) {
			t.Fatalf("%s was sent %q, not %q", action, body, want)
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
		if got := cloudMemoryMiB(boot); got != want {
			t.Errorf("a %d MiB boot size is %d MiB to Cloud Hypervisor, not %d", boot, got, want)
		}
	}
	// What a size boots with (BootMiB: 2133, 8391, 33422), as the VMM is asked for it.
	for size, want := range map[int]int{2048: 2134, 8192: 8392, 32768: 33422} {
		vm := VM{ID: vmID, VCPUs: 2, MemoryMiB: size, Lease: Lease{Tap: "crewt1"}}
		job, err := cloudConfig(vm, Launch{Cmdline: "console=ttyS0"}, "/jail")
		if err != nil {
			t.Fatal(err)
		}
		var got struct{ Memory struct{ Size int64 } }
		if err = json.Unmarshal(job, &got); err != nil {
			t.Fatal(err)
		}
		if got.Memory.Size != int64(want)<<20 {
			t.Errorf("a %d MiB size asks Cloud Hypervisor for %d bytes, not %d MiB", size, got.Memory.Size, want)
		}
	}
}
