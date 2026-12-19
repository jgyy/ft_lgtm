import { basicSetup } from "codemirror";
import { EditorView, keymap } from "@codemirror/view";
import { EditorState, Prec } from "@codemirror/state";
import { indentUnit } from "@codemirror/language";
import { indentWithTab } from "@codemirror/commands";
import { lintGutter, setDiagnostics, type Diagnostic } from "@codemirror/lint";
import { go } from "@codemirror/lang-go";
import { oneDark } from "@codemirror/theme-one-dark";

import tour from "../examples/tour.go";
import compileErrors from "../examples/compile-errors.go";
import panic from "../examples/panic.go";
import infiniteLoop from "../examples/infinite-loop.go";
import tooMuchOutput from "../examples/too-much-output.go";
import memoryHog from "../examples/memory-hog.go";
import sandboxEscape from "../examples/sandbox-escape.go";

type Status = "ok" | "compile_error" | "runtime_error" | "timeout" | "output_limit" | "internal_error";
type Tone = "ok" | "bad" | "warn";

interface ExecuteResult {
  status: Status;
  output: string;
  cid?: string;
  error?: string;
  upload_error?: string;
  compile_ms: number;
  run_ms: number;
  upload_ms: number;
}

interface Refusal {
  error?: string;
}

const examples: [name: string, code: string][] = [
  ["Tour of Go", tour],
  ["Compile errors", compileErrors],
  ["Runtime panic", panic],
  ["Infinite loop: time limit", infiniteLoop],
  ["Too much output: output limit", tooMuchOutput],
  ["Memory hog: memory limit", memoryHog],
  ["Sandbox escape attempt", sandboxEscape],
];

const outcomes: Record<Status, [label: string, tone: Tone]> = {
  ok: ["Success", "ok"],
  compile_error: ["Compilation failed", "bad"],
  runtime_error: ["Runtime error", "bad"],
  timeout: ["Time limit exceeded", "warn"],
  output_limit: ["Output limit exceeded", "warn"],
  internal_error: ["Server error", "bad"],
};

function element<T extends HTMLElement = HTMLElement>(id: string): T {
  const found = document.getElementById(id);
  if (!found) throw new Error(`the page has no #${id}`);
  return found as T;
}

const runButton = element<HTMLButtonElement>("run");
const exampleList = element<HTMLSelectElement>("example");
const statusBadge = element("status");
const progress = element("progress");
const elapsed = element("elapsed");
const timings = element("timings");
const output = element("output");
const errorNotice = element("error");
const share = element("share");
const ipfsLink = element<HTMLAnchorElement>("ipfs-link");
const ipfsPublic = element<HTMLAnchorElement>("ipfs-public");
const uploadNotice = element("upload-error");

const sibling = (name: string): string => `${location.protocol}//${name}.${location.host}`;

const editorTheme = EditorView.theme(
  {
    "&": { height: "100%", fontSize: "14px", backgroundColor: "var(--panel)" },
    ".cm-scroller": { fontFamily: "var(--mono)", lineHeight: "1.6" },
    ".cm-gutters": { backgroundColor: "var(--panel)", border: "none" },
    ".cm-content": { padding: "12px 0" },
  },
  { dark: true },
);

const editor = new EditorView({
  parent: element("editor"),
  state: EditorState.create({
    doc: examples[0][1],
    extensions: [
      Prec.highest(
        keymap.of([
          {
            key: "Mod-Enter",
            run: () => {
              void run();
              return true;
            },
          },
        ]),
      ),
      editorTheme,
      basicSetup,
      keymap.of([indentWithTab]),
      indentUnit.of("\t"),
      EditorState.tabSize.of(4),
      lintGutter(),
      go(),
      oneDark,
    ],
  }),
});

for (const [name] of examples) exampleList.add(new Option(name));
exampleList.addEventListener("change", () => {
  editor.dispatch({
    changes: { from: 0, to: editor.state.doc.length, insert: examples[exampleList.selectedIndex][1] },
    selection: { anchor: 0 },
    scrollIntoView: true,
  });
  editor.dispatch(setDiagnostics(editor.state, []));
  editor.focus();
});

runButton.addEventListener("click", () => void run());
element("shortcut").textContent = /Mac|iPhone|iPad/.test(navigator.userAgent) ? "⌘ ↵" : "Ctrl ↵";
element<HTMLAnchorElement>("grafana").href = `${sibling("grafana")}/dashboards`;

let busy = false;
let ticker: number | undefined;

async function run(): Promise<void> {
  if (busy) return;
  busy = true;
  const code = editor.state.doc.toString();
  const started = performance.now();
  editor.dispatch(setDiagnostics(editor.state, []));
  setRunning(true);
  let response: Response | null;
  let body: unknown = {};
  try {
    response = await fetch("/api/execute", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ code }),
    });
    body = await response.json().catch(() => ({}));
  } catch {
    response = null;
  }
  setRunning(false);
  busy = false;
  const refusal = body as Refusal;
  if (!response) {
    showProblem("Unreachable", "The server could not be reached. Is the cluster running?");
  } else if (response.status === 503) {
    showProblem("Server busy", sentence(refusal.error ?? "the server is busy, try again in a moment"), "warn");
  } else if (!response.ok) {
    showProblem(`Error ${response.status}`, sentence(refusal.error ?? response.statusText));
  } else {
    showResult(body as ExecuteResult, performance.now() - started, code);
  }
}

function setRunning(running: boolean): void {
  runButton.disabled = running;
  runButton.setAttribute("aria-busy", String(running));
  runButton.classList.toggle("running", running);
  progress.hidden = !running;
  output.classList.toggle("running", running);
  clearInterval(ticker);
  if (!running) return;
  for (const hidden of [statusBadge, timings, errorNotice, share, uploadNotice]) hidden.hidden = true;
  const started = performance.now();
  const tick = () => {
    elapsed.textContent = `${((performance.now() - started) / 1000).toFixed(1)} s`;
  };
  tick();
  ticker = setInterval(tick, 100);
}

function showResult(result: ExecuteResult, took: number, code: string): void {
  const [label, tone] = outcomes[result.status] ?? [result.status, "bad"];
  showStatus(label, tone);
  showTimings(result, took);
  if (result.status === "compile_error") {
    showOutput(result.output, `${tone} diagnostics`);
    if (editor.state.doc.toString() === code) markDiagnostics(result.output);
  } else if (result.output) {
    showOutput(result.output, tone);
  } else {
    showOutput(result.status === "ok" ? "The program printed nothing." : "The program printed nothing before it stopped.", "placeholder");
  }
  const failure = result.status === "runtime_error" ? `The program failed: ${result.error}` : (result.error ?? "");
  showNotice(errorNotice, result.status === "ok" || result.status === "compile_error" ? "" : sentence(failure));
  showShare(result.cid);
  showNotice(uploadNotice, result.upload_error ? sentence(result.upload_error) : "");
}

function showProblem(label: string, message: string, tone: Tone = "bad"): void {
  showStatus(label, tone);
  showOutput("Nothing ran.", "placeholder");
  showNotice(errorNotice, message);
}

function showStatus(label: string, tone: Tone): void {
  statusBadge.textContent = label;
  statusBadge.className = `status ${tone}`;
  statusBadge.hidden = false;
}

function showOutput(text: string, tone: string): void {
  output.textContent = text;
  output.className = `output ${tone}`;
}

function showNotice(notice: HTMLElement, text: string): void {
  notice.textContent = text;
  notice.hidden = !text;
}

function showTimings(result: ExecuteResult, took: number): void {
  const phases: [name: string, ms: number][] = [["compile", result.compile_ms]];
  if (result.status !== "compile_error") phases.push(["run", result.run_ms]);
  if (result.cid || result.upload_error) phases.push(["IPFS upload", result.upload_ms]);
  phases.push(["total", took]);
  timings.replaceChildren(
    ...phases.map(([name, ms]) => {
      const chip = document.createElement("span");
      const value = document.createElement("b");
      value.textContent = ms < 1000 ? `${Math.round(ms)} ms` : `${(ms / 1000).toFixed(2)} s`;
      chip.append(`${name} `, value);
      return chip;
    }),
  );
  timings.hidden = false;
}

function showShare(cid: string | undefined): void {
  share.hidden = !cid;
  if (!cid) return;
  const path = `/ipfs/${encodeURIComponent(cid)}/`;
  ipfsLink.href = `${sibling("ipfs")}${path}`;
  ipfsLink.textContent = `ipfs.${location.host}${path}`;
  ipfsPublic.href = `https://ipfs.io${path}`;
}

function markDiagnostics(text: string): void {
  const doc = editor.state.doc;
  const diagnostics: Diagnostic[] = [];
  for (const [, row, column, message] of text.matchAll(/^(?:\.\/)?main\.go:(\d+):(\d+): (.+)$/gm)) {
    if (Number(row) > doc.lines) continue;
    const line = doc.line(Number(row));
    const from = Math.min(line.from + Number(column) - 1, line.to);
    const word = editor.state.wordAt(from);
    const token = /^\S*/.exec(doc.sliceString(from, line.to))?.[0] ?? "";
    diagnostics.push({ from, to: word ? word.to : from + token.length, severity: "error", message });
  }
  editor.dispatch(setDiagnostics(editor.state, diagnostics));
}

function sentence(text: string): string {
  const trimmed = text.trim();
  const capital = trimmed.charAt(0).toUpperCase() + trimmed.slice(1);
  return /[.!?]$/.test(capital) ? capital : `${capital}.`;
}
