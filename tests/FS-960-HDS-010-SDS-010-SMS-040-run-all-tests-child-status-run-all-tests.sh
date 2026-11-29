#!/usr/bin/env bash
# GAMP-ID: RTM-GUARD-CPM-FS-960-HDS-010-SDS-010-SMS-040-RUN-ALL-TESTS-CHILD-STATUS-RUN-ALL-TESTS-001
# Shim for the two repositories that documented `bash tests/run.sh`. Same reason as
# `run-all-tests.sh`: one implementation in `tests/test.sh`, this file forwards.
set -euo pipefail
exec bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test.sh" "$@"
