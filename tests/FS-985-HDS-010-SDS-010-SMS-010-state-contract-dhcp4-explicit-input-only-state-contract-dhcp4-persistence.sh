#!/usr/bin/env bash
# GAMP-ID: RTM-GUARD-CPM-FS-985-HDS-010-SDS-010-SMS-010-STATE-CONTRACT-DHCP4-EXPLICIT-INPUT-ONLY-STATE-CONTRACT-DHCP4-PERSISTENCE-001
# GAMP-SCOPE: software-module-test
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/state-contracts-test.sh"
state_assert_true dhcp4PersistenceContract "state dhcp4 persistence contract"
