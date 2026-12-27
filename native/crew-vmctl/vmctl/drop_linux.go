//go:build linux && (amd64 || arm64)

package vmctl

import (
	"errors"
	"fmt"
	"runtime"
	"slices"
	"unsafe"

	"golang.org/x/sys/unix"
)

// becomeLease drops the calling thread to c and execs path from it. A
// thread's ids and capability sets are its own, the bounding set too, and
// execve gives the new program those of the thread that called it, so it
// all happens on one locked thread, with raw system calls: Go's own
// setresuid and setgroups change every thread. The amd64 and arm64 calls
// take 32-bit ids. It returns only on failure, which can leave the thread
// half-dropped, so the caller exits.
func becomeLease(c leaseCred, path string, argv, env []string) error {
	// Never unlocked: the thread ends as the new program's, or with the process.
	runtime.LockOSThread()
	last, err := lastCap()
	if err == nil {
		err = dropTo(c, last)
	}
	if err == nil {
		err = checkDropped(c, last)
	}
	if err != nil {
		return fmt.Errorf("dropping to uid %d: %w", c.uid, err)
	}
	return unix.Exec(path, argv, env)
}

func dropTo(c leaseCred, last int) error {
	if err := unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); err != nil {
		return fmt.Errorf("no_new_privs: %w", err)
	}
	if err := unix.Prctl(unix.PR_CAP_AMBIENT, unix.PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0); err != nil {
		return fmt.Errorf("ambient capabilities: %w", err)
	}
	// While CAP_SETPCAP is still effective.
	for capability := 0; capability <= last; capability++ {
		if err := unix.Prctl(unix.PR_CAPBSET_DROP, uintptr(capability), 0, 0, 0); err != nil {
			return fmt.Errorf("bounding set, capability %d: %w", capability, err)
		}
	}
	kvm := uint32(c.kvm)
	if _, _, errno := unix.RawSyscall(unix.SYS_SETGROUPS, 1, uintptr(unsafe.Pointer(&kvm)), 0); errno != 0 {
		return fmt.Errorf("setgroups: %w", errno)
	}
	if _, _, errno := unix.RawSyscall(unix.SYS_SETRESGID, uintptr(c.gid), uintptr(c.gid), uintptr(c.gid)); errno != 0 {
		return fmt.Errorf("setresgid: %w", errno)
	}
	if _, _, errno := unix.RawSyscall(unix.SYS_SETRESUID, uintptr(c.uid), uintptr(c.uid), uintptr(c.uid)); errno != 0 {
		return fmt.Errorf("setresuid: %w", errno)
	}
	// Leaving uid 0 empties the permitted and effective sets, but not the
	// inheritable one, nor any of them under SECBIT_KEEP_CAPS.
	hdr := unix.CapUserHeader{Version: unix.LINUX_CAPABILITY_VERSION_3}
	var none [2]unix.CapUserData
	if err := unix.Capset(&hdr, &none[0]); err != nil {
		return fmt.Errorf("capset: %w", err)
	}
	return nil
}

// checkDropped fails unless this thread is c's, every capability set is
// empty and no_new_privs is set: nothing is exec'd on trust.
func checkDropped(c leaseCred, last int) error {
	if r, e, s := unix.Getresuid(); r != c.uid || e != c.uid || s != c.uid {
		return fmt.Errorf("the uids are %d, %d and %d", r, e, s)
	}
	if r, e, s := unix.Getresgid(); r != c.gid || e != c.gid || s != c.gid {
		return fmt.Errorf("the gids are %d, %d and %d", r, e, s)
	}
	if groups, err := unix.Getgroups(); err != nil || !slices.Equal(groups, []int{c.kvm}) {
		return fmt.Errorf("the groups are %v (%v), not %d", groups, err, c.kvm)
	}
	hdr := unix.CapUserHeader{Version: unix.LINUX_CAPABILITY_VERSION_3}
	var held [2]unix.CapUserData
	if err := unix.Capget(&hdr, &held[0]); err != nil || held != [2]unix.CapUserData{} {
		return fmt.Errorf("capabilities are left: %+v (%v)", held, err)
	}
	for capability := 0; capability <= last; capability++ {
		if n, err := unix.PrctlRetInt(unix.PR_CAPBSET_READ, uintptr(capability), 0, 0, 0); n != 0 || err != nil {
			return fmt.Errorf("capability %d is in the bounding set (%v)", capability, err)
		}
		if n, err := unix.PrctlRetInt(unix.PR_CAP_AMBIENT, unix.PR_CAP_AMBIENT_IS_SET, uintptr(capability), 0, 0); n != 0 || err != nil {
			return fmt.Errorf("capability %d is ambient (%v)", capability, err)
		}
	}
	if n, err := unix.PrctlRetInt(unix.PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0); n != 1 || err != nil {
		return fmt.Errorf("no_new_privs isn't set (%v)", err)
	}
	return nil
}

// lastCap is the kernel's last capability: PR_CAPBSET_READ refuses the
// one after it.
func lastCap() (int, error) {
	for capability := 0; capability < 64; capability++ {
		_, err := unix.PrctlRetInt(unix.PR_CAPBSET_READ, uintptr(capability), 0, 0, 0)
		if errors.Is(err, unix.EINVAL) && capability > 0 {
			return capability - 1, nil
		}
		if err != nil {
			return 0, fmt.Errorf("bounding set, capability %d: %w", capability, err)
		}
	}
	return 0, errors.New("the kernel knows 64 capabilities or more")
}
