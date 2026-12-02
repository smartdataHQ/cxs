#!/usr/bin/env python3
"""Compare digests (sha expiry_ms key) of a frozen replica and a restarted primary.
Exit 0 only if no replica key is missing (unless it has since expired) and no
key present on both differs in value or expiry."""
import sys
def load(p):
    d = {}
    for line in open(p, encoding="utf-8", errors="surrogateescape"):
        sha, exp, key = line.rstrip("\n").split(" ", 2)
        d[key] = (sha, int(exp))
    return d
replica, primary, now_ms = load(sys.argv[1]), load(sys.argv[2]), int(sys.argv[3])
missing = [k for k, (_, e) in replica.items() if k not in primary and not (0 < e <= now_ms)]
expired = sum(1 for k, (_, e) in replica.items() if k not in primary and 0 < e <= now_ms)
changed = [k for k in replica.keys() & primary.keys() if replica[k] != primary[k]]
extra = len(primary.keys() - replica.keys())
print(f"replica {len(replica)} primary {len(primary)}: missing {len(missing)} changed {len(changed)} "
      f"expired-since {expired} only-on-primary {extra}")
for k in (missing + changed)[:10]:
    print("  ", "MISSING" if k in missing else "CHANGED", k[:100])
sys.exit(1 if missing or changed else 0)
