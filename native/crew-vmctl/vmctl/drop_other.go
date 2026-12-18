//go:build !linux || !(amd64 || arm64)

package vmctl

import "errors"

// becomeLease is only built where crew-vmctl runs VMs: Linux on amd64 and
// arm64, whose setresuid and setgroups take 32-bit ids. The rest of
// cloud-run-as is tested everywhere.
func becomeLease(leaseCred, string, []string, []string) error {
	return errors.New("dropping to a lease's ids is only built for Linux on amd64 and arm64")
}
