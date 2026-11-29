#!/usr/bin/env bash
# GAMP-ID: FS-800-HDS-030-SDS-020-SMS-030
# GAMP-SCOPE: software-module-test
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/state-contracts-test.sh"
state_assert_true explicitEphemeralContract "state explicit ephemeral contract"
