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

	loading, end := startPhase(ctx, "load")
	module, err := rt.CompileModule(loading, wasm)
	if err != nil {
		end(err.Error())
		return executeResponse{Status: statusRuntimeError, Error: err.Error()}, 0, nil
	}
	end("")

	running, end := startPhase(ctx, "run")
	runCtx, stop := context.WithTimeout(running, lim.Time)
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
		end(ctx.Err().Error())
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
	if res.Status == statusOK {
		end("", "output_bytes", len(res.Output))
	} else {
		end(res.Error, "status", res.Status, "output", validText(res.Output))
	}
	return res, ran, nil
}
