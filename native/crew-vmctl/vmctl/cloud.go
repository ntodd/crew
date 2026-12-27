package vmctl

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

// Each VMM gets its lease identity, a private view of /srv/crew, and only
// its checked kernel and clone. Only the root post-stop recorder can
// create files in the job directory.
func cloudUnit(vm VM, p Paths, now time.Time) []string {
	dir := p.Chroot(vm.ID)
	args := []string{"systemd-run", "--unit=crew-vm-" + vm.ID, "--collect", "--slice=crew-jobs.slice"}
	for _, prop := range []string{
		"Type=notify",
		"NotifyAccess=main",
		"TimeoutStartSec=30",
		"TimeoutStopSec=5",
		"KillMode=control-group",
		// 64 MiB over what placement counts. On a native worker crew-jobs.slice holds the
		// VMs' sum to the operator's budget; a Flatcar box's slice has no limit, and
		// placement keeps the box's reserve for the host.
		"MemoryMax=" + strconv.Itoa(BootMiB(vm.MemoryMiB)+CloudOverheadMiB(vm.MemoryMiB)+64) + "M",
		"MemorySwapMax=0",
		// The vCPU threads can't use more than the size's. The CPU over it is for the
		// VMM's disk and network threads: without it a job busy on both CPU and disk
		// was throttled, and got about 10% less done.
		"CPUQuota=" + strconv.Itoa((vm.VCPUs+1)*100) + "%",
		"RuntimeMaxSec=" + strconv.FormatInt(max(1, int64(vm.Deadline.Sub(now)/time.Second)), 10),
		"TasksMax=1024",
		// A host short of memory takes a job before Foreman or the agent.
		"OOMScoreAdjust=500",
		"NoNewPrivileges=yes",
		"CapabilityBoundingSet=CAP_SETUID CAP_SETGID CAP_SETPCAP",
		"PrivateTmp=yes",
		"ProtectSystem=strict",
		"ProtectHome=yes",
		"ProtectControlGroups=yes",
		"ProtectKernelModules=yes",
		"ProtectKernelTunables=yes",
		"UMask=0077",
		"DevicePolicy=closed",
		"DeviceAllow=/dev/kvm rw",
		"DeviceAllow=/dev/net/tun rw",
		"TemporaryFileSystem=" + p.Data + ":ro /run:ro",
		"BindReadOnlyPaths=" + p.Vmctl() + " " + p.bin("cloud-hypervisor") + " " + dir + " -/run/systemd/notify",
		"BindPaths=" + p.JailDir(vm.ID) + " " + filepath.Join(dir, "rootfs.ext4"),
		"RestrictAddressFamilies=AF_UNIX",
		"RestrictNamespaces=yes",
		"ProtectProc=invisible",
		"StandardOutput=append:" + p.Console(vm.ID),
		"StandardError=append:" + p.Stderr(vm.ID),
		"ExecStopPost=" + p.Vmctl() + " exited " + vm.ID,
	} {
		args = append(args, "-p", prop)
	}
	// systemd requires User= to resolve through NSS, and lease IDs
	// deliberately have no passwd entries. crew-vmctl drops to the lease
	// itself, with only the capabilities that takes, before any job code
	// runs (RunCloudAs).
	return append(args, "--", p.Vmctl(), "cloud-run-as", strconv.Itoa(vm.Lease.UID), strconv.Itoa(vm.Lease.GID), vm.ID)
}

// VMConfigFile is Cloud Hypervisor's configuration for a VM, the body of
// its vm.create, in the jail's root/. start builds it as root, and
// cloud-run sends it as it is.
const VMConfigFile = "vm-config.json"

// rateLimiter and tokenBucket are Cloud Hypervisor's RateLimiterConfig
// and TokenBucket: sizes in bytes or operations, refill times in ms.
type rateLimiter struct {
	Bandwidth *tokenBucket `json:"bandwidth,omitempty"`
	Ops       *tokenBucket `json:"ops,omitempty"`
}

type tokenBucket struct {
	Size       int64 `json:"size"`
	RefillTime int64 `json:"refill_time"`
}

// cloudConfig is Cloud Hypervisor's configuration for vm: the size's
// vCPUs and boot memory, the kernel and the clone in dir (the jail's
// root/), the lease's tap and MAC, and from the agent's launch.json
// only the kernel command line and the size's limits.
func cloudConfig(vm VM, l Launch, dir string) ([]byte, error) {
	// Direct I/O: the guest has its own page cache, and a second copy on the
	// host would be charged to the job's unit and fill what it has to spare.
	disk := map[string]any{"path": filepath.Join(dir, "rootfs.ext4"), "image_type": "Raw", "direct": true, "rate_limiter_config": l.Limits.disk()}
	// Cloud Hypervisor leaves checksum and segmentation offloads off unless asked.
	// Without them a job moves about a tenth of the traffic for nine times the CPU.
	nic := map[string]any{"tap": vm.Lease.Tap, "mac": vm.Lease.MAC, "rate_limiter_config": l.Limits.net(),
		"offload_tso": true, "offload_ufo": true, "offload_csum": true}
	return json.Marshal(map[string]any{
		"payload": map[string]any{"kernel": filepath.Join(dir, "kernel"), "cmdline": l.Cmdline},
		"cpus":    map[string]int{"boot_vcpus": vm.VCPUs, "max_vcpus": vm.VCPUs},
		// Concurrent short-lived jobs can stall on host compaction when the VMM requests huge pages.
		"memory": map[string]any{"size": int64(cloudMemoryMiB(BootMiB(vm.MemoryMiB))) << 20, "thp": false},
		// Cloud Hypervisor's own rules, on the threads that run the guest.
		// startConfined confines the whole process.
		"landlock_enable": true,
		"landlock_rules":  []map[string]string{{"path": filepath.Join("/sys/class/net", vm.Lease.Tap, "tun_flags"), "access": "r"}},
		"disks":           []any{disk},
		"net":             []any{nic},
		// The VMM's stdout, which the unit appends to console.log. Given the path,
		// Cloud Hypervisor opens it without O_APPEND and keeps its own offset, so
		// the agent's cap would leave a hole of NULs behind every truncation.
		"serial":  map[string]string{"mode": "Tty"},
		"console": map[string]string{"mode": "Off"},
	})
}

// cloudMemoryMiB is the memory Cloud Hypervisor gives a guest that boots
// with bootMiB: the next multiple of 2 MiB. A guest with an odd number of
// MiB ran seven times slower on arm64 under nested KVM (first request
// after 14 s at 2133 MiB, 1.9 s at 2134), and BootMiB is odd for most
// sizes. The extra MiB is inside what CloudOverheadMiB counts beyond the
// measured overhead, and inside the unit's MemoryMax.
func cloudMemoryMiB(bootMiB int) int { return bootMiB + bootMiB%2 }

// RunCloud runs as the job's uid. It sends the configuration start built
// (VMConfigFile) as it is, in a private API request, so the guest's token
// on its command line never appears in ps, the unit properties or
// journald.
func RunCloud(p Paths, id, notify string) error {
	dir := p.Chroot(id)
	body, err := os.ReadFile(filepath.Join(dir, VMConfigFile))
	if err != nil {
		return err
	}
	tap, err := jailTap(p, id)
	if err != nil {
		return err
	}
	tmp, err := os.MkdirTemp("", "crew-vmm-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp)
	addr := filepath.Join(tmp, "api")
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: addr, Net: "unix"})
	if err != nil {
		return err
	}
	defer listener.Close()
	fd, err := listener.File()
	if err != nil {
		return err
	}

	events, monitor, err := os.Pipe()
	if err != nil {
		fd.Close()
		return err
	}
	cmd := exec.Command(p.bin("cloud-hypervisor"), "--api-socket", "fd=3", "--event-monitor", "fd=4")
	cmd.ExtraFiles = []*os.File{fd, monitor}
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	err = startConfined(cmd, cloudRules(p, dir, tap, runtime.GOARCH))
	monitor.Close()
	if err != nil {
		fd.Close()
		events.Close()
		return err
	}
	// A guest that reboots or panics ends its VM. Cloud Hypervisor would
	// boot it again on its used disk, with a token the agent has already
	// taken back.
	var reset atomic.Bool
	go func() {
		defer events.Close()
		if guestReset(events) {
			reset.Store(true)
			fmt.Fprintln(os.Stderr, "crew-vmctl: the guest reset, so its VM ends here")
			_ = cmd.Process.Kill()
		}
	}()
	defer func() {
		if cmd.ProcessState == nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		}
	}()
	fd.Close()
	listener.SetUnlinkOnClose(false)
	listener.Close()
	client := http.Client{Timeout: 12 * time.Second, Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		var dialer net.Dialer
		return dialer.DialContext(ctx, "unix", addr)
	}}}
	defer client.CloseIdleConnections()
	for _, action := range []string{"vm.create", "vm.boot"} {
		req, err := http.NewRequest("PUT", "http://localhost/api/v1/"+action, bytes.NewReader(body))
		if err != nil {
			return err
		}
		req.Header.Set("Content-Type", "application/json")
		resp, err := client.Do(req)
		if err != nil {
			return err
		}
		resp.Body.Close()
		if resp.StatusCode/100 != 2 {
			return fmt.Errorf("Cloud Hypervisor %s: %s", action, resp.Status)
		}
		body = nil
	}
	if err := os.Remove(addr); err != nil {
		return err
	}
	socket, err := net.Dial("unixgram", notify)
	if err != nil {
		return err
	}
	_, err = socket.Write([]byte("READY=1"))
	socket.Close()
	if err != nil {
		return err
	}
	// After a reset the VMM dies by the SIGKILL above, or has left by
	// itself. Any other end is still its failure.
	if err = cmd.Wait(); reset.Load() && cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() == syscall.SIGKILL {
		return nil
	}
	return err
}

// jailTap is the tap of the lease start recorded in the VM's jail
// directory, root's, which the unit binds in: the VMM's Landlock rules
// name it.
func jailTap(p Paths, id string) (string, error) {
	body, err := os.ReadFile(leaseFile(p, id))
	if err != nil {
		return "", err
	}
	n, err := strconv.Atoi(strings.TrimSpace(string(body)))
	if err != nil || n < 1 || n >= MaxLeases {
		return "", fmt.Errorf("%s: %q isn't a lease", leaseFile(p, id), body)
	}
	return tapName(n), nil
}

// ExitStatus is what cloud-run exits with after err: the VMM's own status,
// or 128 plus the signal that ended it, which is how the unit's exit
// record counts a signal; 1 for a failure of cloud-run's own.
func ExitStatus(err error) int {
	var vmm *exec.ExitError
	if !errors.As(err, &vmm) {
		return 1
	}
	if status, ok := vmm.Sys().(syscall.WaitStatus); ok && status.Signaled() {
		return 128 + int(status.Signal())
	}
	if code := vmm.ExitCode(); code > 0 {
		return code
	}
	return 1
}

// guestReset reads Cloud Hypervisor's events until the guest resets
// (true) or the VMM is gone. It never stops reading early: the VMM mustn't
// find the pipe closed or full.
func guestReset(events io.Reader) bool {
	stream := json.NewDecoder(events)
	for {
		var e struct{ Source, Event string }
		if err := stream.Decode(&e); err != nil {
			_, _ = io.Copy(io.Discard, events)
			return false
		}
		if e.Source == "vm" && e.Event == "rebooting" {
			return true
		}
	}
}
