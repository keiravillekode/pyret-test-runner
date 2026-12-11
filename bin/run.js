#!/usr/bin/env node
// Runs the tests of a Pyret solution and writes results.json.
//
// Usage: run.js exercise-slug path/to/solution/folder/ path/to/output/directory/
//
// The results follow version 3 of the specification at
// https://exercism.org/docs/building/tooling/test-runners/interface

"use strict";

const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

// Each check block prints MARKER, its line number and MARKER_END before it runs,
// so that we can tell which block printed what.
const MARKER = "<<exercism-check-block-at-line-";
const MARKER_END = ">>";
const CHECK_HEADER = /^check([ \t].*)?:[ \t]*$/;
const LEGACY_HARNESS = "data TestRun: test(run, active) end";
const TASK = /^\s*## task ([0-9]+)\s*$/;
// The end of a check block's location: its first and last line numbers.
const LOCATION = /:([0-9]+):[0-9]+-([0-9]+):[0-9]+$/;

const MAX_OUTPUT_CHARS = 500; // set by the interface
const OUTPUT_TRUNCATED = "\nOutput was truncated. Please limit to 500 chars";
const MAX_MESSAGE_BYTES = Number(process.env.MAX_MESSAGE_BYTES ?? 65535);
const MESSAGE_TRUNCATED = "\n[output truncated]";

// Makes the test file run all its tests and mark its check blocks. Returns its lines.
function prepareTestFile(file) {
  const text = fs.readFileSync(file, "utf8");
  let lines = text.split("\n");
  if (text.includes(LEGACY_HARNESS)) {
    // The legacy test harness skips all tests except the first one; run them all.
    lines = lines.map((line) => line.replace(/test\(([^)]*), false/, "test($1, true"));
  }
  // The marker goes on the header line, so the line numbers that Pyret reports do not change.
  lines = lines.map((line, index) =>
    CHECK_HEADER.test(line) ? `${line.trimEnd()} print("${MARKER}${index + 1}${MARKER_END}")` : line,
  );
  fs.writeFileSync(file, lines.join("\n"));
  return lines;
}

// Returns Pyret's exit code, stdout and stderr.
function runPyret(testFile, solutionDir, workDir) {
  const stdoutFile = path.join(workDir, "stdout");
  const stderrFile = path.join(workDir, "stderr");
  // Pyret seems to hang more often if stderr is redirected to stdout.
  const { status } = spawnSync("pyret", ["-q", "--checks", "main", "--checks-format", "json", testFile], {
    cwd: solutionDir,
    stdio: ["inherit", fs.openSync(stdoutFile, "w"), fs.openSync(stderrFile, "w")],
  });
  return [status, fs.readFileSync(stdoutFile, "utf8"), fs.readFileSync(stderrFile, "utf8")];
}

// Removes the folder from paths, and Pyret's trailing spaces and extra blank lines.
function clean(text, baseUrl) {
  return text
    .replaceAll(baseUrl, "")
    .replace(/[ \t]+\n/g, "\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

function truncateMessage(text) {
  const bytes = Buffer.from(text);
  if (bytes.length <= MAX_MESSAGE_BYTES) return text;
  let limit = MAX_MESSAGE_BYTES - Buffer.byteLength(MESSAGE_TRUNCATED);
  // Do not cut a character in two.
  while (limit > 0 && (bytes[limit] & 0xc0) === 0x80) limit--;
  return bytes.subarray(0, limit).toString() + MESSAGE_TRUNCATED;
}

function truncateOutput(text) {
  const chars = Array.from(text);
  if (chars.length <= MAX_OUTPUT_CHARS) return text;
  return chars.slice(0, MAX_OUTPUT_CHARS - OUTPUT_TRUNCATED.length).join("") + OUTPUT_TRUNCATED;
}

// Turns Pyret's result for one check block into a test of results.json.
function toTest(block, lines, outputs, baseUrl) {
  const [first, last] = block.loc.match(LOCATION).slice(1).map(Number);
  // The lines between the block's header and its `end`.
  const body = lines.slice(first, last - 1);
  const taskIds = body.flatMap((line) => line.match(TASK)?.[1] ?? []).map(Number);
  const code = body.filter((line) => !TASK.test(line));
  const indents = code.filter((line) => line.trim()).map((line) => line.length - line.trimStart().length);
  const indent = Math.min(...indents, Infinity);
  const testCode = code
    .map((line) => line.slice(indent))
    .join("\n")
    // Drop blank lines at the start and end.
    .replace(/^\s*\n/, "")
    .replace(/\n\s*$/, "");

  const messages = block.results.toReversed().filter((result) => !result.passed).map((result) => result.message);
  if (typeof block.errored === "string") messages.push(block.errored);
  const output = outputs.get(String(first)) ?? "";

  const test = { name: block.name };
  test.status = block.errored ? "error" : block.failed > 0 ? "fail" : "pass";
  if (messages.length > 0) {
    test.message = truncateMessage(messages.map((message) => clean(message, baseUrl)).join("\n\n"));
  }
  test.test_code = testCode;
  if (taskIds.length > 0) test.task_id = taskIds[0];
  if (output.trim()) test.output = truncateOutput(output);
  return test;
}

function results(exitCode, stdout, stderr, lines, testFile, baseUrl) {
  // Pyret prints its results last, after anything the solution printed.
  const start = `{"${baseUrl}${testFile}": `;
  const before = stdout.split(start);
  const pyretResults = before.pop();
  // What was printed before the first check block ran, then what each block printed.
  const [loading, ...rest] = (before.length > 0 ? before.join(start) : stdout).split(MARKER);
  const printed = rest.map((text) => {
    const end = text.indexOf(MARKER_END);
    return [text.slice(0, end), text.slice(end + MARKER_END.length)];
  });

  // Pyret exits with 0 if all checks passed and with 4 if some did not.
  if (![0, 4].includes(exitCode) || before.length === 0) {
    const output = loading + printed.map(([, text]) => text).join("");
    const message = [output, stderr].map((text) => clean(text, baseUrl)).filter(Boolean).join("\n\n");
    return { version: 3, status: "error", message: truncateMessage(message) };
  }

  const [blocks] = Object.values(JSON.parse(start + pyretResults));
  blocks.reverse();
  const outputs = new Map(printed);
  // What was printed while the solution and test file were loading goes with the first block.
  const firstLine = blocks[0].loc.match(LOCATION)[1];
  outputs.set(firstLine, loading + (outputs.get(firstLine) ?? ""));
  const tests = blocks.map((block) => toTest(block, lines, outputs, baseUrl));
  const status = tests.every((test) => test.status === "pass") ? "pass" : "fail";
  return { version: 3, status, tests };
}

function main(slug, solutionDir, outputDir) {
  fs.mkdirSync(outputDir, { recursive: true });
  const testFile = `${slug}-test.arr`;
  console.log(`${slug}: testing...`);

  // Run in a copy, so that Pyret's build files stay out of the solution folder.
  const workDir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "pyret-test-runner-")));
  let result;
  try {
    const solution = path.join(workDir, "solution");
    fs.cpSync(solutionDir, solution, { recursive: true });
    const testPath = path.join(solution, testFile);
    const lines = fs.existsSync(testPath) ? prepareTestFile(testPath) : [];
    const [exitCode, stdout, stderr] = runPyret(testFile, solution, workDir);
    result = results(exitCode, stdout, stderr, lines, testFile, `file://${solution}/`);
  } finally {
    fs.rmSync(workDir, { recursive: true, force: true });
  }

  fs.writeFileSync(path.join(outputDir, "results.json"), JSON.stringify(result, null, 2) + "\n");
  console.log(`${slug}: done`);
}

main(...process.argv.slice(2, 5));
