const fs = require("fs");
const path = require("path");
const { spawn } = require("child_process");

function findCodexExe() {
  const localRoot = path.join(process.env.LOCALAPPDATA || "", "OpenAI", "Codex", "bin");
  if (fs.existsSync(localRoot)) {
    const candidates = [];
    for (const dir of fs.readdirSync(localRoot, { withFileTypes: true })) {
      if (!dir.isDirectory()) continue;
      const exe = path.join(localRoot, dir.name, "codex.exe");
      if (fs.existsSync(exe)) {
        candidates.push({ exe, mtimeMs: fs.statSync(exe).mtimeMs });
      }
    }
    candidates.sort((a, b) => b.mtimeMs - a.mtimeMs);
    if (candidates[0]) return candidates[0].exe;
  }

  return "codex.exe";
}

function send(child, message) {
  child.stdin.write(`${JSON.stringify(message)}\n`);
}

const child = spawn(findCodexExe(), ["app-server", "--stdio"], {
  stdio: ["pipe", "pipe", "pipe"],
  windowsHide: true,
});

let finished = false;
let buffer = "";
let rateLimits = null;
let tokenUsage = null;
let rateLimitsError = null;
let tokenUsageError = null;

function finish(payload, exitCode = 0) {
  if (finished) return;
  finished = true;
  try {
    child.stdin.end();
  } catch {}
  try {
    child.kill();
  } catch {}
  process.stdout.write(`${JSON.stringify(payload)}\n`);
  setTimeout(() => process.exit(exitCode), 10);
}

function maybeFinish() {
  const hasRateLimitsAnswer = rateLimits || rateLimitsError;
  const hasTokenUsageAnswer = tokenUsage || tokenUsageError;
  if (!hasRateLimitsAnswer || !hasTokenUsageAnswer) return;

  if (rateLimits || tokenUsage) {
    finish({
      ok: true,
      result: {
        rateLimits,
        tokenUsage,
        errors: {
          rateLimits: rateLimitsError,
          tokenUsage: tokenUsageError,
        },
      },
    });
  } else {
    finish({
      ok: false,
      error: { rateLimits: rateLimitsError, tokenUsage: tokenUsageError },
    }, 1);
  }
}

child.stdout.on("data", (chunk) => {
  buffer += chunk.toString("utf8");
  const lines = buffer.split(/\r?\n/);
  buffer = lines.pop() || "";

  for (const line of lines) {
    if (!line.trim()) continue;
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      continue;
    }

    if (message.id === 1) {
      if (message.result) {
        rateLimits = message.result;
      } else {
        rateLimitsError = message.error || "missing result";
      }
      maybeFinish();
    }

    if (message.id === 2) {
      if (message.result) {
        tokenUsage = message.result;
      } else {
        tokenUsageError = message.error || "missing result";
      }
      maybeFinish();
    }
  }
});

child.on("error", (error) => {
  finish({ ok: false, error: error.message }, 1);
});

send(child, {
  jsonrpc: "2.0",
  id: 0,
  method: "initialize",
  params: {
    clientInfo: { name: "claude-codex-battery-windows", version: "0.1.0" },
    capabilities: { experimentalApi: true },
  },
});

setTimeout(() => {
  send(child, { jsonrpc: "2.0", method: "initialized" });
}, 120);

setTimeout(() => {
  send(child, {
    jsonrpc: "2.0",
    id: 1,
    method: "account/rateLimits/read",
    params: null,
  });
  send(child, {
    jsonrpc: "2.0",
    id: 2,
    method: "account/usage/read",
    params: null,
  });
}, 900);

setTimeout(() => {
  if (rateLimits || tokenUsage) {
    finish({
      ok: true,
      result: {
        rateLimits,
        tokenUsage,
        errors: {
          rateLimits: rateLimitsError || (rateLimits ? null : "timeout"),
          tokenUsage: tokenUsageError || (tokenUsage ? null : "timeout"),
        },
      },
    });
  } else {
    finish({ ok: false, error: "timeout" }, 1);
  }
}, 6500);
