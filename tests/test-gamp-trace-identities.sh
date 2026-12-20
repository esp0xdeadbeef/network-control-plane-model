#!/usr/bin/env bash
# GAMP-ID: FS-981-HDS-010-SDS-010-SMS-070
# GAMP-SCOPE: construction-test
#
# A trace-bound test file name and its GAMP-ID header must name the same chain,
# and no trace-bound test may carry an abbreviated FS-NNN... identifier in its
# content. Missing headers and non-full legacy headers are metadata warnings and
# are intentionally not rejected here.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "${repo_root}" <<'PY'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
trace = re.compile(r"^(FS-\d{3}-HDS-\d{3}-SDS-\d{3}-SMS-\d{3})")
id_line = re.compile(r"^# GAMP-ID:\s*(FS-\d{3}-HDS-\d{3}-SDS-\d{3}-SMS-\d{3})(.*)$")
issues = []
for path in sorted((root / "tests").rglob("*.sh")):
    if path.is_symlink() or not path.is_file():
        continue
    match = trace.match(path.name)
    if not match:
        continue
    expected = match.group(1)
    rel = path.relative_to(root)
    text = path.read_text(errors="ignore")
    for line in text.splitlines():
        if line.startswith("# GAMP-ID:"):
            header = id_line.match(line)
            if header:
                actual, suffix = header.group(1), header.group(2)
                if actual != expected:
                    issues.append(f"{rel}: GAMP-ID {actual} does not match filename {expected}")
                if suffix.startswith("/"):
                    issues.append(f"{rel}: GAMP-ID uses an abbreviated list suffix: {line}")
            break
    if re.search(r"FS-\d{3}\.\.\.", text):
        issues.append(f"{rel}: abbreviated trace ID in content")

if issues:
    for issue in issues:
        print(f"FAIL trace-identities: {issue}", file=sys.stderr)
    sys.exit(1)
print("PASS trace-identities: GAMP-ID headers match filenames and no abbreviated trace IDs remain")
PY
