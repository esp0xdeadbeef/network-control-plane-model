#!/usr/bin/env bash
# GAMP-ID: RTM-GUARD-CPM-FS-860-HDS-010-SDS-010-SMS-020-STATE-CONTRACT-DHCPV6-REQUIRED-ROOT-FAILS-001
# GAMP-SCOPE: software-module-test
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/state-contracts-test.sh"
state_assert_fails missingDhcpv6PersistenceRootThrows 'statePolicy\.persistence\.root' "state dhcpv6 persistence required root diagnostic"
