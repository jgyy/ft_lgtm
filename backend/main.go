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
	"os/signal"
	"syscall"
	"time"

	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/trace"
)

type limits struct {
	Source  int64
	Compile time.Duration
	Time    time.Duration
	Upload  time.Duration
	Memory  uint32
	Output  int
	Workers int
	Queue   int
}

var defaultLimits = limits{
	Source:  64 << 10,
	Compile: 30 * time.Second,
	Time:    5 * time.Second,
	Upload:  10 * time.Second,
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
	statusInternal     = "internal_error"

	clientLeft = "the client left before the answer"
	stopTime   = 20 * time.Second
)

var statuses = []string{statusOK, statusCompileError, statusRuntimeError, statusTimeout, statusOutputLimit, statusInternal}

type executeRequest struct {
	Code string `json:"code"`
}

type executeResponse struct {
	Status      string `json:"status"`
	Output      string `json:"output"`
	CID         string `json:"cid,omitempty"`
	Error       string `json:"error,omitempty"`
	UploadError string `json:"upload_error,omitempty"`
	CompileMS   int64  `json:"compile_ms"`
	RunMS       int64  `json:"run_ms"`
	UploadMS    int64  `json:"upload_ms"`
}

func execute(ctx context.Context, code string, lim limits, ipfs string) (executeResponse, error) {
	start := time.Now()
	compiling, end := startPhase(ctx, "compile")
	wasm, diagnostics, err := compile(compiling, code, lim)
	if err != nil {
		end(err.Error())
		return executeResponse{}, err
	}
	if wasm == nil {
		end("the program does not compile", "diagnostics", validText(diagnostics))
		return executeResponse{
			Status:    statusCompileError,
			Output:    diagnostics,
			Error:     "compilation failed",
			CompileMS: time.Since(start).Milliseconds(),
		}, nil
	}
	end("", "wasm_bytes", len(wasm))
	res, ran, err := run(ctx, wasm, lim)
	if err != nil {
		return executeResponse{}, err
	}
	res.CompileMS = (time.Since(start) - ran).Milliseconds()
	res.RunMS = ran.Milliseconds()
	if res.Status != statusOK {
		return res, nil
	}
	uploadStart := time.Now()
	uploading, end := startPhase(ctx, "upload")
	res.CID, err = upload(uploading, ipfs, code, res.Output, lim)
	res.UploadMS = time.Since(uploadStart).Milliseconds()
	if err != nil {
		end(err.Error())
		if ctx.Err() != nil {
			return executeResponse{}, ctx.Err()
		}
		res.UploadError = "the program ran, but its code and output could not be uploaded to IPFS"
		return res, nil
	}
	end("", "cid", res.CID)
	return res, nil
}

func handleExecute(lim limits, ipfs string) http.HandlerFunc {
	admitted := make(chan struct{}, lim.Workers+lim.Queue)
	running := make(chan struct{}, lim.Workers)
	return func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		ctx := r.Context()
		span := trace.SpanFromContext(ctx)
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
		identify(ctx, req.Code)
		select {
		case admitted <- struct{}{}:
			defer func() { <-admitted }()
		default:
			slog.WarnContext(ctx, "rejected: the queue is full")
			w.Header().Set("Retry-After", "5")
			writeError(w, http.StatusServiceUnavailable, "the server is busy, try again in a moment")
			return
		}
		_, waiting := tracer.Start(ctx, "queue")
		select {
		case running <- struct{}{}:
			waiting.End()
			defer func() { <-running }()
		case <-ctx.Done():
			waiting.End()
			span.SetStatus(codes.Error, clientLeft)
			return
		}
		res, err := execute(ctx, req.Code, lim, ipfs)
		if err != nil {
			if ctx.Err() != nil {
				span.SetStatus(codes.Error, clientLeft)
				return
			}
			slog.ErrorContext(ctx, "execute", "err", err)
			recordExecution(ctx, executeResponse{Status: statusInternal, Error: err.Error()}, time.Since(start))
			writeError(w, http.StatusInternalServerError, "internal error")
			return
		}
		recordExecution(ctx, res, time.Since(start))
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

func newServer(lim limits, ipfs string) http.Handler {
	const route = "POST /api/execute"
	mux := http.NewServeMux()
	mux.Handle(route, otelhttp.NewHandler(handleExecute(lim, ipfs), route))
	return mux
}

func serve(addr, ipfs string) error {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	stopTelemetry, err := startTelemetry(ctx)
	if err != nil {
		return err
	}
	defer stopTelemetry()

	slog.Info("compiling the standard library for WASI")
	if err := warm(ctx); err != nil {
		return fmt.Errorf("the Go toolchain is not usable: %w", err)
	}

	server := &http.Server{Addr: addr, Handler: newServer(defaultLimits, ipfs)}
	failed := make(chan error, 1)
	go func() { failed <- server.ListenAndServe() }()
	slog.Info("listening", "addr", addr)
	select {
	case err := <-failed:
		return err
	case <-ctx.Done():
	}
	slog.Info("stopping")
	grace, cancelGrace := context.WithTimeout(context.Background(), stopTime)
	defer cancelGrace()
	return server.Shutdown(grace)
}

func main() {
	addr := flag.String("addr", ":8080", "address to listen on")
	ipfs := flag.String("ipfs", "http://ipfs:5001", "address of the Kubo RPC API")
	flag.Parse()
	if err := serve(*addr, *ipfs); err != nil {
		slog.Error("server stopped", "err", err)
		os.Exit(1)
	}
}
