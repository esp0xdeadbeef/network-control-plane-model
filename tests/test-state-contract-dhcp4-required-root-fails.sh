#!/usr/bin/env bash
# GAMP-ID: RTM-GUARD-CPM-STATE-CONTRACT-DHCP4-REQUIRED-ROOT-FAILS-001
# GAMP-SCOPE: software-module-test
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/state-contracts-test.sh"
state_assert_fails missingPersistenceRootThrows 'statePolicy\.persistence\.root' "state persistence required root diagnostic"
