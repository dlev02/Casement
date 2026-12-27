#!/bin/bash
# Prints a free TCP port for a test host in this checkout's own block, so parallel worktrees
# (and their agents) never fight over one: each checkout path maps to a block of 10 ports in
# 47900–48899, and the first one nothing is listening on is printed.
#   PORT=$(scripts/test-port.sh)                 # this checkout's first free port
#   PORT=$(scripts/test-port.sh 3)               # skip the block's first 3 (a second host)
# 47820 is the real host, 47821–47829 the PC's firewall range; neither is ever handed out.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
skip=${1:-0}
block=$(( $(printf '%s' "$root" | cksum | cut -d' ' -f1) % 100 ))
base=$(( 47900 + block * 10 ))

exec python3 -I - "$base" "$skip" <<'PY'
import errno, socket, sys

base = int(sys.argv[1])
skip = int(sys.argv[2])


def is_in_use(port: int) -> bool:
    # The host binds every interface, so a listener on any one address is a collision. No
    # SO_REUSEADDR: with it, a wildcard bind succeeds beside a listener on a specific address.
    for family, addr in ((socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::")):
        try:
            with socket.socket(family, socket.SOCK_STREAM) as s:
                if family == socket.AF_INET6:
                    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                s.bind((addr, port))
        except OSError as error:
            if family == socket.AF_INET6 and error.errno == errno.EAFNOSUPPORT:
                continue
            return True
    return False


for offset in range(skip, 10):
    port = base + offset
    if not is_in_use(port):
        print(port)
        sys.exit(0)

print(f"test-port: every port in {base}–{base + 9} is taken", file=sys.stderr)
sys.exit(1)
PY
