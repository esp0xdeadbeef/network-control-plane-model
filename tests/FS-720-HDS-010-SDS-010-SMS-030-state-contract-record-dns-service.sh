#!/usr/bin/env bash
# GAMP-ID: RTM-GUARD-CPM-FS-720-HDS-010-SDS-010-SMS-030-STATE-CONTRACT-RECORD-DNS-SERVICE-001
# GAMP-SCOPE: software-module-test
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/state-contracts-test.sh"
state_assert_true dnsServiceOperationalRecordContract "state dns service operational record contract"
