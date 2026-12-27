//go:build linux && (amd64 || arm64)

package vmctl

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"unsafe"

	"golang.org/x/sys/unix"
)

// The VM unit's first stage, for real: what it execs runs as the lease's
// uid and gid with /dev/kvm's group, holds no capability in any set, and
// can't get root back.
func TestBecomeLease(t *testing.T) {
	if os.Geteuid() != 0 {
		// CI runs this as root (ci.yml's vmctl job). Without this, a CI
		// that lost root would hide the test.
		if os.Getenv("CI") != "" {
			t.Fatal("dropping to a lease's ids needs root")
		}
		t.Skip("dropping to a lease's ids needs root")
	}
	// A copy the lease's uid can execute: t.TempDir() is root's alone.
	dir, err := os.MkdirTemp("", "crew-drop-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	if err = os.Chmod(dir, 0755); err != nil {
		t.Fatal(err)
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	bin := filepath.Join(dir, "vmctl.test")
	if err = copyExecutable(exe, bin); err != nil {
		t.Fatal(err)
	}

	// The supplementary group is whichever owns the device, and never root's.
	kvm := filepath.Join(dir, "kvm")
	if err = os.WriteFile(kvm, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = deviceGroup(kvm); err == nil {
		t.Fatal("took root's group for /dev/kvm's")
	}
	if err = os.Chown(kvm, 0, 4242); err != nil {
		t.Fatal(err)
	}
	group, err := deviceGroup(kvm)
	if err != nil || group != 4242 {
		t.Fatalf("/dev/kvm's group: %d, %v", group, err)
	}

	// Different uid and gid, so a mix-up shows.
	uid, gid := UIDBase+MaxLeases-1, UIDBase+1
	cmd := exec.Command(bin, "-test.run=^TestBecomeLeaseChild$")
	cmd.Dir = dir
	cmd.Env = []string{fmt.Sprintf("CREW_TEST_LEASE=%d:%d:%d", uid, gid, group)}
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	got := map[string]string{}
	for _, line := range strings.Split(string(out), "\n") {
		if k, v, ok := strings.Cut(line, ":"); ok {
			got[k] = strings.Join(strings.Fields(v), " ")
		}
	}
	none := "0000000000000000"
	ids := func(id int) string { return strings.Repeat(strconv.Itoa(id)+" ", 3) + strconv.Itoa(id) }
	for k, want := range map[string]string{
		"Uid": ids(uid), "Gid": ids(gid), "Groups": "4242",
		"CapInh": none, "CapPrm": none, "CapEff": none, "CapBnd": none, "CapAmb": none,
		"NoNewPrivs": "1", "setresuid(0)": "EPERM", "setgroups(0)": "EPERM",
	} {
		if got[k] != want {
			t.Errorf("%s: %q, not %q", k, got[k], want)
		}
	}
	if t.Failed() {
		t.Logf("the child said:\n%s", out)
	}
}

// Root, in the child TestBecomeLease starts: drop, and exec the test
// binary as TestLeaseChild.
func TestBecomeLeaseChild(t *testing.T) {
	var c leaseCred
	if _, err := fmt.Sscanf(os.Getenv("CREW_TEST_LEASE"), "%d:%d:%d", &c.uid, &c.gid, &c.kvm); err != nil {
		t.Skip("child process")
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	err = becomeLease(c, exe, []string{exe, "-test.run=^TestLeaseChild$"}, []string{"CREW_TEST_DROPPED=1"})
	t.Fatalf("didn't exec: %v", err)
}

// What runs after the drop: says who it is and what it holds, and tries to
// be root again.
func TestLeaseChild(t *testing.T) {
	if os.Getenv("CREW_TEST_DROPPED") != "1" {
		t.Skip("child process")
	}
	status, err := os.ReadFile("/proc/self/status")
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range strings.Split(string(status), "\n") {
		for _, k := range []string{"Uid:", "Gid:", "Groups:", "CapInh:", "CapPrm:", "CapEff:", "CapBnd:", "CapAmb:", "NoNewPrivs:"} {
			if strings.HasPrefix(line, k) {
				fmt.Println(line)
			}
		}
	}
	name := func(errno unix.Errno) string {
		if errors.Is(errno, unix.EPERM) {
			return "EPERM"
		}
		return errno.Error()
	}
	_, _, errno := unix.RawSyscall(unix.SYS_SETRESUID, 0, 0, 0)
	fmt.Println("setresuid(0):", name(errno))
	zero := uint32(0)
	_, _, errno = unix.RawSyscall(unix.SYS_SETGROUPS, 1, uintptr(unsafe.Pointer(&zero)), 0)
	fmt.Println("setgroups(0):", name(errno))
}

func copyExecutable(from, to string) error {
	src, err := os.Open(from)
	if err != nil {
		return err
	}
	defer src.Close()
	dst, err := os.OpenFile(to, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0755)
	if err != nil {
		return err
	}
	if _, err = io.Copy(dst, src); err != nil {
		dst.Close()
		return err
	}
	return dst.Close()
}
