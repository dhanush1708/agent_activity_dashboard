# Pi activity extension

From the repository root, run Pi with the extension for one invocation.

```sh
pi -e ./integrations/pi/agent-activity.ts
```

To enable it for future Pi sessions, place the extension in Pi’s global extensions folder. The copy command preserves any existing file with the same name. Restart Pi or run `/reload` in Pi to load it. To disable it, remove the installed extension and restart or reload Pi. [Pi extension documentation](https://docs.pi.dev/latest/extensions)

```sh
mkdir -p "$HOME/.pi/agent/extensions"
cp -n integrations/pi/agent-activity.ts "$HOME/.pi/agent/extensions/agent-activity.ts"
```

Agent Activity displays Pi while a prompt is running and while an extension dialog within that run is waiting for input. Each Pi process updates its own snapshot at `~/.pi/agent/agent-activity/<pid>.json` every five seconds. A finished or closed run removes its snapshot. After a crash, Agent Activity ignores snapshots older than 30 seconds, and the next Pi session removes expired files whose writers have exited.

The local snapshot contains the session ID, the explicit Pi session name set with `/name` (or **Pi session**), the model ID, the status, the update time, and the token total from completed model responses in the current run when Pi reports usage. The extension does not access the network or write prompts, responses, tool arguments, or working directories into the feed.

Run the extension test with Node.js 22.18 or newer. It uses two child processes and a temporary home directory with simulated Pi events.

```sh
node --test Tests/pi-activity.test.mjs
```
