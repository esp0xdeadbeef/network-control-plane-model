#!/usr/bin/env bash
# GAMP-ID: RTM-GUARD-CPM-FS-870-HDS-010-SDS-010-SMS-020-STATE-CONTRACT-EPHEMERAL-SUMMARY-001
# GAMP-SCOPE: software-module-test
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/state-contracts-test.sh"
state_assert_true persistentSummaryNotEphemeral "state persistence summary is explicit"
