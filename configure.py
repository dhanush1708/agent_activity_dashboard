"""Generate the signed bundle's metadata. An unconfigured build stays local."""
import json
from pathlib import Path
import plistlib
import re
import sys


def metadata(base, config):
    result = dict(base)
    if config is None:
        return result
    keys = {"host", "user", "hostKeyAlias", "dashboardPath"}
    if not isinstance(config, dict) or config.keys() - keys:
        raise ValueError("Expected a JSON object with only " + ", ".join(sorted(keys)))
    if any(not isinstance(v, str) for v in config.values()):
        raise ValueError("All Windows settings must be strings")
    host = config.get("host", "").lower().rstrip(".")
    user = config.get("user", "")
    alias = config.get("hostKeyAlias", host)
    script = config.get("dashboardPath", "agent-activity/dashboard.py")
    label = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    if len(host) > 253 or not re.fullmatch(rf"{label}\.{label}\.ts\.net", host):
        raise ValueError("host must be the PC's full MagicDNS name, e.g. pc.example.ts.net")
    if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,63}", user):
        raise ValueError("user must be a simple Windows OpenSSH username")
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]*", alias):
        raise ValueError("hostKeyAlias must be an existing known_hosts name or IPv4 address")
    if (not script.endswith(".py") or any(part in ("", ".", "..") or
            not re.fullmatch(r"[\w .()-]+", part) or part.strip(" .") != part
            for part in script.split("/"))):
        raise ValueError("dashboardPath must be a home-relative .py path with forward slashes")
    result.update(WindowsHost=host, WindowsUser=user, WindowsHostKeyAlias=alias,
                  WindowsDashboardPath=script,
                  NSAppTransportSecurity={"NSExceptionDomains": {
                      host: {"NSExceptionAllowsInsecureHTTPLoads": True}}})
    return result


if __name__ == "__main__":
    root = Path(__file__).resolve().parent
    local = root / "config.local.json"
    try:
        config = json.loads(local.read_text(encoding="utf-8")) if local.exists() else None
        if local.exists() and config is None:
            raise ValueError("Expected an object, got null")
        base = plistlib.loads((root / "Info.plist").read_bytes())
        Path(sys.argv[1]).write_bytes(plistlib.dumps(metadata(base, config)))
    except (OSError, ValueError) as error:
        sys.exit(f"Build configuration error: {error}")
