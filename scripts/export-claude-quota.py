#!/usr/bin/env python3
"""Optional Claude Code statusline filter. Persist only documented quota aggregates."""
import json
import math
import os
import stat
import sys
import tempfile
import time


def main():
    raw = sys.stdin.buffer.read(65_537)
    if len(raw) > 65_536:
        return 1
    try:
        source = json.loads(raw)
        limits = source.get("rate_limits", {})
        result = {}
        for name in ("five_hour", "seven_day"):
            row = limits.get(name, {})
            used = row.get("used_percentage")
            reset = row.get("resets_at")
            if type(used) in (int, float) and math.isfinite(used) and 0 <= used <= 100:
                entry = {"used_percentage": used}
                if type(reset) in (int, float) and math.isfinite(reset) and 0 < reset < 100_000_000_000:
                    entry["resets_at"] = reset
                result[name] = entry
        if not result:
            return 0
        directory = os.path.expanduser("~/.notchly")
        os.makedirs(directory, mode=0o700, exist_ok=True)
        info = os.lstat(directory)
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            return 1
        fd, temp = tempfile.mkstemp(prefix=".claude-quota-", dir=directory)
        try:
            with os.fdopen(fd, "w") as out:
                json.dump({"observedAt": int(time.time()), "rate_limits": result}, out)
            os.replace(temp, os.path.join(directory, "claude-quota.json"))
        finally:
            if os.path.exists(temp):
                os.unlink(temp)
        print(" ".join(f"{'5h' if key == 'five_hour' else '7d'}: {value['used_percentage']:.0f}%" for key, value in result.items()))
        return 0
    except (AttributeError, TypeError, ValueError, OSError, OverflowError):
        return 1


if __name__ == "__main__":
    sys.exit(main())
