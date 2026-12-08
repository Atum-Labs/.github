#!/usr/bin/env bash
#
# test-verify-pr-signatures.sh — Self-test for verify-pr-signatures.sh.
#
# Runs the check against a stub `gh` that serves canned PR commits, so it needs
# no network and no token. The main case is a commit whose message is far
# larger than a pipe buffer: the check once printed the subject with
# `jq ... | head -1`, `head` exited before `jq` finished writing, `jq` failed
# with "writing output failed: Broken pipe", and `set -o pipefail` stopped the
# whole check at random on PRs with long squash messages.
#
# Usage: ssh-policy/test-verify-pr-signatures.sh
#
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CHECK="${SCRIPT_DIR}/verify-pr-signatures.sh"

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

passed=0
failed=0

# A stub gh: the PR commit list comes from $STUB_COMMITS (a JSON array), and
# every per-commit lookup reports an unverified signature, which the check
# turns into a plain FAIL line without needing ssh-keygen or a real key.
mkdir -p "${tmpdir}/bin"
cat > "${tmpdir}/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
args="$*"
case "$args" in
  *"/pulls/"*"/commits"*)
    jq -r '.[] | @base64' "$STUB_COMMITS"
    ;;
  *"/commits/"*)
    echo '{"verified":false,"reason":"unsigned","signature":null}'
    ;;
  *)
    echo "stub gh: unexpected call: $args" >&2
    exit 99
    ;;
esac
STUB
chmod +x "${tmpdir}/bin/gh"
: > "${tmpdir}/allowed_signers"

# run_check <commits-json-file>: runs the check, leaves output in $out and the
# exit code in $rc.
run_check() {
  rc=0
  out=$(STUB_COMMITS="$1" PATH="${tmpdir}/bin:${PATH}" \
    "$CHECK" Atum-Labs/example 1 "${tmpdir}/allowed_signers" 2>&1) || rc=$?
}

# expect <name> <command...>: passes when the command succeeds.
expect() {
  local name="$1"; shift
  if "$@"; then
    passed=$((passed + 1))
    echo "ok   - ${name}"
  else
    failed=$((failed + 1))
    echo "FAIL - ${name}"
    echo "$out" | sed 's/^/       /' | head -20
  fi
}

contains() { grep -qF -- "$1" <<<"$out"; }
lacks() { ! grep -qF -- "$1" <<<"$out"; }

# Case 1: a ~1 MB message, well over a pipe buffer (64 KB on Linux). The CI
# failure came from a 42 KB message; on macOS 72 KB is not enough to lose the
# race but 1 MB loses it every time. Run it several times, because the failure
# is a race.
subject="feat(fuzz): a subject line before a very long body"
body=$(head -c 1000000 /dev/zero | tr '\0' 'x' | fold -w 100)
jq -n --arg msg "${subject}"$'\n\n'"${body}" '[
  {sha: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
   author: {login: "someone"}, committer: {login: "someone"},
   commit: {message: $msg}}
]' > "${tmpdir}/long.json"
msg_bytes=$(jq -r '.[0].commit.message' "${tmpdir}/long.json" | wc -c | tr -d ' ')
[ "$msg_bytes" -gt 65536 ] || { echo "fixture too small: ${msg_bytes} bytes" >&2; exit 1; }

for i in 1 2 3 4 5; do
  run_check "${tmpdir}/long.json"
  expect "long message (${msg_bytes} bytes), run ${i}: exits 1 for the unsigned commit, not on a pipe error" \
    test "$rc" -eq 1
  expect "long message, run ${i}: prints only the subject" contains "--- aaaaaaaa: ${subject}"
  expect "long message, run ${i}: reaches the signature check" contains "FAIL: not verified (unsigned)"
  expect "long message, run ${i}: no broken pipe" lacks "Broken pipe"
done

# Case 2: an empty message prints an empty subject, not "null".
jq -n '[
  {sha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
   author: {login: "someone"}, committer: {login: "someone"},
   commit: {message: ""}}
]' > "${tmpdir}/empty.json"
run_check "${tmpdir}/empty.json"
expect "empty message: exits 1 for the unsigned commit" test "$rc" -eq 1
expect "empty message: no \"null\" subject" lacks "--- bbbbbbbb: null"

# Case 3: GitHub merge commits are still skipped, with a long message.
jq --arg c web-flow '.[0].committer.login = $c' "${tmpdir}/long.json" > "${tmpdir}/merge.json"
run_check "${tmpdir}/merge.json"
expect "web-flow merge commit with a long message: skipped, exit 0" test "$rc" -eq 0
expect "web-flow merge commit: SKIP line" contains "SKIP (GitHub merge commit)"

echo ""
echo "${passed} passed, ${failed} failed"
[ "$failed" -eq 0 ]
