package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

var testLimits = limits{
	Source:  defaultLimits.Source,
	Compile: defaultLimits.Compile,
	Time:    time.Second,
	Upload:  defaultLimits.Upload,
	Memory:  defaultLimits.Memory,
	Output:  defaultLimits.Output,
	Workers: defaultLimits.Workers,
	Queue:   defaultLimits.Queue,
}

type fakeNode struct {
	*httptest.Server
	mu          sync.Mutex
	directories map[string]map[string]string
}

var testNode = newFakeNode()

func newFakeNode() *fakeNode {
	node := &fakeNode{directories: map[string]map[string]string{}}
	node.Server = httptest.NewServer(http.HandlerFunc(node.add))
	return node
}

func (n *fakeNode) add(w http.ResponseWriter, r *http.Request) {
	form, err := r.MultipartReader()
	if err != nil || r.Method != http.MethodPost || r.URL.Path != "/api/v0/add" ||
		r.URL.Query().Get("wrap-with-directory") != "true" {
		http.Error(w, fmt.Sprintf("unexpected request %s %s: %v", r.Method, r.URL, err), http.StatusBadRequest)
		return
	}
	files := map[string]string{}
	sum := sha256.New()
	for {
		part, err := form.NextPart()
		if err != nil {
			break
		}
		content, _ := io.ReadAll(part)
		files[part.FileName()] = string(content)
		fmt.Fprintf(sum, "%q %q ", part.FileName(), content)
	}
	cid := fmt.Sprintf("fake-%x", sum.Sum(nil)[:8])
	n.mu.Lock()
	n.directories[cid] = files
	n.mu.Unlock()
	reply := json.NewEncoder(w)
	for name := range files {
		reply.Encode(map[string]string{"Name": name, "Hash": "fake-file"})
	}
	reply.Encode(map[string]string{"Name": "", "Hash": cid})
}

func (n *fakeNode) directory(cid string) map[string]string {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.directories[cid]
}

func TestMain(m *testing.M) {
	recordTelemetry()
	if err := warm(context.Background()); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Exit(m.Run())
}

func program(imports, body string) string {
	return "package main\n\nimport (\n" + imports + "\n)\n\nfunc main() {\n" + body + "\n}\n"
}

func TestExecute(t *testing.T) {
	tests := []struct {
		name     string
		code     string
		status   string
		errMsg   string
		contains []string
		absent   []string
	}{
		{
			name:     "hello",
			code:     program(`"fmt"`, `fmt.Println("Hello, world!")`),
			status:   statusOK,
			contains: []string{"Hello, world!\n"},
		},
		{
			name: "stdout and stderr keep their order",
			code: program(`"fmt"; "os"`, `
				fmt.Println("one")
				fmt.Fprintln(os.Stderr, "two")
				fmt.Println("three")`),
			status:   statusOK,
			contains: []string{"one\ntwo\nthree\n"},
		},
		{
			name: "sleep takes real time",
			code: program(`"fmt"; "time"`, `
				start := time.Now()
				time.Sleep(50 * time.Millisecond)
				fmt.Println(time.Since(start) >= 50*time.Millisecond, time.Now().Year() >= 2026)`),
			status:   statusOK,
			contains: []string{"true true"},
		},
		{
			name: "no arguments, environment or stdin",
			code: program(`"fmt"; "io"; "os"`, `
				in, err := io.ReadAll(os.Stdin)
				fmt.Println(os.Args, len(os.Environ()), len(in), err)`),
			status:   statusOK,
			contains: []string{"[main] 0 0 <nil>"},
		},
		{
			name:     "compile error",
			code:     "package main\n\nfunc main() {\n\tmissing()\n}\n",
			status:   statusCompileError,
			errMsg:   "compilation failed",
			contains: []string{"./main.go:4:2: undefined: missing"},
			absent:   []string{"command-line-arguments", os.TempDir()},
		},
		{
			name:     "empty program",
			code:     "",
			status:   statusCompileError,
			contains: []string{"expected 'package'"},
		},
		{
			name:     "not package main",
			code:     "package lib\n\nfunc F() {}\n",
			status:   statusCompileError,
			contains: []string{"package main"},
		},
		{
			name:   "cgo is off",
			code:   "package main\n\n// #cgo LDFLAGS: -fplugin=/tmp/evil.so\nimport \"C\"\n\nfunc main() {}\n",
			status: statusCompileError,
		},
		{
			name:     "embed cannot read an absolute path",
			code:     "package main\n\nimport _ \"embed\"\n\n//go:embed /etc/passwd\nvar file string\n\nfunc main() { print(file) }\n",
			status:   statusCompileError,
			contains: []string{"invalid pattern syntax"},
		},
		{
			name:     "embed cannot read a parent directory",
			code:     "package main\n\nimport _ \"embed\"\n\n//go:embed ../../../../../etc/passwd\nvar file string\n\nfunc main() { print(file) }\n",
			status:   statusCompileError,
			contains: []string{"invalid pattern syntax"},
		},
		{
			name:   "no modules from the network",
			code:   program(`"fmt"; "github.com/google/uuid"`, `fmt.Println(uuid.New())`),
			status: statusCompileError,
		},
		{
			name:     "panic",
			code:     program(`"errors"`, `panic(errors.New("boom"))`),
			status:   statusRuntimeError,
			errMsg:   "exit status 2",
			contains: []string{"panic: boom"},
			absent:   []string{os.TempDir()},
		},
		{
			name:     "exit status",
			code:     program(`"fmt"; "os"`, `fmt.Println("bye"); os.Exit(3)`),
			status:   statusRuntimeError,
			errMsg:   "exit status 3",
			contains: []string{"bye\n"},
		},
		{
			name:     "time limit stops a busy loop",
			code:     program(`"fmt"`, `fmt.Println("start"); for {}`),
			status:   statusTimeout,
			errMsg:   "more than 1s",
			contains: []string{"start\n"},
		},
		{
			name:   "time limit stops a sleep",
			code:   program(`"time"`, `time.Sleep(time.Hour)`),
			status: statusTimeout,
		},
		{
			name: "memory limit stops allocations",
			code: program(`"fmt"`, `
				var keep [][]byte
				for {
					keep = append(keep, make([]byte, 1<<20))
					fmt.Println(len(keep), "MiB")
				}`),
			status:   statusRuntimeError,
			errMsg:   "exit status 2",
			contains: []string{"1 MiB\n", "out of memory"},
			absent:   []string{"10 MiB\n"},
		},
		{
			name: "memory limit stops a large global",
			code: "package main\n\nimport \"fmt\"\n\nvar big [64 << 20]byte\n\n" +
				"func main() {\n\tbig[len(big)-1] = 1\n\tfmt.Println(big[0])\n}\n",
			status: statusRuntimeError,
			errMsg: "over limit",
		},
		{
			name:   "output limit",
			code:   program(`"fmt"`, `for { fmt.Println("spam") }`),
			status: statusOutputLimit,
			errMsg: "more than 10240 bytes",
		},
		{
			name: "no filesystem",
			code: program(`"fmt"; "os"`, `
				_, err := os.ReadFile("/etc/passwd")
				fmt.Println("read:", err)
				_, err = os.ReadDir("/")
				fmt.Println("list:", err)
				err = os.WriteFile("/tmp/lgtm-escape", []byte("x"), 0o644)
				fmt.Println("write:", err)`),
			status:   statusOK,
			contains: []string{"read: ", "list: ", "write: "},
			absent:   []string{"<nil>"},
		},
		{
			name: "no network",
			code: program(`"fmt"; "net"`, `
				_, err := net.Dial("tcp", "1.1.1.1:80")
				fmt.Println("dial:", err)
				_, err = net.LookupHost("example.com")
				fmt.Println("lookup:", err)`),
			status:   statusOK,
			contains: []string{"dial: ", "lookup: "},
			absent:   []string{"<nil>"},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()
			res, err := execute(context.Background(), tt.code, testLimits, testNode.URL)
			if err != nil {
				t.Fatal(err)
			}
			t.Logf("compile %d ms, run %d ms, upload %d ms, error %q, output %.300q",
				res.CompileMS, res.RunMS, res.UploadMS, res.Error, res.Output)
			if res.Status != tt.status {
				t.Errorf("status = %q, want %q", res.Status, tt.status)
			}
			if !strings.Contains(res.Error, tt.errMsg) {
				t.Errorf("error = %q, want it to contain %q", res.Error, tt.errMsg)
			}
			for _, want := range tt.contains {
				if !strings.Contains(res.Output, want) {
					t.Errorf("output does not contain %q", want)
				}
			}
			for _, bad := range tt.absent {
				if strings.Contains(res.Output, bad) {
					t.Errorf("output contains %q", bad)
				}
			}
			files := testNode.directory(res.CID)
			if tt.status != statusOK {
				if res.CID != "" {
					t.Errorf("uploaded a run that ended with %q as %q", res.Status, res.CID)
				}
			} else if len(files) != 2 || files["main.go"] != tt.code || files["output.txt"] != res.Output || res.UploadError != "" {
				t.Errorf("CID %q holds %q, upload error %q, want main.go and output.txt", res.CID, files, res.UploadError)
			}
			switch tt.status {
			case statusTimeout:
				if ran := time.Duration(res.RunMS) * time.Millisecond; ran < testLimits.Time || ran > 2*testLimits.Time {
					t.Errorf("ran for %v, want about %v", ran, testLimits.Time)
				}
			case statusOutputLimit:
				if len(res.Output) != testLimits.Output {
					t.Errorf("kept %d bytes of output, want %d", len(res.Output), testLimits.Output)
				}
			}
		})
	}
}

func TestCompileTimeLimit(t *testing.T) {
	lim := testLimits
	lim.Compile = time.Millisecond
	res, err := execute(context.Background(), program(`"fmt"`, `fmt.Println("hi")`), lim, testNode.URL)
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != statusCompileError || !strings.Contains(res.Output, "took longer than 1ms") {
		t.Errorf("got status %q and output %q", res.Status, res.Output)
	}
}

func TestClientGone(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	lim := testLimits
	lim.Time = time.Minute
	start := time.Now()
	_, err := execute(ctx, program(`"time"`, `time.Sleep(time.Hour)`), lim, testNode.URL)
	if err == nil || time.Since(start) > lim.Time/2 {
		t.Errorf("got error %v after %v, want the context's error long before the time limit", err, time.Since(start))
	}
}

func TestUploadFails(t *testing.T) {
	answers := func(handler http.HandlerFunc) string {
		node := httptest.NewServer(handler)
		t.Cleanup(node.Close)
		return node.URL
	}
	down := httptest.NewServer(nil)
	down.Close()
	tests := []struct {
		name string
		ipfs string
		want string
	}{
		{"the node is down", down.URL, "connect"},
		{"the node reports an error", answers(func(w http.ResponseWriter, r *http.Request) {
			http.Error(w, `{"Message":"no space left","Type":"error"}`, http.StatusInternalServerError)
		}), "no space left"},
		{"the reply names no directory", answers(func(w http.ResponseWriter, r *http.Request) {
			io.WriteString(w, `{"Name":"main.go","Hash":"fake-file"}`+"\n")
		}), "no directory"},
		{"the node does not answer", answers(func(w http.ResponseWriter, r *http.Request) {
			io.Copy(io.Discard, r.Body)
			<-r.Context().Done()
		}), "deadline exceeded"},
	}
	lim := testLimits
	lim.Upload = 200 * time.Millisecond
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			cid, err := upload(context.Background(), tt.ipfs, "package main", "", lim)
			if cid != "" || err == nil || !strings.Contains(err.Error(), tt.want) {
				t.Errorf("got CID %q and error %v, want an error containing %q", cid, err, tt.want)
			}
		})
	}
}

func TestExecuteKeepsOutputWhenUploadFails(t *testing.T) {
	down := httptest.NewServer(nil)
	down.Close()
	res, err := execute(context.Background(), program(`"fmt"`, `fmt.Println("hi")`), testLimits, down.URL)
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != statusOK || res.Output != "hi\n" || res.CID != "" || res.UploadError == "" {
		t.Errorf("got %+v, want the output with an upload error and no CID", res)
	}
}

func TestHandler(t *testing.T) {
	tests := []struct {
		name   string
		body   string
		status int
		want   string
	}{
		{"runs a program", `{"code": "package main\nfunc main() { println(\"hi\") }"}`, http.StatusOK, `"status":"ok","output":"hi\n","cid":"fake-`},
		{"rejects a body that is not JSON", `package main`, http.StatusBadRequest, `"error":`},
		{"rejects a large body", `{"code": "` + strings.Repeat("a", int(testLimits.Source)) + `"}`, http.StatusRequestEntityTooLarge, `"error":`},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			rec := httptest.NewRecorder()
			req := httptest.NewRequest(http.MethodPost, "/api/execute", strings.NewReader(tt.body))
			handleExecute(testLimits, testNode.URL)(rec, req)
			if rec.Code != tt.status {
				t.Errorf("status = %d, want %d", rec.Code, tt.status)
			}
			if !json.Valid(rec.Body.Bytes()) || !strings.Contains(rec.Body.String(), tt.want) {
				t.Errorf("body = %s, want JSON containing %s", rec.Body, tt.want)
			}
		})
	}
}

func TestHandlerBusy(t *testing.T) {
	lim := testLimits
	lim.Workers, lim.Queue = 1, 1
	handler := handleExecute(lim, testNode.URL)
	body := `{"code": "package main\nfunc main() { println(\"hi\") }"}`
	codes := make(chan int, 3)
	for range 3 {
		go func() {
			rec := httptest.NewRecorder()
			handler(rec, httptest.NewRequest(http.MethodPost, "/api/execute", strings.NewReader(body)))
			codes <- rec.Code
		}()
	}
	got := map[int]int{}
	for range 3 {
		got[<-codes]++
	}
	if got[http.StatusOK] != 2 || got[http.StatusServiceUnavailable] != 1 {
		t.Errorf("got status codes %v, want two 200s and one 503", got)
	}
}
