import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import {
  buildDevServerEnv,
  parseMode,
  resolveProxyTarget,
  superviseChildren,
} from "./dev";

const tempDirs: string[] = [];

function makeTempDir(): string {
  const dir = mkdtempSync(path.join(tmpdir(), "iridoporth-dev-test-"));
  tempDirs.push(dir);
  return dir;
}

function isProcessAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === "ESRCH") {
      return false;
    }
    throw err;
  }
}

async function waitForFile(filePath: string, timeoutMs = 2000): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(filePath)) {
      const content = readFileSync(filePath, "utf8").trim();
      if (content.length > 0) return content;
    }
    await Bun.sleep(10);
  }
  throw new Error(`Timed out waiting for file: ${filePath}`);
}

afterEach(() => {
  while (tempDirs.length > 0) {
    const dir = tempDirs.pop();
    if (dir) rmSync(dir, { recursive: true, force: true });
  }
});

describe("parseMode", () => {
  test("defaults to dev with no args", () => {
    expect(parseMode([])).toBe("dev");
  });

  test("selects prod with --prod", () => {
    expect(parseMode(["--prod"])).toBe("prod");
  });

  test("throws on unknown or extra arguments", () => {
    expect(() => parseMode(["--unknown"])).toThrow(Error);
    expect(() => parseMode(["dev"])).toThrow(Error);
    expect(() => parseMode(["--prod", "extra"])).toThrow(Error);
    expect(() => parseMode(["--prod", "--prod"])).toThrow(Error);
  });
});

describe("resolveProxyTarget", () => {
  test("defaults to loopback 8080 when undefined or empty", () => {
    expect(resolveProxyTarget(undefined)).toBe("http://127.0.0.1:8080");
    expect(resolveProxyTarget("")).toBe("http://127.0.0.1:8080");
  });

  test("preserves explicit IPv4 and bracketed IPv6 loopback addresses", () => {
    expect(resolveProxyTarget("127.0.0.1:9090")).toBe("http://127.0.0.1:9090");
    expect(resolveProxyTarget("[::1]:8080")).toBe("http://[::1]:8080");
  });

  test("rewrites wildcard bind hosts to loopback for dev proxy", () => {
    expect(resolveProxyTarget("0.0.0.0:8080")).toBe("http://127.0.0.1:8080");
    expect(resolveProxyTarget("[::]:8080")).toBe("http://[::1]:8080");
  });
});

describe("buildDevServerEnv", () => {
  test("forces empty IRIDOPORTH_STATIC_DIR without mutating baseEnv", () => {
    const baseEnv: Record<string, string | undefined> = {
      IRIDOPORTH_ADDR: "127.0.0.1:9090",
      IRIDOPORTH_STATIC_DIR: "./web/dist",
      PATH: "/usr/bin",
    };

    const result = buildDevServerEnv(baseEnv);

    expect(result.IRIDOPORTH_STATIC_DIR).toBe("");
    expect(result.IRIDOPORTH_ADDR).toBe("127.0.0.1:9090");
    expect(result.PATH).toBe("/usr/bin");
    expect(baseEnv.IRIDOPORTH_STATIC_DIR).toBe("./web/dist");
  });
});

describe("superviseChildren", () => {
  test("propagates crash exit code and terminates surviving siblings", async () => {
    const dir = makeTempDir();
    const pidFileB = path.join(dir, "b.pid");

    const codePromise = superviseChildren([
      {
        name: "child-b",
        cmd: [
          "bun",
          "-e",
          `import { writeFileSync } from "node:fs"; writeFileSync(${JSON.stringify(pidFileB)}, String(process.pid)); process.on("SIGTERM", () => process.exit(0)); setInterval(() => {}, 10_000);`,
        ],
        stdin: "ignore",
        stdout: "ignore",
        stderr: "ignore",
      },
      {
        name: "child-a",
        cmd: [
          "bun",
          "-e",
          `import { existsSync } from "node:fs"; const t = setInterval(() => { if (existsSync(${JSON.stringify(pidFileB)})) { clearInterval(t); process.exit(7); } }, 10);`,
        ],
        stdin: "ignore",
        stdout: "ignore",
        stderr: "ignore",
      },
    ]);

    const pidB = Number(await waitForFile(pidFileB));
    const exitCode = await codePromise;

    expect(exitCode).toBe(7);
    expect(isProcessAlive(pidB)).toBe(false);
  });

  test("shuts down all children gracefully on signal abort", async () => {
    const dir = makeTempDir();
    const pidFileA = path.join(dir, "a.pid");
    const pidFileB = path.join(dir, "b.pid");
    const flagA = path.join(dir, "a.sigterm");
    const flagB = path.join(dir, "b.sigterm");
    const controller = new AbortController();

    const makeScript = (pidFile: string, flagFile: string) =>
      `import { writeFileSync } from "node:fs"; writeFileSync(${JSON.stringify(pidFile)}, String(process.pid)); process.on("SIGTERM", () => { writeFileSync(${JSON.stringify(flagFile)}, "ok"); process.exit(0); }); setInterval(() => {}, 10_000);`;

    const codePromise = superviseChildren(
      [
        {
          name: "child-a",
          cmd: ["bun", "-e", makeScript(pidFileA, flagA)],
          stdin: "ignore",
          stdout: "ignore",
          stderr: "ignore",
        },
        {
          name: "child-b",
          cmd: ["bun", "-e", makeScript(pidFileB, flagB)],
          stdin: "ignore",
          stdout: "ignore",
          stderr: "ignore",
        },
      ],
      { signal: controller.signal },
    );

    const [pidA, pidB] = await Promise.all([
      waitForFile(pidFileA).then(Number),
      waitForFile(pidFileB).then(Number),
    ]);

    controller.abort();
    const exitCode = await codePromise;

    expect(exitCode).toBe(0);
    expect(existsSync(flagA)).toBe(true);
    expect(existsSync(flagB)).toBe(true);
    expect(isProcessAlive(pidA)).toBe(false);
    expect(isProcessAlive(pidB)).toBe(false);
  });

  test("escalates to SIGKILL when a child ignores SIGTERM", async () => {
    const dir = makeTempDir();
    const pidFile = path.join(dir, "stubborn.pid");
    const controller = new AbortController();

    const codePromise = superviseChildren(
      [
        {
          name: "stubborn",
          cmd: [
            "bun",
            "-e",
            `import { writeFileSync } from "node:fs"; process.on("SIGTERM", () => {}); writeFileSync(${JSON.stringify(pidFile)}, String(process.pid)); setInterval(() => {}, 10_000);`,
          ],
          stdin: "ignore",
          stdout: "ignore",
          stderr: "ignore",
        },
      ],
      { signal: controller.signal, killTimeoutMs: 150 },
    );

    const pid = Number(await waitForFile(pidFile));
    const startedAt = Date.now();
    controller.abort();
    const exitCode = await codePromise;
    const elapsedMs = Date.now() - startedAt;

    expect(exitCode).toBe(0);
    expect(elapsedMs).toBeLessThan(2000);
    expect(isProcessAlive(pid)).toBe(false);
  });
});
