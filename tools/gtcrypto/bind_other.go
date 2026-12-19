// SPDX-License-Identifier: AGPL-3.0-or-later
//go:build !linux

package main

import (
	"fmt"
	"syscall"
)

// On non-Linux builds SO_BINDTODEVICE is unavailable. Interface-bound paths
// fail closed instead of claiming a VPN/interface that cannot be enforced.
func bindToDevice(iface string) func(network, address string, c syscall.RawConn) error {
	return func(network, address string, c syscall.RawConn) error {
		return fmt.Errorf("interface binding for %q is not supported on this platform", iface)
	}
}
