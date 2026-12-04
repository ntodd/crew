package vmctl

import (
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"
)

// A box reprovisioned from Firecracker onto Cloud Hypervisor keeps, on
// its data disk, the jails of the VMs the reboot ended, as jailer left
// them: root/ given to the VM's ids, jailer's copy of the binary, the
// device nodes it made. cleanup removes one like its own, and moves the
// console and stderr into vms/<vm_id>/ first; Firecracker's own log in
// root/ goes with the jail. As root (CI runs it so) the jail is exactly
// jailer's, nodes and owners included.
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

	if err := h.RemoveJail(vmID); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(jail); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the jail is still there: %v", err)
	}
	for name, want := range map[string]string{"console.log": "guest console\n", "fc.stderr": ""} {
		got, err := os.ReadFile(filepath.Join(vms, name))
		if err != nil || string(got) != want {
			t.Errorf("vms/<vm_id>/%s: %q, %v", name, got, err)
		}
	}
	// The clone and the kernel are the agent's to remove.
	for _, name := range []string{"rootfs.ext4", "kernel", "vm.json"} {
		if _, err := os.Stat(filepath.Join(vms, name)); err != nil {
			t.Errorf("vms/<vm_id>/%s: %v", name, err)
		}
	}
	if err := h.RemoveJail(vmID); err != nil {
		t.Fatalf("a second cleanup: %v", err)
	}
}

// The jail start lays out, for real: what the VMM is given is the VM's,
// Cloud Hypervisor's configuration readable by its uid alone, since the
// command line in it holds the guest's token.
func TestPrepareJail(t *testing.T) {
	if os.Geteuid() != 0 {
		// CI runs this as root (ci.yml's vmctl job).
		if os.Getenv("CI") != "" {
			t.Fatal("laying out a jail needs root")
		}
		t.Skip("laying out a jail needs root")
	}
	h := &LinuxSys{Paths: Paths{Data: t.TempDir()}}
	agent := Peer{UID: 9100, GID: 9100}
	lease, err := testNet(t).Lease(3)
	if err != nil {
		t.Fatal(err)
	}
	vms := h.Paths.VMDir(vmID)
	if err = os.MkdirAll(vms, 0o750); err != nil {
		t.Fatal(err)
	}
	for name, mode := range map[string]os.FileMode{"rootfs.ext4": 0o600, "kernel": 0o444} {
		path := filepath.Join(vms, name)
		if err = os.WriteFile(path, []byte(name), mode); err != nil {
			t.Fatal(err)
		}
		if err = os.Chmod(path, mode); err != nil {
			t.Fatal(err)
		}
		if err = os.Chown(path, agent.UID, agent.GID); err != nil {
			t.Fatal(err)
		}
	}
	config := []byte(`{"payload":{"cmdline":"crew.token=secret"}}`)
	if err = h.PrepareJail(Jail{VM: VM{ID: vmID, Lease: lease}, Config: config, Owner: agent}); err != nil {
		t.Fatal(err)
	}
	jail, root := h.Paths.JailDir(vmID), h.Paths.Chroot(vmID)
	for path, want := range map[string]struct {
		mode     os.FileMode
		uid, gid int
		body     string
	}{
		filepath.Join(root, VMConfigFile):  {0o400, lease.UID, lease.GID, string(config)},
		filepath.Join(root, "rootfs.ext4"): {0o600, lease.UID, lease.GID, "rootfs.ext4"},
		filepath.Join(root, "kernel"):      {0o444, agent.UID, agent.GID, "kernel"},
		filepath.Join(jail, "lease"):       {0o644, 0, 0, "3\n"},
		filepath.Join(jail, "console.log"): {0o640, agent.UID, agent.GID, ""},
		filepath.Join(jail, "vmm.stderr"):  {0o640, agent.UID, agent.GID, ""},
	} {
		fi, err := os.Lstat(path)
		if err != nil {
			t.Error(err)
			continue
		}
		st := fi.Sys().(*syscall.Stat_t)
		body, _ := os.ReadFile(path)
		if fi.Mode() != want.mode || int(st.Uid) != want.uid || int(st.Gid) != want.gid || string(body) != want.body {
			t.Errorf("%s: %v %d:%d %q", path, fi.Mode(), st.Uid, st.Gid, body)
		}
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, e := range entries {
		names = append(names, e.Name())
	}
	if want := []string{"kernel", "rootfs.ext4", VMConfigFile}; !reflect.DeepEqual(names, want) {
		t.Errorf("root/ holds %q, not %q", names, want)
	}

	// cleanup moves what the guest and the VMM wrote into vms/<vm_id>/.
	for _, name := range []string{"console.log", "vmm.stderr"} {
		if err = os.WriteFile(filepath.Join(jail, name), []byte(name), 0o640); err != nil {
			t.Fatal(err)
		}
	}
	if err = h.RemoveJail(vmID); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"console.log", "vmm.stderr"} {
		if got, err := os.ReadFile(filepath.Join(vms, name)); err != nil || string(got) != name {
			t.Errorf("vms/<vm_id>/%s: %q, %v", name, got, err)
		}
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
