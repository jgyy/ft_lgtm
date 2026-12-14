package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"time"
)

type limits struct {
	Source  int64
	Compile time.Duration
	Time    time.Duration
	Memory  uint32
	Output  int
	Workers int
	Queue   int
}

var defaultLimits = limits{
	Source:  64 << 10,
	Compile: 30 * time.Second,
	Time:    5 * time.Second,
	Memory:  10 << 20,
	Output:  10 << 10,
	Workers: 2,
	Queue:   8,
}

const (
	statusOK           = "ok"
	statusCompileError = "compile_error"
	statusRuntimeError = "runtime_error"
	statusTimeout      = "timeout"
	statusOutputLimit  = "output_limit"
)

type executeRequest struct {
	Code string `json:"code"`
}

type executeResponse struct {
	Status    string `json:"status"`
	Output    string `json:"output"`
	Error     string `json:"error,omitempty"`
	CompileMS int64  `json:"compile_ms"`
	RunMS     int64  `json:"run_ms"`
}

func execute(ctx context.Context, code string, lim limits) (executeResponse, error) {
	start := time.Now()
	wasm, diagnostics, err := compile(ctx, code, lim)
	if err != nil {
		return executeResponse{}, err
	}
	if wasm == nil {
		return executeResponse{
			Status:    statusCompileError,
			Output:    diagnostics,
			Error:     "compilation failed",
			CompileMS: time.Since(start).Milliseconds(),
		}, nil
	}
	res, ran, err := run(ctx, wasm, lim)
	if err != nil {
		return executeResponse{}, err
	}
	res.CompileMS = (time.Since(start) - ran).Milliseconds()
	res.RunMS = ran.Milliseconds()
	return res, nil
}

func handleExecute(lim limits) http.HandlerFunc {
	admitted := make(chan struct{}, lim.Workers+lim.Queue)
	running := make(chan struct{}, lim.Workers)
	return func(w http.ResponseWriter, r *http.Request) {
		var req executeRequest
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, lim.Source)).Decode(&req); err != nil {
			var tooLarge *http.MaxBytesError
			if errors.As(err, &tooLarge) {
				writeError(w, http.StatusRequestEntityTooLarge, fmt.Sprintf("the request is larger than %d bytes", lim.Source))
				return
			}
			writeError(w, http.StatusBadRequest, `the body must be JSON: {"code": "package main ..."}`)
			return
		}
		select {
		case admitted <- struct{}{}:
			defer func() { <-admitted }()
		default:
			w.Header().Set("Retry-After", "5")
			writeError(w, http.StatusServiceUnavailable, "the server is busy, try again in a moment")
			return
		}
		select {
		case running <- struct{}{}:
			defer func() { <-running }()
		case <-r.Context().Done():
			return
		}
		res, err := execute(r.Context(), req.Code, lim)
		if err != nil {
			if r.Context().Err() != nil {
				return
			}
			slog.Error("execute", "err", err)
			writeError(w, http.StatusInternalServerError, "internal error")
			return
		}
		slog.Info("execute", "status", res.Status, "compile_ms", res.CompileMS, "run_ms", res.RunMS)
		writeJSON(w, http.StatusOK, res)
	}
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(body)
}

func writeError(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]string{"error": message})
}

func main() {
	addr := flag.String("addr", ":8080", "address to listen on")
	flag.Parse()

	slog.Info("compiling the standard library for WASI")
	if err := warm(context.Background()); err != nil {
		slog.Error("the Go toolchain is not usable", "err", err)
		os.Exit(1)
	}

	mux := http.NewServeMux()
	mux.Handle("POST /api/execute", handleExecute(defaultLimits))
	slog.Info("listening", "addr", *addr)
	if err := http.ListenAndServe(*addr, mux); err != nil {
		slog.Error("server stopped", "err", err)
		os.Exit(1)
	}
}
