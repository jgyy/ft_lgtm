package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/sdk/trace/tracetest"
)

var (
	testSpans   = tracetest.NewSpanRecorder()
	testMetrics = sdkmetric.NewManualReader()
)

func recordTelemetry() {
	otel.SetTracerProvider(sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(testSpans)))
	otel.SetMeterProvider(sdkmetric.NewMeterProvider(sdkmetric.WithReader(testMetrics)))
}

func attributes(span sdktrace.ReadOnlySpan) map[string]string {
	values := map[string]string{}
	for _, attr := range span.Attributes() {
		values[string(attr.Key)] = attr.Value.String()
	}
	return values
}

func collect(t *testing.T) (counts map[string]int64, exemplars []string) {
	t.Helper()
	var all metricdata.ResourceMetrics
	if err := testMetrics.Collect(context.Background(), &all); err != nil {
		t.Fatal(err)
	}
	counts = map[string]int64{}
	for _, group := range all.ScopeMetrics {
		for _, m := range group.Metrics {
			switch m.Name {
			case "lgtm.executions":
				for _, point := range m.Data.(metricdata.Sum[int64]).DataPoints {
					status, _ := point.Attributes.Value(attribute.Key("status"))
					counts[status.AsString()] = point.Value
				}
			case "lgtm.execution.duration":
				for _, point := range m.Data.(metricdata.Histogram[float64]).DataPoints {
					for _, exemplar := range point.Exemplars {
						exemplars = append(exemplars, hex.EncodeToString(exemplar.TraceID))
					}
				}
			}
		}
	}
	return counts, exemplars
}

func TestTelemetry(t *testing.T) {
	down := httptest.NewServer(nil)
	down.Close()
	tests := []struct {
		name   string
		code   string
		ipfs   string
		status string
		phases []string
		failed []string
	}{
		{
			name:   "success",
			code:   program(`"fmt"`, `fmt.Println("hi")`),
			ipfs:   testNode.URL,
			status: statusOK,
			phases: []string{"queue", "compile", "load", "run", "upload"},
		},
		{
			name:   "compile error",
			code:   program(`"fmt"`, `missing()`),
			ipfs:   testNode.URL,
			status: statusCompileError,
			phases: []string{"queue", "compile"},
			failed: []string{"compile", "POST /api/execute"},
		},
		{
			name:   "time limit",
			code:   program(`"fmt"`, `fmt.Println("start"); for {}`),
			ipfs:   testNode.URL,
			status: statusTimeout,
			phases: []string{"queue", "compile", "load", "run"},
			failed: []string{"run", "POST /api/execute"},
		},
		{
			name:   "upload failure",
			code:   program(`"fmt"`, `fmt.Println("hi")`),
			ipfs:   down.URL,
			status: statusOK,
			phases: []string{"queue", "compile", "load", "run", "upload"},
			failed: []string{"upload"},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			testSpans.Reset()
			before, _ := collect(t)
			body, _ := json.Marshal(executeRequest{Code: tt.code})
			rec := httptest.NewRecorder()
			newServer(testLimits, tt.ipfs).ServeHTTP(rec,
				httptest.NewRequest(http.MethodPost, "/api/execute", strings.NewReader(string(body))))

			spans := testSpans.Ended()
			root := spans[len(spans)-1]
			if root.Name() != "POST /api/execute" || root.Parent().IsValid() {
				t.Fatalf("the last span to end is %q, want the root span", root.Name())
			}
			var phases, failed []string
			for _, span := range spans {
				if span.Status().Code == codes.Error {
					failed = append(failed, span.Name())
				}
				if span != root {
					phases = append(phases, span.Name())
					if span.Parent().SpanID() != root.SpanContext().SpanID() {
						t.Errorf("%q is not a child of the root span", span.Name())
					}
				}
			}
			if !slices.Equal(phases, tt.phases) {
				t.Errorf("phases = %q, want %q", phases, tt.phases)
			}
			if !slices.Equal(failed, tt.failed) {
				t.Errorf("spans with an error = %q, want %q", failed, tt.failed)
			}

			var res executeResponse
			if err := json.Unmarshal(rec.Body.Bytes(), &res); err != nil {
				t.Fatal(err)
			}
			attrs := attributes(root)
			if attrs["lgtm.status"] != tt.status || attrs["lgtm.cid"] != res.CID ||
				attrs["lgtm.code.snippet"] != tt.code || len(attrs["lgtm.code.sha256"]) != 64 {
				t.Errorf("the root span has attributes %q, want status %q, CID %q and the code", attrs, tt.status, res.CID)
			}

			after, exemplars := collect(t)
			for _, status := range statuses {
				want := before[status]
				if status == tt.status {
					want++
				}
				if after[status] != want {
					t.Errorf("counted %d %q runs, want %d", after[status], status, want)
				}
			}
			if id := root.SpanContext().TraceID().String(); !slices.Contains(exemplars, id) {
				t.Errorf("no duration exemplar leads to trace %s, got %q", id, exemplars)
			}
		})
	}
}

func TestSnippetIsValidText(t *testing.T) {
	testSpans.Reset()
	ctx, span := tracer.Start(context.Background(), "test")
	identify(ctx, "a"+strings.Repeat("é", snippetLen))
	span.End()
	want := "a" + strings.Repeat("é", snippetLen/2-1)
	if got := attributes(testSpans.Ended()[0])["lgtm.code.snippet"]; got != want {
		t.Errorf("the snippet has %d bytes, want %d bytes of whole characters", len(got), len(want))
	}
}
