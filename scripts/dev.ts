import { existsSync } from "node:fs";
import path from "node:path";

export type Mode = "dev" | "prod";

export interface ChildSpec {
  name: string;
  cmd: string[];
  cwd?: string;
  env?: Record<string, string | undefined>;
  stdin?: "inherit" | "ignore" | "pipe";
  stdout?: "inherit" | "ignore" | "pipe";
  stderr?: "inherit" | "ignore" | "pipe";
}

export interface SuperviseOptions {
  signal?: AbortSignal;
  killTimeoutMs?: number;
}

const DEFAULT_ADDR = "127.0.0.1:8080";
const DEFAULT_KILL_TIMEOUT_MS = 3000;

export function parseMode(args: string[]): Mode {
  if (args.length === 0) return "dev";
  if (args.length === 1 && args[0] === "--prod") return "prod";
  throw new Error(`Invalid arguments: ${args.join(" ")}. Expected none or --prod.`);
}

export function resolveProxyTarget(addr: string | undefined): string {
  const raw = addr && addr.length > 0 ? addr : DEFAULT_ADDR;
  if (raw.startsWith("0.0.0.0:")) {
    return `http://127.0.0.1:${raw.slice("0.0.0.0:".length)}`;
  }
  if (raw.startsWith("[::]:")) {
    return `http://[::1]:${raw.slice("[::]:".length)}`;
  }
  return `http://${raw}`;
}

export function buildDevServerEnv(
  baseEnv: Record<string, string | undefined>,
): Record<string, string | undefined> {
  return {
    ...baseEnv,
    IRIDOPORTH_STATIC_DIR: "",
  };
}

type RaceOutcome =
  | { kind: "abort" }
  | { kind: "exit"; code: number };

export async function superviseChildren(
  specs: ChildSpec[],
  options: SuperviseOptions = {},
): Promise<number> {
  const killTimeoutMs = options.killTimeoutMs ?? DEFAULT_KILL_TIMEOUT_MS;
  const signal = options.signal;

  if (specs.length === 0 || signal?.aborted) {
    return 0;
  }

  const children = specs.map((spec) => {
    const proc = Bun.spawn(spec.cmd, {
      cwd: spec.cwd,
      env: spec.env,
      stdin: spec.stdin ?? "inherit",
      stdout: spec.stdout ?? "inherit",
      stderr: spec.stderr ?? "inherit",
    });
    const entry = {
      name: spec.name,
      proc,
      exited: false,
    };
    const exitPromise = proc.exited.then((code) => {
      entry.exited = true;
      return code;
    });
    return { entry, exitPromise };
  });

  let shutdownPromise: Promise<void> | null = null;
  const shutdownAll = (): Promise<void> => {
    if (shutdownPromise) return shutdownPromise;

    shutdownPromise = Promise.all(
      children.map(async ({ entry, exitPromise }) => {
        if (entry.exited) return;

        try {
          entry.proc.kill("SIGTERM");
        } catch {
          // Process may have exited between the check and kill().
        }

        let timer: ReturnType<typeof setTimeout> | undefined;
        try {
          const timeoutPromise = new Promise<void>((resolve) => {
            timer = setTimeout(() => {
              if (!entry.exited) {
                try {
                  entry.proc.kill("SIGKILL");
                } catch {
                  // Process may have already exited.
                }
              }
              resolve();
            }, killTimeoutMs);
          });

          await Promise.race([exitPromise.then(() => undefined), timeoutPromise]);
          await exitPromise;
        } finally {
          if (timer !== undefined) clearTimeout(timer);
        }
      }),
    ).then(() => undefined);

    return shutdownPromise;
  };

  let onAbort: (() => void) | undefined;
  try {
    const racers: Promise<RaceOutcome>[] = children.map(({ exitPromise }) =>
      exitPromise.then((code): RaceOutcome => ({ kind: "exit", code })),
    );

    if (signal) {
      racers.push(
        new Promise<RaceOutcome>((resolve) => {
          onAbort = () => resolve({ kind: "abort" });
          if (signal.aborted) {
            resolve({ kind: "abort" });
            return;
          }
          signal.addEventListener("abort", onAbort, { once: true });
        }),
      );
    }

    const first = await Promise.race(racers);
    await shutdownAll();

    if (first.kind === "abort") {
      return 0;
    }

    return first.code !== 0 ? first.code : specs.length > 1 ? 1 : 0;
  } finally {
    if (signal && onAbort) {
      signal.removeEventListener("abort", onAbort);
    }
  }
}

if (import.meta.main) {
  const mode = parseMode(Bun.argv.slice(2));
  const rootDir = process.cwd();
  const webDir = path.join(rootDir, "web");
  const serverBin = "./zig-out/bin/iridoporth";

  const controller = new AbortController();
  const triggerShutdown = () => controller.abort();
  process.on("SIGINT", triggerShutdown);
  process.on("SIGTERM", triggerShutdown);

  let specs: ChildSpec[];
  if (mode === "dev") {
    if (!existsSync(path.join(webDir, "node_modules"))) {
      console.error("Missing web/node_modules. Run: zig build setup");
      process.exit(1);
    }
    const proxyTarget = resolveProxyTarget(process.env.IRIDOPORTH_ADDR);
    specs = [
      {
        name: "server",
        cmd: [serverBin],
        cwd: rootDir,
        env: buildDevServerEnv(process.env),
      },
      {
        name: "web",
        cmd: ["bun", "run", "dev"],
        cwd: webDir,
        env: {
          ...process.env,
          IRIDOPORTH_DEV_BACKEND_URL: proxyTarget,
        },
      },
    ];
  } else {
    specs = [
      {
        name: "server",
        cmd: [serverBin],
        cwd: rootDir,
        env: process.env,
      },
    ];
  }

  const exitCode = await superviseChildren(specs, { signal: controller.signal });
  process.off("SIGINT", triggerShutdown);
  process.off("SIGTERM", triggerShutdown);
  process.exit(exitCode);
}
