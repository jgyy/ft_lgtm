package main

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"strings"
	"time"

	"go.opentelemetry.io/contrib/bridges/otelslog"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/exporters/otlp/otlplog/otlploghttp"
	"go.opentelemetry.io/otel/exporters/otlp/otlpmetric/otlpmetrichttp"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp"
	"go.opentelemetry.io/otel/metric"
	sdklog "go.opentelemetry.io/otel/sdk/log"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"
)

const (
	scope      = "lgtm/backend"
	snippetLen = 1 << 10
	flushTime  = 5 * time.Second
)

var (
	tracer     = otel.Tracer(scope)
	meter      = otel.Meter(scope)
	executions = must(meter.Int64Counter("lgtm.executions",
		metric.WithDescription("Programs received, by how they ended")))
	duration = must(meter.Float64Histogram("lgtm.execution.duration",
		metric.WithUnit("s"),
		metric.WithDescription("Time to answer /api/execute, from the queue to the IPFS upload"),
		metric.WithExplicitBucketBoundaries(0.1, 0.25, 0.5, 0.75, 1, 1.5, 2, 3, 4, 5, 6, 8, 10, 15, 20, 30, 45)))
)

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

func startTelemetry(ctx context.Context) (stop func(), err error) {
	console := slog.NewTextHandler(os.Stderr, nil)
	otel.SetErrorHandler(otel.ErrorHandlerFunc(func(err error) {
		slog.New(console).Error("telemetry", "err", err)
	}))

	spanExporter, err := otlptracehttp.New(ctx)
	if err != nil {
		return nil, err
	}
	metricExporter, err := otlpmetrichttp.New(ctx)
	if err != nil {
		return nil, err
	}
	logExporter, err := otlploghttp.New(ctx)
	if err != nil {
		return nil, err
	}
	traces := sdktrace.NewTracerProvider(sdktrace.WithBatcher(spanExporter))
	metrics := sdkmetric.NewMeterProvider(sdkmetric.WithReader(sdkmetric.NewPeriodicReader(metricExporter)))
	logs := sdklog.NewLoggerProvider(sdklog.WithProcessor(sdklog.NewBatchProcessor(logExporter)))

	otel.SetTracerProvider(traces)
	otel.SetMeterProvider(metrics)
	slog.SetDefault(slog.New(slog.NewMultiHandler(console,
		otelslog.NewHandler(scope, otelslog.WithLoggerProvider(logs)))))
	for _, status := range statuses {
		executions.Add(ctx, 0, metric.WithAttributes(attribute.String("status", status)))
	}

	return func() {
		ctx, cancel := context.WithTimeout(context.Background(), flushTime)
		defer cancel()
		if err := errors.Join(traces.Shutdown(ctx), metrics.Shutdown(ctx), logs.Shutdown(ctx)); err != nil {
			slog.Error("telemetry", "err", err)
		}
	}, nil
}

func startPhase(ctx context.Context, name string) (context.Context, func(failure string, details ...any)) {
	ctx, span := tracer.Start(ctx, name)
	return ctx, func(failure string, details ...any) {
		if failure != "" {
			span.SetStatus(codes.Error, failure)
			slog.WarnContext(ctx, name+" failed: "+failure, details...)
		} else {
			slog.InfoContext(ctx, name+" done", details...)
		}
		span.End()
	}
}

func identify(ctx context.Context, code string) {
	trace.SpanFromContext(ctx).SetAttributes(
		attribute.String("lgtm.code.sha256", fmt.Sprintf("%x", sha256.Sum256([]byte(code)))),
		attribute.String("lgtm.code.snippet", validText(code[:min(len(code), snippetLen)])))
}

func recordExecution(ctx context.Context, res executeResponse, took time.Duration) {
	executions.Add(ctx, 1, metric.WithAttributes(attribute.String("status", res.Status)))
	duration.Record(ctx, took.Seconds())
	span := trace.SpanFromContext(ctx)
	span.SetAttributes(attribute.String("lgtm.status", res.Status))
	if res.CID != "" {
		span.SetAttributes(attribute.String("lgtm.cid", res.CID))
	}
	if res.Status != statusOK {
		span.SetStatus(codes.Error, res.Error)
	}
}

func validText(s string) string { return strings.ToValidUTF8(s, "") }
