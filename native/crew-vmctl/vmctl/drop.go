package vmctl

import (
	"fmt"
	"os"
	"strconv"
	"syscall"
)

// kvmDevice's group is the one supplementary group a VMM keeps.
const kvmDevice = "/dev/kvm"

// leaseCred is who cloud-run runs as: a lease's uid and gid, and the
// group that owns /dev/kvm.
type leaseCred struct{ uid, gid, kvm int }

// RunCloudAs is the VM unit's command (cloudUnit), started as root with
// only CAP_SETUID, CAP_SETGID and CAP_SETPCAP. It becomes the lease's uid
// and gid, with /dev/kvm's group and no capability in any set, and execs
// cloud-run, so what reads the job's files and starts the VMM has never
// held a capability. systemd's User= needs a passwd entry, which lease
// ids deliberately lack, and Flatcar has no setpriv. It returns only on
// failure.
func RunCloudAs(p Paths, uid, gid, id, notify string) error {
	c, err := leaseIDs(uid, gid)
	if err != nil {
		return err
	}
	if !IsUUID(id) {
		return fmt.Errorf("cloud-run-as: %q isn't a VM id", id)
	}
	if c.kvm, err = deviceGroup(kvmDevice); err != nil {
		return err
	}
	env := []string{"PATH=" + SafePath}
	if notify != "" {
		env = append(env, "NOTIFY_SOCKET="+notify)
	}
	return becomeLease(c, p.Vmctl(), []string{p.Vmctl(), "--data-dir", p.Data, "cloud-run", id}, env)
}

// leaseIDs parses the uid and gid cloudUnit wrote: each a lease's, in
// plain decimal. Root's, or anyone else's, is refused.
func leaseIDs(uid, gid string) (leaseCred, error) {
	var ids [2]int
	for i, s := range []string{uid, gid} {
		n, err := strconv.Atoi(s)
		if err != nil || strconv.Itoa(n) != s || n <= UIDBase || n >= UIDBase+MaxLeases {
			return leaseCred{}, fmt.Errorf("cloud-run-as: %q isn't a lease's id (%d to %d)", s, UIDBase+1, UIDBase+MaxLeases-1)
		}
		ids[i] = n
	}
	return leaseCred{uid: ids[0], gid: ids[1]}, nil
}

// deviceGroup is the group that owns path, which mustn't be root's.
func deviceGroup(path string) (int, error) {
	fi, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, fmt.Errorf("%s: no owner", path)
	}
	if st.Gid == 0 {
		return 0, fmt.Errorf("%s belongs to root's group, which a VMM doesn't get", path)
	}
	return int(st.Gid), nil
}
