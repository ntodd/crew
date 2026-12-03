package vmctl

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// A box reprovisioned from Firecracker onto Cloud Hypervisor keeps, on
// its data disk, the jails of the VMs the reboot ended, as jailer left
// them: root/ given to the VM's ids, jailer's copy of the binary, the
// device nodes it made. cleanup removes one like its own, and moves the
// console and logs into vms/<vm_id>/ first. As root (CI runs it so) the
// jail is exactly jailer's, nodes and owners included.
func TestRemoveJailTakesAFirecrackerJail(t *testing.T) {
	asRoot := os.Geteuid() == 0
	data := t.TempDir()
	h := &LinuxSys{Paths: Paths{Data: data}}
	jail, chroot, vms := h.Paths.JailDir(vmID), h.Paths.Chroot(vmID), h.Paths.VMDir(vmID)
	lease := Lease{UID: UIDBase + 3, GID: UIDBase + 3}
	agent := Peer{UID: os.Getuid(), GID: os.Getgid()}
	if asRoot {
		agent = Peer{UID: 9100, GID: 9100}
	}
	vm := func(uid, gid int) func(string) {
		return func(path string) {
			if asRoot {
				if err := os.Lchown(path, uid, gid); err != nil {
					t.Fatal(err)
				}
			}
		}
	}
	owned := func(path string, mode os.FileMode, body string, own func(string)) {
		if err := os.WriteFile(path, []byte(body), mode); err != nil {
			t.Fatal(err)
		}
		own(path)
	}
	for _, dir := range []string{vms, filepath.Join(chroot, "dev", "net"), filepath.Join(chroot, "run")} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	owned(filepath.Join(vms, "rootfs.ext4"), 0o600, "the clone", vm(lease.UID, lease.GID))
	owned(filepath.Join(vms, "kernel"), 0o444, "the kernel", vm(agent.UID, agent.GID))
	owned(filepath.Join(vms, "vm.json"), 0o640, "{}", vm(agent.UID, agent.GID))
	owned(filepath.Join(jail, "lease"), 0o644, "3\n", vm(0, 0))
	owned(filepath.Join(jail, "console.log"), 0o640, "guest console\n", vm(agent.UID, agent.GID))
	owned(filepath.Join(jail, "fc.stderr"), 0o640, "", vm(agent.UID, agent.GID))
	owned(filepath.Join(jail, "exited.json"), 0o644, `{"service_result":"success"}`, vm(0, 0))
	for _, link := range []string{"rootfs.ext4", "kernel"} {
		if err := os.Link(filepath.Join(vms, link), filepath.Join(chroot, link)); err != nil {
			t.Fatal(err)
		}
	}
	owned(filepath.Join(chroot, "firecracker"), 0o755, "#!/bin/false\n", vm(lease.UID, lease.GID))
	owned(filepath.Join(chroot, "fc.json"), 0o400, "{}", vm(lease.UID, lease.GID))
	owned(filepath.Join(chroot, "fc.log"), 0o600, "firecracker's log\n", vm(lease.UID, lease.GID))
	owned(filepath.Join(chroot, "fc.metrics"), 0o600, "", vm(lease.UID, lease.GID))
	if asRoot {
		for name, dev := range map[string][2]uint32{"dev/kvm": {10, 232}, "dev/net/tun": {10, 200}, "dev/urandom": {1, 9}} {
			path := filepath.Join(chroot, name)
			if err := unix.Mknod(path, unix.S_IFCHR|0o600, int(unix.Mkdev(dev[0], dev[1]))); err != nil {
				t.Fatal(err)
			}
			vm(lease.UID, lease.GID)(path)
		}
	}
	for _, dir := range []string{filepath.Join(chroot, "dev", "net"), filepath.Join(chroot, "dev"), filepath.Join(chroot, "run"), chroot} {
		vm(lease.UID, lease.GID)(dir)
	}

	if err := h.RemoveJail(vmID, agent); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(jail); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the jail is still there: %v", err)
	}
	for name, want := range map[string]string{"console.log": "guest console\n", "fc.stderr": "", "fc.log": "firecracker's log\n"} {
		got, err := os.ReadFile(filepath.Join(vms, name))
		if err != nil || string(got) != want {
			t.Errorf("vms/<vm_id>/%s: %q, %v", name, got, err)
		}
	}
	var st unix.Stat_t
	if err := unix.Stat(filepath.Join(vms, "fc.log"), &st); err != nil || int(st.Uid) != agent.UID || st.Mode&0o777 != 0o640 {
		t.Errorf("fc.log isn't the agent's: uid %d, mode %o, %v", st.Uid, st.Mode&0o777, err)
	}
	// The clone and the kernel are the agent's to remove.
	for _, name := range []string{"rootfs.ext4", "kernel", "vm.json"} {
		if _, err := os.Stat(filepath.Join(vms, name)); err != nil {
			t.Errorf("vms/<vm_id>/%s: %v", name, err)
		}
	}
	if err := h.RemoveJail(vmID, agent); err != nil {
		t.Fatalf("a second cleanup: %v", err)
	}
}

func TestReadOpensNonblocking(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "config"), []byte("example"), 0600); err != nil {
		t.Fatal(err)
	}
	h := &LinuxSys{Paths: Paths{Data: dir}}
	fd, err := h.beneath("config", unix.O_RDONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(fd)
	flags, err := unix.FcntlInt(uintptr(fd), unix.F_GETFL, 0)
	if err != nil {
		t.Fatal(err)
	}
	if flags&unix.O_NONBLOCK == 0 {
		t.Fatal("opened without O_NONBLOCK")
	}
}
