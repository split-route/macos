//go:build darwin || linux

// The daemon's app: the platform half of the service. The supervisor package
// runs the engine and answers the app; this adds what only a root launchd or
// systemd service has: the pf kill switch, the cleanup of what earlier versions
// left, the restart that lets the service manager start an updated binary, and
// the export of the old root-only files. It implements the control socket's
// Backend by embedding the supervisor.

package main

import (
	"context"
	"log"
	"path/filepath"
	"time"

	"github.com/split-route/legacy-core"
	"github.com/split-route/legacy-core/supervisor"
)

// version is set at build time (-X main.version=...).
var version = "dev"

const defaultState = "/var/db/splitroute"

type app struct {
	*supervisor.Supervisor
	stateDir string
	ks       *killSwitch

	// Tests replace these; nil runs the real command.
	exec   func(name string, args []string, stdin string) error
	query  func(name string, args ...string) (string, error)
	runDir string // where an earlier version kept its engine pid files

	restart chan struct{} // exit, so the service manager starts the updated binary
}

// newApp builds the service. A nil factory runs the core's engine.
func newApp(stateDir string, f func(core.Config) (supervisor.Engine, error)) (*app, error) {
	a := &app{stateDir: stateDir, ks: newKillSwitch(stateDir), restart: make(chan struct{}, 1)}
	s, err := supervisor.New(supervisor.Config{
		Version:    version,
		WorkDir:    filepath.Join(stateDir, "engine"),
		KillSwitch: a.ks,
		Network:    network{},
		NewEngine:  f,
		Cleanup:    a.cleanupLegacy,
	})
	if err != nil {
		return nil, err
	}
	a.Supervisor = s
	return a, nil
}

func (a *app) tunnelsDir() string { return filepath.Join(a.stateDir, "tunnels") }

// Restart asks the loop to stop the tunnels and exit, so the service manager
// starts the updated binary (app upgrades). The exit waits a moment so the
// socket reply goes out first.
func (a *app) Restart() error {
	time.AfterFunc(300*time.Millisecond, func() {
		select {
		case a.restart <- struct{}{}:
		default:
		}
	})
	return nil
}

// run keeps the service up until ctx ends or a restart is asked for.
func (a *app) run(ctx context.Context) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		select {
		case <-a.restart:
			log.Print("restarting to run the updated binary")
			cancel()
		case <-ctx.Done():
		}
	}()
	return a.Supervisor.Run(ctx)
}
