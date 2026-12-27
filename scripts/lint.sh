#!/bin/bash
# Repo rules a script can check. The judgement calls are in CODING_STANDARDS.md.
#
#   scripts/lint.sh                 tracked files in the working tree (check.sh and CI)
#   scripts/lint.sh --cached        what's staged (the pre-commit hook)
#   scripts/lint.sh --commits A..B  messages and added lines of those commits (pre-push, CI)
#
# A line that must break a rule on purpose can carry the marker `lint:allow`.
set -euo pipefail
cd "$(dirname "$0")/.."

mode=files
range=
case "${1:-}" in
  --cached) mode=cached ;;
  --commits) mode=commits; range="${2:?--commits needs a range, e.g. origin/main..HEAD}" ;;
  "") ;;
  *) echo "usage: scripts/lint.sh [--cached | --commits A..B]" >&2; exit 2 ;;
esac

exec python3 -I - "$mode" "$range" <<'PY'
import os
import re
import subprocess
import sys

mode, rev_range = sys.argv[1], sys.argv[2]
failures = 0


def report(rule: str, matches: list[str]) -> None:
    global failures
    if not matches:
        return
    failures += 1
    sys.stdout.write(f"\n\u2717 {rule}\n")
    sys.stdout.write("\n".join(matches[:20]) + "\n")


# --- Nothing personal (CLAUDE.md, "Nothing personal in tracked files") --------------------
# Placeholders: tail1234.ts.net, example.ts.net, 100.64.0.x, fd7a:115c:a1e0::x, you@your-pc.
TS_IPV4 = re.compile(r"(^|[^0-9.])100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}($|[^0-9])")
# The range's own edges (tests of the listener's filter) and MagicDNS's fixed address aren't anyone's.
TS_IPV4_OK = re.compile(r"100\.64\.0\.|100\.100\.100\.100|100\.127\.255\.25[45]")
TS_IPV6 = re.compile(r"fd7a:115c:a1e0:[0-9a-fA-F]{1,4}:[0-9a-fA-F]{1,4}")
TAILNET = re.compile(r"[A-Za-z0-9-]+\.ts\.net")
TAILNET_OK = re.compile(r"^(tail1234|example|tailnet|studio|mullvad)\.ts\.net$")
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@(gmail|googlemail|icloud|me|mac|outlook|hotmail|live|yahoo|proton|protonmail)\.(com|me)")
# The owner's own computers and devices go by their first name ("drew-pc", "Drew's iPad Pro",
# "drews-macbook-pro"); examples use made-up ones (Desk-PC, Alex's iPad).
DEVICE_NAME = re.compile(r"drew(['\u2019]?s)?[- ]?(pc|ipad|iphone|mac|macbook|studio|imac|mini)", re.IGNORECASE)


def check_personal(lines: list[str]) -> None:
    ipv4, ipv6, tailnet, email, device = [], [], [], [], []
    for line in lines:
        if "lint:allow" in line:
            continue
        if "100." in line and TS_IPV4.search(line) and not TS_IPV4_OK.search(line):
            ipv4.append(line)
        if "fd7a:" in line and TS_IPV6.search(line):
            ipv6.append(line)
        if ".ts.net" in line:
            names = TAILNET.findall(line)
            if any(not TAILNET_OK.match(name) for name in names):
                tailnet.append(line)
        if "@" in line and EMAIL.search(line):
            email.append(line)
        if "drew" in line.lower() and DEVICE_NAME.search(line):
            device.append(line)
    report("A Tailscale IPv4 address (use 100.64.0.x)", ipv4)
    report("A Tailscale IPv6 address (use fd7a:115c:a1e0::x)", ipv6)
    report("A tailnet name (use tail1234.ts.net or example.ts.net)", tailnet)
    report("A personal email address (use you@your-pc)", email)
    report("A real device's name (use Desk-PC, Alex's iPad)", device)


def spawn_fixed_grep(needles: list[str], pathspecs: list[str], ignore_case: bool = False) -> subprocess.Popen[str]:
    cmd = ["git", "grep", "-z"]
    if mode == "cached":
        cmd.append("--cached")
    cmd.append("-nIFi" if ignore_case else "-nIF")
    for needle in needles:
        cmd.extend(["-e", needle])
    cmd.extend(["--", *pathspecs])
    return subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace")


def read_matches(proc: subprocess.Popen[str]):
    out, err = proc.communicate()
    if proc.returncode not in (0, 1):
        sys.stderr.write(err)
        sys.exit(proc.returncode or 1)
    # git grep -n -z writes path NUL number NUL content LF. Paths can contain LF.
    start = 0
    while start < len(out):
        path_end = out.index("\0", start)
        number_end = out.index("\0", path_end + 1)
        end = out.index("\n", number_end + 1)
        path = out[start:path_end]
        number = out[path_end + 1:number_end]
        content = out[number_end + 1:end]
        yield path, content, f"{path}:{number}:{content}"
        start = end + 1


if mode != "commits":
    # Launch fixed-string git grep scans in parallel; Python applies the exact rules in memory.
    user_docs = [
        "README.md", "PRIVACY.md", "TERMS.md", "SECURITY.md", "CONTRIBUTING.md",
        "WindowsHost/README.md", "docs/releases/*.md",
    ]
    app_swift = [
        "Vantage/*.swift", "VantageHost/*.swift", "Shared/*.swift",
        "VantageWidgets/*.swift", "VantageWatch/*.swift", "Packages/VantageCore/Sources/*.swift",
    ]
    kofi_paths = [
        "Vantage", "VantageHost", "Shared", "VantageWidgets",
        "docs/app-store/metadata", "docs/app-store/review-notes.txt",
    ]
    cs_paths = [
        "WindowsHost/src/*.cs",
        ":!WindowsHost/src/Vantage.SyntheticHost",
        ":!WindowsHost/src/Vantage.Host.Windows.Cli",
    ]

    p_personal = spawn_fixed_grep(["100.", "fd7a:", ".ts.net", "@", "drew"], [".", ":!scripts/lint.sh"], ignore_case=True)
    p_docs = spawn_fixed_grep(["](", 'src="', 'href="', 'srcset="'], user_docs)
    p_swift = spawn_fixed_grep(
        ["prefersPointerLocked", "minimumIncompleteLength", "tccutil", "kSecAttrAccess", "print(", "debugPrint(", "NSLog(", "Host.current()"],
        app_swift,
    )
    p_kofi = spawn_fixed_grep(["kofi", "ko-fi"], kofi_paths, ignore_case=True)
    p_ent = spawn_fixed_grep(
        ["hid.virtual.device", "VantageHost-VirtualHID", "keychain-access-groups"],
        ["VantageHost/VantageHost.entitlements", "Vantage.xcodeproj/project.pbxproj"],
    )
    p_cs = spawn_fixed_grep(["Console.Write", "Console.Error"], cs_paths)

    check_personal([line for _, _, line in read_matches(p_personal)])

    # --- User-facing documents (CLAUDE.md, "User-facing text") ---------------------------
    # Every link and picture that points inside the repository exists. A line inside an HTML
    # comment (a picture still to take) is skipped.
    link_re = re.compile(r'\]\(([^)\s]+)\)|(?:src|href|srcset)="([^"]+)"')
    broken_links = []
    for file_path, text, _ in read_matches(p_docs):
        if "lint:allow" in text or text.lstrip().startswith("<!--"):
            continue
        base_dir = os.path.dirname(file_path) or "."
        for lm in link_re.finditer(text):
            target = lm.group(1) or lm.group(2) or ""
            target = re.split(r"[\s#]", target, maxsplit=1)[0]
            if not target or re.match(r"^(https?:|mailto:)", target):
                continue
            if not os.path.exists(f"{base_dir}/{target}"):
                broken_links.append(f"{file_path} \u2192 {target}")
    report("A link or picture in a user-facing document points at a file that isn't there", broken_links)

    # --- Code rules (docs/guide/*.md say why) --------------------------------------------
    re_pointer_lock = re.compile(r"prefersPointerLocked\s*(:[^=]*)?=\s*true|prefersPointerLocked:\s*Bool\s*\{\s*true")
    re_min_len = re.compile(r"minimumIncompleteLength:\s*[^1 ]|minimumIncompleteLength:\s*1[0-9]")
    re_tccutil = re.compile(r"tccutil")
    re_sec_access = re.compile(r"kSecAttrAccess([^iCG]|$)")
    re_print = re.compile(r"^\s*(print|debugPrint|NSLog)\(")
    re_host_current = re.compile(r"Host\.current\(\)")
    re_cs_console = re.compile(r"^\s*Console\.(Write|Error)")

    m_pointer, m_min_len, m_tcc, m_sec, m_print, m_host = [], [], [], [], [], []
    for file_path, content, line in read_matches(p_swift):
        if "lint:allow" in content or content.lstrip().startswith(("//", "#")):
            continue
        if re_pointer_lock.search(content):
            m_pointer.append(line)
        if file_path.startswith("Packages/VantageCore/Sources/VantageCore/Transport/") and re_min_len.search(content):
            m_min_len.append(line)
        if re_tccutil.search(content):
            m_tcc.append(line)
        if re_sec_access.search(content):
            m_sec.append(line)
        if re_print.search(content):
            m_print.append(line)
        if (file_path.startswith("Vantage/") or file_path.startswith("Shared/")) and re_host_current.search(content):
            m_host.append(line)

    m_kofi = [line for _, content, line in read_matches(p_kofi) if "lint:allow" not in content]
    m_hid, m_keychain = [], []
    for file_path, content, line in read_matches(p_ent):
        if "lint:allow" in content:
            continue
        if "hid.virtual.device" in content or "VantageHost-VirtualHID" in content:
            m_hid.append(line)
        if file_path == "VantageHost/VantageHost.entitlements" and "keychain-access-groups" in content:
            m_keychain.append(line)
    m_cs = []
    for _, content, line in read_matches(p_cs):
        if "lint:allow" not in content and re_cs_console.search(content):
            m_cs.append(line)

    report("Pointer lock is asked for only while the device shows no picture, never unconditionally (docs/guide/input.md)", m_pointer)
    report("MessageChannel must read with minimumIncompleteLength: 1 (CLAUDE.md, Transport)", m_min_len)
    report("Never run tccutil from the app (docs/guide/mac-host.md, setup window)", m_tcc)
    report("Never change a Keychain item's access rules: kSecAttrAccess raises a system dialog (CLAUDE.md)", m_sec)
    report("The donation link lives only on GitHub: App Review 3.1.1 (docs/guide/releases.md)", m_kofi)
    report("Log through os.Logger, not print (shared guide: diagnostics)", m_print)
    report("The client never calls Host.current(): it can block on DNS (docs/guide/mac-client.md)", m_host)
    report("The virtual HID entitlement needs a profile, so it lives only in VantageHost-VirtualHID.entitlements, applied by the scripts that have one (docs/guide/releases.md)", m_hid)
    report("Casement Host's Keychain group (Apple Account pairing) needs a profile too, so it lives only in VantageHost-VirtualHID.entitlements (docs/guide/releases.md)", m_keychain)
    report("Log through ILogger, not the console, in the Windows host's libraries and app", m_cs)
else:
    # --- Commits: messages and the lines they add ------------------------------------------
    p_msgs = subprocess.Popen(["git", "log", "--format=%h %B", rev_range], stdout=subprocess.PIPE, text=True, errors="replace")
    p_diff = subprocess.Popen(
        ["git", "log", "-p", "--no-merges", "--format=commit %h", rev_range, "--", ".", ":!scripts/lint.sh"],
        stdout=subprocess.PIPE, text=True, errors="replace",
    )
    msg_out, _ = p_msgs.communicate()
    diff_out, _ = p_diff.communicate()
    if p_msgs.returncode or p_diff.returncode:
        sys.exit(p_msgs.returncode or p_diff.returncode)

    ai_re = re.compile(r"co-authored-by|generated (with|by)|claude|anthropic", re.IGNORECASE)
    ai_hits = [
        f"{idx}:{line}"
        for idx, line in enumerate(msg_out.splitlines(), start=1)
        if ai_re.search(line) and "lint:allow" not in line
    ]
    report('No AI attribution in commit messages (CLAUDE.md, "Never name Claude")', ai_hits)

    added = []
    commit_sha = ""
    file_path = ""
    for line in diff_out.splitlines():
        if line.startswith("commit "):
            commit_sha = line.split(" ", 1)[1]
        elif line.startswith("+++ "):
            file_path = line[6:]
        elif line.startswith("+") and not line.startswith("+++"):
            added.append(f"{commit_sha} {file_path}: {line[1:]}")
    check_personal(added)

if failures > 0:
    sys.stderr.write(f"\n{failures} rule(s) broken. Fix them, or mark a deliberate line with lint:allow.\n")
    sys.exit(1)
suffix = f" {rev_range}" if rev_range else ""
sys.stdout.write(f"lint: ok ({mode}{suffix})\n")
PY
