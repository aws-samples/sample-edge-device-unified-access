#!/usr/bin/env bash
# Static checks for the sample scripts: bash syntax and ShellCheck (warning level).
# Usage: bash tests/run-tests.sh
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
scripts=$(find remote-access monitoring tests -name '*.sh' | sort)

echo "==> bash -n"
for f in $scripts; do
  if bash -n "$f"; then echo "  ok    $f"; else echo "  FAIL  $f"; fail=1; fi
done

echo "==> shellcheck -S warning"
if command -v shellcheck >/dev/null 2>&1; then
  # shellcheck disable=SC2086
  if shellcheck -S warning $scripts; then echo "  ok    no warnings"; else fail=1; fi
else
  echo "  skip  shellcheck not installed (pip install shellcheck-py==0.11.0.1)"
fi

echo "==> no hard-coded AWS account IDs or access keys"
# 111122223333 / 123456789012 are the placeholder account IDs used in AWS documentation
# shellcheck disable=SC2086
if grep -nE '\b[0-9]{12}\b|AKIA[0-9A-Z]{16}' $scripts | grep -vE '111122223333|123456789012'; then
  fail=1
else
  echo "  ok"
fi

exit $fail
