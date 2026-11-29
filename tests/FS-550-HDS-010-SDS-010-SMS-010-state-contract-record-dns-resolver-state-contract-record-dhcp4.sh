#!/usr/bin/env bash
# GAMP-ID: RTM-GUARD-CPM-FS-550-HDS-010-SDS-010-SMS-010-STATE-CONTRACT-RECORD-DNS-RESOLVER-STATE-CONTRACT-RECORD-DHCP4-001
# GAMP-SCOPE: software-module-test
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/state-contracts-test.sh"
state_assert_true dhcp4OperationalRecordContract "state dhcp4 operational record contract"
