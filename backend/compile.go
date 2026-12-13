package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
)

func compile(ctx context.Context, code string, lim limits) (wasm []byte, diagnostics string, err error) {
	dir, err := os.MkdirTemp("", "lgtm-")
	if err != nil {
		return nil, "", err
	}
	defer os.RemoveAll(dir)
	if err := os.WriteFile(filepath.Join(dir, "main.go"), []byte(code), 0o600); err != nil {
		return nil, "", err
	}

	buildCtx, cancel := context.WithTimeout(ctx, lim.Compile)
	defer cancel()
	out := &cappedBuffer{left: lim.Output}
	cmd := goCommand(buildCtx, dir, "build", "-trimpath", "-o", "main.wasm", "main.go")
	cmd.Stdout, cmd.Stderr = out, out
	err = cmd.Run()

	var exit *exec.ExitError
	switch {
	case err == nil:
		wasm, err = os.ReadFile(filepath.Join(dir, "main.wasm"))
		if err == nil && !bytes.HasPrefix(wasm, []byte("\x00asm")) {
			return nil, "./main.go: the program must be in package main\n", nil
		}
		return wasm, "", err
	case ctx.Err() != nil:
		return nil, "", ctx.Err()
	case buildCtx.Err() != nil:
		return nil, fmt.Sprintf("compilation took longer than %v\n", lim.Compile), nil
	case errors.As(err, &exit):
		return nil, strings.TrimPrefix(out.String(), "# command-line-arguments\n"), nil
	default:
		return nil, "", err
	}
}

func warm(ctx context.Context) error {
	out, err := goCommand(ctx, os.TempDir(), "build", "std").CombinedOutput()
	if err != nil {
		return fmt.Errorf("go build std: %w\n%s", err, out)
	}
	return nil
}

func goCommand(ctx context.Context, dir string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, "go", args...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(),
		"GOOS=wasip1", "GOARCH=wasm", "CGO_ENABLED=0",
		"GOPROXY=off", "GOTOOLCHAIN=local", "GOFLAGS=", "GOWORK=off")
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	return cmd
}

type cappedBuffer struct {
	buf        bytes.Buffer
	left       int
	overflowed bool
	full       func()
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	n := min(len(p), b.left)
	b.buf.Write(p[:n])
	b.left -= n
	if n < len(p) && !b.overflowed {
		b.overflowed = true
		if b.full != nil {
			b.full()
		}
	}
	return len(p), nil
}

func (b *cappedBuffer) String() string { return b.buf.String() }
