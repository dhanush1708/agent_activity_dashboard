import { randomUUID } from "node:crypto";
import { lstatSync, mkdirSync, readdirSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const heartbeatMs = 5_000;
const staleMs = 30_000;

type ActiveChat = {
  id: string;
  title: string;
  model?: string;
  status: "working" | "waiting";
  tokens?: number;
};

function removeFile(path: string) {
  try {
    unlinkSync(path);
  } catch {
    // A missing or unwritable feed must not disrupt Pi.
  }
}

function removeStaleFiles(directory: string) {
  let names: string[];
  try {
    names = readdirSync(directory);
  } catch {
    return;
  }

  for (const name of names) {
    const match = /^(\d+)\.json(?:\.[0-9a-f-]{36}\.tmp)?$/.exec(name);
    if (!match) continue;
    const pid = Number(match[1]);
    if (pid <= 0 || pid > 2_147_483_647) continue;

    const path = join(directory, name);
    try {
      const file = lstatSync(path);
      if (!file.isFile() || Date.now() - file.mtimeMs <= staleMs) continue;
      process.kill(pid, 0);
    } catch (error) {
      // Signal 0 checks whether the writer exists without sending a signal.
      if ((error as NodeJS.ErrnoException).code === "ESRCH") removeFile(path);
    }
  }
}

export default function (pi: ExtensionAPI) {
  const directory = join(homedir(), ".pi", "agent", "agent-activity");
  const snapshotPath = join(directory, `${process.pid}.json`);
  const temporaryPath = `${snapshotPath}.${randomUUID()}.tmp`;
  let chat: ActiveChat | undefined;
  let heartbeat: NodeJS.Timeout | undefined;

  function title() {
    return pi.getSessionName()?.trim() || "Pi session";
  }

  function publish() {
    if (!chat) return;
    try {
      mkdirSync(directory, { recursive: true, mode: 0o700 });
      const snapshot = { updatedAt: new Date().toISOString(), chats: [chat] };
      writeFileSync(temporaryPath, JSON.stringify(snapshot), { encoding: "utf8", flag: "wx", mode: 0o600 });
      renameSync(temporaryPath, snapshotPath);
    } catch {
      removeFile(temporaryPath);
    }
  }

  function finish() {
    clearInterval(heartbeat);
    heartbeat = undefined;
    if (!chat) return;
    chat = undefined;
    removeFile(snapshotPath);
  }

  pi.on("session_start", () => removeStaleFiles(directory));
  pi.on("agent_start", (_event, ctx) => {
    const id = ctx.sessionManager.getSessionId();
    if (chat?.id !== id) {
      finish();
      chat = { id, title: title(), status: "working" };
    }
    chat.model = ctx.model?.id;
    heartbeat ??= setInterval(() => {
      // Older Pi versions lack the agent_settled event.
      if (ctx.isIdle()) finish();
      else publish();
    }, heartbeatMs).unref();
    publish();
  });
  pi.on("message_end", ({ message }) => {
    if (!chat || message.role !== "assistant") return;
    chat.model = message.model;
    const tokens = message.usage?.totalTokens;
    if (typeof tokens === "number" && Number.isSafeInteger(tokens) && tokens >= 0) {
      chat.tokens = (chat.tokens ?? 0) + tokens;
    }
    publish();
  });
  pi.on("session_info_changed", () => {
    if (!chat) return;
    chat.title = title();
    publish();
  });
  pi.on("ui_prompt_start", () => {
    if (!chat) return;
    chat.status = "waiting";
    publish();
  });
  pi.on("ui_prompt_end", () => {
    if (!chat) return;
    chat.status = "working";
    publish();
  });
  pi.on("agent_settled", finish);
  pi.on("session_shutdown", finish);
}
