package vmctl

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// A process started confined can read what its rules name and nothing
// else, and the thread that started it is gone afterwards: nothing of
// ours runs confined.
func TestStartConfined(t *testing.T) {
	if _, _, errno := unix.Syscall(unix.SYS_LANDLOCK_CREATE_RULESET, 0, 0, unix.LANDLOCK_CREATE_RULESET_VERSION); errno != 0 {
		// GitHub's runners have Landlock. Without this, a runner that lost it would hide the test.
		if os.Getenv("CI") != "" {
			t.Fatalf("no Landlock on this kernel: %v", errno)
		}
		t.Skipf("no Landlock on this kernel: %v", errno)
	}
	dir := t.TempDir()
	allowed, denied := filepath.Join(dir, "allowed"), filepath.Join(dir, "denied")
	for _, f := range []string{allowed, denied} {
		if err := os.WriteFile(f, []byte("x"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	// What a Go test binary needs to start: itself and the loader's libraries.
	start := []pathRule{{exe, fsRead | fsExecute}}
	for _, lib := range []string{"/lib", "/lib64", "/usr/lib", "/usr/lib64", "/etc/ld.so.cache"} {
		if _, err := os.Stat(lib); err == nil {
			start = append(start, pathRule{lib, fsRead | fsExecute})
		}
	}
	// Confining sets no_new_privs on the thread, which is how to find it.
	// The process's first thread doesn't count: when a locked goroutine
	// ends on that one, Go parks it for good instead of ending it.
	confined := func() int {
		tasks, _ := filepath.Glob("/proc/self/task/*/status")
		n := 0
		for _, task := range tasks {
			if filepath.Base(filepath.Dir(task)) == strconv.Itoa(os.Getpid()) {
				continue
			}
			if status, err := os.ReadFile(task); err == nil && strings.Contains(string(status), "NoNewPrivs:\t1") {
				n++
			}
		}
		return n
	}
	before := confined()

	// Stdin is left unset, as the launcher leaves the VMM's.
	cmd := exec.Command(exe, "-test.run=TestConfinedChild")
	cmd.Env = append(os.Environ(), "CREW_TEST_CONFINED="+allowed+":"+denied)
	var out strings.Builder
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := startConfined(cmd, append(start, pathRule{allowed, fsRead})); err != nil {
		t.Fatal(err)
	}
	if err := cmd.Wait(); err != nil {
		t.Fatalf("%v: %s", err, out.String())
	}
	if !strings.Contains(out.String(), "allowed=<nil> denied=EACCES write=EACCES create=EACCES") {
		t.Fatalf("the child wasn't confined to its rules: %s", out.String())
	}
	if before == 0 {
		gone := false
		for end := time.Now().Add(5 * time.Second); !gone && time.Now().Before(end); time.Sleep(10 * time.Millisecond) {
			gone = confined() == 0
		}
		if !gone {
			t.Fatal("the confined thread outlived the start, so our own code can run on it")
		}
	}
	// Whichever threads our goroutines land on, they read what the child couldn't.
	var refused atomic.Int32
	var readers sync.WaitGroup
	for i := 0; i < 4*runtime.GOMAXPROCS(0); i++ {
		readers.Add(1)
		go func() {
			defer readers.Done()
			for j := 0; j < 50; j++ {
				if _, err := os.ReadFile(denied); err != nil {
					refused.Add(1)
				}
			}
		}()
	}
	readers.Wait()
	if refused.Load() != 0 {
		t.Fatalf("%d of our own reads ran confined", refused.Load())
	}

	// A rule for a file that isn't there stops the start, before anything runs.
	missing := filepath.Join(dir, "missing")
	err = startConfined(exec.Command(exe, "-test.run=^$"), append(start, pathRule{missing, fsRead}))
	if err == nil || !strings.Contains(err.Error(), missing) {
		t.Fatalf("started without a rule for %s: %v", missing, err)
	}
}

func TestConfinedChild(t *testing.T) {
	paths := strings.Split(os.Getenv("CREW_TEST_CONFINED"), ":")
	if len(paths) != 2 {
		t.Skip("child process")
	}
	name := func(err error) string {
		if errors.Is(err, unix.EACCES) {
			return "EACCES"
		}
		return "<nil>"
	}
	_, read := os.ReadFile(paths[0])
	_, other := os.ReadFile(paths[1])
	_, write := os.OpenFile(paths[0], os.O_WRONLY, 0)
	_, create := os.Create(filepath.Join(filepath.Dir(paths[0]), "new"))
	os.Stdout.WriteString("allowed=" + name(read) + " denied=" + name(other) + " write=" + name(write) + " create=" + name(create) + "\n")
}
