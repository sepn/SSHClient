#!/usr/bin/env bash
# Brings up the docker test sshds, waits for them to accept connections,
# then runs the SSHClientIntegrationTests target. Pass through any extra
# args to xcodebuild (e.g. -only-testing:SSHClientIntegrationTests/SSHServiceConnectionTests/testConnectsWithPasswordAuth).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIM_UDID="${SIM_UDID:-6323BC23-9CB9-470D-ABBA-F50ABD46D4FE}"

echo "==> Bringing up test sshds"
(cd "$REPO_ROOT/test-servers" && docker compose up -d)

wait_for_port() {
  local port="$1"
  for _ in $(seq 1 30); do
    if nc -z 127.0.0.1 "$port" 2>/dev/null; then
      return 0
    fi
    sleep 0.5
  done
  echo "ERROR: 127.0.0.1:$port never opened" >&2
  exit 1
}

echo "==> Waiting for sshd readiness"
wait_for_port 2222
wait_for_port 2223

echo "==> Running integration tests"
xcodebuild \
  -project "$REPO_ROOT/SSHClient/SSHClient.xcodeproj" \
  -scheme SSHClient \
  -sdk iphonesimulator \
  -destination "id=$SIM_UDID" \
  -only-testing:SSHClientIntegrationTests \
  test \
  "$@"
