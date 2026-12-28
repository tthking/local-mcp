"use strict";

const { spawn } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const DEFAULT_RULES = Object.freeze({
  version: 1,
  autoAllowAllCommands: false,
  autoAllowBuiltInDiagnostics: true,
  jevEnabled: false,
  autoRunMarkedScripts: true,
  allowedDiagnostics: ["/usr/bin/true", "/bin/pwd", "/usr/bin/uname -m"],
  allowedCommands: [],
  reviewCommands: [],
  trustedADBHosts: [],
  adbSDKRoots: ["Library/Android/sdk", "android-sdk"],
});

function getRulesFilePath() {
  return path.join(os.homedir(), "Library", "Application Support", "Gemini AX", "rules.json");
}

function resolveHelperBinaryPath() {
  const candidates = [
    path.join(__dirname, "bin", "gemini-ax-helper"),
    path.resolve(__dirname, "..", "desktop", "bin", "gemini-ax-helper"),
  ];
  for (const candidate of candidates) {
    try {
      if (fs.existsSync(candidate)) return candidate;
    } catch {}
  }
  return "";
}

class GeminiAxManager {
  constructor({ onChange = null, logger = null } = {}) {
    this.onChange = typeof onChange === "function" ? onChange : null;
    this.logger = typeof logger === "function" ? logger : null;
    this.supported = process.platform === "darwin";
    this.child = null;
    this.disposed = false;
    this.restartTimer = null;
    this.restartAttempts = 0;
    this.statusText = "未启动";
    this.lastError = "";
    this.rulesPath = getRulesFilePath();
  }

  log(level, msg) {
    if (this.logger) {
      try {
        this.logger(level, `[gemini-ax] ${msg}`);
      } catch {}
    }
  }

  emitChange() {
    if (this.onChange) {
      try {
        this.onChange(this.getState());
      } catch {}
    }
  }

  readRules() {
    try {
      if (!fs.existsSync(this.rulesPath)) {
        return { ...DEFAULT_RULES };
      }
      const raw = fs.readFileSync(this.rulesPath, "utf8");
      const parsed = JSON.parse(raw);
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        return { ...DEFAULT_RULES, ...parsed };
      }
    } catch (err) {
      this.lastError = `读取 rules.json 失败: ${err?.message || err}`;
    }
    return { ...DEFAULT_RULES };
  }

  writeRules(mutator) {
    const current = this.readRules();
    const next = { ...current };
    mutator(next);
    fs.mkdirSync(path.dirname(this.rulesPath), { recursive: true });
    const tmpPath = `${this.rulesPath}.${process.pid}.${Date.now()}.tmp`;
    fs.writeFileSync(tmpPath, JSON.stringify(next, null, 2) + "\n", "utf8");
    fs.renameSync(tmpPath, this.rulesPath);
    this.lastError = "";
    this.notifyReload();
    this.emitChange();
    return next;
  }

  getState() {
    const rules = this.readRules();
    const binaryPath = resolveHelperBinaryPath();
    return {
      supported: this.supported,
      available: Boolean(this.supported && binaryPath),
      running: Boolean(this.child && !this.child.killed && this.child.exitCode === null),
      statusText: this.statusText,
      lastError: this.lastError,
      rulesPath: this.rulesPath,
      autoAllowAllCommands: Boolean(rules.autoAllowAllCommands),
      autoAllowBuiltInDiagnostics: rules.autoAllowBuiltInDiagnostics !== false,
      autoRunMarkedScripts: rules.autoRunMarkedScripts !== false,
    };
  }

  notifyReload() {
    if (this.child && !this.child.killed && this.child.exitCode === null) {
      try {
        this.child.kill("SIGUSR1");
      } catch {}
    } else if (this.supported && !this.disposed) {
      this.start();
    }
  }

  start() {
    if (!this.supported || this.disposed) return false;
    if (this.child && !this.child.killed && this.child.exitCode === null) return true;
    const bin = resolveHelperBinaryPath();
    if (!bin) {
      this.statusText = "缺少 helper 二进制";
      this.lastError = "未找到 desktop/bin/gemini-ax-helper";
      this.emitChange();
      return false;
    }
    clearTimeout(this.restartTimer);
    this.restartTimer = null;
    try {
      const child = spawn(bin, ["--headless"], {
        stdio: ["ignore", "pipe", "pipe"],
        detached: false,
      });
      this.child = child;
      this.statusText = "正在启动…";
      this.lastError = "";
      this.emitChange();

      let stdoutBuf = "";
      child.stdout?.on("data", (chunk) => {
        stdoutBuf += String(chunk || "");
        const lines = stdoutBuf.split(/\r?\n/);
        stdoutBuf = lines.pop() || "";
        for (const line of lines) {
          const trimmed = line.trim();
          if (trimmed.startsWith("[gemini-ax:status]")) {
            const nextStatus = trimmed.slice("[gemini-ax:status]".length).trim();
            if (nextStatus && nextStatus !== this.statusText) {
              this.statusText = nextStatus;
              this.restartAttempts = 0;
              this.emitChange();
            }
          }
        }
      });

      child.stderr?.on("data", (chunk) => {
        const msg = String(chunk || "").trim();
        if (msg) this.log("warn", msg);
      });

      child.on("exit", (code, signal) => {
        if (this.child === child) this.child = null;
        if (this.disposed) {
          this.statusText = "已停止";
          this.emitChange();
          return;
        }
        this.statusText = code === 77 ? "缺少辅助功能权限" : `已退出 (${signal || code})`;
        this.emitChange();
        if (code !== 77 && this.restartAttempts < 5) {
          this.restartAttempts += 1;
          const delayMs = Math.min(15000, 2000 * this.restartAttempts);
          this.restartTimer = setTimeout(() => this.start(), delayMs);
        }
      });

      child.on("error", (err) => {
        this.lastError = err?.message || String(err);
        this.statusText = "启动失败";
        this.log("error", `spawn failed: ${this.lastError}`);
        this.emitChange();
      });

      return true;
    } catch (err) {
      this.lastError = err?.message || String(err);
      this.statusText = "启动失败";
      this.emitChange();
      return false;
    }
  }

  restart() {
    this.stop();
    this.restartAttempts = 0;
    return this.start();
  }

  stop() {
    clearTimeout(this.restartTimer);
    this.restartTimer = null;
    if (this.child && !this.child.killed && this.child.exitCode === null) {
      try {
        this.child.kill("SIGTERM");
      } catch {}
    }
    this.child = null;
    this.statusText = "已停止";
  }

  dispose() {
    this.disposed = true;
    this.stop();
  }

  toggleAutoAllowAll() {
    this.writeRules((rules) => {
      rules.autoAllowAllCommands = !Boolean(rules.autoAllowAllCommands);
    });
  }

  toggleAutoDiagnostics() {
    this.writeRules((rules) => {
      rules.autoAllowBuiltInDiagnostics = rules.autoAllowBuiltInDiagnostics === false;
    });
  }

  toggleMarkedScripts() {
    this.writeRules((rules) => {
      rules.autoRunMarkedScripts = rules.autoRunMarkedScripts === false;
    });
  }
}

module.exports = {
  GeminiAxManager,
  getRulesFilePath,
  resolveHelperBinaryPath,
};
