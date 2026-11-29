#!/usr/bin/env bash
# GAMP-ID: FS-483
# GAMP-SCOPE: software-module-test
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/state-contracts-test.sh"
state_assert_true relatedServicePersistenceContract "state related service persistence contract"
