package vmctl

import (
	"errors"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"
)

// What a VM's unit becomes: cloud-run, as the lease, with /dev/kvm's
// group, told where the data directory is and which VM to start, and
// given systemd's notify socket, without which no VM's unit ever starts.
func TestCloudRunAs(t *testing.T) {
	p := Paths{Data: "/srv/crew"}
	var asked []string
	group := func(path string) (int, error) {
		asked = append(asked, path)
		return 36, nil
	}
	x, err := cloudRunAs(p, "200003", "200004", vmID, "/run/systemd/notify", group)
	if err != nil {
		t.Fatal(err)
	}
	if want := (leaseCred{uid: 200003, gid: 200004, kvm: 36}); x.cred != want {
		t.Errorf("drops to %+v, not %+v", x.cred, want)
	}
	if want := []string{"/dev/kvm"}; !reflect.DeepEqual(asked, want) {
		t.Errorf("took the group of %q, not %q", asked, want)
	}
	if x.path != p.Vmctl() {
		t.Errorf("execs %s, not %s", x.path, p.Vmctl())
	}
	if want := []string{p.Vmctl(), "--data-dir", "/srv/crew", "cloud-run", vmID}; !reflect.DeepEqual(x.argv, want) {
		t.Errorf("execs %q, not %q", x.argv, want)
	}
	if want := []string{"PATH=" + SafePath, "NOTIFY_SOCKET=/run/systemd/notify"}; !reflect.DeepEqual(x.env, want) {
		t.Errorf("the environment is %q, not %q", x.env, want)
	}

	// Run by hand, outside a unit, there's no socket to pass on.
	x, err = cloudRunAs(p, "200003", "200004", vmID, "", group)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"PATH=" + SafePath}; !reflect.DeepEqual(x.env, want) {
		t.Errorf("the environment is %q, not %q", x.env, want)
	}
}

// What the unit runs (cloudUnit) is what cloud-run-as takes, and the VM it
// names is the one cloud-run starts, as the VM's lease.
func TestCloudUnitRunsCloudRunAs(t *testing.T) {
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
	cmd := argv[slices.Index(argv, "--")+1:]
	if len(cmd) != 5 || cmd[0] != p.Vmctl() || cmd[1] != "cloud-run-as" {
		t.Fatalf("the unit runs %q", cmd)
	}
	x, err := cloudRunAs(p, cmd[2], cmd[3], cmd[4], "/run/systemd/notify", func(string) (int, error) { return 36, nil })
	if err != nil {
		t.Fatal(err)
	}
	if x.cred.uid != vm.Lease.UID || x.cred.gid != vm.Lease.GID {
		t.Errorf("drops to %+v, not the lease's %d:%d", x.cred, vm.Lease.UID, vm.Lease.GID)
	}
	if got := x.argv[len(x.argv)-1]; got != vm.ID {
		t.Errorf("cloud-run starts %s, not %s", got, vm.ID)
	}
}

// Anything but a lease's ids and a VM's id is refused before cloud-run-as
// changes anything, and so is a /dev/kvm it can't use.
func TestCloudRunAsRefuses(t *testing.T) {
	p := Paths{Data: "/srv/crew"}
	kvm := func(string) (int, error) { return 36, nil }
	missing := func(path string) (int, error) { return 0, errors.New(path + ": no such file or directory") }
	for name, c := range map[string]struct {
		uid, gid, id string
		group        func(string) (int, error)
	}{
		"root's uid":               {"0", "200003", vmID, kvm},
		"root's gid":               {"200003", "0", vmID, kvm},
		"a uid past the leases":    {"216384", "200003", vmID, kvm},
		"an empty VM id":           {"200003", "200003", "", kvm},
		"a path for a VM id":       {"200003", "200003", "../../../etc", kvm},
		"a VM id and more":         {"200003", "200003", vmID + "/..", kvm},
		"an uppercase VM id":       {"200003", "200003", strings.ToUpper(vmID), kvm},
		"a VM id with a newline":   {"200003", "200003", vmID + "\n", kvm},
		"no /dev/kvm":              {"200003", "200003", vmID, missing},
		"/dev/kvm in root's group": {"200003", "200003", vmID, func(string) (int, error) { return deviceGroup("/") }},
	} {
		if x, err := cloudRunAs(p, c.uid, c.gid, c.id, "/run/systemd/notify", c.group); err == nil {
			t.Errorf("%s: would exec %q as %+v", name, x.argv, x.cred)
		}
	}
}
