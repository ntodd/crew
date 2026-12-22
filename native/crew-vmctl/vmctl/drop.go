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
	x, err := cloudRunAs(p, uid, gid, id, notify, deviceGroup)
	if err != nil {
		return err
	}
	return becomeLease(x.cred, x.path, x.argv, x.env)
}

// leaseExec is what cloud-run-as becomes: the ids it drops to, and the
// program it execs with its arguments and environment.
type leaseExec struct {
	cred leaseCred
	path string
	argv []string
	env  []string
}

// cloudRunAs checks cloud-run-as's arguments and works out what it
// execs, changing nothing: cloud-run for the VM, as the lease, with
// /dev/kvm's group (group is deviceGroup, but for tests) and systemd's
// notify socket, through which cloud-run tells the unit the VM is up.
func cloudRunAs(p Paths, uid, gid, id, notify string, group func(string) (int, error)) (leaseExec, error) {
	c, err := leaseIDs(uid, gid)
	if err != nil {
		return leaseExec{}, err
	}
	if !IsUUID(id) {
		return leaseExec{}, fmt.Errorf("cloud-run-as: %q isn't a VM id", id)
	}
	if c.kvm, err = group(kvmDevice); err != nil {
		return leaseExec{}, err
	}
	env := []string{"PATH=" + SafePath}
	if notify != "" {
		env = append(env, "NOTIFY_SOCKET="+notify)
	}
	return leaseExec{cred: c, path: p.Vmctl(), argv: []string{p.Vmctl(), "--data-dir", p.Data, "cloud-run", id}, env: env}, nil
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
