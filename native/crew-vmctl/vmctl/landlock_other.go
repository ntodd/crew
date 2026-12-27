//go:build !linux

package vmctl

// confine does nothing here: only Linux runs a VMM, and the launcher's
// own logic is tested everywhere.
var confine = func([]pathRule) error { return nil }
