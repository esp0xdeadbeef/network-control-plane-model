#!/usr/bin/env bash
# GAMP-ID: RTM-GUARD-CPM-STATE-CONTRACT-RELATED-SERVICE-PERSISTENCE-001
# GAMP-SCOPE: software-module-test
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/state-contracts-test.sh"
state_assert_true relatedServicePersistenceContract "state related service persistence contract"
