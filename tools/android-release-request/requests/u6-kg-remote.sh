#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Retained verbs use the installed H and the same token-owned mutation fence.
set -euo pipefail
exec /usr/bin/python3 -I -S -B -c '
import hashlib, os, re, stat, sys
from pathlib import Path

work, digest, token, verb, *args = sys.argv[1:]
if not re.fullmatch(r"[0-9a-f]{64}", digest) or not re.fullmatch(r"[0-9a-f]{32}", token):
    raise SystemExit(64)
path = Path(work) / "r38-bin" / ("unit-" + digest + ".py")
fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
with os.fdopen(fd, "rb") as source:
    mode = os.fstat(source.fileno()).st_mode
    if not stat.S_ISREG(mode):
        raise SystemExit(65)
    data = source.read()
if hashlib.sha256(data).hexdigest() != digest:
    raise SystemExit(65)
ns = {"__name__": "sealed_host", "__file__": str(path)}
exec(compile(data, str(path), "exec"), ns)
host = ns["Host"](work, token)
if verb in ("lock-acquire", "build-receipt-write"):
    cgroup = Path("/proc/self/cgroup").read_text().strip()
    if cgroup != "0::" + host.cgroup_name("m-" + verb):
        raise SystemExit(64)
    ns["invoke"](host, "fenced", [verb, "--", verb, *args])
elif verb in ("lock-check", "lock-show", "lock-release", "build-receipt-check"):
    ns["invoke"](host, verb, args)
else:
    raise SystemExit(64)
' "$@"
