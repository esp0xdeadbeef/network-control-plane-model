#!/usr/bin/env bash
# GAMP-ID: RTM-GUARD-CPM-FS-890-HDS-010-SDS-010-SMS-010-STATE-CONTRACT-RECORD-REQUIRED-ROOT-FAILS-001
# GAMP-SCOPE: software-module-test
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/state-contracts-test.sh"
state_assert_fails missingRecordRootThrows 'statePolicy\.operationalRecords\.root' "state operational records required root diagnostic"
