package vmctl

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
)

// The Landlock filesystem rights the job's rules grant (linux/landlock.h).
const (
	fsExecute  = 1 << 0
	fsWrite    = 1 << 1
	fsRead     = 1 << 2
	fsIoctlDev = 1 << 15
)

// pathRule lets a confined process use one file, or what's beneath a
// directory. It can't read, write or execute anything no rule names.
type pathRule struct {
	path   string
	access uint64
}

// cloudRules is every file Cloud Hypervisor opens for a job: itself, the
// kernel and the clone, KVM, the job's TAP and where it asks whether the
// TAP has several queues, and the entropy it hands the guest.
func cloudRules(p Paths, dir, tap string) []pathRule {
	return []pathRule{
		{p.bin("cloud-hypervisor"), fsRead | fsExecute},
		{filepath.Join(dir, "kernel"), fsRead},
		{filepath.Join(dir, "rootfs.ext4"), fsRead | fsWrite},
		{"/dev/kvm", fsRead | fsWrite | fsIoctlDev},
		{"/dev/net/tun", fsRead | fsWrite | fsIoctlDev},
		{"/dev/urandom", fsRead},
		{filepath.Join("/sys/class/net", tap, "tun_flags"), fsRead},
	}
}

// startConfined starts cmd from a thread confined to rules. A process
// inherits its restrictions from the thread that started it, so every
// thread the VMM ever has is confined, from its first instruction.
// Cloud Hypervisor's own landlock_enable covers the thread that creates
// the VM and the vCPU and device threads it starts, but not its main, API
// and signal threads. Its --landlock flag covers those, but wants the
// kernel and its command line as arguments, where ps shows the guest's
// token.
//
// The thread is never unlocked, so it ends with this goroutine and runs
// nothing else of ours.
func startConfined(cmd *exec.Cmd, rules []pathRule) error {
	// os/exec opens /dev/null for what's left unset, and it would do it on
	// the confined thread, where no rule allows it.
	if cmd.Stdin == nil || cmd.Stdout == nil || cmd.Stderr == nil {
		null, err := os.OpenFile(os.DevNull, os.O_RDWR, 0)
		if err != nil {
			return err
		}
		defer null.Close()
		if cmd.Stdin == nil {
			cmd.Stdin = null
		}
		if cmd.Stdout == nil {
			cmd.Stdout = null
		}
		if cmd.Stderr == nil {
			cmd.Stderr = null
		}
	}
	started := make(chan error, 1)
	go func() {
		runtime.LockOSThread()
		if err := confine(rules); err != nil {
			started <- err
			return
		}
		started <- cmd.Start()
	}()
	return <-started
}
