// SPDX-License-Identifier: AGPL-3.0-or-later
//go:build linux

package main

import (
	"fmt"
	"syscall"
)

// bindToDevice returns a net.Dialer Control function that uses
// SO_BINDTODEVICE. A source-address bind alone does not prove that traffic uses
// the requested VPN/interface. If the kernel rejects the bind, the dial fails
// closed instead of silently using the default WAN.
func bindToDevice(iface string) func(network, address string, c syscall.RawConn) error {
	return func(network, address string, c syscall.RawConn) error {
		var sockErr error
		if err := c.Control(func(fd uintptr) {
			sockErr = syscall.SetsockoptString(int(fd), syscall.SOL_SOCKET, syscall.SO_BINDTODEVICE, iface)
		}); err != nil {
			return fmt.Errorf("cannot bind socket to interface %q: %w", iface, err)
		}
		if sockErr != nil {
			return fmt.Errorf("SO_BINDTODEVICE failed for interface %q: %w", iface, sockErr)
		}
		return nil
	}
}
