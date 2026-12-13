package main

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"time"

	"github.com/tetratelabs/wazero"
	"github.com/tetratelabs/wazero/imports/wasi_snapshot_preview1"
	"github.com/tetratelabs/wazero/sys"
)

const wasmPage = 64 << 10

func run(ctx context.Context, wasm []byte, lim limits) (executeResponse, time.Duration, error) {
	rt := wazero.NewRuntimeWithConfig(ctx, wazero.NewRuntimeConfig().
		WithMemoryLimitPages(lim.Memory/wasmPage).
		WithCloseOnContextDone(true))
	defer rt.Close(context.Background())
	wasi_snapshot_preview1.MustInstantiate(ctx, rt)

	module, err := rt.CompileModule(ctx, wasm)
	if err != nil {
		return executeResponse{Status: statusRuntimeError, Error: err.Error()}, 0, nil
	}

	runCtx, stop := context.WithTimeout(ctx, lim.Time)
	defer stop()
	out := &cappedBuffer{left: lim.Output, full: stop}
	config := wazero.NewModuleConfig().
		WithArgs("main").
		WithStdout(out).WithStderr(out).
		WithSysWalltime().WithSysNanotime().
		WithNanosleep(func(ns int64) {
			select {
			case <-time.After(time.Duration(ns)):
			case <-runCtx.Done():
			}
		}).
		WithRandSource(rand.Reader)

	start := time.Now()
	_, err = rt.InstantiateModule(runCtx, module, config)
	ran := time.Since(start)

	res := executeResponse{Status: statusOK, Output: out.String()}
	var exit *sys.ExitError
	switch {
	case out.overflowed:
		res.Status = statusOutputLimit
		res.Error = fmt.Sprintf("the program wrote more than %d bytes", lim.Output)
	case err == nil:
	case ctx.Err() != nil:
		return executeResponse{}, 0, ctx.Err()
	case runCtx.Err() != nil:
		res.Status = statusTimeout
		res.Error = fmt.Sprintf("the program ran for more than %v", lim.Time)
	case errors.As(err, &exit):
		res.Status = statusRuntimeError
		res.Error = fmt.Sprintf("exit status %d", exit.ExitCode())
	default:
		res.Status = statusRuntimeError
		res.Error = err.Error()
	}
	return res, ran, nil
}
