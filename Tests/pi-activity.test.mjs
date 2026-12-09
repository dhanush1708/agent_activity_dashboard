import assert from "node:assert/strict";
import { fork } from "node:child_process";
import { once } from "node:events";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, utimesSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { setTimeout } from "node:timers/promises";
import extension from "../integrations/pi/agent-activity.ts";

if (process.send) {
  const handlers = new Map();
  let name;
  let idle = true;
  const ctx = {
    sessionManager: { getSessionId: () => "same-session" },
    model: { id: "test-model" },
    isIdle: () => idle,
  };
  extension({ on: (event, handler) => handlers.set(event, handler), getSessionName: () => name });
  process.on("message", ([event, data]) => {
    if (event === "agent_start") idle = false;
    if (event === "agent_settled" || event === "session_shutdown") idle = true;
    if (event === "session_info_changed") name = data.name;
    handlers.get(event)?.(data, ctx);
    process.send("handled");
  });
} else {
  test("Pi snapshots isolate active processes and discard settled and crashed work", { timeout: 15_000 }, async (t) => {
    const home = mkdtempSync(join(tmpdir(), "pi-activity-test-"));
    const directory = join(home, ".pi", "agent", "agent-activity");
    const workers = [];
    t.after(async () => {
      for (const worker of workers) {
        if (worker.exitCode !== null || worker.signalCode !== null) continue;
        const exit = once(worker, "exit");
        worker.kill();
        await exit;
      }
      rmSync(home, { recursive: true, force: true });
    });

    function launch() {
      const worker = fork(new URL(import.meta.url), { execArgv: [], env: { ...process.env, HOME: home, USERPROFILE: home } });
      workers.push(worker);
      const path = join(directory, `${worker.pid}.json`);
      return {
        worker,
        path,
        read: () => JSON.parse(readFileSync(path, "utf8")),
        async emit(event, data = {}) {
          const handled = once(worker, "message");
          worker.send([event, data]);
          await handled;
        },
      };
    }

    const first = launch();
    const second = launch();
    await Promise.all([first.emit("session_start"), second.emit("session_start")]);
    assert.equal(existsSync(directory), false);
    await Promise.all([first.emit("agent_start"), second.emit("agent_start")]);
    assert.equal(readdirSync(directory).length, 2);
    assert.deepEqual(first.read().chats, [{ id: "same-session", title: "Pi session", model: "test-model", status: "working" }]);

    await first.emit("session_info_changed", { name: "Review changes" });
    await first.emit("message_end", { message: { role: "user", content: "private prompt" } });
    for (const totalTokens of [100, 20]) {
      await first.emit("message_end", { message: { role: "assistant", model: "routed-model", usage: { totalTokens }, content: "private response" } });
    }
    await first.emit("ui_prompt_start", { title: "private question" });
    const waiting = first.read();
    assert.deepEqual(waiting.chats, [{ id: "same-session", title: "Review changes", model: "routed-model", status: "waiting", tokens: 120 }]);
    await first.emit("ui_prompt_end");
    assert.equal(first.read().chats[0].status, "working");

    const beganAt = second.read().updatedAt;
    for (let check = 0; check < 32 && second.read().updatedAt === beganAt; check++) {
      await setTimeout(250);
    }
    assert.ok(Date.parse(second.read().updatedAt) > Date.parse(beganAt));

    const crashed = once(first.worker, "exit");
    first.worker.kill("SIGKILL");
    await crashed;
    const expired = new Date(Date.now() - 31_000);
    utimesSync(first.path, expired, expired);
    await second.emit("session_start");
    assert.equal(existsSync(first.path), false);
    assert.equal(existsSync(second.path), true);

    await second.emit("agent_settled");
    assert.equal(existsSync(second.path), false);
    await second.emit("agent_start");
    assert.equal(second.read().chats[0].tokens, undefined);
    await second.emit("session_shutdown");
    assert.deepEqual(readdirSync(directory), []);
  });
}
