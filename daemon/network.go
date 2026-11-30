//go:build darwin || linux

package main

import (
	"context"
	"net/netip"
	"syscall"
	"time"
)

// network is the supervisor's view of the physical interface (probe_darwin.go, probe_linux.go).
type network struct{}

func (network) PhysicalInterface() (int, error) { return physicalInterface() }

func (network) BindControl(ifIndex int) func(network, address string, c syscall.RawConn) error {
	return bindControl(ifIndex)
}

func (network) Ping(ctx context.Context, ip netip.Addr, bound int) (time.Duration, error) {
	return pingOnce(ctx, ip, bound)
}
