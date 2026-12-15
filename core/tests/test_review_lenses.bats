#!/usr/bin/env bats
# Review lenses and the findings ledger (v0.12.3). A large change is reviewed by several fresh reviewers at once,
# each through one lens, their findings merged; every window's branch carries a ledger of the findings earlier
# reviews counted, so a re-review checks those first and hunts fresh only in what changed since.

bats_require_minimum_version 1.5.0

setup() {
  DAEDALUS_HOME="$BATS_TEST_TMPDIR/dae"
  mkdir -p "$DAEDALUS_HOME/core/agents" "$DAEDALUS_HOME/target/thing"
  SRC="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  cp "$SRC/lib.sh" "$SRC/gates.sh" "$SRC/manifest-append.py" "$SRC/refute.sh" "$SRC/fingerprint.sh" "$SRC/agentdef.py" \
     "$SRC/refute-pitfalls.py" "$SRC/pitfall-inject.py" "$SRC/verifylib.py" "$SRC/leaselib.py" "$SRC/call-agent.sh" \
     "$SRC/call_agent.py" "$SRC/distcheck.py" "$SRC/review-lenses.py" "$DAEDALUS_HOME/core/"
  cp "$SRC/agents/refuter.md" "$DAEDALUS_HOME/core/agents/"
  export DAEDALUS_HOME
  export CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR"; mkdir -p "$BATS_TEST_TMPDIR/sessions"
  printf 'target/\nvault/\nstate/\nworktrees/\nconfig.yaml\n__pycache__/\n*.pyc\n' > "$DAEDALUS_HOME/.gitignore"
  git init -q -b main "$DAEDALUS_HOME"
  git -C "$DAEDALUS_HOME" add -A
  git -C "$DAEDALUS_HOME" -c user.email=t@x -c user.name=t commit -q -m fixture
  T="$DAEDALUS_HOME/target/thing"
  echo "marker" > "$T/marker.txt"
  git init -q -b main "$T"; git -C "$T" add -A; git -C "$T" -c user.email=t@x -c user.name=t commit -q -m i
  git -C "$T" checkout -q -b lease/03
  STUB="$BATS_TEST_TMPDIR/stub"; mkdir -p "$STUB"
  stub_claude
}

# write_config [verify-lines] — lenses at 50 lines or 10 files, so a fixture can be large without being slow.
write_config() {
  cat > "$DAEDALUS_HOME/config.yaml" <<EOF
target:
  repo: https://example.com/thing.git
  branch: main
gates:
  - true
verify:
  refute: true
  lens_lines: 50
  lens_files: 10
${1:-}
EOF
}

# stub_claude — the reviewer. Each call reads its prompt, finds its lens ("Your lens: <name>", else "all"), saves
# the prompt as prompt-<lens>-<n>, and prints out-<lens> (or out-all, or a bare STANDS). sleep-<lens> makes that
# lens hang past the timeout; fail-<lens> holding N makes that lens's first N calls fail as an outage does (the tool's
# error line on stderr, exit 1).
stub_claude() {
  cat > "$STUB/claude" <<STUB
#!/usr/bin/env bash
p="\$(mktemp)"; cat > "\$p"
lens="\$(sed -n 's/^Your lens: \([a-z0-9_]*\)\..*/\1/p' "\$p" | head -1)"; lens="\${lens:-all}"
n=1; while [ -e "$STUB/prompt-\$lens-\$n" ]; do n=\$((n + 1)); done
cp "\$p" "$STUB/prompt-\$lens-\$n"
[ -f "$STUB/sleep-\$lens" ] && sleep "\$(cat "$STUB/sleep-\$lens")"
if [ -f "$STUB/fail-\$lens" ] && [ "\$n" -le "\$(cat "$STUB/fail-\$lens")" ]; then
  printf 'API Error: 503 upstream is unavailable\n' >&2; exit 1
fi
if [ -f "$STUB/out-\$lens" ]; then cat "$STUB/out-\$lens"
elif [ -f "$STUB/out-all" ]; then cat "$STUB/out-all"
else printf 'Searched everything.\n\nVERDICT: STANDS\n'; fi
STUB
  chmod +x "$STUB/claude"
}

gates() { PATH="$STUB:$PATH" run bash "$DAEDALUS_HOME/core/gates.sh"; }
run_id() { printf '%s\n' "$output" | sed -n 's/^.*run-id: //p' | tail -1; }
small_change() { printf 'one\n' >> "$T/marker.txt"; }
large_change() { seq 1 120 > "$T/big.txt"; }
count_prompts() { ls "$STUB" | grep -c "^prompt-${1}-" || true; }

# lease_for <nn> [promoted-count] — a lease this session holds, so my-lease names it; a leased session's gates run in
# its window's checkout, so T moves there (once).
lease_for() {
  export DAEDALUS_SESSION_ID=s-lens
  mkdir -p "$DAEDALUS_HOME/state/leases" "$DAEDALUS_HOME/worktrees/$1"
  [ -d "$DAEDALUS_HOME/worktrees/$1/thing" ] || cp -R "$DAEDALUS_HOME/target/thing" "$DAEDALUS_HOME/worktrees/$1/thing"
  T="$DAEDALUS_HOME/worktrees/$1/thing"
  python3 - "$DAEDALUS_HOME/state/leases/$1.json" "${2:-0}" <<'PY'
import json, sys
out, n = sys.argv[1], int(sys.argv[2])
json.dump({"lease": out.rsplit("/", 1)[1][:2], "session_id": "s-lens", "created": "2026-10-19T09:00:00",
           "promoted": ["p%d" % i for i in range(n)], "branch": "lease/03"}, open(out, "w"))
PY
}

# staged_fixture — what the staging-branch tests (PROP-048 cause 1) build, in the primary checkout $T: a staging branch
# `next` cut from main with a 120-line file committed on it (a large release already staged); a bare clone of it as
# `origin`, so origin/main and origin/next both resolve; the window's branch lease/03 cut from next, with one 3-line
# commit on top. Against trunk that branch is 123 lines in 2 files; against the staging branch it is 3 lines in 1.
staged_fixture() {
  git -C "$T" checkout -q -b next main
  seq 1 120 > "$T/staged.txt"
  git -C "$T" add -A; git -C "$T" -c user.email=t@x -c user.name=t commit -q -m staged
  git clone -q --bare "$T" "$BATS_TEST_TMPDIR/origin.git"
  git -C "$T" remote add origin "$BATS_TEST_TMPDIR/origin.git"
  git -C "$T" fetch -q origin
  git -C "$T" checkout -q -B lease/03 next
  printf 'a\nb\nc\n' >> "$T/marker.txt"
  git -C "$T" add -A; git -C "$T" -c user.email=t@x -c user.name=t commit -q -m small
}

@test "PROP-048 cause 1: with promote.commits_must_be_on set, a small branch on top of a large staged release is reviewed as small, by one reviewer, against the staging branch" {
  write_config "$(printf 'promote:\n  commits_must_be_on: next')"; staged_fixture
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'review: one reviewer' || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'against origin/next' || { echo "$output"; return 1; }
  [ "$(count_prompts all)" -eq 1 ]
  grep -q 'marker.txt' "$STUB/prompt-all-1"
  if grep -q 'staged.txt' "$STUB/prompt-all-1"; then echo "the staged release's file is in the diff"; return 1; fi
  grep -q '^## Diff against origin/next$' "$STUB/prompt-all-1"
}

@test "without promote.commits_must_be_on the same branch is reviewed against trunk, by the lenses, as in v0.13.0" {
  write_config; staged_fixture
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'review: [0-9]* lenses' || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'against origin/main' || { echo "$output"; return 1; }
  ls "$STUB" | grep -q '^prompt-' && grep -q 'staged.txt' "$(ls "$STUB"/prompt-* | head -1)"
}

@test "a staging branch the checkout does not have stops the review: exit 2, the sentence names promote.commits_must_be_on, no reviewer starts" {
  write_config "$(printf 'promote:\n  commits_must_be_on: ghost')"; staged_fixture
  gates
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'config promote.commits_must_be_on names ghost, but this checkout has no origin/ghost' || { echo "$output"; return 1; }
  if ls "$STUB" | grep -q '^prompt-'; then echo "a reviewer started though the staging branch does not resolve"; return 1; fi
}

@test "a small change gets one reviewer, and the run says so and why" {
  write_config; small_change
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(count_prompts all)" -eq 1 ]
  ! grep -q '^Your lens:' "$STUB/prompt-all-1"
  printf '%s\n' "$output" | grep -q 'review: one reviewer — the change is small (1 line in 1 file' || { echo "$output"; return 1; }
}

@test "a large change gets one reviewer per lens, run in parallel, each told its lens; their findings are merged with duplicates made one, one reviewer's labels kept" {
  write_config; large_change
  # Two lenses find the same defect at the same place with different labels; one finds something else.
  printf '### F1 — big.txt:7 — hypothetical — in scope — LOW — reach: user\nWhat is wrong: the trust view.\nInput: x.\nHow to confirm: y.\n\nVERDICT: STANDS\n' > "$STUB/out-trust"
  printf '### F1 — big.txt:7 — observed — in scope — HIGH — reach: user\nWhat is wrong: the failure view.\nInput: x.\nHow to confirm: y.\n\n### F2 — big.txt:9 — hypothetical — out of scope — LOW — reach: user\nWhat is wrong: other.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-failure"
  gates
  [ "$status" -ne 0 ]
  for l in criteria trust upgrade failure; do
    [ "$(count_prompts "$l")" -eq 1 ] || { echo "lens $l: $(ls "$STUB")"; return 1; }
  done
  [ "$(count_prompts all)" -eq 0 ]
  printf '%s\n' "$output" | grep -q 'review: 4 lenses (criteria, trust, upgrade, failure) — the change is large (120 lines in 1 file against main; lenses from 50 lines or 10 files)' || { echo "$output"; return 1; }
  id="$(run_id)"; m="$DAEDALUS_HOME/vault/evidence/$id-review.md"
  [ -f "$m" ]
  # One finding at big.txt:7, with one reviewer's labels, naming both lenses; the other kept.
  [ "$(grep -c '^### F[0-9]* — big.txt:7 ' "$m")" -eq 1 ] || { cat "$m"; return 1; }
  # PROP-048: the merged finding carries the labels of one reviewer (the failure lens, whose finding counts), whole.
  grep -q '^### F[0-9]* — big.txt:7 — observed — in scope — HIGH — reach: user — found by: trust, failure' "$m" || { cat "$m"; return 1; }
  if grep -q '^### F[0-9]* — big.txt:7 — hypothetical' "$m"; then echo "the merged finding at big.txt:7 took the hypothetical reviewer's labels"; cat "$m"; return 1; fi
  grep -q 'the trust view' "$m"; grep -q 'the failure view' "$m"
  grep -q '^### F[0-9]* — big.txt:9 — hypothetical — out of scope — LOW' "$m"
  # Each lens's own review is kept and manifested beside the merged one.
  for l in criteria trust upgrade failure; do
    [ -f "$DAEDALUS_HOME/vault/evidence/$id-lens-$l-review.md" ] || { ls "$DAEDALUS_HOME/vault/evidence"; return 1; }
    grep -qF "$DAEDALUS_HOME/vault/evidence/$id-lens-$l-review.md" "$DAEDALUS_HOME/vault/evidence/.manifest"
  done
  grep -qF "$m" "$DAEDALUS_HOME/vault/evidence/.manifest"
  [ "$(grep -c '"result": "FAIL"' "$DAEDALUS_HOME/state/evidence/$id/run.json")" -eq 1 ]
  # The verdict re-read from the merged file is the run's.
  run bash "$DAEDALUS_HOME/core/refute.sh" --verdict-of "$m"
  [ "$status" -eq 1 ]
}

# lens_out <lens> <heading-rest> [<second-heading-rest>] — the stub reviewer for <lens> reports one finding (two with a
# second heading), the rubric and VERDICT: STANDS (as each reviewer's own file did in the field).
lens_out() {
  local f="$STUB/out-$1"
  printf '### F1 — %s\nWhat is wrong: the %s view of it.\nInput: x.\nHow to confirm: y.\n\n' "$2" "$1" > "$f"
  if [ -n "${3:-}" ]; then
    printf '### F2 — %s\nWhat is wrong: the %s view of something else.\nInput: x.\nHow to confirm: y.\n\n' "$3" "$1" >> "$f"
  fi
  printf 'Correctness: PASS\n\nVERDICT: STANDS\n' >> "$f"
}

# merged_review — the path of the merged review after a run.
merged_review() { ls -t "$DAEDALUS_HOME"/vault/evidence/*[0-9a-f]-review.md | grep -v -- '-lens-' | head -1; }

@test "PROP-048 A1 (run 20261104-183340-34c642): four reviewers, none of whose finding counts alone, merge to STANDS with one live check" {
  lease_for 03; write_config; large_change
  lens_out criteria 'CHANGELOG.md:8 — plausible — in scope — MEDIUM — reach: user — live-only'
  lens_out trust    'CHANGELOG.md:8 — plausible — in scope — MEDIUM — reach: none'
  lens_out upgrade  'CHANGELOG.md:8 — observed — in scope — LOW — reach: user'
  lens_out failure  'CHANGELOG.md:8 — plausible — in scope — MEDIUM — reach: user — live-only'
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  m="$(merged_review)"
  [ "$(grep -c '^### F' "$m")" -eq 1 ] || { cat "$m"; return 1; }
  grep -q '^### F1 — CHANGELOG.md:8 — plausible — in scope — MEDIUM — reach: user — live-only — found by: criteria, trust, upgrade, failure$' "$m" || { cat "$m"; return 1; }
  printf '%s\n' "$output" | grep -q '1 live check' || { echo "$output"; return 1; }
  python3 -c "
import json,sys; f=json.load(open(sys.argv[1]))['findings']
assert [x['status'] for x in f]==['live check'], f" "$DAEDALUS_HOME/state/review-ledger/03.json"
}

@test "PROP-048 A2 (20261104-185405-f85121): MEDIUM and reach user from a live-only reviewer, observed from LOW reviewers — STANDS" {
  write_config; large_change
  lens_out criteria 'CHANGELOG.md:8 — plausible — in scope — LOW — reach: none — live-only'
  lens_out trust    'CHANGELOG.md:8 — plausible — in scope — MEDIUM — reach: user — live-only'
  lens_out upgrade  'CHANGELOG.md:8 — observed — in scope — LOW — reach: none'
  lens_out failure  'CHANGELOG.md:8 — observed — in scope — LOW — reach: none — live-only'
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^### F1 — CHANGELOG.md:8 — plausible — in scope — MEDIUM — reach: user — live-only — found by: ' "$(merged_review)" || { cat "$(merged_review)"; return 1; }
}

@test "PROP-048 A3 (20261112-074710-17d78c): a trust flag from a hypothetical out-of-scope finding does not attach to another reviewer's plausible in-scope one — STANDS" {
  write_config; large_change
  lens_out upgrade 'pkg/brief.py:306 — hypothetical — out of scope — MEDIUM — reach: none — trust'
  lens_out failure 'pkg/brief.py:306 — plausible — in scope — MEDIUM — reach: none'
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  m="$(merged_review)"
  grep -q '^### F1 — pkg/brief.py:306 — plausible — in scope — MEDIUM — reach: none — found by: upgrade, failure$' "$m" || { cat "$m"; return 1; }
}

@test "PROP-048 A4 (20261118-114317-5b6c32): one reviewer's second finding at the same line does not lend its flag to the first — STANDS" {
  write_config; large_change
  lens_out criteria 'pkg/cli.py:4758 — plausible — in scope — MEDIUM — reach: none'
  lens_out trust    'pkg/cli.py:4758 — plausible — in scope — MEDIUM — reach: none' \
                    'pkg/cli.py:4758 — hypothetical — out of scope — LOW — reach: none — trust'
  lens_out upgrade  'pkg/cli.py:4758 — plausible — in scope — MEDIUM — reach: none'
  lens_out failure  'pkg/cli.py:4758 — plausible — in scope — MEDIUM — reach: none'
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  m="$(merged_review)"
  [ "$(grep -c '^### F' "$m")" -eq 1 ] || { cat "$m"; return 1; }
  grep -q '^### F1 — pkg/cli.py:4758 — plausible — in scope — MEDIUM — reach: none — found by: criteria, trust, upgrade, failure$' "$m" || { cat "$m"; return 1; }
}

@test "PROP-048 A5 (20261205-095753-2d7f94): the one reviewer that meets the bar marked it live-only — STANDS, a live check" {
  write_config; large_change
  lens_out upgrade 'pkg/dup.py:186-200 — plausible — in scope — MEDIUM — reach: user — live-only'
  lens_out failure 'pkg/dup.py:186-200 — hypothetical — out of scope — LOW — reach: none'
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  m="$(merged_review)"
  grep -q '^### F1 — pkg/dup.py:186-200 — plausible — in scope — MEDIUM — reach: user — live-only — found by: upgrade, failure$' "$m" || { cat "$m"; return 1; }
  printf '%s\n' "$output" | grep -q '1 live check' || { echo "$output"; return 1; }
}

@test "PROP-048 A6 (20261214-072311-119ed3): in scope and MEDIUM from one reviewer, reach user from another — STANDS" {
  write_config; large_change
  lens_out criteria 'CHANGELOG.md:8 — observed — out of scope — LOW — reach: user — live-only'
  lens_out trust    'CHANGELOG.md:8 — observed — out of scope — LOW — reach: none — live-only'
  lens_out upgrade  'CHANGELOG.md:8 — observed — in scope — MEDIUM — reach: none'
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  m="$(merged_review)"
  grep -q '^### F1 — CHANGELOG.md:8 — observed — in scope — MEDIUM — reach: none — found by: criteria, trust, upgrade$' "$m" || { cat "$m"; return 1; }
}

@test "control: a finding that counts by one reviewer's own labels still refutes after the merge, with that reviewer's labels" {
  write_config; large_change
  lens_out criteria 'a.py:3 — observed — in scope — MEDIUM — reach: user'
  lens_out trust    'a.py:3 — hypothetical — out of scope — LOW — reach: none'
  gates
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  grep -q '^### F1 — a.py:3 — observed — in scope — MEDIUM — reach: user — found by: criteria, trust$' "$(merged_review)" || { cat "$(merged_review)"; return 1; }
}

@test "control: two reviewers that each count produce one finding" {
  write_config; large_change
  lens_out criteria 'a.py:3 — observed — in scope — MEDIUM — reach: user'
  lens_out trust    'a.py:3 — plausible — in scope — HIGH — reach: routine'
  gates
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  m="$(merged_review)"
  [ "$(grep -c '^### F' "$m")" -eq 1 ] || { cat "$m"; return 1; }
  grep -q '^### F1 — a.py:3 — plausible — in scope — HIGH — reach: routine — found by: criteria, trust$' "$m" || { cat "$m"; return 1; }
}

@test "large: all lenses STAND with nothing counted, the run stands; the lenses run at the same time" {
  write_config; large_change
  for l in criteria trust upgrade failure; do echo 2 > "$STUB/sleep-$l"; done
  start=$(date +%s)
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(count_prompts criteria)" -eq 1 ]
  # Four 2-second reviewers in series take 8 seconds; at once, about 2 plus the launcher's own time.
  [ $(( $(date +%s) - start )) -lt 7 ] || { echo "took $(( $(date +%s) - start ))s"; return 1; }
}

@test "a lens that times out leaves the run UNREVIEWED, naming the lens; a partial review never stands" {
  write_config "  refute_timeout: 2"; large_change
  echo 30 > "$STUB/sleep-upgrade"
  gates
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'the upgrade lens: refuter timed out after 2s' || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -qi 'cannot certify' || { echo "$output"; return 1; }
  # The lenses that finished are kept and manifested, not left unaccounted for under vault/evidence.
  grep -qF "$DAEDALUS_HOME/vault/evidence/$(run_id)-lens-criteria-review.md" "$DAEDALUS_HOME/vault/evidence/.manifest"
  id="$(run_id)"
  [ "$(grep -c '"result": "UNREVIEWED"' "$DAEDALUS_HOME/state/evidence/$id/run.json")" -eq 1 ]
  [ ! -f "$DAEDALUS_HOME/vault/evidence/$id-review.md" ]
}

@test "PROP-035 §2 (2026-10-21, run 20261021-134402-54c704): every lens's review path is manifested before any lens starts, so another window never sees a lens file no run accounts for; a lens that times out leaves its path manifested" {
  write_config "  refute_timeout: 2"; large_change
  echo 30 > "$STUB/sleep-upgrade"
  # each reviewer, as it starts, notes whether its own review path is in the manifest already
  sed -i '' "s|^cp \"\\\$p\" \"$STUB/prompt-\\\$lens-\\\$n\"\$|&\\
grep -c -- \"-lens-\\\$lens-review.md\" \"$DAEDALUS_HOME/vault/evidence/.manifest\" > \"$STUB/manifested-\\\$lens\" 2>/dev/null|" "$STUB/claude"
  grep -q "manifested-" "$STUB/claude" || { cat "$STUB/claude"; return 1; }
  gates
  [ "$status" -ne 0 ]
  id="$(run_id)"
  for l in criteria trust upgrade failure; do
    [ "$(cat "$STUB/manifested-$l" 2>/dev/null)" -ge 1 ] 2>/dev/null || { echo "lens $l started unmanifested: $(cat "$STUB/manifested-$l" 2>&1)"; return 1; }
    grep -qF "$DAEDALUS_HOME/vault/evidence/$id-lens-$l-review.md" "$DAEDALUS_HOME/vault/evidence/.manifest" || { echo "lens $l"; return 1; }
  done
  # each path once: manifested before the launch, not again after it
  [ "$(grep -cF -- "$id-lens-criteria-review.md" "$DAEDALUS_HOME/vault/evidence/.manifest")" -eq 1 ]
}

@test "review 2026-10-21 (H1): the run's own verdict path, <run>-review.md, is manifested before its reviewer starts — one reviewer and the lens merge alike" {
  write_config; small_change
  sed -i '' "s|^cp \"\\\$p\" \"$STUB/prompt-\\\$lens-\\\$n\"\$|&\\
grep -c -- '-[0-9a-f]\\\\{6\\\\}-review.md\$' \"$DAEDALUS_HOME/vault/evidence/.manifest\" > \"$STUB/verdict-manifested-\\\$lens\" 2>/dev/null|" "$STUB/claude"
  grep -q "verdict-manifested-" "$STUB/claude" || { cat "$STUB/claude"; return 1; }
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$STUB/verdict-manifested-all")" -ge 1 ] || { echo "one reviewer started with its verdict path unmanifested"; return 1; }
  rm -f "$STUB"/verdict-manifested-*; large_change
  gates
  [ "$(cat "$STUB/verdict-manifested-criteria" 2>/dev/null)" -ge 2 ] 2>/dev/null || { echo "lens run: $(cat "$STUB/verdict-manifested-criteria" 2>&1) $output"; return 1; }
}

@test "review 2026-10-21 round 3 (M-A): a run that ends without a verdict records each pre-manifested path in state/evidence/<run>/unwritten.json — absent when its writer wrote nothing, its sha256 when it did" {
  write_config "  refute_retry_wait: 0"; small_change     # the failing reviewer is retried once (PROP-048 cause 7)
  printf '#!/usr/bin/env bash\ncat >/dev/null\nexit 3\n' > "$STUB/claude"; chmod +x "$STUB/claude"
  gates
  [ "$status" -ne 0 ]
  id="$(ls "$DAEDALUS_HOME/state/evidence" | head -1)"
  python3 - "$DAEDALUS_HOME/state/evidence/$id/unwritten.json" "$(cd "$DAEDALUS_HOME/vault/evidence" && pwd -P)/$id-review.md" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))["paths"]
assert d == {sys.argv[2]: "absent"}, d
PY
  grep -qF "$DAEDALUS_HOME/state/evidence/$id/unwritten.json" "$DAEDALUS_HOME/vault/evidence/.manifest"
  # the lens case: the timed-out lens is absent, a finished lens's file is recorded by its sha
  stub_claude; write_config "  refute_timeout: 2"; large_change; echo 30 > "$STUB/sleep-upgrade"
  gates; [ "$status" -ne 0 ]
  id2="$(ls "$DAEDALUS_HOME/state/evidence" | grep -v "^$id\$" | head -1)"
  E="$(cd "$DAEDALUS_HOME/vault/evidence" && pwd -P)"
  python3 - "$DAEDALUS_HOME/state/evidence/$id2/unwritten.json" "$E" "$id2" <<'PY'
import hashlib, json, sys
d = json.load(open(sys.argv[1]))["paths"]; e, rid = sys.argv[2], sys.argv[3]
assert d[e + "/" + rid + "-lens-upgrade-review.md"] == "absent", d
assert d[e + "/" + rid + "-review.md"] == "absent", d
crit = e + "/" + rid + "-lens-criteria-review.md"
assert d[crit] == hashlib.sha256(open(crit, "rb").read()).hexdigest(), d
PY
}

@test "review 2026-10-21 round 4: refute.sh refuses a run id that is not gates.sh's format before it builds any path from it" {
  write_config
  for bad in "../../x" "20261021-120000-ABCDEF" "r1" "20261021-120000-abcdef/../y"; do
    run bash "$DAEDALUS_HOME/core/refute.sh" "$bad"
    [ "$status" -eq 2 ] || { echo "$bad: $status $output"; return 1; }
    case "$output" in *"is not a run id"*) : ;; *) echo "$bad: $output"; return 1 ;; esac
  done
  [ ! -e "$DAEDALUS_HOME/vault/evidence/.manifest" ] || ! grep -q '\.\.' "$DAEDALUS_HOME/vault/evidence/.manifest"
}

@test "a lens whose review cannot be certified (an unlabelled finding) fails the run closed" {
  write_config; large_change
  printf '### F1 — big.txt:1 — HIGH\nWhat is wrong: x.\n\nVERDICT: STANDS\n' > "$STUB/out-criteria"
  gates
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'the criteria lens: review findings without their labels' || { echo "$output"; return 1; }
}

@test "lenses: one lens that fails once is run again alone; the other lenses are not run twice" {
  write_config "  refute_retry_wait: 0"; large_change
  echo 1 > "$STUB/fail-trust"
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -f "$STUB/prompt-trust-2" ]
  [ ! -e "$STUB/prompt-trust-3" ]
  [ ! -e "$STUB/prompt-criteria-2" ]
  [ ! -e "$STUB/prompt-upgrade-2" ]
  [ ! -e "$STUB/prompt-failure-2" ]
  printf '%s\n' "$output" | grep -q 'review: the trust lens failed once and was run again' || { echo "$output"; return 1; }
  id="$(printf '%s\n' "$output" | tail -1)"
  [ -f "$DAEDALUS_HOME/vault/evidence/$id-review.md" ]
  grep -q "^sources: .*$id-lens-trust-review.md" "$DAEDALUS_HOME/vault/evidence/$id-review.md"
}

@test "lenses: a lens that fails twice fails the run closed with what the tool said; the others are not run twice" {
  write_config "  refute_retry_wait: 0"; large_change
  echo 2 > "$STUB/fail-trust"
  gates
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'the trust lens: refuter CLI failed twice (exit 1, no output); it said: API Error: 503 upstream is unavailable — cannot certify the run; receipt: ' \
    || { echo "$output"; return 1; }
  [ -f "$STUB/prompt-trust-2" ]
  [ ! -e "$STUB/prompt-criteria-2" ]
}

@test "a prompt over verify.review_max_bytes starts no reviewer and says its size and the limit" {
  write_config "  review_max_bytes: 200"; small_change
  gates
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q "the review's prompt is [0-9]* bytes, over the limit of 200 (verify.review_max_bytes; the reviewer's command line tool takes at most 10 MB on its input) — cannot certify the run; no reviewer was started" \
    || { echo "$output"; return 1; }
  if ls "$STUB" | grep -q '^prompt-'; then echo "a reviewer started on a prompt over the limit"; return 1; fi
  id="$(run_id)"
  [ ! -f "$DAEDALUS_HOME/vault/evidence/$id-review.md" ]
}

@test "the lens set and thresholds come from config; a bad lens name is refused before any reviewer runs" {
  write_config "  lenses: correctness, speed"; large_change
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(count_prompts correctness)" -eq 1 ]; [ "$(count_prompts speed)" -eq 1 ]
  [ "$(count_prompts trust)" -eq 0 ]
  grep -q '^Your lens: speed\. ' "$STUB/prompt-speed-1"
  rm -f "$STUB"/prompt-*
  write_config "  lenses: ok, Bad Name"
  gates
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'verify.lenses' || { echo "$output"; return 1; }
  [ "$(ls "$STUB" | grep -c '^prompt-')" -eq 0 ]
}

@test "ledger: a second run is told the findings the first counted, checks them first, and hunts fresh only in what changed since" {
  lease_for 03; write_config; small_change
  git -C "$T" -c user.email=t@x -c user.name=t commit -qam first
  printf '### F1 — marker.txt:2 — observed — in scope — HIGH — reach: user\nWhat is wrong: the second line is wrong.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-all"
  gates
  [ "$status" -ne 0 ]
  first="$(run_id)"
  led="$DAEDALUS_HOME/state/review-ledger/03.json"
  [ -f "$led" ]
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); f=d['findings']; assert len(f)==1 and f[0]['id']=='L1' and f[0]['status']=='open', d" "$led"
  # The fix, and a new file; the reviewer says L1 is resolved and finds nothing new.
  printf 'fresh\n' > "$T/new.txt"; git -C "$T" add -A; git -C "$T" -c user.email=t@x -c user.name=t commit -qm second
  printf 'Checked L1.\nResolved: L1\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  p="$STUB/prompt-all-2"
  grep -q '^## Earlier findings on this branch' "$p"
  grep -q 'L1 — marker.txt:2 — observed — in scope — HIGH — reach: user — the second line is wrong' "$p"
  grep -q "^## Changed since the last review (run $first)" "$p"
  # The fresh-hunt section holds the new file and not the first run's change.
  sec="$(awk '/^## Changed since the last review/{f=1; next} /^## /{f=0} f' "$p")"
  printf '%s\n' "$sec" | grep -q 'new.txt' || { echo "$sec"; return 1; }
  ! printf '%s\n' "$sec" | grep -q 'marker.txt'
  printf '%s\n' "$output" | grep -q 'review: 1 earlier finding: 1 resolved, 0 open' || { echo "$output"; return 1; }
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d['findings'][0]['status']=='resolved', d" "$led"
}

@test "ledger: an earlier finding the review neither resolves nor reports again is carried into the verdict" {
  lease_for 03; write_config; small_change
  printf '### F1 — marker.txt:2 — observed — in scope — HIGH — reach: user\nWhat is wrong: wrong.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-all"
  gates; [ "$status" -ne 0 ]
  printf 'Nothing.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  printf 'two\n' >> "$T/marker.txt"
  gates
  [ "$status" -ne 0 ]
  id="$(run_id)"
  grep -q '^### F[0-9]* — marker.txt:2 — observed — in scope — HIGH — reach: user — carried L1' "$DAEDALUS_HOME/vault/evidence/$id-review.md" \
    || { cat "$DAEDALUS_HOME/vault/evidence/$id-review.md"; return 1; }
  printf '%s\n' "$output" | grep -q 'review: 1 earlier finding: 0 resolved, 1 open' || { echo "$output"; return 1; }
}

# hand_ledger <json-findings> — state/review-ledger/03.json as an earlier run left it: the findings given, under the
# key review-lenses.py computes for this lease and branch, with no runs.
hand_ledger() {
  python3 - "$DAEDALUS_HOME" "$1" <<'PY'
import json, subprocess, sys
home, findings = sys.argv[1], json.loads(sys.argv[2])
key = json.loads(subprocess.check_output(["python3", home + "/core/review-lenses.py", "key", home, "03", "lease/03"]))
import os
os.makedirs(home + "/state/review-ledger", exist_ok=True)
json.dump({"key": key, "runs": [], "findings": findings}, open(home + "/state/review-ledger/03.json", "w"))
PY
}

@test "ledger: the next review is shown an earlier finding's full text, not only its first line" {
  lease_for 03; write_config; small_change
  printf '### F1 — marker.txt:2 — observed — in scope — HIGH — reach: user\nWhat is wrong: the second line is wrong.\nInput: the string ledger-input-xyzzy.\nHow to confirm: run ledger-confirm-plugh.\n\nVERDICT: REFUTED\n' > "$STUB/out-all"
  gates
  [ "$status" -ne 0 ]
  python3 -c "import json,sys; f=json.load(open(sys.argv[1]))['findings'][0]; assert 'ledger-input-xyzzy' in f['text'] and 'ledger-confirm-plugh' in f['text'], f" \
    "$DAEDALUS_HOME/state/review-ledger/03.json"
  printf 'Nothing.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  printf 'two\n' >> "$T/marker.txt"
  gates
  grep -q 'Input: the string ledger-input-xyzzy' "$STUB/prompt-all-2" || { cat "$STUB/prompt-all-2"; return 1; }
  grep -q 'How to confirm: run ledger-confirm-plugh' "$STUB/prompt-all-2"
}

@test "PROP-048 B13/B15: an earlier finding recorded with no text is not carried — the run stands and the ledger marks it unchecked" {
  lease_for 03; write_config; small_change
  hand_ledger '[{"id": "L1", "file": "marker.txt", "line": 2, "severity": "HIGH", "standing": "observed", "scope": "in scope", "reach": "user", "flags": [], "what": "", "status": "open", "first_run": "r0", "last_run": "r0"}]'
  printf 'Nothing found.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  if grep -q 'L1' "$STUB/prompt-all-1"; then echo "the reviewer was shown L1, a finding recorded with no text"; return 1; fi
  python3 -c "import json,sys; f=json.load(open(sys.argv[1]))['findings']; assert len(f)==1 and f[0]['status']=='unchecked', f" \
    "$DAEDALUS_HOME/state/review-ledger/03.json"
  run python3 "$DAEDALUS_HOME/core/review-lenses.py" unsettled "$DAEDALUS_HOME" 03 lease/03
  [ "$status" -eq 0 ]
  python3 -c "
import json,sys; r=json.loads(sys.argv[1])
assert r==[{'id': 'L1', 'file': 'marker.txt', 'line': 2, 'what': '', 'why': 'it was recorded with no text, so no review could check it'}], r" "$output"
}

@test "control: an earlier finding with text that the review neither resolves nor reports is still carried and refutes" {
  lease_for 03; write_config; small_change
  hand_ledger '[{"id": "L1", "file": "marker.txt", "line": 2, "severity": "HIGH", "standing": "observed", "scope": "in scope", "reach": "user", "flags": [], "what": "", "text": "Input: only the body was kept.", "status": "open", "first_run": "r0", "last_run": "r0"}]'
  printf 'Nothing found.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -ne 0 ]
  grep -q 'Input: only the body was kept' "$STUB/prompt-all-1" || { cat "$STUB/prompt-all-1"; return 1; }
  grep -q 'carried L1' "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md"
  run python3 "$DAEDALUS_HOME/core/review-lenses.py" unsettled "$DAEDALUS_HOME" 03 lease/03
  [ "$output" = "[]" ]
}

@test "a ledger from v0.13.0 (what, no text) is read as before" {
  lease_for 03; write_config; small_change
  hand_ledger '[{"id": "L1", "file": "marker.txt", "line": 2, "severity": "HIGH", "standing": "observed", "scope": "in scope", "reach": "user", "flags": [], "what": "the second line is wrong.", "status": "open", "first_run": "r0", "last_run": "r0"}]'
  printf 'Checked L1.\nResolved: L1\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q 'L1 — marker.txt:2 — observed — in scope — HIGH — reach: user — the second line is wrong.' "$STUB/prompt-all-1"
  python3 -c "import json,sys; f=json.load(open(sys.argv[1]))['findings']; assert f[0]['status']=='resolved', f" \
    "$DAEDALUS_HOME/state/review-ledger/03.json"
}

@test "ledger: a finding its fix broke (regressed) refutes whatever its labels; one reported again keeps its id" {
  lease_for 03; write_config; small_change
  printf '### F1 — marker.txt:2 — observed — in scope — HIGH — reach: user\nWhat is wrong: wrong.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-all"
  gates; [ "$status" -ne 0 ]
  printf 'two\n' >> "$T/marker.txt"
  printf '### F1 — marker.txt:3 — hypothetical — in scope — LOW — reach: user — regressed L1\nWhat is wrong: the fix broke the third line.\nInput: x.\nHow to confirm: y.\n\nResolved: L1\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  led="$DAEDALUS_HOME/state/review-ledger/03.json"
  python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); f={x['id']: x for x in d['findings']}
assert f['L1']['status']=='open', d" "$led"
}

@test "ledger and refutation count start again when the window promotes or its lease is new" {
  lease_for 03; write_config; small_change
  printf '### F1 — marker.txt:2 — observed — in scope — HIGH — reach: user\nWhat is wrong: wrong.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-all"
  gates; [ "$status" -ne 0 ]
  lease_for 03 1          # promoted since
  printf 'Nothing.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q '^## Earlier findings' "$STUB/prompt-all-2"
  ! grep -q '^## Changed since the last review' "$STUB/prompt-all-2"
}

# PROP-048 cause 5 (field report): the refutation count and the ledger restarted only on a new lease or a promote, so
# with releases staged on a staging branch a release's first refutation said "refuted 3 times". twice_refuted builds a
# leased window on the staging fixture whose branch two reviews refuted, with L1 and L2 open (the second run carries
# both). Config is the caller's.
two_findings() {
  printf '### F1 — marker.txt:2 — observed — in scope — HIGH — reach: user\nWhat is wrong: the second line is wrong.\nInput: x.\nHow to confirm: y.\n\n### F2 — marker.txt:3 — observed — in scope — HIGH — reach: user\nWhat is wrong: the third line is wrong.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-all"
}
twice_refuted() {
  staged_fixture; lease_for 03
  two_findings
  gates; [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  printf 'Nothing.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  printf 'two\n' >> "$T/marker.txt"; git -C "$T" -c user.email=t@x -c user.name=t commit -qam second
  gates; [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'refuted 2 times' || { echo "$output"; return 1; }
}
# third_refuting_run — a new commit, and a review that refutes on a new finding.
third_refuting_run() {
  printf 'three\n' >> "$T/marker.txt"; git -C "$T" -c user.email=t@x -c user.name=t commit -qam third
  printf '### F1 — marker.txt:6 — observed — in scope — HIGH — reach: user\nWhat is wrong: the sixth line is wrong.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-all"
  gates
}
refutation_count() { python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['count'])" "$DAEDALUS_HOME/state/refutations/03.json"; }
STAGED_WHY='it was still open when its work went to the staging branch'

@test "PROP-048 cause 5: a window refuted twice whose branch then goes to the staging branch is 'refuted' once on its next refutation, not three times" {
  write_config "$(printf 'promote:\n  commits_must_be_on: next')"
  twice_refuted
  git -C "$T" push -q origin lease/03:next; git -C "$T" fetch -q origin
  third_refuting_run
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  if printf '%s\n' "$output" | grep -q 'has been refuted'; then echo "the count did not restart: $output"; return 1; fi
  [ "$(refutation_count)" = 1 ] || { cat "$DAEDALUS_HOME/state/refutations/03.json"; return 1; }
  python3 -c "import json,sys; r=json.load(open(sys.argv[1])); assert len(r.get('head') or '')==40, r" "$DAEDALUS_HOME/state/refutations/03.json"
}

@test "the ledger restarts with it: findings open when the work was staged become 'left open', the next review is a first review, and unsettled lists them" {
  write_config "$(printf 'promote:\n  commits_must_be_on: next')"
  twice_refuted
  git -C "$T" push -q origin lease/03:next; git -C "$T" fetch -q origin
  third_refuting_run
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  p="$STUB/prompt-all-3"
  grep -q "first full review" "$p" || { cat "$p"; return 1; }
  if grep -q '^## Earlier findings on this branch' "$p"; then echo "the staged work's findings were shown again"; return 1; fi
  if grep -q '^## Changed since the last review' "$p"; then echo "the review was narrowed to a delta after the restart"; return 1; fi
  run python3 "$DAEDALUS_HOME/core/review-lenses.py" unsettled "$DAEDALUS_HOME" 03 lease/03
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  python3 -c "
import json,sys; r=json.loads(sys.argv[1]); why=sys.argv[2]
assert [(x['id'], x['file'], x['line'], x['what'], x['why']) for x in r] == [
    ('L1', 'marker.txt', 2, 'the second line is wrong.', why), ('L2', 'marker.txt', 3, 'the third line is wrong.', why)], r
" "$output" "$STAGED_WHY"
  # The third run's own finding is open on the restarted ledger.
  python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); s={f['id']: f['status'] for f in d['findings']}
assert s == {'L1': 'left open', 'L2': 'left open', 'L3': 'open'}, s
assert len(d['runs']) == 1, d['runs']" "$DAEDALUS_HOME/state/review-ledger/03.json"
}

@test "a branch rebased onto the staging branch without staging its work keeps its count and its ledger" {
  write_config "$(printf 'promote:\n  commits_must_be_on: next')"
  twice_refuted
  # Someone else's work lands on the staging branch; the window rebases onto it without staging its own.
  other="$BATS_TEST_TMPDIR/other"
  git clone -q "$BATS_TEST_TMPDIR/origin.git" "$other"; git -C "$other" checkout -q next
  printf 'other\n' > "$other/other.txt"; git -C "$other" add -A; git -C "$other" -c user.email=t@x -c user.name=t commit -qm other
  git -C "$other" push -q origin next
  git -C "$T" fetch -q origin; git -C "$T" -c user.email=t@x -c user.name=t rebase -q origin/next
  third_refuting_run
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'refuted 3 times' || { echo "$output"; return 1; }
  [ "$(refutation_count)" = 3 ]
  grep -q '^## Earlier findings on this branch' "$STUB/prompt-all-3" || { cat "$STUB/prompt-all-3"; return 1; }
  run python3 "$DAEDALUS_HOME/core/review-lenses.py" unsettled "$DAEDALUS_HOME" 03 lease/03
  [ "$output" = "[]" ] || { echo "$output"; return 1; }
}

@test "without promote.commits_must_be_on the count and ledger restart only on a new lease or a promote, as in v0.13.0" {
  write_config
  twice_refuted
  git -C "$T" push -q origin lease/03:next; git -C "$T" fetch -q origin
  third_refuting_run
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'refuted 3 times' || { echo "$output"; return 1; }
  [ "$(refutation_count)" = 3 ]
  # Measured against trunk the staged release makes the change large: the lenses review it, as in v0.13.0.
  grep -q '^## Earlier findings on this branch' "$STUB/prompt-criteria-3" || { cat "$STUB/prompt-criteria-3"; return 1; }
  if grep -q "first full review" "$STUB/prompt-criteria-3"; then echo "a third review was told it is the first"; return 1; fi
  run python3 "$DAEDALUS_HOME/core/review-lenses.py" unsettled "$DAEDALUS_HOME" 03 lease/03
  [ "$output" = "[]" ] || { echo "$output"; return 1; }
}

@test "a dirty-tree window on top of the staging branch is refuted twice: the count reaches 2, the ledger is not restarted, and nothing is listed as unsettled" {
  # Task 4 review, fix round 1: the window's HEAD is the staging branch's tip and its change is uncommitted, so the
  # judged work is not HEAD; HEAD being on origin/next must not read as the work having been staged.
  write_config "$(printf 'promote:\n  commits_must_be_on: next')"
  staged_fixture
  git -C "$T" reset -q HEAD~1          # the 3-line change, uncommitted; HEAD is origin/next's tip
  lease_for 03
  two_findings
  gates; [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  printf 'Nothing.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  printf 'two\n' >> "$T/marker.txt"
  gates
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'refuted 2 times' || { echo "$output"; return 1; }
  grep -q '^## Earlier findings on this branch' "$STUB/prompt-all-2" || { cat "$STUB/prompt-all-2"; return 1; }
  if grep -q "first full review" "$STUB/prompt-all-2"; then echo "the second review of uncommitted work was told it is the first"; return 1; fi
  run python3 "$DAEDALUS_HOME/core/review-lenses.py" unsettled "$DAEDALUS_HOME" 03 lease/03
  [ "$output" = "[]" ] || { echo "$output"; return 1; }
  python3 -c "import json,sys; r=json.load(open(sys.argv[1])); assert r.get('clean') is False, r" "$DAEDALUS_HOME/state/refutations/03.json"
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert [r.get('clean') for r in d['runs']]==[False, False], d['runs']" \
    "$DAEDALUS_HOME/state/review-ledger/03.json"
}

@test "a refutation record or ledger run with no clean flag never restarts" {
  write_config "$(printf 'promote:\n  commits_must_be_on: next')"
  staged_fixture; lease_for 03
  # As a run before the clean flag left them: a refutation record with a head, a ledger run with that head, L1 open.
  python3 - "$DAEDALUS_HOME" "$(git -C "$T" rev-parse HEAD)" <<'PY'
import json, os, subprocess, sys
home, head = sys.argv[1], sys.argv[2]
key = json.loads(subprocess.check_output(["python3", home + "/core/review-lenses.py", "key", home, "03", "lease/03"]))
os.makedirs(home + "/state/review-ledger", exist_ok=True); os.makedirs(home + "/state/refutations", exist_ok=True)
json.dump({"key": key, "count": 1, "head": head}, open(home + "/state/refutations/03.json", "w"))
json.dump({"key": key, "runs": [{"run_id": "r0", "heads": {".": head}}], "findings": [
    {"id": "L1", "file": "marker.txt", "line": 2, "severity": "HIGH", "standing": "observed", "scope": "in scope",
     "reach": "user", "flags": [], "what": "the second line is wrong.", "text": "What is wrong: the second line is wrong.",
     "status": "open", "first_run": "r0", "last_run": "r0"}]}, open(home + "/state/review-ledger/03.json", "w"))
PY
  git -C "$T" push -q origin lease/03:next; git -C "$T" fetch -q origin
  printf 'three\n' >> "$T/marker.txt"; git -C "$T" -c user.email=t@x -c user.name=t commit -qam third
  printf 'Nothing.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'refuted 2 times' || { echo "$output"; return 1; }
  [ "$(refutation_count)" = 2 ]
  grep -q '^## Earlier findings on this branch' "$STUB/prompt-all-1" || { cat "$STUB/prompt-all-1"; return 1; }
  run python3 "$DAEDALUS_HOME/core/review-lenses.py" unsettled "$DAEDALUS_HOME" 03 lease/03
  [ "$output" = "[]" ] || { echo "$output"; return 1; }
}

@test "lenses and ledger together: each lens gets the earlier findings; a re-report by any lens keeps it open over another's Resolved" {
  lease_for 03; write_config; small_change
  printf '### F1 — marker.txt:2 — observed — in scope — HIGH — reach: user\nWhat is wrong: wrong.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-all"
  gates; [ "$status" -ne 0 ]
  rm -f "$STUB/out-all"
  large_change
  printf 'Resolved: L1\n\nVERDICT: STANDS\n' > "$STUB/out-criteria"
  printf '### F1 — marker.txt:2 — observed — in scope — HIGH — reach: user — earlier L1\nWhat is wrong: still wrong.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-trust"
  printf 'Resolved: L1\n\nVERDICT: STANDS\n' > "$STUB/out-upgrade"
  printf 'Resolved: L1\n\nVERDICT: STANDS\n' > "$STUB/out-failure"
  gates
  [ "$status" -ne 0 ]
  for l in criteria trust upgrade failure; do grep -q 'L1 — marker.txt:2' "$STUB/prompt-$l-1"; done
  printf '%s\n' "$output" | grep -q 'review: 1 earlier finding: 0 resolved, 1 open' || { echo "$output"; return 1; }
}

@test "the boundary hook excuses a manifested lens review by its run's record, like the run's merged review" {
  mkdir -p "$DAEDALUS_HOME/state/evidence/20261019-120000-abcdef" "$DAEDALUS_HOME/vault/evidence"
  printf '{"run_id": "20261019-120000-abcdef", "result": "PASS"}\n' > "$DAEDALUS_HOME/state/evidence/20261019-120000-abcdef/run.json"
  cp "$SRC/boundary-hook.py" "$DAEDALUS_HOME/core/"
  run python3 - "$DAEDALUS_HOME" <<'PY'
import importlib.util, sys
from pathlib import Path
root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("bh", str(root / "core" / "boundary-hook.py"))
bh = importlib.util.module_from_spec(spec); spec.loader.exec_module(bh)
ok = lambda name: bh._sanctioned_evidence(root, "vault/evidence/" + name, {str((root / "vault/evidence" / name).resolve())})
assert ok("20261019-120000-abcdef-lens-trust-review.md"), "lens review not excused"
assert ok("20261019-120000-abcdef-review.md")
assert not ok("20261019-999999-ffffff-lens-trust-review.md"), "a lens review for no run excused"
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# --- review 2026-10-19 (fresh-context, under the labelled bar) ------------------------------------------------------

refute_l1() {
  printf '### F1 — marker.txt:2 — observed — in scope — HIGH — reach: user\nWhat is wrong: wrong.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-all"
}

@test "review F1: a regression carried unchecked into a later review still refutes" {
  lease_for 03; write_config; small_change; refute_l1
  gates; [ "$status" -ne 0 ]
  printf 'two\n' >> "$T/marker.txt"
  printf '### F1 — marker.txt:3 — hypothetical — in scope — LOW — reach: user — regressed L1\nWhat is wrong: broke.\nInput: x.\nHow to confirm: y.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates; [ "$status" -ne 0 ]
  printf 'three\n' >> "$T/marker.txt"
  printf 'Nothing.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  id="$(run_id)"
  grep -q 'carried L1.*regressed L1' "$DAEDALUS_HOME/vault/evidence/$id-review.md" || { cat "$DAEDALUS_HOME/vault/evidence/$id-review.md"; return 1; }
}

@test "review F2: a lens that says REFUTED and names no labelled finding refutes the merged run" {
  write_config; large_change
  printf '1. The parser drops the last line.\n\nVERDICT: REFUTED\n' > "$STUB/out-criteria"
  gates
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  id="$(run_id)"
  grep -q 'unlabelled refutation by the criteria lens' "$DAEDALUS_HOME/vault/evidence/$id-review.md"
}

@test "review F3/F4: lenses re-reporting one earlier finding at different lines keep it open on the strongest; a new defect on a re-reported line gets its own id" {
  lease_for 03; write_config; small_change; refute_l1
  gates; [ "$status" -ne 0 ]
  rm -f "$STUB/out-all"; large_change
  printf '### F1 — big.txt:7 — observed — in scope — HIGH — reach: user — earlier L1\nWhat is wrong: still.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-trust"
  printf '### F1 — big.txt:8 — hypothetical — in scope — LOW — reach: user — earlier L1\nWhat is wrong: maybe.\nInput: x.\nHow to confirm: y.\n\nVERDICT: STANDS\n' > "$STUB/out-upgrade"
  printf '### F1 — big.txt:7 — observed — in scope — HIGH — reach: user\nWhat is wrong: a new defect.\nInput: x.\nHow to confirm: y.\n\nVERDICT: REFUTED\n' > "$STUB/out-failure"
  gates; [ "$status" -ne 0 ]
  python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); f={x['id']: x for x in d['findings']}
assert f['L1']['status']=='open' and f['L1']['severity']=='HIGH', d
assert 'L2' in f and f['L2']['what']=='a new defect.', d" "$DAEDALUS_HOME/state/review-ledger/03.json"
  printf '%s\n' "$output" | grep -q 'review: 1 earlier finding: 0 resolved, 1 open; 1 new' || { echo "$output"; return 1; }
}

@test "review F5: the first run says what it recorded; a run that gives no verdict says the earlier findings stay as they were" {
  lease_for 03; write_config "  refute_timeout: 2"; small_change; refute_l1
  gates; [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'review: 1 counted finding recorded for the next review to check' || { echo "$output"; return 1; }
  echo 30 > "$STUB/sleep-all"
  printf 'two\n' >> "$T/marker.txt"
  gates; [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'review: 1 earlier finding shown to the reviewers stays open, as this review gave no verdict' || { echo "$output"; return 1; }
}

@test "review F7: verify.lens_concurrency is checked, and bounds how many lenses run at once" {
  write_config "  lens_concurrency: 00"; large_change
  gates; [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'verify.lens_concurrency must be' || { echo "$output"; return 1; }
  write_config "  lens_concurrency: 1"
  for l in criteria trust upgrade failure; do echo 1 > "$STUB/sleep-$l"; done
  start=$(date +%s)
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ $(( $(date +%s) - start )) -ge 4 ] || { echo "one at a time took $(( $(date +%s) - start ))s"; return 1; }
}

@test "--resume-review after a lens run names each lens's call instead of resuming one lens as if it were the review" {
  write_config; lease_for 03; large_change
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  PATH="$STUB:$PATH" run bash "$DAEDALUS_HOME/core/call-agent.sh" --resume-review 03 "why F1?"
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  case "$output" in *"Window 03's latest review (run "*") was 4 reviewers at once, one per lens: criteria "*", failure "*", trust "*", upgrade "*"core/call-agent.sh --resume <call-id>"*) : ;; *) echo "$output"; return 1 ;; esac
  # nothing was resumed: no reviewer ran past the four lenses
  [ "$(ls "$STUB" | grep -c '^prompt-')" -eq 4 ]
}

# --- v0.12.4: a later review refutes only on new ground; a broad first pass; live checks ---------------------------

# second_round <reviewer output> — run 1 refutes L1 at marker.txt:2 on a committed change; then a new file, committed,
# is the only change since; the reviewer of run 2 resolves L1 and prints <reviewer output> after it.
second_round() {
  lease_for 03; write_config; small_change
  git -C "$T" -c user.email=t@x -c user.name=t commit -qam first
  refute_l1; gates; [ "$status" -ne 0 ]
  seq 1 5 > "$T/new.txt"; git -C "$T" add -A; git -C "$T" -c user.email=t@x -c user.name=t commit -qm second
  printf 'Resolved: L1\n\n%b\nVERDICT: STANDS\n' "$1" > "$STUB/out-all"
  gates
}
finding() {   # finding <file:line> <labels> — one finding block for second_round
  printf '### F1 — %s — %s\\nWhat is wrong: %s is wrong.\\nInput: x.\\nHow to confirm: y.\\n' "$1" "$2" "$1"
}

@test "new ground: a later run's new finding outside the change since the last review is labelled missed earlier, does not refute, and is kept as a backlog candidate" {
  second_round "$(finding marker.txt:1 'plausible — in scope — MEDIUM — reach: user')"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  id="$(printf '%s\n' "$output" | tail -1)"; m="$DAEDALUS_HOME/vault/evidence/$id-review.md"     # a PASS ends with its run-id
  grep -q '^new-ground: ' "$m" || { cat "$m"; return 1; }
  grep -q '^### F1 — marker.txt:1 — plausible — in scope — MEDIUM — reach: user — missed earlier' "$m" || { cat "$m"; return 1; }
  printf '%s\n' "$output" | grep -q 'backlog candidate.*missed earlier' || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'review: kept in the ledger, not counted: 1 backlog candidate' || { echo "$output"; return 1; }
  python3 -c "
import json,sys; d=json.load(open(sys.argv[1])); f=[x for x in d['findings'] if x['status']=='backlog']
assert len(f)==1 and f[0]['file']=='marker.txt' and f[0]['line']==1 and f[0].get('missed_earlier'), d" "$DAEDALUS_HOME/state/review-ledger/03.json"
  # A re-read gives the run's verdict.
  run bash "$DAEDALUS_HOME/core/refute.sh" --verdict-of "$m"; [ "$status" -eq 0 ]
}

@test "new ground: the same finding inside the change since the last review refutes; so does an observed HIGH with the data or trust flag outside it; an observed HIGH without a flag outside it does not" {
  second_round "$(finding new.txt:3 'plausible — in scope — MEDIUM — reach: user')"
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [ -f "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md" ]; ! grep -q '^### .*missed earlier' "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md" || { echo "$output"; cat "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md"; return 1; }
  rm -rf "$DAEDALUS_HOME/state" "$DAEDALUS_HOME/vault" "$DAEDALUS_HOME/worktrees"; rm -f "$STUB"/prompt-*
  second_round "$(finding marker.txt:1 'observed — in scope — HIGH — reach: none — data')"
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  grep -q 'reach: none — data — missed earlier' "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md"
  rm -rf "$DAEDALUS_HOME/state" "$DAEDALUS_HOME/vault" "$DAEDALUS_HOME/worktrees"; rm -f "$STUB"/prompt-*
  second_round "$(finding marker.txt:1 'observed — in scope — HIGH — reach: user')"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "new ground: a finding whose place cannot be read counts as before; a reviewer's own 'missed earlier' label is not honoured" {
  second_round "### F1 — the whole design — plausible — in scope — MEDIUM — reach: user\nWhat is wrong: x.\nInput: x.\nHow to confirm: y.\n"
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  rm -rf "$DAEDALUS_HOME/state" "$DAEDALUS_HOME/vault" "$DAEDALUS_HOME/worktrees"; rm -f "$STUB"/prompt-*
  second_round "$(finding new.txt:2 'plausible — in scope — MEDIUM — reach: user — missed earlier')"
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  # And on a first review, which the launcher writes itself, the label is the reviewer's and counts for nothing.
  rm -rf "$DAEDALUS_HOME/state" "$DAEDALUS_HOME/vault" "$DAEDALUS_HOME/worktrees"; rm -f "$STUB"/prompt-*
  lease_for 03; write_config; small_change
  printf '### F1 — marker.txt:2 — plausible — in scope — MEDIUM — reach: user — missed earlier\nWhat is wrong: x.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
}

@test "a broad first pass: the first review of a branch is told to report every defect at once; a later review is not, and is told findings outside the new ground are missed earlier" {
  second_round "$(finding new.txt:1 'hypothetical — in scope — LOW — reach: none')"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "^This is the branch's first full review: report every defect you find" "$STUB/prompt-all-1"
  ! grep -q "first full review" "$STUB/prompt-all-2"
  grep -q 'labelled missed earlier and does not refute' "$STUB/prompt-all-2"
}

@test "live checks: a live-only finding does not refute, is recorded in the ledger as a required live check, and the live verb lists it for promote" {
  lease_for 03; write_config; small_change
  printf '### F1 — marker.txt:2 — plausible — in scope — HIGH — reach: routine — live-only\nWhat is wrong: the scheduled job may not reach the service.\nInput: x.\nHow to confirm: run it.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q 'review: kept in the ledger, not counted: 1 live check' || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -q '1 live check, not counted' || { echo "$output"; return 1; }
  run python3 "$DAEDALUS_HOME/core/review-lenses.py" live "$DAEDALUS_HOME" 03 lease/03
  [ "$status" -eq 0 ]
  python3 -c "
import json,sys; r=json.loads(sys.argv[1])
assert r==[{'id': 'L1', 'file': 'marker.txt', 'line': 2, 'what': 'the scheduled job may not reach the service.'}], r" "$output"
  # A second run that reports it again keeps one live check, not two.
  printf 'two\n' >> "$T/marker.txt"
  gates; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # The second reviewer is told the check is already kept (review 2026-10-20, round 2, F3).
  grep -q '^## Live checks already recorded on this branch' "$STUB/prompt-all-2" || { cat "$STUB/prompt-all-2"; return 1; }
  grep -q '^- L1 — marker.txt:2 — the scheduled job may not reach the service.' "$STUB/prompt-all-2"
  run python3 "$DAEDALUS_HOME/core/review-lenses.py" live "$DAEDALUS_HOME" 03 lease/03
  [ "$(printf '%s' "$output" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" -eq 1 ] || { echo "$output"; return 1; }
}

@test "review 2026-10-20 F4: new ground is numbered as the working tree the reviewer reads — a committed change below uncommitted lines added above it is still new ground" {
  lease_for 03; write_config; small_change; seq 1 30 > "$T/f.txt"
  git -C "$T" add -A; git -C "$T" -c user.email=t@x -c user.name=t commit -qm first
  refute_l1; gates; [ "$status" -ne 0 ]
  sed -i '' 's/^20$/twenty/' "$T/f.txt"; git -C "$T" -c user.email=t@x -c user.name=t commit -qam second
  { seq 101 110; cat "$T/f.txt"; } > "$T/f.new"; mv "$T/f.new" "$T/f.txt"      # uncommitted, above the commit's line
  printf 'Resolved: L1\n\n### F1 — f.txt:30 — plausible — in scope — MEDIUM — reach: user\nWhat is wrong: twenty.\nInput: x.\nHow to confirm: y.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [ -f "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md" ]; ! grep -q '^### .*missed earlier' "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md" || { echo "$output"; cat "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md"; return 1; }
}

@test "review 2026-10-20 round 4: a committed change cited by its HEAD number, as the reviewer is shown it, is new ground though uncommitted lines above shift the working tree" {
  lease_for 03; write_config; small_change; seq 1 30 > "$T/f.txt"
  git -C "$T" add -A; git -C "$T" -c user.email=t@x -c user.name=t commit -qm first
  refute_l1; gates; [ "$status" -ne 0 ]
  { seq 201 210; sed 's/^20$/twenty/' "$T/f.txt"; } > "$T/f.new"; mv "$T/f.new" "$T/f.txt"   # committed: HEAD line 30, last review's line 20
  git -C "$T" -c user.email=t@x -c user.name=t commit -qam second
  { seq 101 110; cat "$T/f.txt"; } > "$T/f.new"; mv "$T/f.new" "$T/f.txt"                    # uncommitted: working-tree line 40
  printf 'Resolved: L1\n\n### F1 — f.txt:30 — plausible — in scope — MEDIUM — reach: user\nWhat is wrong: twenty.\nInput: x.\nHow to confirm: y.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [ -f "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md" ]; ! grep -q '^### .*missed earlier' "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md" || { echo "$output"; cat "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md"; return 1; }
}

@test "review 2026-10-20 round 5: a line uncommitted work deleted, cited by its HEAD number as the reviewer is shown it, is new ground" {
  lease_for 03; write_config; small_change; seq 1 70 > "$T/f.txt"
  git -C "$T" add -A; git -C "$T" -c user.email=t@x -c user.name=t commit -qm first
  refute_l1; gates; [ "$status" -ne 0 ]
  { seq 201 210; cat "$T/f.txt"; } > "$T/f.new"; mv "$T/f.new" "$T/f.txt"     # committed: line 50 is now HEAD line 60
  git -C "$T" -c user.email=t@x -c user.name=t commit -qam second
  { seq 101 110; grep -vx 50 "$T/f.txt"; } > "$T/f.new"; mv "$T/f.new" "$T/f.txt"   # uncommitted: deletes it
  printf 'Resolved: L1\n\n### F1 — f.txt:60 — plausible — in scope — MEDIUM — reach: user\nWhat is wrong: the guard is gone.\nInput: x.\nHow to confirm: y.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [ -f "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md" ]; ! grep -q '^### .*missed earlier' "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md" || { echo "$output"; cat "$DAEDALUS_HOME/vault/evidence/$(run_id)-review.md"; return 1; }
}

@test "review 2026-10-20 F5: a live check reported again in other words at the same place stays one live check" {
  lease_for 03; write_config; small_change
  printf '### F1 — marker.txt:2 — plausible — in scope — HIGH — reach: routine — live-only\nWhat is wrong: the job may not reach the service.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  printf 'two\n' >> "$T/marker.txt"
  printf '### F1 — marker.txt:2 — plausible — in scope — HIGH — reach: routine — live-only\nWhat is wrong: whether the scheduled job reaches the service is unknown.\n\nVERDICT: STANDS\n' > "$STUB/out-all"
  gates; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run python3 "$DAEDALUS_HOME/core/review-lenses.py" live "$DAEDALUS_HOME" 03 lease/03
  [ "$(printf '%s' "$output" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" -eq 1 ] || { echo "$output"; return 1; }
}

@test "review 2026-10-20 round 3: new ground counts the context lines the reviewer is shown, a deleted line by its old number, and all of a deleted file" {
  printf 'diff --git a/x.py b/x.py\n--- a/x.py\n+++ b/x.py\n@@ -0,0 +1,10 @@\n+a\n+b\n+c\n+d\n+e\n+f\n+g\n+h\n+i\n+j\n@@ -50 +59,0 @@\n-if not ok: return\ndiff --git a/gone.py b/gone.py\n--- a/gone.py\n+++ /dev/null\n@@ -1,9 +0,0 @@\n-x\n' > "$BATS_TEST_TMPDIR/delta"
  run python3 - "$SRC/review-lenses.py" "$BATS_TEST_TMPDIR" <<'PY'
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("rl", sys.argv[1]); rl = importlib.util.module_from_spec(spec); spec.loader.exec_module(rl)
d = sys.argv[2]
rl.cmd_hunks(d + "/delta", "/t", d + "/h.json"); h = json.load(open(d + "/h.json"))
missed = lambda f, n: rl.missed_earlier({"file": f, "line": n, "end": n}, h)
assert not missed("x.py", 50), "the removed guard, cited by its old line"
assert not missed("x.py", 62), "a context line below the deletion"
assert not missed("gone.py", 5), "a deleted file is all new ground"
assert missed("x.py", 30), "positive control: a line no hunk is near"
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# --- PROP-048 I2 (final review of v0.13.2): what a run with no verdict tells you to do depends on why ---------------

AGAIN='Run the gates again: on the same tree the passing gates are reused and only the review runs.'
# unreviewed_run — the last gates run ended UNREVIEWED (exit 1), its run.json says so.
unreviewed_run() {
  [ "$status" -eq 1 ] || { echo "exit $status: $output"; return 1; }
  id="$(run_id)"; [ -n "$id" ] || { echo "no run-id: $output"; return 1; }
  [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["result"])' "$DAEDALUS_HOME/state/evidence/$id/run.json")" = UNREVIEWED ]
}
# no_again — the run's message does not tell anyone to run the gates again.
no_again() {
  if printf '%s\n' "$output" | grep -qi 'run the gates again'; then echo "told to run the gates again: $output"; return 1; fi
  if printf '%s\n' "$output" | grep -q '^review-no-verdict:\|review-no-verdict: '; then echo "the marked line leaked: $output"; return 1; fi
}

@test "PROP-048 I2: a reviewer that fails twice — the run is UNREVIEWED and says to run the gates again" {
  write_config "  refute_retry_wait: 0"; small_change; echo 2 > "$STUB/fail-all"
  gates; unreviewed_run
  printf '%s\n' "$output" | tail -1 | grep -qF "). $AGAIN" || { echo "$output"; return 1; }
  if printf '%s\n' "$output" | grep -q 'review-no-verdict'; then echo "the marked line leaked: $output"; return 1; fi
}

@test "PROP-048 I2: nothing to review with no staging branch — the run says there is no change against the ref, and not to run again" {
  write_config
  gates; unreviewed_run
  printf '%s\n' "$output" | tail -1 | grep -qF "). There is no change against main to review." || { echo "$output"; return 1; }
  no_again
}

@test "PROP-048 I2: with a staging branch set, a window whose work is all on it — no change against origin/next; the work is already there, an earlier run of this tree is the one to cite, promote reviews what goes to trunk; never run the gates again" {
  write_config "$(printf 'promote:\n  commits_must_be_on: next')"; staged_fixture
  git -C "$T" push -q origin lease/03:refs/heads/next; git -C "$T" fetch -q origin
  gates; unreviewed_run
  printf '%s\n' "$output" | tail -1 | grep -qF "). There is no change against origin/next to review: this branch's work is already on origin/next (config promote.commits_must_be_on). An earlier run of this same tree is the one to cite, and promote reviews what goes to trunk." \
    || { echo "$output"; return 1; }
  no_again
}

@test "PROP-048 I2: a config cause — a prompt over verify.review_max_bytes, a staging branch the checkout lacks — says to fix what it names, then run the gates again" {
  write_config "  review_max_bytes: 200"; small_change
  gates; unreviewed_run
  printf '%s\n' "$output" | tail -1 | grep -qF "(verify.review_max_bytes; " || { echo "$output"; return 1; }
  printf '%s\n' "$output" | tail -1 | grep -qF ". Fix what that names, then run the gates again: on the same tree the passing gates are reused and only the review runs." \
    || { echo "$output"; return 1; }
  write_config "$(printf 'promote:\n  commits_must_be_on: ghost')"
  gates; unreviewed_run
  printf '%s\n' "$output" | tail -1 | grep -qF "config promote.commits_must_be_on names ghost" || { echo "$output"; return 1; }
  printf '%s\n' "$output" | tail -1 | grep -qF ". Fix what that names, then run the gates again" || { echo "$output"; return 1; }
}

@test "PROP-048 I2: a cause refute.sh does not classify (its pitfall selector is gone) keeps today's sentence" {
  write_config; small_change; rm "$DAEDALUS_HOME/core/refute-pitfalls.py"
  gates; unreviewed_run
  printf '%s\n' "$output" | tail -1 | grep -qF "pitfall selector failed" || { echo "$output"; return 1; }
  printf '%s\n' "$output" | tail -1 | grep -qF "). $AGAIN" || { echo "$output"; return 1; }
}

@test "final review: when no reviewer started (a prompt over verify.review_max_bytes), the run does not say earlier findings were shown to the reviewers" {
  lease_for 03; write_config; small_change; refute_l1
  gates; [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'review: 1 counted finding recorded for the next review to check' || { echo "$output"; return 1; }
  write_config "  review_max_bytes: 200"
  printf 'two\n' >> "$T/marker.txt"
  gates; unreviewed_run
  if printf '%s\n' "$output" | grep -q 'shown to the reviewers'; then echo "said the findings were shown, though no reviewer started: $output"; return 1; fi
}
