# Agent Activity Dashboard

A native SwiftUI window for following coding agents on a Mac and an optional Windows PC. See which chats are working, which agents are waiting, and how many tokens a turn has used. Filter by device and harness independently.

Completed Mac Codex agents are collapsed under **Completed** while the chat is active. Expand the section to inspect them. **Waiting** means a blocking wait is outstanding (for example, a Codex input request or an agent wait), or a connected source explicitly reports a wait. **Idle** can appear on a parent with active children or an inactive ApplyPilot worker.

**macOS 14+** · **Local by default** · **No Mac web server, login item, or browser**

| Activity source | Mac | Windows |
| --- | --- | --- |
| Codex | Local SQLite and rollout files | Loopback dashboard via Tailscale Serve |
| OpenCode, including OpenCode Go | Local SQLite | Read-only SQLite queries over SSH |
| Claude Code | Registered live sessions and transcripts | Not supported |
| Antigravity desktop and CLI | Local summaries and generation metadata | Read-only queries over SSH |
| ApplyPilot | Not supported | Optional worker groups from an existing compatible dashboard |

The app checks immediately and every three seconds while visible. Hiding, minimizing, or covering the window suspends polling and closes the SSH reader. Closing the last window quits the app. A failed feed retains its last snapshot with a stale indicator.

## Run on a Mac

Use a recent Swift toolchain (Swift 6 in Swift 5 mode), macOS SDK, Git and Python 3.9+. Install Xcode Command Line Tools with `xcode-select --install` if needed. Python generates build metadata. The Mac app itself runs natively.

```bash
git clone https://github.com/dhanush1708/agent_activity_dashboard.git
cd agent_activity_dashboard
./build.sh
open "build/Agent Activity Dashboard.app"
```

Start a turn in a supported harness. Idle sessions normally disappear. The build is locally signed for the current Mac architecture. To install, quit the app and drag the bundle to Applications or run the following.

```bash
mkdir -p "$HOME/Applications"
ditto "build/Agent Activity Dashboard.app" "$HOME/Applications/Agent Activity Dashboard.app"
open "$HOME/Applications/Agent Activity Dashboard.app"
```

## Add a harness or device without rebuilding

Click **+** beside the harness filter, or use **Settings…** (⌘,) → **Add Harness**. Settings also lists your saved sources for editing or removal. Removing a source stops its polling and leaves its files and installed extensions intact.

- **Pi on this Mac** — Choose **Pi (local extension)**, click **Install Pi Extension**, save the source, and restart Pi or use `/reload`. Start a prompt to see it appear. Installation is opt-in and preserves existing files. See the [Pi integration notes](integrations/pi/README.md) for manual setup and removal.
- **Another local harness** — Have its adapter write an activity snapshot to a JSON file. Select **Local JSON File** and choose that file. A native transcript or SQLite database needs an adapter first.
- **Another computer** — Click **+** beside the device filter. Supply a name, harness and a trusted HTTPS endpoint returning the same snapshot. To add more feeds, select the device under **Add Harness**. Each device and harness pair has one source. A custom endpoint is read-only and does not use the built-in Windows SSH recovery.

Choose **Test Connection**, then **Save Source**. The dashboard stores your settings in local macOS preferences. Keep secrets out of paths and URLs. HTTPS sources use a direct GET without stored credentials, redirects, query strings or fragments.

### Snapshot contract

Return UTF-8 JSON with an ISO 8601 timestamp and a `chats` array. Keep IDs stable across refreshes. Use `working` or `waiting` for active entries and publish an empty array when idle. Children use the same fields recursively. Supply a nonnegative integer `tokens` only when current-turn usage is known.

```json
{
  "updatedAt": "2026-12-09T00:00:00Z",
  "chats": [{
    "id": "build",
    "title": "Check the build",
    "status": "working",
    "model": "example-model",
    "tokens": 150,
    "agents": [{
      "id": "lint",
      "taskName": "Lint sources",
      "name": "River",
      "status": "waiting",
      "model": "example-model"
    }]
  }]
}
```

Write local snapshots to a temporary file and rename it into place. A generic feed is authoritative until replaced, so clear finished chats. The Pi adapter uses a heartbeat and expires abandoned snapshots after 30 seconds.

## Connect a Windows PC

Skip this section for Mac-only use. The Mac initiates both connections. Windows needs Python 3.11+ available as `python` in an SSH session. The Windows account must own or have access to the activity records.

```text
Mac  →  Windows MagicDNS name:47864  →  Tailscale Serve  →  127.0.0.1:47863  →  Codex
Mac  →  Windows OpenSSH:22           →  Python over stdin  →  OpenCode + Antigravity
```

### 1. Establish the private connection

Install [Tailscale](https://tailscale.com/download) on both devices, sign in to the same tailnet and enable [MagicDNS](https://tailscale.com/docs/features/magicdns). Restrict tailnet access to the intended Mac and Windows TCP ports 22 and 47864. Use ordinary Windows OpenSSH over Tailscale. No public port forwarding or Funnel is needed.

On **Windows** in PowerShell, get the PC name and account. Use the full DNS name without its trailing dot.

```powershell
(tailscale status --json | ConvertFrom-Json).Self.DNSName.TrimEnd('.')
$env:USERNAME
python --version
Get-Service sshd
```

If OpenSSH Server is missing, follow [Microsoft's server setup](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_install_firstuse). Start `sshd`, restrict the firewall rule to the intended Tailscale peer, and install the Mac user's **public** key using [Microsoft's key instructions](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_keymanagement). Administrator accounts may use the shared administrators key file. Prefer an unprivileged account when it can read the required stores. Never copy a private key to the PC.

Inspect the host fingerprint on Windows with `ssh-keygen -lf "$env:ProgramData\ssh\ssh_host_ed25519_key.pub"`. On the **Mac**, set the two example values and verify the first connection against that fingerprint before accepting it.

```bash
WIN_HOST=windows-pc.example-tailnet.ts.net
WIN_USER=your-windows-username
tailscale ping "$WIN_HOST"
tailscale ip -4
tailscale ip -6
ssh -F /dev/null "$WIN_USER@$WIN_HOST" whoami
ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=yes \
  "$WIN_USER@$WIN_HOST" 'python -B -c "import sqlite3,sys; print(sys.version)"'
```

The last command must succeed without a password prompt. The app uses system SSH with `-F /dev/null`, so use a default key or a key available through the Mac login session's SSH agent. If the Tailscale Mac CLI isn't on PATH, use the executable inside `/Applications/Tailscale.app/Contents/MacOS/`.

### 2. Prepare the Windows dashboard

If a compatible dashboard already serves `/api/activity` on the ports above, keep it and skip to step 3. Otherwise copy [windows/dashboard.py](windows/dashboard.py) to `%USERPROFILE%\agent-activity\dashboard.py` on the PC. For example, from the Mac in the repository root:

```bash
ssh "$WIN_USER@$WIN_HOST" 'powershell -NoProfile -Command "New-Item -Force -ItemType Directory ~/agent-activity | Out-Null"'
scp windows/dashboard.py "${WIN_USER}@${WIN_HOST}:agent-activity/dashboard.py"
```

Create `allowed-peers.txt` alongside the script with the **Mac's** exact Tailscale IPv4 and IPv6 addresses, one per line. In Windows PowerShell, replace the example placeholders before running. Inspect existing Serve routes first. Leave unrelated routes intact.

```powershell
Set-Location "$HOME\agent-activity"
@('MAC_TAILSCALE_IPV4','MAC_TAILSCALE_IPV6') | Set-Content -Encoding ascii allowed-peers.txt
tailscale serve status
tailscale serve --bg --http=47864 http://127.0.0.1:47863
python -B dashboard.py
```

The last command runs in the foreground for the initial test. The listener binds only to loopback. [Tailscale Serve](https://tailscale.com/docs/reference/tailscale-cli/serve) carries HTTP inside the encrypted tailnet. The bundled server checks the peer allowlist and [Serve identity headers](https://tailscale.com/docs/features/tailscale-serve#identity-headers). Use a user-owned Mac node, since tagged clients may lack user identity. Keep the loopback listener private and do not place another proxy in front of it.

From the Mac, check the response without printing chat titles.

```bash
curl --fail --silent --show-error --max-time 8 "http://$WIN_HOST:47864/api/activity" |
  python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["updatedAt"], len(d["chats"]), "groups")'
```

### 3. Build with the connection settings

From the Mac repository root, use the variables set above or copy [config.example.json](config.example.json) to `config.local.json` and edit it.

```bash
python3 - "$WIN_HOST" "$WIN_USER" <<'PY'
import json, pathlib, sys
path = pathlib.Path("config.local.json")
with path.open("x") as out:
    json.dump(dict(host=sys.argv[1], user=sys.argv[2],
                   dashboardPath="agent-activity/dashboard.py"), out, indent=2)
PY
./build.sh
open "build/Agent Activity Dashboard.app"
```

- `host` is the exact Windows MagicDNS name. Only that hostname gets a macOS HTTP exception.
- `user` is the Windows SSH account. For a host already trusted under its IP, set the optional `hostKeyAlias` to the corresponding verified entry in `known_hosts` and test SSH with `-o HostKeyAlias=...`.
- `dashboardPath` is relative to the Windows account's home folder. Use forward slashes and a trusted Python script. The app can start this script automatically.

Quit before replacing an installed copy. Rebuild and reinstall after any settings change. Remove `config.local.json` and rebuild for a Mac-only app. **Keep configured bundles private.** They contain the host, username and script path. Passwords and private keys never belong in the config.

### Recovery and troubleshooting

If the API connection fails or returns 502, 503 or 504, the app checks the Windows loopback port via SSH. Only a confirmed closed port triggers a launch through Windows CIM. It retries the API after startup, with recovery attempts limited to once per minute during an outage. The dashboard can remain running after the Mac app quits. The app doesn't modify Tailscale, install a Windows service or wake a sleeping PC.

| Symptom | Check |
| --- | --- |
| Windows not configured | Rebuild with the local JSON file and open the newly built copy. |
| HTTP 403 | Check the Mac's current Tailscale addresses, user identity and allowlist. |
| 502 or disconnected | Check `tailscale serve status`, Windows Python, script location, and the noninteractive SSH test. A stopped PC or missing Serve route requires separate attention. |
| SSH fails but Codex works | Verify the host key, login key and `python` under the actual Windows SSH account. Never disable host-key checks. |
| Empty or incomplete results | Start a live turn and check the OS account. Internal schemas vary by version. Missing usage stays blank. Claude Code requires registered processes with transcripts. |

To remove just the route created here, run `tailscale serve --http=47864 off` on Windows after verifying its target. Stop the dashboard you launched if it is no longer needed.

## Verification for setup agents

Run `./test.sh` from the repository root with Python 3.11+ for fixture checks. Then run the command below with the app closed. It opens a test window, minimizes, restores, hides, unhides and closes it in about 20 seconds.

```bash
open -n -W --env AGENT_ACTIVITY_TRACE=1 --env AGENT_ACTIVITY_TEST=1 \
  --stderr "$PWD/build/lifecycle.log" "$PWD/build/Agent Activity Dashboard.app"
grep -E 'test |polling |received |failed ' build/lifecycle.log
```

Expect immediate reads, three-second intervals, no reads while suspended and a clean exit. With Windows configured, verify both the HTTP and SSH feeds. Without a local configuration, verify no Windows reads. Never commit logs, local settings, peer lists, chat data or configured binaries.

## Data boundaries

Mac readers use local stores under `~/.codex`, `~/.local/share/opencode`, `~/.claude` and `~/.gemini`. The app follows OS profile data, so a harness account switch does not isolate records. Windows sends activity metadata including chat titles, names, models and usage to the Mac. Treat titles as sensitive. Activity states and token totals depend on each harness's recorded events and can lag after a crash.

The bundled Windows endpoint provides Codex activity. Existing dashboards can additionally return ApplyPilot `workerGroup` entries with `reportedUsage` and worker `lastReportedTokens`. See [the response fixtures](Tests/WindowsReaderTests.swift) for the expected JSON.
