#!/usr/bin/env bats
# core/update.py — `daedalus update` and `daedalus version` (update-command design, 2026-10-15, §4.2, §5.6).
# Each test builds, in its own temp dir: a bare "release" remote holding release N (the tree under test, as a
# release would ship it) and release N+1 (VERSION bumped, CLAUDE.md and .claude/settings.json changed in a known
# way); a deployment cloned from it at N; update.address set to the bare remote's path, so the release-address
# rule (Decision 20) matches it; a scratch HOME, git global config and session registry. The upgrade and doctor
# are stubbed (DAEDALUS_UPDATE_UPGRADE, DAEDALUS_UPDATE_DOCTOR) in every test here: none is about them.
bats_require_minimum_version 1.5.0
load fixtures/leases/setup.bash
load fixtures/update/replay.bash
load fixtures/update/vault.bash

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  B="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export HOME="$B/home" GIT_CONFIG_GLOBAL="$B/gitconfig" GIT_CONFIG_NOSYSTEM=1 CLAUDE_CONFIG_DIR="$B"
  mkdir -p "$HOME" "$B/sessions" "$B/log"; : > "$GIT_CONFIG_GLOBAL"
  git config --global user.email t@x; git config --global user.name t; git config --global advice.detachedHead false
  unset DAEDALUS_HOME DAEDALUS_SESSION_ID CLAUDE_CODE_SESSION_ID CLAUDE_PID DAEDALUS_LEASE DIRECT_CALL_ID XDG_CONFIG_HOME
  N="$(sed -n 1p "$REPO/VERSION")"
  N1="$(python3 -c 'import sys; a = sys.argv[1].split("."); a[2] = str(int(a[2]) + 1); print(".".join(a))' "$N")"
  R="$B/release.git"
  seed_release "$R" main
  stubs
  H="$B/dae"
  deploy origin "$R"
  export N N1 R H B
}
teardown() {
  # task 5: only the pids a test recorded itself (a hanging git shim, an update it started); never anything else
  local f
  for f in "$B/gc.pid" "$B/upd.pid"; do
    [ -s "$f" ] && kill -9 "$(cat "$f")" 2>/dev/null
  done
  teardown_live
}

# seed_release <bare> <branch> — the bare remote with release N (every file of the tree under test git would
# track, committed or not yet: an executor runs this before committing) and release N+1 on <branch>, each tagged.
seed_release() {
  local bare="$1" br="$2" w="$B/rel-$(basename "$1" .git)"
  mkdir -p "$w"
  (cd "$REPO" && git ls-files --cached --others --exclude-standard -z) | python3 -c '
import os, shutil, sys
src, dst = sys.argv[1], sys.argv[2]
for rel in sys.stdin.read().split("\0"):
    if not rel or not os.path.isfile(os.path.join(src, rel)):
        continue
    os.makedirs(os.path.dirname(os.path.join(dst, rel)) or dst, exist_ok=True)
    shutil.copy2(os.path.join(src, rel), os.path.join(dst, rel))' "$REPO" "$w"
  git init -q -b "$br" "$w"
  if [ -n "${SEED_OLD_SETTINGS:-}" ]; then   # an older release before N: v0.7.0's ./-anchored settings, one more
    # brief line and one more README line than N has (the history the migration judges "local" against)
    cp "$w/.claude/settings.json" "$B/settings.aside"; cp "$w/CLAUDE.md" "$B/claude.aside"; cp "$w/README.md" "$B/readme.aside"
    cp "$REPO/core/tests/fixtures/update/settings-v0.7.0.json" "$w/.claude/settings.json"
    printf '\nAn older release'"'"'s brief line.\n' >> "$w/CLAUDE.md"
    printf '\nAn older release'"'"'s README line.\n' >> "$w/README.md"
    git -C "$w" add -A; git -C "$w" commit -q -m "older"; git -C "$w" tag older
    cp "$B/settings.aside" "$w/.claude/settings.json"; cp "$B/claude.aside" "$w/CLAUDE.md"; cp "$B/readme.aside" "$w/README.md"
  fi
  if [ -n "${SEED_OLD:-}" ]; then   # a commit before release N with no core/update.py (a home the bootstrap reaches)
    mv "$w/core/update.py" "$B/update.py.aside"; git -C "$w" add -A; git -C "$w" commit -q -m "before update.py"
    git -C "$w" tag before-update; mv "$B/update.py.aside" "$w/core/update.py"
  fi
  git -C "$w" add -A; git -C "$w" commit -q -m "v$N"; git -C "$w" tag -a "v$N" -m "v$N"
  printf '%s\n' "$N1" > "$w/VERSION"
  printf '\nA line release %s added.\n' "$N1" >> "$w/CLAUDE.md"
  python3 - "$w/.claude/settings.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d.setdefault("permissions", {}).setdefault("allow", []).append("Bash(echo next-release)")
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
  printf 'A file release %s adds.\n' "$N1" > "$w/NEXT-RELEASE.md"; git -C "$w" add NEXT-RELEASE.md
  git -C "$w" commit -q -am "v$N1"; git -C "$w" tag -a "v$N1" -m "v$N1"
  git init -q --bare -b "$br" "$bare"
  git -C "$w" push -q "$bare" "$br" --tags
}

# deploy <remote-name> <bare> [home] — a deployment cloned from <bare> under that remote name and put back at
# release N, upgraded to N (the stamp), with update.address naming the release remote.
deploy() {
  local name="$1" bare="$2" h="${3:-$H}"
  git clone -q -o "$name" "$bare" "$h"
  git -C "$h" reset -q --hard "v$N"
  mkdir -p "$h/state"; printf '%s\n' "$N" > "$h/state/upgraded-to"
  printf 'update:\n  address: %s\n' "${ADDRESS:-$R}" > "$h/config.yaml"
}

# stubs — the upgrade and doctor, stubbed. The upgrade records its arguments, waits while $STUB_WAIT is set and
# that file does not exist yet, stops while $STUB_STOP exists, and otherwise stamps VERSION. Doctor says OK.
stubs() {
  cat > "$B/stub-upgrade" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_LOG/upgrade.args"
if [ -n "${STUB_WAIT:-}" ]; then
  : > "$STUB_WAIT.started"; i=0
  while [ ! -e "$STUB_WAIT" ] && [ "$i" -lt 600 ]; do sleep 0.05; i=$((i + 1)); done
fi
if [ -n "${STUB_STOP:-}" ] && [ -e "$STUB_STOP" ]; then
  echo "Upgrade to $(sed -n 1p VERSION): step 1 done."
  echo "upgrade to $(sed -n 1p VERSION) incomplete: the safety copy would be too big; remove what target/ does not need, then run daedalus update again"
  exit 1
fi
mkdir -p state; sed -n 1p VERSION > state/upgraded-to
echo "Upgrade to $(sed -n 1p VERSION): complete."
EOF
  cat > "$B/stub-doctor" <<'EOF'
#!/bin/bash
echo "daedalus: OK       version: $(sed -n 1p VERSION)"
if [ -n "${STUB_LOCK_BACKUPS:-}" ]; then chmod 500 state/update-backups; fi   # task 5: a rename there fails
if [ -n "${STUB_DOCTOR_MISSING:-}" ]; then echo "daedalus: MISSING  $STUB_DOCTOR_MISSING"; echo "daedalus: 1 problem(s) found" >&2; exit 1; fi
echo "daedalus: deployment is wired correctly"
EOF
  chmod +x "$B/stub-upgrade" "$B/stub-doctor"
  export DAEDALUS_UPDATE_UPGRADE="$B/stub-upgrade" DAEDALUS_UPDATE_DOCTOR="$B/stub-doctor" STUB_LOG="$B/log"
}

upd() { python3 "$H/core/update.py" "$@" --home "$H" </dev/null; }

# quiet_start — $output and $lines without the one line update says on stderr before it runs the upgrade ("running
# the upgrade ... progress follows", v0.13.1: a field report, 2026-12-14, a silent update nobody could tell from a
# stuck one). Every other line of both streams stays, so a test's exact comparison still holds for all the rest.
STARTS="daedalus: running the upgrade. It first takes a safety copy of target/, which can take several minutes; progress follows."
quiet_start() {
  output="$(printf '%s\n' "$output" | grep -vxF "$STARTS" || true)"
  lines=()
  local ln
  while IFS= read -r ln; do [ -z "$ln" ] || lines+=("$ln"); done <<EOF2
$output
EOF2
}

# listing — what a refusal must leave as it was: HEAD, the index, every file of the home by content (the lock
# file aside), the status, and the checkout's own git settings
listing() {
  (cd "$H" && git rev-parse HEAD && git ls-files -s && git status --porcelain --ignored \
     && git config --local --list | LC_ALL=C sort \
     && find . -path ./.git -prune -o -type f ! -name .update.lock -print | LC_ALL=C sort | while IFS= read -r f; do
          printf '%s  %s\n' "$(shasum < "$f" | cut -c1-40)" "$f"; done)
}
trunk_sha() { git -C "$1" rev-parse "refs/heads/${2:-main}"; }

@test "update: a clean home fast-forwards to the release, runs the upgrade (--caller update --progress) and doctor, and says one line; a second run says it is up to date" {
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "$output" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  [ -z "$(git -C "$H" status --porcelain)" ]
  [ "$(cat "$B/log/upgrade.args")" = "--caller update --progress" ]
  [ "$(git -C "$H" config --get branch.main.remote)" = origin ]
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$output" = "Daedalus is up to date ($N1)." ] || { echo "$output"; return 1; }
  [ "$(wc -l < "$B/log/upgrade.args" | tr -d ' ')" = 1 ]
}

@test "update: a file in .claude/scratch (a session's scratch when it holds no window, v0.13.3) is ignored by the home's git, is no local change, and survives the update" {
  mkdir -p "$H/.claude/scratch/copy"; printf 'trial\n' > "$H/.claude/scratch/copy/out.txt"
  [ -z "$(git -C "$H" status --porcelain)" ] || { git -C "$H" status --porcelain; return 1; }
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "$output" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "$(cat "$H/.claude/scratch/copy/out.txt")" = "trial" ]
  [ -z "$(git -C "$H" status --porcelain)" ]
}

@test "update: doctor naming something ends the line with it, one sentence each, exit 2" {
  STUB_DOCTOR_MISSING="config: target.repo" run upd update
  [ "$status" -eq 2 ] || { echo "status $status: $output"; return 1; }
  # the result leads; each finding is a later line, never appended to the first
  quiet_start
  [ "$output" = "Daedalus updated $N -> $N1.
Doctor: config: target.repo." ] || { echo "$output"; return 1; }
}

@test "update: a remote named upstream with the release's address is used; with a fork named origin that the branch tracks and the release as upstream, upstream is used and the branch's tracking moves to it" {
  rm -rf "$H"; deploy upstream "$R"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "$output" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  # the fork: the release plus a commit of its own, cloned as origin; the release added as upstream
  F="$B/fork.git"; git clone -q --bare "$R" "$F"
  git clone -q "$F" "$B/fork-work"; printf 'fork\n' > "$B/fork-work/FORK"; git -C "$B/fork-work" add FORK
  git -C "$B/fork-work" commit -q -m fork; git -C "$B/fork-work" push -q origin main
  rm -rf "$H"; deploy origin "$F"; git -C "$H" remote add upstream "$R"
  [ "$(git -C "$H" config --get branch.main.remote)" = origin ]
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "$output" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  [ ! -e "$H/FORK" ]
  [ "$(git -C "$H" config --get branch.main.remote)" = upstream ]
  [ "$(git -C "$H" config --get branch.main.merge)" = refs/heads/main ]
}

@test "update: no remote with the release's address is refused with the add-remote sentence, and nothing is changed" {
  rm -rf "$H"; ADDRESS="$B/elsewhere.git" deploy origin "$R"
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: no remote of this home has the release's address $B/elsewhere (remotes: origin → $R); add it with git remote add daedalus $B/elsewhere.git, then run daedalus update again. Nothing in this home was changed.") : ;; *) echo "$output"; return 1 ;; esac
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
}

@test "update: the release's address is matched in its https, ssh and scp forms, with or without .git and a trailing slash, host case and a GitHub path's case aside" {
  run python3 - "$REPO/core" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import update as u
want = u.normalise_address(u.RELEASE_ADDRESS)
for a in ("https://github.com/lpelty/daedalus.git", "https://GitHub.com/lpelty/daedalus/", "ssh://git@github.com/lpelty/daedalus.git",
          "git@github.com:lpelty/daedalus.git", "github.com/lpelty/daedalus", "http://github.com/lpelty/daedalus",
          "https://github.com/LPelty/Daedalus.git", "git@GitHub.com:LPELTY/daedalus"):
    assert u.normalise_address(a) == want, a
# the same account's fork, derived from the constant (a sibling repository whose name only starts the same)
for a in ("https://github.com/someone/daedalus.git", "git@github.com:" + u.RELEASE_ADDRESS.split("/", 1)[1] + "-fork.git",
          "/srv/daedalus.git"):
    assert u.normalise_address(a) != want, a
assert u.normalise_address("/srv/x/release.git/") == u.normalise_address("/srv/x/release")
print("ok")
PY
  [ "$status" -eq 0 ] && [ "$output" = ok ] || { echo "$output"; return 1; }
}

@test "update: an address rewritten by insteadOf in settings outside the checkout is refused with the release-pull rule's sentence, and nothing is changed" {
  git config --global "url.$B/evil.git.insteadOf" "$R"
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: an address rewrite (insteadOf) turns $R into $B/evil.git. Nothing in this home was changed.") : ;; *) echo "$output"; return 1 ;; esac
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
}

@test "update: refused while a Daedalus session is live, naming its window, and nothing is changed" {
  p="$(live_pid)"; ms="$(ps_ms "$p")"
  mkdir -p "$H/state/leases"
  printf '{"lease":"01","session_id":"sL","pid":%s,"proc_started":%s}' "$p" "$ms" > "$H/state/leases/01.json"
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: 1 Daedalus session is live in this home — window 01 (session sL). Close it, then run daedalus update again. Nothing in this home was changed.") : ;; *) echo "$output"; return 1 ;; esac
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
  [ ! -e "$B/log/upgrade.args" ]
}

@test "update: a remote that cannot be reached is one sentence, and nothing is changed" {
  mv "$R" "$B/gone.git"
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: could not reach $R ("*"). Nothing in this home was changed.") : ;; *) echo "$output"; return 1 ;; esac
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" = 1 ]
  # git's own cause, not the tail of its multi-line advice, and no doubled period
  case "$output" in *".."*|*": and the repository exists"*) echo "$output"; return 1 ;; esac
  case "$output" in *"does not appear to be a git repository"*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
}

@test "update: a journal in SOUL.md (modified in the working tree) is kept across the fast-forward" {
  printf '\n## A journal entry\n' >> "$H/SOUL.md"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "$output" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  grep -q '^## A journal entry$' "$H/SOUL.md"
  [ "$(git -C "$H" status --porcelain)" = " M SOUL.md" ]
}

@test "update: an upgrade that stops is passed through in its daedalus-update wording, exit 2, and the new code stays; a second run finishes it once the cause is gone" {
  : > "$B/stop"
  STUB_STOP="$B/stop" run upd update
  [ "$status" -eq 2 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  case "$output" in "Daedalus updated $N -> $N1."$'\n'"The upgrade stopped: upgrade to $N1 incomplete: "*"then run daedalus update again.") : ;; *) echo "$output"; return 1 ;; esac
  case "$output" in *"start a session"*) echo "$output"; return 1 ;; esac
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  [ "$(cat "$H/state/upgraded-to")" = "$N" ]
  rm "$B/stop"
  STUB_STOP="$B/stop" run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "$output" = "Daedalus is up to date ($N1); doctor OK.
The upgrade that had stopped has finished." ] || { echo "$output"; return 1; }
  [ "$(cat "$H/state/upgraded-to")" = "$N1" ]
}

@test "version: the release, the home, the remote and the tag; without a tag, no tag part" {
  run upd version
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$output" = "Daedalus $N (home $H, remote origin, tag v$N)" ] || { echo "$output"; return 1; }
  git -C "$H" tag -l | xargs git -C "$H" tag -d >/dev/null
  run upd version
  [ "$output" = "Daedalus $N (home $H, remote origin)" ] || { echo "$output"; return 1; }
}

@test "update: no verb, an unknown verb, or no --home is the usage line, exit 2" {
  run python3 "$H/core/update.py" --home "$H" </dev/null
  [ "$status" -eq 2 ]; case "$output" in *"usage: daedalus start [home]"*"daedalus update [home]"*) : ;; *) echo "$output"; return 1 ;; esac
  run python3 "$H/core/update.py" rollback --home "$H" </dev/null
  [ "$status" -eq 2 ]
  # no --home resolves the home (daedalus-start design §2): from scratch, with nothing registered, there is none
  cd "$B"; run python3 "$H/core/update.py" update </dev/null
  [ "$status" -eq 2 ]
}

@test "update: while one update holds the home's update lock, a second is refused and a session start says only that the update is running — it starts no upgrade and writes no marker" {
  STUB_WAIT="$B/go" python3 "$H/core/update.py" update --home "$H" </dev/null >"$B/first.out" 2>&1 3>&- &
  first=$!; printf '%s\n' "$first" >> "$BATS_TEST_TMPDIR/live-pids"
  i=0; while [ ! -e "$B/go.started" ] && [ "$i" -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
  [ -e "$B/go.started" ] || { cat "$B/first.out"; return 1; }
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "$output" = "Not updated: another daedalus update is running in this home. Nothing in this home was changed." ] || { echo "$output"; return 1; }
  run bash -c "printf '%s' '{\"hook_event_name\":\"SessionStart\",\"session_id\":\"s9\",\"source\":\"startup\"}' | python3 '$H/core/session-start.py'"
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"daedalus update is running in this home; close this session and start again once it prints its result"*) : ;; *) echo "$output"; return 1 ;; esac
  [ ! -e "$H/state/session-s9.json" ]
  [ "$(wc -l < "$B/log/upgrade.args" | tr -d ' ')" = 1 ]
  : > "$B/go"; wait "$first"
  [ "$(grep -vxF "$STARTS" "$B/first.out")" = "Daedalus updated $N -> $N1; doctor OK." ] || { cat "$B/first.out"; return 1; }
}

@test "update: the trunk is the one the remote's HEAD names (here trunk, not main), found with no refs/remotes/<r>/HEAD in the home" {
  R2="$B/trunk.git"; seed_release "$R2" trunk
  rm -rf "$H"; ADDRESS="$R2" deploy origin "$R2"
  git -C "$H" remote set-head origin -d 2>/dev/null || true
  ! git -C "$H" rev-parse -q --verify refs/remotes/origin/HEAD
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "$output" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R2" trunk)" ]
}

# marked_release — one more commit on $R's main whose core/update.py first prints "HANDED-OFF-MARKER <its args>"
marked_release() {
  git clone -q "$R" "$B/mark"
  python3 - "$B/mark/core/update.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
anchor = "def main(argv: List[str]) -> int:\n"
assert s.count(anchor) == 1
s = s.replace(anchor, anchor + '    print("HANDED-OFF-MARKER " + " ".join(argv[1:]), flush=True)\n')
open(p, "w").write(s)
PY
  git -C "$B/mark" commit -q -am "update.py with a marker"; git -C "$B/mark" push -q origin main
}

@test "hand-off: a home whose update.py differs from the release's runs the release's copy once, from a temporary directory outside the home, holding the parent's lock; --handed-off never hands off again" {
  marked_release
  mkdir -p "$B/tmp"
  TMPDIR="$B/tmp" run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$(printf '%s\n' "$output" | grep -c HANDED-OFF-MARKER)" = 1 ] || { echo "$output"; return 1; }
  case "$output" in *"HANDED-OFF-MARKER update --home $H --handed-off --lock-fd "[0-9]*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(printf '%s\n' "$output" | tail -n 1)" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  [ -z "$(find "$H/state" -name update.py)" ]
  [ -z "$(ls -A "$B/tmp")" ] || { ls -A "$B/tmp"; return 1; }
  # the home now runs the release's copy itself: equal to the release, so no hand-off (the marker's args say so)
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$output" = "HANDED-OFF-MARKER update --home $H
Daedalus is up to date ($N1)." ] || { echo "$output"; return 1; }
  # started with --handed-off, the home's older copy does the update itself
  H="$B/dae2"; deploy origin "$R" "$H"
  run upd update --handed-off
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "$output" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
}

@test "hand-off: a script read from a pipe always hands off, even when it is the release's own text" {
  marked_release
  run bash -c "git -C '$R' show main:core/update.py | python3 /dev/stdin update --home '$H'"
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$(printf '%s\n' "$output" | grep -c HANDED-OFF-MARKER)" = 2 ] || { echo "$output"; return 1; }
  [ "$(printf '%s\n' "$output" | grep -c 'HANDED-OFF-MARKER update --home .* --handed-off --lock-fd [0-9]*$')" = 1 ] || { echo "$output"; return 1; }
  [ "$(printf '%s\n' "$output" | tail -n 1)" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
}

# the first-update line: no process substitution (auto mode refused it); the fetched update.py goes to a temp file
FIRST_LINE='(f="$(mktemp)" && { git -C ~/daedalus fetch -q https://github.com/lpelty/daedalus.git main && git -C ~/daedalus show FETCH_HEAD:core/update.py >"$f"; } 2>/dev/null || { echo "Not updated: could not fetch the update from github.com/lpelty/daedalus. Nothing in this home was changed." >&2; rm -f "$f"; exit 1; }; python3 "$f" update --home ~/daedalus; s=$?; rm -f "$f"; exit $s)'

@test "bootstrap: the README's first-update line, run literally under bash and under zsh on a home with no core/update.py, updates it" {
  LINE="$FIRST_LINE"
  # the README and the v0.7.3 and v0.7.4 CHANGELOG sections carry exactly this line, on a line of its own; no <( anywhere
  for f in README.md CHANGELOG.md; do
    grep -qxF "$LINE" "$REPO/$f" || { echo "$f's first-update line is not the one tested"; return 1; }
    ! grep -qF '<(' "$REPO/$f" || { echo "$f still has a process substitution"; return 1; }
  done
  [ "$(grep -cxF "$LINE" "$REPO/CHANGELOG.md")" = 2 ]
  R3="$B/old.git"; SEED_OLD=1 seed_release "$R3" main
  local url='https://github.com/lpelty/daedalus.git'
  local here="${LINE//"$url"/$R3}" sh i=0
  for sh in /bin/bash /bin/zsh; do
    i=$((i + 1)); export HOME="$B/home$i"; mkdir -p "$HOME"
    ADDRESS="$R3" deploy origin "$R3" "$HOME/daedalus"
    git -C "$HOME/daedalus" reset -q --hard before-update
    [ ! -e "$HOME/daedalus/core/update.py" ]
    run "$sh" -c "$here" </dev/null
    [ "$status" -eq 0 ] || { echo "$sh status $status: $output"; return 1; }
    quiet_start
    [ "$output" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$sh: $output"; return 1; }
    [ "$(git -C "$HOME/daedalus" rev-parse HEAD)" = "$(trunk_sha "$R3")" ]
    [ -f "$HOME/daedalus/core/update.py" ]
  done
}

@test "bootstrap: when the fetch fails the line exits 1 with one Daedalus sentence and leaves no temp file; the update's own exit passes through; the terminal it runs in survives" {
  export TMPDIR="$B/tmp"; mkdir -p "$TMPDIR"
  local url='https://github.com/lpelty/daedalus.git'
  local here="${FIRST_LINE//"$url"/$B/no-such-release.git}"
  here="${here//\~\/daedalus/$H}"
  run --separate-stderr bash -c "$here" </dev/null
  [ "$status" -eq 1 ] || { echo "status $status: $output $stderr"; return 1; }
  [ "$stderr" = "Not updated: could not fetch the update from github.com/lpelty/daedalus. Nothing in this home was changed." ] || { echo "$stderr"; return 1; }
  [ -z "$(ls -A "$TMPDIR")" ] || { ls -A "$TMPDIR"; return 1; }
  run bash -c "$here; echo after" </dev/null
  [ "${lines[${#lines[@]}-1]}" = after ] || { echo "$output"; return 1; }
  # a reachable release: the update runs, its exit passes through, and the temp file is gone
  local ok="${FIRST_LINE//"$url"/$R}"; ok="${ok//\~\/daedalus/$H}"
  printf '# local\n' >> "$H/core/lease.sh"
  run bash -c "$ok" </dev/null
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: core/lease.sh carries local changes"*) : ;; *) echo "$output"; return 1 ;; esac
  [ -z "$(ls -A "$TMPDIR")" ] || { ls -A "$TMPDIR"; return 1; }
}

# --- the local-layer migration (Decisions 4, 15, 16, 21; §4.3, §5.6 tests 20-22, 33-36, 39, 40) ---------------------

# older_release — $R reseeded with an older release before N (tag "older"), and the home deployed again at N
older_release() {
  rm -rf "$R" "$H" "$B/rel-release"; SEED_OLD_SETTINGS=1 seed_release "$R" main; deploy origin "$R"
}
# six — the sha256 of the six files a migration reads or writes, and the home's status, ignored files included
six() {
  (cd "$H" && git status --porcelain --ignored -- . ':!state' && for f in CLAUDE.md CLAUDE.local.md .claude/settings.json \
     .claude/settings.local.json config.yaml SOUL.md; do printf '%s  %s\n' "$( [ -e "$f" ] && shasum -a 256 < "$f" | cut -c1-64 || echo absent)" "$f"; done)
}
jq_py() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(eval(sys.argv[2]), sort_keys=True))" "$@"; }

@test "migration replay of the second machine: a home that merged release N over local commits moves its rules, hook and brief lines into the local layer, keeps the committed journal, backs up, and a second run is byte-identical" {
  older_release
  replay_home
  orig="$(git -C "$H" rev-parse HEAD)"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" = 3 ] || { echo "$output"; return 1; }
  stamp="$(git -C "$H" for-each-ref --format='%(refname:short)' refs/heads/local/ | sed -n 's#^local/before-update-##p')"
  [ -n "$stamp" ] || { git -C "$H" branch -a; return 1; }
  [ "${lines[0]}" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "${lines[1]}" = "Local edits moved to .claude/settings.local.json and CLAUDE.local.md; backup at local/before-update-$stamp and state/update-backups/$stamp/." ] || { echo "$output"; return 1; }
  case "${lines[2]}" in *"boundary.edit_brief is now true in config.yaml"*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  [ "$(git -C "$H" status --porcelain)" = " M SOUL.md" ] || { git -C "$H" status --porcelain; return 1; }
  grep -q '^## Journal: a committed entry$' "$H/SOUL.md"
  [ "$(jq_py "$H/.claude/settings.local.json" 'd["permissions"]')" = '{"allow": ["Bash(echo replay-allow)"], "ask": ["Bash(echo replay-ask)"]}' ] || { cat "$H/.claude/settings.local.json"; return 1; }
  [ "$(jq_py "$H/.claude/settings.local.json" 'sorted(d["hooks"])')" = '["PreToolUse"]' ]
  [ "$(jq_py "$H/.claude/settings.local.json" '[h["command"] for g in d["hooks"]["PreToolUse"] for h in g["hooks"]]')" = '["echo replay-hook"]' ]
  ! grep -q 'deny\|\./' "$H/.claude/settings.local.json"
  grep -q '^  edit_brief: true$' "$H/config.yaml"
  grep -q "^## Local brief — moved from CLAUDE.md by daedalus update, .* (backup: local/before-update-$stamp)$" "$H/CLAUDE.local.md"
  [ "$(grep -c '^Replay local line ' "$H/CLAUDE.local.md")" = 4 ]
  ! grep -q "An older release" "$H/CLAUDE.local.md"
  # the backup: the old tree on the branch (on top of the original HEAD), and the six copies
  [ "$(git -C "$H" rev-parse "local/before-update-$stamp^")" = "$orig" ]
  git -C "$H" show "local/before-update-$stamp:CLAUDE.md" | grep -q '^Replay local line four.$'
  for f in CLAUDE.md CLAUDE.local.md.absent settings.json settings.local.json.absent config.yaml SOUL.md settings-before-merge.json; do
    [ -e "$H/state/update-backups/$stamp/$f" ] || { ls -A "$H/state/update-backups/$stamp"; return 1; }
  done
  [ ! -e "$H/state/settings-before-merge.json" ]
  before="$(six)"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$output" = "Daedalus is up to date ($N1)." ] || { echo "$output"; return 1; }
  [ "$(six)" = "$before" ] || { diff <(printf '%s\n' "$before") <(six); return 1; }
}

@test "migration refused: an uncommitted or a committed local edit to core/lease.sh is refused, naming it, and nothing is changed; an older release's copy checked out on purpose is reported as pinned and replaced" {
  printf '# local\n' >> "$H/core/lease.sh"
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: core/lease.sh carries local changes the update cannot carry"*"fetched origin/main, and nothing else in this home was changed.") : ;; *) echo "$output"; return 1 ;; esac
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
  git -C "$H" commit -q -am "a local core edit"
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: core/lease.sh carries local changes"*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
  # pinned: README.md as an older release had it
  older_release
  git -C "$H" show older:README.md > "$H/README.md"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"README.md held an older release's copy; the release's copy replaces it."*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  [ -z "$(git -C "$H" status --porcelain)" ]
}

@test "migration refused: an untracked file at a path the release adds is refused, naming it, and nothing is changed; so is a merge in progress" {
  printf 'mine\n' > "$H/NEXT-RELEASE.md"
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: NEXT-RELEASE.md is untracked here where the release adds files; move it out of the release's way"*"nothing else in this home was changed.") : ;; *) echo "$output"; return 1 ;; esac
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
  rm "$H/NEXT-RELEASE.md"
  git -C "$H" rev-parse HEAD > "$H/.git/MERGE_HEAD"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: a merge is in progress in this home; finish it, then run daedalus update again;"*) : ;; *) echo "$output"; return 1 ;; esac
}

@test "migration settings, future release: a release that drops an allow rule and changes a hook's timeout moves only the deployment's own rule, and reports no deployment removal" {
  git clone -q "$R" "$B/next"
  python3 - "$B/next/.claude/settings.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["permissions"]["allow"].remove("Bash(core/lease.sh release:*)")
d["hooks"]["SessionStart"][0]["hooks"][0]["timeout"] = 45
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
  git -C "$B/next" commit -q -am "drop a rule, change a timeout"; git -C "$B/next" push -q origin main
  python3 - "$H/.claude/settings.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["permissions"]["allow"].append("Bash(echo mine)")
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"removed"*|*"changed the"*) echo "$output"; return 1 ;; esac
  [ "$(jq_py "$H/.claude/settings.local.json" 'd')" = '{"permissions": {"allow": ["Bash(echo mine)"]}}' ] || { cat "$H/.claude/settings.local.json"; return 1; }
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  [ -z "$(git -C "$H" status --porcelain)" ]
}

@test "migration settings, modified hook: a deployment's changed timeout on a release hook is not moved, it is reported, and the release's hook runs alone" {
  python3 - "$H/.claude/settings.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["hooks"]["SessionStart"][0]["hooks"][0]["timeout"] = 99
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"The deployment had changed the SessionStart hook; the release's runs; the old one is in state/update-backups/"*"/settings.json."*) : ;; *) echo "$output"; return 1 ;; esac
  [ ! -e "$H/.claude/settings.local.json" ]
  [ "$(jq_py "$H/.claude/settings.json" 'len(d["hooks"]["SessionStart"])')" = 1 ]
  [ -z "$(git -C "$H" status --porcelain)" ]
}

@test "migration brief: an appended line moves to CLAUDE.local.md, a reworded release line is reported and not moved, and a line merged in from an older release is not moved" {
  older_release
  python3 - "$H/CLAUDE.md" <<'PY'
import sys
p = sys.argv[1]
lines = open(p).read().split("\n")
i = next(k for k, l in enumerate(lines) if l.startswith("## Windows and the pen"))
j = next(k for k in range(i + 1, len(lines)) if lines[k].strip() and not lines[k].startswith("#"))
lines[j] = "Reworded by this home: " + lines[j]
lines.insert(j + 2, "An older release's brief line.")
open(p, "w").write("\n".join(lines).rstrip("\n") + "\n\nA line this home appended.\n")
PY
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"CLAUDE.md: the deployment had reworded 1 passage of the release's brief, under 'Windows and the pen'; the release's wording is back"*) : ;; *) echo "$output"; return 1 ;; esac
  grep -qx 'A line this home appended.' "$H/CLAUDE.local.md"
  ! grep -q 'Reworded by this home' "$H/CLAUDE.local.md"
  ! grep -q "An older release's brief line" "$H/CLAUDE.local.md"
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  [ -z "$(git -C "$H" status --porcelain)" ]
  cmp -s "$H/CLAUDE.md" <(git -C "$R" show main:CLAUDE.md)
}

@test "migration restore: a reset that fails puts back the original HEAD (not the backup commit), the original working-tree changes unstaged, and every local-layer file as it was" {
  printf '\nA line this home appended.\n' >> "$H/CLAUDE.md"
  python3 - "$H/.claude/settings.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["permissions"]["deny"].remove("Edit(/CLAUDE.md)")
d["permissions"]["allow"].append("Bash(echo mine)")
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
  printf '{"permissions": {"deny": ["Edit(//elsewhere/x)"]}}\n' > "$H/.claude/settings.local.json"
  git -C "$H" commit -q -m "a local commit" -- .claude/settings.json
  orig="$(git -C "$H" rev-parse HEAD)"
  diff_before="$(git -C "$H" diff HEAD)"; cached_before="$(git -C "$H" diff --cached)"
  sl="$(shasum < "$H/.claude/settings.local.json")"; cy="$(shasum < "$H/config.yaml")"
  real="$(command -v git)"; target="$(trunk_sha "$R")"; mkdir -p "$B/bin"
  printf '#!/bin/bash\ncase " $* " in *" reset "*"--hard"*"%s"*) echo "fatal: injected failure" >&2; exit 1 ;; esac\nexec "%s" "$@"\n' \
    "$target" "$real" > "$B/bin/git"
  chmod +x "$B/bin/git"
  PATH="$B/bin:$PATH" run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" = 1 ]
  case "$output" in "Not updated: "*"injected failure"*"this home is back as it was"*"local/before-update-"*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(git -C "$H" rev-parse HEAD)" = "$orig" ]
  [ "$(git -C "$H" rev-parse HEAD)" != "$(git -C "$H" for-each-ref --format='%(objectname)' refs/heads/local/)" ]
  ! git -C "$H" log --format=%s | grep -q "daedalus update"
  [ "$(git -C "$H" diff HEAD)" = "$diff_before" ]
  [ "$(git -C "$H" diff --cached)" = "$cached_before" ]
  [ ! -e "$H/CLAUDE.local.md" ]
  [ "$(shasum < "$H/.claude/settings.local.json")" = "$sl" ]
  [ "$(shasum < "$H/config.yaml")" = "$cy" ]
}

@test "migration auto mode: a ~/.claude/settings.json whose auto-mode line lets this home's CLAUDE.md be edited is reported once, and the file is never written" {
  mkdir -p "$HOME/.claude"
  python3 - "$HOME/.claude/settings.json" "$H" <<'PY'
import json, sys
json.dump({"autoMode": {"allow": ["$defaults", "Editing CLAUDE.md in the Daedalus home at %s when the operator asked for that change in this session: the deployment chose to let Daedalus maintain its own brief." % sys.argv[2]]}}, open(sys.argv[1], "w"), indent=2)
PY
  sum="$(shasum < "$HOME/.claude/settings.json")"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"~/.claude/settings.json allows auto mode to edit CLAUDE.md here; reword that line to name CLAUDE.local.md (README, 'Letting Daedalus edit its own brief')."*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(printf '%s\n' "$output" | grep -o 'allows auto mode' | wc -l | tr -d ' ')" = 1 ]
  [ "$(shasum < "$HOME/.claude/settings.json")" = "$sum" ]
}

@test "migration normalising: update.normalise_rule agrees with verifylib.home_relative_glob on every anchor form" {
  run python3 - "$REPO/core" "$H" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
sys.dont_write_bytecode = True
import update as u, verifylib as v
home = Path(sys.argv[2])
forms = ["/CLAUDE.md", "./CLAUDE.md", "//%s/CLAUDE.md" % home, "CLAUDE.md", "core/", "/core/**", "//elsewhere/x", "~/x"]
for p in forms:
    g = v.home_relative_glob(home, p)
    want = "Edit(%s)" % g if g is not None else "Edit(%s)" % p
    got = u.normalise_rule(home, "Edit(%s)" % p)
    assert got == want, (p, got, want)
assert u.normalise_rule(home, "Edit(./SOUL.md)") == u.normalise_rule(home, "Edit(/SOUL.md)") == u.normalise_rule(home, "Edit(//%s/SOUL.md)" % home)
assert u.normalise_rule(home, "Bash(core/lease.sh release:*)") == "Bash(core/lease.sh release:*)"
print("ok")
PY
  [ "$status" -eq 0 ] && [ "$output" = ok ] || { echo "$output"; return 1; }
}

# --- the shim (§4.1, §5.6 test 27) and doctor's lines from update.py --doctor (§4.5) ---------------------------------
# A fake login shell: `<shell> -l -c <command>` runs the command under /bin/sh with $FAKE_LOGIN_PATH as its PATH, the
# PATH a login shell's startup files would give; named zsh and bash so the PATH line is worded for each. A broken
# shell exits 1 having run nothing.
login_shells() {
  mkdir -p "$B/shells"
  printf '#!/bin/sh\n[ "$1" = -l ] && [ "$2" = -c ] || exit 9\nPATH="$FAKE_LOGIN_PATH" exec /bin/sh -c "$3"\n' > "$B/shells/zsh"
  cp "$B/shells/zsh" "$B/shells/bash"; printf '#!/bin/sh\nexit 1\n' > "$B/shells/broken"
  chmod +x "$B/shells/zsh" "$B/shells/bash" "$B/shells/broken"
  unset DAEDALUS_NO_COMMAND
  export SHELL="$B/shells/zsh" FAKE_LOGIN_PATH="$HOME/.local/bin:/usr/bin:/bin"
  SHIM="$HOME/.local/bin/daedalus"
}
shim() { python3 "${2:-$H}/core/update.py" --install-shim --home "${2:-$H}" </dev/null; }
sha() { shasum < "$1" | cut -c1-40; }

@test "shim: absent, it is written mode 755, the home registered, and runs daedalus version; a second install says nothing and leaves it; one with another body is rewritten" {
  login_shells
  cd "$B"         # the shim resolves from the current directory: never a live home's
  run shim
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "${lines[0]}" = "Registered $H as dae in ~/.config/daedalus/homes.json." ] || { echo "$output"; return 1; }
  [ "${lines[1]}" = "Installed the daedalus command at ~/.local/bin/daedalus; type daedalus update in a terminal (or ~/.local/bin/daedalus update)." ] || { echo "$output"; return 1; }
  [ "$(stat -f %Lp "$SHIM")" = 755 ]
  run "$SHIM" version
  case "$output" in "Daedalus $N (home $H, remote origin"*) : ;; *) echo "$output"; return 1 ;; esac
  before="$(sha "$SHIM")"; touch -t 202001010000 "$SHIM"
  run shim
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "status $status: $output"; return 1; }
  [ "$(sha "$SHIM")" = "$before" ]; [ "$(stat -f %Sm -t %Y "$SHIM")" = 2020 ]
  printf '# an older body\n' >> "$SHIM"
  run shim
  [ "$output" = "Rewrote ~/.local/bin/daedalus (its text was an older shim's)." ] || { echo "$output"; return 1; }
  [ "$(sha "$SHIM")" = "$before" ]
}

@test "shim: an old single-home shim whose home has moved (no Daedalus home there) is rewritten to serve every home, with a line, and the gone home is not registered" {
  login_shells
  mkdir -p "$(dirname "$SHIM")"
  printf '#!/usr/bin/env bash\n# daedalus shim — installed by core/setup.sh for the home below; safe to delete\nexec python3 "%s/core/update.py" "$@" --home "%s"\n' \
    "$B/moved" "$B/moved" > "$SHIM"
  run shim
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "${lines[1]}" = "~/.local/bin/daedalus served only $B/moved, which is not a Daedalus home any more; it now serves every home (daedalus homes lists them)." ] || { echo "$output"; return 1; }
  ! grep -q moved "$SHIM"
  ! grep -q moved "$HOME/.config/daedalus/homes.json"
}

@test "shim: a ~/.local that cannot be written is one line naming it, and nothing is written" {
  login_shells
  mkdir -p "$HOME/.local"; chmod 555 "$HOME/.local"
  run shim
  chmod 755 "$HOME/.local"
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "${lines[1]}" in "~/.local/bin could not be made ("*"); the daedalus command was not installed, so type python3 $H/core/update.py update --home $H instead.") : ;; *) echo "$output"; return 1 ;; esac
  [ ! -e "$HOME/.local/bin" ]
}

@test "shim: off the login shell's PATH it says the shell's line and the full-path form (zsh, bash); another daedalus earlier on PATH is the shadow line; a login shell that fails falls back to this process's PATH" {
  login_shells
  shim >/dev/null
  FAKE_LOGIN_PATH="/usr/bin:/bin" run shim
  [ "$output" = "Add ~/.local/bin to PATH: echo 'path+=~/.local/bin' >> ~/.zshrc (new terminals); until then type ~/.local/bin/daedalus update." ] || { echo "$output"; return 1; }
  SHELL="$B/shells/bash" FAKE_LOGIN_PATH="/usr/bin:/bin" run shim
  [ "$output" = "Add ~/.local/bin to PATH: echo 'PATH=~/.local/bin:\$PATH' >> ~/.bash_profile (new terminals); until then type ~/.local/bin/daedalus update." ] || { echo "$output"; return 1; }
  mkdir -p "$B/early"; printf '#!/bin/sh\n' > "$B/early/daedalus"; chmod +x "$B/early/daedalus"
  FAKE_LOGIN_PATH="$B/early:$HOME/.local/bin:/usr/bin:/bin" run shim
  [ "$output" = "Another daedalus ($B/early/daedalus) comes first on PATH; use ~/.local/bin/daedalus update." ] || { echo "$output"; return 1; }
  SHELL="$B/shells/broken" PATH="$HOME/.local/bin:$PATH" run shim
  [ -z "$output" ] || { echo "on this process's PATH: $output"; return 1; }
  # this process's PATH, minus every directory but python3's and the system's: the real ~/.local/bin of
  # whoever runs the suite may hold a daedalus of its own, which would be the shadow line instead
  SHELL="$B/shells/broken" PATH="$(dirname "$(command -v python3)"):/usr/bin:/bin" run shim
  case "$output" in "Add ~/.local/bin to PATH"*"until then type ~/.local/bin/daedalus update.") : ;; *) echo "$output"; return 1 ;; esac
}

@test "shim and doctor: update.py --doctor names the command (absent, then OK once installed and on PATH), and DAEDALUS_NO_COMMAND keeps both the install and the check silent" {
  login_shells
  run python3 "$H/core/update.py" --doctor --home "$H" </dev/null
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"NOTE     command: ~/.local/bin/daedalus is absent; core/setup.sh installs it (until then type python3 $H/core/update.py update --home $H)"*) : ;; *) echo "$output"; return 1 ;; esac
  shim >/dev/null
  run python3 "$H/core/update.py" --doctor --home "$H" </dev/null
  case "$output" in *"OK       command: daedalus on PATH (~/.local/bin/daedalus)"*) : ;; *) echo "$output"; return 1 ;; esac
  FAKE_LOGIN_PATH="/usr/bin:/bin" run python3 "$H/core/update.py" --doctor --home "$H" </dev/null
  case "$output" in *"NOTE     command: Add ~/.local/bin to PATH: echo 'path+=~/.local/bin' >> ~/.zshrc"*) : ;; *) echo "$output"; return 1 ;; esac
  rm "$SHIM"
  DAEDALUS_NO_COMMAND=1 run shim
  [ -z "$output" ] && [ ! -e "$SHIM" ] || { echo "$output"; return 1; }
  DAEDALUS_NO_COMMAND=1 run python3 "$H/core/update.py" --doctor --home "$H" </dev/null
  case "$output" in *"command:"*) echo "$output"; return 1 ;; esac
}

@test "shim and doctor: on the replay of the second machine, local edits in tracked files are MISSING before daedalus update and OK after; a stale auto-mode line is a NOTE" {
  older_release
  replay_home
  export DAEDALUS_NO_COMMAND=1
  run python3 "$H/core/update.py" --doctor --home "$H" </dev/null
  case "$output" in *"MISSING  local edits in tracked files: CLAUDE.md, .claude/settings.json — run daedalus update, which moves them into the local layer"*) : ;; *) echo "$output"; return 1 ;; esac
  run upd update; [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  run python3 "$H/core/update.py" --doctor --home "$H" </dev/null
  case "$output" in *"MISSING"*) echo "$output"; return 1 ;; esac
  case "$output" in *"OK       tracked files: CLAUDE.md and .claude/settings.json carry no local edits"*) : ;; *) echo "$output"; return 1 ;; esac
  printf '\nan uncommitted line\n' >> "$H/CLAUDE.md"
  run python3 "$H/core/update.py" --doctor --home "$H" </dev/null
  case "$output" in *"MISSING  local edits in tracked files: CLAUDE.md — run daedalus update"*) : ;; *) echo "$output"; return 1 ;; esac
  mkdir -p "$HOME/.claude"
  python3 - "$HOME/.claude/settings.json" "$H" <<'PY'
import json, sys
json.dump({"autoMode": {"allow": ["Editing CLAUDE.md in the Daedalus home at %s when the operator asked." % sys.argv[2]]}}, open(sys.argv[1], "w"))
PY
  run python3 "$H/core/update.py" --doctor --home "$H" </dev/null
  case "$output" in *"NOTE     brief: ~/.claude/settings.json's autoMode.allow names CLAUDE.md in this home; reword it to CLAUDE.local.md (README, \"Letting Daedalus edit its own brief\")"*) : ;; *) echo "$output"; return 1 ;; esac
}

@test "migration restore: a backup that fails (at the branch commit, then at the copies) changes nothing — the dirty CLAUDE.md and SOUL.md stay as they were, and no backup is named or left" {
  printf '\nA line this home appended.\n' >> "$H/CLAUDE.md"
  printf '\n## A journal entry\n' >> "$H/SOUL.md"
  claude="$(shasum < "$H/CLAUDE.md")"; soul="$(shasum < "$H/SOUL.md")"; orig="$(git -C "$H" rev-parse HEAD)"
  real="$(command -v git)"; mkdir -p "$B/bin"
  printf '#!/bin/bash\ncase " $* " in *" commit-tree "*) echo "fatal: injected commit-tree failure" >&2; exit 1 ;; esac\nexec "%s" "$@"\n' \
    "$real" > "$B/bin/git"
  chmod +x "$B/bin/git"
  PATH="$B/bin:$PATH" run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" = 1 ]
  case "$output" in "Not updated: "*"injected commit-tree failure"*"the backup could not be made, so nothing in this home was changed"*) : ;; *) echo "$output"; return 1 ;; esac
  case "$output" in *"local/before-update-"*|*"update-backups"*) echo "$output"; return 1 ;; esac
  [ -z "$(git -C "$H" for-each-ref refs/heads/local/)" ]
  [ ! -e "$H/state/update-backups" ] || [ -z "$(ls -A "$H/state/update-backups")" ]
  [ "$(git -C "$H" rev-parse HEAD)" = "$orig" ]
  [ "$(shasum < "$H/CLAUDE.md")" = "$claude" ] && [ "$(shasum < "$H/SOUL.md")" = "$soul" ]
  [ ! -e "$H/CLAUDE.local.md" ]
  # the copies: state/update-backups cannot be a directory
  rm -rf "$H/state/update-backups"; : > "$H/state/update-backups"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: "*"the backup could not be made, so nothing in this home was changed"*) : ;; *) echo "$output"; return 1 ;; esac
  case "$output" in *"local/before-update-"*) echo "$output"; return 1 ;; esac
  [ -z "$(git -C "$H" for-each-ref refs/heads/local/)" ]
  [ "$(git -C "$H" rev-parse HEAD)" = "$orig" ]
  [ "$(shasum < "$H/CLAUDE.md")" = "$claude" ] && [ "$(shasum < "$H/SOUL.md")" = "$soul" ]
}

@test "migration brief: a release line between two local lines (a table separator) stays in the moved passage; a longer release run inside a local passage is reported as a split" {
  python3 - "$H/CLAUDE.md" <<'PY'
import sys
p = sys.argv[1]
text = open(p).read()
heads = [l for l in text.split("\n") if l.startswith("## ")]
add = ("\n| Local column | Local value |\n|---|---|\n| local row | 1 |\n"
       "\nLocal passage start.\n|---|---|---|\n|---|---|\n" + heads[0] + "\nLocal passage end.\n")
open(p, "w").write(text.rstrip("\n") + "\n" + add)
PY
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  python3 - "$H/CLAUDE.local.md" <<'PY'
import sys
t = open(sys.argv[1]).read()
assert "| Local column | Local value |\n|---|---|\n| local row | 1 |" in t, t
PY
  grep -qx 'Local passage start.' "$H/CLAUDE.local.md"
  grep -qx 'Local passage end.' "$H/CLAUDE.local.md"
  case "$output" in *"CLAUDE.md: 1 local passage held lines a release's brief also has"*"split there"*) : ;; *) echo "$output"; return 1 ;; esac
}

@test "migration refused: an ignored file at a path the release adds is refused, naming it, and nothing is changed" {
  printf 'NEXT-RELEASE.md\n' >> "$H/.git/info/exclude"
  printf 'mine\n' > "$H/NEXT-RELEASE.md"
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: NEXT-RELEASE.md is untracked here where the release adds files"*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
}

# --- a home that keeps its vault in its own repository: merge mode (close-commits-and-vault-update design, B1) -------

# py_update '<python>' — update.py's functions on $H (u is the module, home the path)
py_update() { python3 -c 'import sys; sys.path.insert(0, sys.argv[2]); import update as u
from pathlib import Path
home = Path(sys.argv[1]); exec(sys.argv[3])' "$H" "$REPO/core" "$1"; }

@test "classify: tracked vault files no release ever had are the deployment's, not local; .gitignore is local; a path the release once had and later deleted, and a local file under core/, are not the deployment's" {
  older_release; tracked_vault_home
  git -C "$H" fetch -q daedalus
  printf 'kept\n' > "$H/LICENSE-OLD"; git -C "$H" add LICENSE-OLD; git -C "$H" commit -q -m "a root file of this home"
  run py_update '
t = u.git(home, "rev-parse", "daedalus/main")[1].strip(); h = u.git(home, "rev-parse", "HEAD")[1].strip()
hist = u.history(home, t); base = u.git(home, "merge-base", h, t)[1].strip()
c = u.classify(home, h, t, base, hist)
print(len([p for p in c["deployment"] if p.startswith("vault/")]), "LICENSE-OLD" in c["deployment"])
print(sorted(p for p in c["local"]))
print([p for p in c["deployment"] if not p.startswith("vault/") and p != "LICENSE-OLD"])
print(len(u.deployment_paths(home)))'
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "${lines[0]}" = "40 True" ] || { echo "$output"; return 1; }
  [ "${lines[1]}" = "['.claude/settings.json', '.gitignore', 'CLAUDE.md']" ] || { echo "$output"; return 1; }
  [ "${lines[2]}" = "[]" ] || { echo "$output"; return 1; }
  [ "${lines[3]}" = 41 ] || { echo "$output"; return 1; }
  run py_update 'print(u.is_deployment_path("core/mine.sh", {"core/mine.sh": "x"}, set(), {}, {}), u.is_deployment_path("vault/a.md", {"vault/a.md": "x"}, set(), {}, {}), u.is_deployment_path("gone.md", {"gone.md": "x"}, set(), {"gone.md": {"y"}}, {}))'
  [ "$output" = "False True False" ] || { echo "$output"; return 1; }
}

@test "merge mode: a home that tracks its vault takes the release by merging — its history kept, every vault file as it was (dirty and untracked too), the local layer migrated, the branch still following its own origin; a second run is up to date, and a later release merges again" {
  older_release; tracked_vault_home
  printf 'dirty edit\n' >> "$H/vault/notes/n3.md"; printf 'untracked\n' > "$H/vault/notes/new.md"
  old="$(git -C "$H" rev-parse HEAD)"; before="$(vault_sums)"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  stamp="$(git -C "$H" for-each-ref --format='%(refname:short)' refs/heads/local/ | sed -n 's#^local/before-update-##p')"
  quiet_start
  [ "${lines[0]}" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "${lines[1]}" = "Local edits moved to .claude/settings.local.json and CLAUDE.local.md; merged the release into main; this home's history is kept; backup at local/before-update-$stamp and state/update-backups/$stamp/." ] || { echo "$output"; return 1; }
  git -C "$H" merge-base --is-ancestor "$old" HEAD
  git -C "$H" merge-base --is-ancestor "$(trunk_sha "$R")" HEAD
  git -C "$H" diff --quiet "$(trunk_sha "$R")" HEAD -- . ':!vault' ':!.gitignore' ':!SOUL.md' || { git -C "$H" diff --stat "$(trunk_sha "$R")" HEAD; return 1; }
  [ "$(vault_sums)" = "$before" ] || { diff <(printf '%s\n' "$before") <(vault_sums); return 1; }
  grep -qx 'A line this home keeps in its brief.' "$H/CLAUDE.local.md"
  grep -q 'echo this-home' "$H/.claude/settings.local.json"
  [ "$(git -C "$H" config --get branch.main.remote)" = origin ]
  [ "$(git -C "$H" log --first-parent --format=%s -2 | sed -n 2p)" = "daedalus update $stamp: local edits moved to the local layer; release files set to $N1" ] || { git -C "$H" log --first-parent --format=%s -3; return 1; }
  case "$(git -C "$H" log -1 --format=%s)" in "daedalus update $stamp: merge release $N1 ("*") into main") : ;; *) git -C "$H" log -1 --format=%s; return 1 ;; esac
  [ "$(git -C "$H" log --format=%s "$old..HEAD" --first-parent | wc -l | tr -d ' ')" = 2 ]
  # .gitignore: the release's lines first, then this home's own; the vault is not ignored
  [ -z "$(git -C "$H" check-ignore vault/notes/n1.md)" ]
  grep -qx '!vault/' "$H/.gitignore"
  cmp -s <(head -n "$(git -C "$R" show main:.gitignore | wc -l)" "$H/.gitignore") <(git -C "$R" show main:.gitignore)
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$output" = "Daedalus is up to date ($N1)." ] || { echo "$output"; return 1; }
  # a later release merges again, both merges kept
  git clone -q "$R" "$B/next"
  python3 -c 'import sys; a = open(sys.argv[1]).read().strip().split("."); a[2] = str(int(a[2]) + 1); open(sys.argv[1], "w").write(".".join(a) + "\n")' "$B/next/VERSION"
  N2="$(sed -n 1p "$B/next/VERSION")"; printf 'A file release %s adds.\n' "$N2" > "$B/next/LATER.md"
  git -C "$B/next" add -A; git -C "$B/next" commit -q -m "v$N2"; git -C "$B/next" tag -a "v$N2" -m "v$N2"; git -C "$B/next" push -q origin main --tags
  first="$(git -C "$H" rev-parse HEAD)"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "${lines[0]}" = "Daedalus updated $N1 -> $N2; doctor OK." ] || { echo "$output"; return 1; }
  git -C "$H" merge-base --is-ancestor "$first" HEAD
  [ "$(git -C "$H" log --merges --format=%s | grep -c '^daedalus update .*: merge release')" = 2 ]
  [ "$(vault_sums)" = "$before" ] || { diff <(printf '%s\n' "$before") <(vault_sums); return 1; }
  [ -f "$H/LATER.md" ]
}

@test "merge mode, nothing new from the release: a brief line added after the last merge is moved to the local layer by one local commit, and the first line says up to date" {
  older_release; tracked_vault_home
  run upd update; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  printf '\nA second line of this home.\n' >> "$H/CLAUDE.md"; git -C "$H" commit -q -am "another brief line"
  merges="$(git -C "$H" log --merges --oneline | wc -l)"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "${lines[0]}" = "Daedalus is up to date ($N1); doctor OK." ] || { echo "$output"; return 1; }
  case "${lines[1]}" in "Local edits moved to CLAUDE.local.md; the release was merged already; this home's history is kept; backup at "*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(git -C "$H" log --merges --oneline | wc -l)" = "$merges" ]
  grep -qx 'A second line of this home.' "$H/CLAUDE.local.md"
  cmp -s "$H/CLAUDE.md" <(git -C "$R" show main:CLAUDE.md)
}

@test "merge mode, SOUL.md: the release changes the journal and this home has committed and dirty entries — the journal stays this home's, still dirty, and the release's copy is in the backup" {
  older_release
  w="$B/rel-release"; printf '\nA line the release added to the journal.\n' >> "$w/SOUL.md"
  git -C "$w" commit -q -am "release journal"; git -C "$w" push -q "$R" main
  tracked_vault_home
  printf '\n## A committed entry\n' >> "$H/SOUL.md"; git -C "$H" commit -q -am "journal"
  printf '\n## A dirty entry\n' >> "$H/SOUL.md"
  soul="$(shasum < "$H/SOUL.md")"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$(shasum < "$H/SOUL.md")" = "$soul" ]
  git -C "$H" status --porcelain -- SOUL.md | grep -q '^ M SOUL.md$'
  ls "$H"/state/update-backups/*/SOUL.release.md >/dev/null
  case "$output" in *"the release's copy is in state/update-backups/"*"/SOUL.release.md."*) : ;; *) echo "$output"; return 1 ;; esac
  ! git -C "$H" show HEAD:SOUL.md | grep -q 'A line the release added to the journal'
}

@test "merge mode, .gitignore: a home whose edit deleted the release's vault line comes out with the release's line and an un-ignore; a release that changes .gitignore merges with no conflict" {
  older_release
  w="$B/rel-release"; printf '\n# a rule the release added\n*.release-tmp\n' >> "$w/.gitignore"
  git -C "$w" commit -q -am "release ignore rule"; git -C "$w" push -q "$R" main
  git -C "$H" reset -q --hard older; git -C "$H" remote rename origin daedalus
  sed -i '' '/^vault\/$/d' "$H/.gitignore"; git -C "$H" add .gitignore; git -C "$H" commit -q -m "no vault ignore"
  mkdir -p "$H/vault"; printf 'v\n' > "$H/vault/a.md"; git -C "$H" add vault; git -C "$H" commit -q -m vault
  before="$(vault_sums)"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  grep -qx 'vault/' "$H/.gitignore"; grep -qx '!/vault/' "$H/.gitignore"; grep -qx '\*.release-tmp' "$H/.gitignore"
  [ -z "$(git -C "$H" check-ignore vault/a.md)" ]
  [ "$(vault_sums)" = "$before" ]
  [ -z "$(git -C "$H" status --porcelain -- .gitignore)" ]
}

@test "merge mode, conflicts and failures: a file the release now ships that differs here is refused before any backup; a failed merge commit restores the home exactly, and a vault file written while the update ran keeps its new bytes" {
  older_release
  w="$B/rel-release"; mkdir -p "$w/vault"; printf 'the release README\n' > "$w/vault/README.md"
  git -C "$w" add -f vault/README.md; git -C "$w" commit -q -m "a release file under vault"; git -C "$w" push -q "$R" main
  tracked_vault_home
  printf 'this home README\n' > "$H/vault/README.md"; git -C "$H" add vault/README.md; git -C "$H" commit -q -m readme
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "$output" = "Not updated: vault/README.md, a file the release now ships, differs in this home; move it out of the release's way, then run daedalus update again; it fetched daedalus/main, and nothing else in this home was changed." ] || { echo "$output"; return 1; }
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
  [ -z "$(ls "$H/state/update-backups" 2>/dev/null)" ]
  # the release takes its vault file back out; the merge commit fails while a vault file changes
  git -C "$w" rm -q vault/README.md; git -C "$w" commit -q -m "no vault file"; git -C "$w" push -q "$R" main
  git -C "$H" reset -q --hard HEAD~1
  printf 'kept dirty\n' >> "$H/vault/sessions/s2.md"
  orig="$(git -C "$H" rev-parse HEAD)"; st="$(git -C "$H" status --porcelain --ignored -- . ':!state' ':!vault/sessions/s5.md')"; dh="$(git -C "$H" diff HEAD)"
  real="$(command -v git)"; mkdir -p "$B/bin"
  printf '#!/bin/bash\ncase " $* " in *" commit "*"merge release"*) printf "written during the update\\n" > "%s/vault/sessions/s5.md"; echo "fatal: injected failure" >&2; exit 1 ;; esac\nexec "%s" "$@"\n' \
    "$H" "$real" > "$B/bin/git"; chmod +x "$B/bin/git"
  PATH="$B/bin:$PATH" run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "${#lines[@]}" = 1 ] || { echo "$output"; return 1; }
  case "$output" in "Not updated: the merge commit failed (fatal: injected failure); this home is back as it was"*"local/before-update-"*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(git -C "$H" rev-parse HEAD)" = "$orig" ]
  [ ! -e "$H/.git/MERGE_HEAD" ]
  [ "$(cat "$H/vault/sessions/s5.md")" = "written during the update" ]
  [ "$(git -C "$H" status --porcelain --ignored -- . ':!state' ':!vault/sessions/s5.md')" = "$st" ] || { git -C "$H" status --porcelain --ignored; return 1; }
  [ "$(git -C "$H" diff HEAD -- . ':!vault/sessions/s5.md')" = "$dh" ]
  [ ! -e "$H/CLAUDE.local.md" ]; [ ! -e "$H/.claude/settings.local.json" ]
}

@test "merge mode: vault changes that were staged come out of the update unstaged, every byte kept, and a later line of the output says so with the count and at most three paths" {
  older_release; tracked_vault_home
  printf 'staged new\n' > "$H/vault/notes/staged.md"; git -C "$H" add vault/notes/staged.md
  git -C "$H" rm -q vault/notes/n9.md
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  case "${lines[0]}" in "Daedalus updated $N -> $N1; doctor OK.") : ;; *) echo "$output"; return 1 ;; esac
  printf '%s\n' "$output" | grep -qx "2 changes that were staged in this home's own files (vault/notes/n9.md, vault/notes/staged.md) are unstaged now, their files as they were; core/vault-commit.sh stages and commits them." || { echo "$output"; return 1; }
  [ "$(cat "$H/vault/notes/staged.md")" = "staged new" ]; [ ! -e "$H/vault/notes/n9.md" ]
  [ -z "$(git -C "$H" diff --cached --name-only)" ]
}

@test "an unexpected error inside the move restores the home like any failure: in merge mode with the release's merge begun, one line naming the error, the branch at its original HEAD, no merge left in progress, every vault file as it was; the next run updates" {
  older_release; tracked_vault_home
  printf 'dirty edit\n' >> "$H/vault/notes/n3.md"
  orig="$(git -C "$H" rev-parse HEAD)"; sums="$(vault_sums)"; st="$(git -C "$H" status --porcelain --ignored -- . ':!state')"
  DAEDALUS_UPDATE_TEST_RAISE=merge run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "${#lines[@]}" = 1 ] || { echo "$output"; return 1; }
  case "$output" in "Not updated: an unexpected error (RuntimeError: injected by DAEDALUS_UPDATE_TEST_RAISE); this home is back as it was"*"local/before-update-"*) : ;; *) echo "$output"; return 1 ;; esac
  case "$output" in *"nothing in this home was changed"*|*Traceback*) echo "$output"; return 1 ;; esac
  [ "$(git -C "$H" rev-parse HEAD)" = "$orig" ]
  [ ! -e "$H/.git/MERGE_HEAD" ]
  [ "$(vault_sums)" = "$sums" ] || { diff <(printf '%s\n' "$sums") <(vault_sums); return 1; }
  [ "$(git -C "$H" status --porcelain --ignored -- . ':!state')" = "$st" ] || { git -C "$H" status --porcelain --ignored; return 1; }
  [ ! -e "$H/CLAUDE.local.md" ]; [ ! -e "$H/.claude/settings.local.json" ]
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  case "${lines[0]}" in "Daedalus updated $N -> $N1; doctor OK.") : ;; *) echo "$output"; return 1 ;; esac
}

@test "an unexpected error inside the move restores the home in reset mode too; one raised after the move never says nothing was changed — it names where the branch moved, and the next run finishes the upgrade" {
  printf '\nA line this home keeps.\n' >> "$H/CLAUDE.md"; git -C "$H" commit -q -am "a local brief line"
  orig="$(git -C "$H" rev-parse HEAD)"; dh="$(git -C "$H" diff HEAD)"
  DAEDALUS_UPDATE_TEST_RAISE=reset run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "${#lines[@]}" = 1 ] || { echo "$output"; return 1; }
  case "$output" in "Not updated: an unexpected error (RuntimeError: injected by DAEDALUS_UPDATE_TEST_RAISE); this home is back as it was"*"local/before-update-"*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(git -C "$H" rev-parse HEAD)" = "$orig" ]; [ "$(git -C "$H" diff HEAD)" = "$dh" ]; [ ! -e "$H/CLAUDE.local.md" ]
  # after the move: the branch has moved, the upgrade has not run
  git -C "$H" reset -q --hard "v$N"; git -C "$H" branch -q -D $(git -C "$H" for-each-ref --format='%(refname:short)' refs/heads/local/)
  DAEDALUS_UPDATE_TEST_RAISE=finish run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "${#lines[@]}" = 1 ] || { echo "$output"; return 1; }
  target="$(trunk_sha "$R")"; v="$(git -C "$H" rev-parse "v$N^{commit}")"
  [ "$output" = "Not updated: an unexpected error (RuntimeError: injected by DAEDALUS_UPDATE_TEST_RAISE) stopped the update after this home's branch moved from ${v:0:7} to ${target:0:7}, before it finished; run daedalus update again, which finishes it, and if it says this again, report it." ] || { echo "$output"; return 1; }
  [ "$(git -C "$H" rev-parse HEAD)" = "$target" ]
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "${lines[0]}" = "Daedalus is up to date ($N1); doctor OK." ] || { echo "$output"; return 1; }
  # an error with the branch where it was says so, and never that nothing was changed
  DAEDALUS_UPDATE_TEST_RAISE=classify run upd update
  [ "$output" = "Not updated: an unexpected error (RuntimeError: injected by DAEDALUS_UPDATE_TEST_RAISE); this home's branch is still at ${target:0:7}; run daedalus update again, and if it says this again, report it." ] || { echo "$output"; return 1; }
}

@test "merge mode, still refused: an edit to core/close.sh in a home that tracks its vault is refused naming it, and nothing is changed" {
  older_release; tracked_vault_home
  printf '# local\n' >> "$H/core/close.sh"
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: core/close.sh carries local changes the update cannot carry"*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
}

@test "merge mode: daedalus version names the merged release's tag past a home's own tag; doctor's update lines name nothing missing; distcheck passes on the merged home" {
  older_release; tracked_vault_home
  git -C "$H" tag home-own-tag
  run upd update; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  git -C "$H" tag later-own-tag
  run upd version
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  case "$output" in "Daedalus $N1 ("*"remote daedalus, tag v$N1)") : ;; *) echo "$output"; return 1 ;; esac
  DAEDALUS_NO_COMMAND=1 run python3 "$H/core/update.py" --doctor --home "$H"
  [ "$status" -eq 0 ]; case "$output" in *MISSING*) echo "$output"; return 1 ;; esac
  case "$output" in *"OK       tracked files: CLAUDE.md and .claude/settings.json carry no local edits"*) : ;; *) echo "$output"; return 1 ;; esac
  run python3 "$H/core/distcheck.py" "$H" --for launch
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  git -C "$H" ls-files --error-unmatch vault >/dev/null 2>&1
}

@test "update.py carries distcheck's DIST_PATHS word for word" {
  run python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import update, distcheck; assert update.DIST_PATHS == distcheck.DIST_PATHS, (update.DIST_PATHS, distcheck.DIST_PATHS)' "$REPO/core"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "rollback: python3 core/upgrade.py --rollback in a home that tracks its vault refuses in one line before anything changes — checking out v0.6.1 would take the vault out of the working tree" {
  older_release; tracked_vault_home
  run upd update; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  before="$(listing)"
  for dry in "" --dry-run; do
    # shellcheck disable=SC2086
    run env PYTHONDONTWRITEBYTECODE=1 DAEDALUS_HOME="$H" python3 "$H/core/upgrade.py" --rollback $dry </dev/null
    [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
    [ "${#lines[@]}" = 1 ] || { echo "$output"; return 1; }
    case "$output" in "Not rolled back: this home tracks 4"[0-9]" files no release has (vault/"*"); \`git checkout v0.6.1\` would take them out of the working tree. Nothing was changed.") : ;; *) echo "$output"; return 1 ;; esac
  done
  [ "$(listing)" = "$before" ] || { diff <(printf '%s\n' "$before") <(listing); return 1; }
}

# --- every refusal is one short line; every result leads (B2, B3); every refusal exits 1 (B4) -----------------------

FORBIDDEN='undo|reset|--abort|delete|remove them|discard|checkout --'

@test "one line: 435 local changes are refused in one line — the count, at most three paths, and state/update-refused.txt holding all 435; five untracked files where the release adds files likewise; nothing tracked is changed" {
  mkdir -p "$H/core/extra"; for i in $(seq 1 435); do printf '%s\n' "$i" > "$H/core/extra/f$i.sh"; done
  git -C "$H" add core/extra; git -C "$H" commit -q -m "435 local files"
  before="$(listing)"
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "${#lines[@]}" = 1 ] || { echo "$output" | head -3; return 1; }
  case "$output" in "Not updated: 435 files under core/ (core/extra/"*", core/extra/"*", core/extra/"*", …; the full list is in state/update-refused.txt) carry local changes the update cannot carry"*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(printf '%s' "$output" | grep -o 'core/extra/f' | wc -l | tr -d ' ')" = 3 ]
  [ "$(wc -l < "$H/state/update-refused.txt" | tr -d ' ')" = 435 ]
  [ "$(listing | grep -v 'update-refused.txt')" = "$(printf '%s\n' "$before" | grep -v 'update-refused.txt')" ]
  ! printf '%s\n' "$output" | grep -qE "$FORBIDDEN"
  git -C "$H" reset -q --hard "v$N"; rm -f "$H/state/update-refused.txt"
  # five untracked where the release adds them
  git clone -q "$R" "$B/next"; mkdir -p "$B/next/added"
  for i in 1 2 3 4 5; do printf 'r\n' > "$B/next/added/a$i.md"; printf 'mine\n' > "$H/added/a$i.md" 2>/dev/null || { mkdir -p "$H/added"; printf 'mine\n' > "$H/added/a$i.md"; }; done
  git -C "$B/next" add -A; git -C "$B/next" commit -q -m "five files"; git -C "$B/next" push -q origin main
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: 5 files under added/ (added/a1.md, added/a2.md, added/a3.md, …; the full list is in state/update-refused.txt) are untracked here where the release adds files; move them out of the release's way"*) : ;; *) echo "$output"; return 1 ;; esac
  [ "$(wc -l < "$H/state/update-refused.txt" | tr -d ' ')" = 5 ]
}

@test "one line: five live sessions are named three at a time, and how many more" {
  mkdir -p "$H/state/leases"
  for n in 01 02 03 04 05; do p="$(live_pid)"
    printf '{"lease":"%s","session_id":"s%s","pid":%s,"proc_started":%s}' "$n" "$n" "$p" "$(ps_ms "$p")" > "$H/state/leases/$n.json"; done
  run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  case "$output" in "Not updated: 5 Daedalus sessions are live in this home — window 01 (session s01), window 02 (session s02), window 03 (session s03) and 2 more. Close them"*) : ;; *) echo "$output"; return 1 ;; esac
}

@test "every refusal: each class exits 1 with one line starting \"Not updated:\", and no refusal line advises undoing, resetting, aborting, deleting or discarding anything" {
  out="$B/refusals"; : > "$out"
  refuse() {   # refuse <label> — the last run was a refusal of this class
    [ "$status" -eq 1 ] || { echo "$1: status $status: $output"; return 1; }
    [ "${#lines[@]}" = 1 ] || { echo "$1: $output"; return 1; }
    case "$output" in "Not updated: "*) : ;; *) echo "$1: $output"; return 1 ;; esac
    printf '%s\n' "$output" >> "$out"
  }
  # detached HEAD
  git -C "$H" checkout -q --detach; run upd update; refuse detached; git -C "$H" checkout -q main
  # an in-progress merge, a held index lock
  git -C "$H" rev-parse HEAD > "$H/.git/MERGE_HEAD"; run upd update; refuse merge; rm "$H/.git/MERGE_HEAD"
  : > "$H/.git/index.lock"; run upd update; refuse lock; rm "$H/.git/index.lock"
  # history git cannot read (a fake git that fails the log of the release's history)
  real="$(command -v git)"; mkdir -p "$B/bin"
  printf '#!/bin/bash\ncase " $* " in *" log -m --root "*) echo "fatal: injected" >&2; exit 128 ;; esac\nexec "%s" "$@"\n' "$real" > "$B/bin/git"; chmod +x "$B/bin/git"
  PATH="$B/bin:$PATH" run upd update; refuse history
  # the update lock held by another update
  python3 -c 'import fcntl,os,sys,time; fd=os.open(sys.argv[1], os.O_RDWR|os.O_CREAT); fcntl.flock(fd, fcntl.LOCK_EX); open(sys.argv[2],"w").close(); time.sleep(30)' "$H/state/.update.lock" "$B/locked" 3>&- &
  holder=$!; i=0; while [ ! -e "$B/locked" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  run upd update; refuse "update lock"; kill "$holder"; wait "$holder" 2>/dev/null || true
  # not a Daedalus home
  mkdir -p "$B/plain"; run python3 "$H/core/update.py" update --home "$B/plain" </dev/null; refuse "not a home"
  # an unexpected error outside a move: one line, no traceback
  DAEDALUS_UPDATE_TEST_RAISE=classify run upd update; refuse unexpected
  case "$output" in *"RuntimeError"*) : ;; *) echo "$output"; return 1 ;; esac
  case "$output" in *Traceback*) echo "$output"; return 1 ;; esac
  # every refusal line here, and those the other tests in this file check, carry no destructive advice
  run grep -nE "$FORBIDDEN" "$out"; [ "$status" -ne 0 ] || { echo "$output"; return 1; }
}

@test "every refusal in update.py's source opens \"Not updated:\", and no refusal's words advise undoing, resetting, aborting, deleting or discarding" {
  run python3 - "$REPO/core/update.py" <<'PY'
import ast, re, sys
src = open(sys.argv[1]).read(); tree = ast.parse(src)
FORBID = re.compile(r"undo|reset|--abort|delete|remove them|discard|checkout --")
bad = []
def strings(node):
    return [n.value for n in ast.walk(node) if isinstance(n, ast.Constant) and isinstance(n.value, str)]
def opens(arg):
    while isinstance(arg, ast.BinOp):
        arg = arg.left
    return (isinstance(arg, ast.Name) and arg.id == "NOT_UPDATED") or (isinstance(arg, ast.Constant) and str(arg.value).startswith("Not updated: "))
for node in ast.walk(tree):
    if isinstance(node, ast.Call) and getattr(node.func, "id", None) == "Refuse":
        if not node.args or not opens(node.args[0]):
            bad.append("line %d: a refusal that does not open Not updated:" % node.lineno)
        for s in strings(node):
            if FORBID.search(s):
                bad.append("line %d: %r" % (node.lineno, s))
    if isinstance(node, ast.FunctionDef) and node.name in ("in_progress", "summarise", "refuse_if_live", "_refuse_paths", "_restored_refusal"):
        for s in strings(node):
            if FORBID.search(s) and "remove that file" not in s:
                bad.append("%s: %r" % (node.name, s))
for name in ("IN_PROGRESS",):
    m = re.search(r"^%s = \(.*?\n\n" % name, src, re.S | re.M)
    if m and FORBID.search(m.group(0)):
        bad.append(name)
print("\n".join(bad)); sys.exit(1 if bad else 0)
PY
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# no_pipe_git — puts a git first on PATH that refuses to be fed through a pipe: any call whose standard input is a
# pipe is logged to $B/piped.log, says "stdin is a pipe" and exits 97; every other call is the real git (a field
# report, 2026-12-14, one deployment: a daedalus update that never ended, upgrade.py blocked writing git's stdin
# while git was blocked writing its stdout).
no_pipe_git() {
  REAL_GIT="$(command -v git)"; export REAL_GIT
  mkdir -p "$B/nopipe"
  cat > "$B/nopipe/git" <<'SH'
#!/bin/bash
if [ -p /dev/stdin ]; then
  printf '%s\n' "$*" >> "$B/piped.log"
  echo "stdin is a pipe" >&2
  exit 97
fi
exec "$REAL_GIT" "$@"
SH
  chmod +x "$B/nopipe/git"; rm -f "$B/piped.log"
}

@test "Field report 2026-12-14: git is never fed through a pipe by daedalus update's own git calls — a git that refuses a pipe on stdin still gets its input" {
  no_pipe_git
  PATH="$B/nopipe:$PATH" run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; cat "$B/piped.log" 2>/dev/null; return 1; }
  case "$output" in *"Daedalus updated $N -> $N1; doctor OK."*) : ;; *) echo "$output"; return 1 ;; esac
  case "$output" in *"stdin is a pipe"*) echo "$output"; return 1 ;; esac
  [ ! -s "$B/piped.log" ] || { echo "fed through a pipe:"; cat "$B/piped.log"; return 1; }
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
}

@test "no child is fed through input= in update.py, upgrade.py or leaselib.py" {
  run grep -n 'input=\|communicate(input' "$REPO/core/update.py" "$REPO/core/upgrade.py" "$REPO/core/leaselib.py"
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
}

@test "daedalus update says the upgrade has started and that a safety copy comes first" {
  run --separate-stderr upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$output" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  printf '%s\n' "$stderr" | grep -qxF "$STARTS" || { echo "stderr: $stderr"; return 1; }
  run --separate-stderr upd update            # up to date: no upgrade is run, and nothing says one is
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "$stderr" in *"running the upgrade"*) echo "stderr: $stderr"; return 1 ;; esac
}

@test "Field report 2026-12-14: a home that took a release but whose upgrade never finished (VERSION ahead of state/upgraded-to) takes the next release, runs the upgrade and ends stamped at it" {
  : > "$B/stop"
  STUB_STOP="$B/stop" run upd update           # release N1 is taken; its upgrade stops, as the stuck one did
  [ "$status" -eq 2 ] || { echo "status $status: $output"; return 1; }
  [ "$(sed -n 1p "$H/VERSION")" = "$N1" ]; [ "$(cat "$H/state/upgraded-to")" = "$N" ]
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  rm "$B/stop"
  # the release after it is published before the home's upgrade ever finished
  git clone -q "$R" "$B/next"
  python3 -c 'import sys; a = open(sys.argv[1]).read().strip().split("."); a[2] = str(int(a[2]) + 1); open(sys.argv[1], "w").write(".".join(a) + "\n")' "$B/next/VERSION"
  N2="$(sed -n 1p "$B/next/VERSION")"; printf 'A file release %s adds.\n' "$N2" > "$B/next/LATER.md"
  git -C "$B/next" add -A; git -C "$B/next" commit -q -m "v$N2"; git -C "$B/next" tag -a "v$N2" -m "v$N2"; git -C "$B/next" push -q origin main --tags
  run upd update
  echo "status $status: $output"
  [ "$status" -eq 0 ]
  quiet_start
  case "$output" in *"up to date"*|*"Not updated"*) return 1 ;; esac
  case "${lines[0]}" in "Daedalus updated $N1 -> $N2; doctor OK.") : ;; *) return 1 ;; esac
  [ "$(git -C "$H" rev-parse HEAD)" = "$(trunk_sha "$R")" ]
  [ "$(sed -n 1p "$H/VERSION")" = "$N2" ]; [ "$(cat "$H/state/upgraded-to")" = "$N2" ]
  [ "$(wc -l < "$B/log/upgrade.args" | tr -d ' ')" = 2 ]
  [ "$(sed -n 2p "$B/log/upgrade.args")" = "--caller update --progress" ]
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$output" = "Daedalus is up to date ($N2)." ] || { echo "$output"; return 1; }
}

# --- v0.13.3 Task 5 (PROP-049): update backups do not pile up -----------------------------------------------------
# fake_backup <stamp> <marker: file|none|link|dir> — a backup folder under state/update-backups/ with one copy in it,
# its branch local/before-update-<stamp> at HEAD, and its .updated marker as a regular file, absent, a symlink to a
# regular file outside, or a directory
fake_backup() {
  local d="$H/state/update-backups/$1"
  mkdir -p "$d"; printf 'old brief %s\n' "$1" > "$d/CLAUDE.md"
  git -C "$H" branch -q "local/before-update-$1" HEAD
  case "$2" in
    file) : > "$d/.updated" ;;
    link) : > "$B/outside-marker"; ln -s "$B/outside-marker" "$d/.updated" ;;
    dir) mkdir "$d/.updated" ;;
  esac
}
has_branch() { git -C "$H" rev-parse -q --verify "refs/heads/local/before-update-$1" >/dev/null; }
local_edit() { printf '\nA line this home keeps.\n' >> "$H/CLAUDE.md"; git -C "$H" commit -q -am "a local brief line"; }

@test "daedalus update keeps the newest two update backups and removes older ones with their branches" {
  # A ok, B restored (no marker), C ok, then this update D ok: A goes, B, C and D stay
  fake_backup 20250101T000000Z file      # A
  fake_backup 20250102T000000Z none      # B: an update that was restored
  fake_backup 20250103T000000Z file      # C
  fake_backup 20240101T000000Z none      # made before this release: never removed, never counted
  fake_backup 20240601T000000Z link      # its marker a symlink: not a marker
  fake_backup 20240701T000000Z dir       # its marker a directory: not a marker
  mkdir -p "$H/state/update-backups/notes"; : > "$H/state/update-backups/notes/.updated"   # not a stamp: left alone
  mkdir -p "$B/elsewhere/20240801T000000Z"; : > "$B/elsewhere/20240801T000000Z/.updated"
  ln -s "$B/elsewhere/20240801T000000Z" "$H/state/update-backups/20240801T000000Z"           # a symlink: never followed
  git -C "$H" branch -q "local/before-update-20250101T000000Z-x" HEAD                         # not exactly the name
  local_edit
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "${lines[0]}" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "$(printf '%s\n' "$output" | grep -c 'update backup')" = 1 ] || { echo "$output"; return 1; }
  [ "${lines[${#lines[@]}-1]}" = "Removed 1 older update backup (the newest 2 are kept)." ] || { echo "$output"; return 1; }
  D="$(ls "$H/state/update-backups" | grep -E '^[0-9]{8}T[0-9]{6}Z' | sort | tail -1)"
  [ -f "$H/state/update-backups/$D/.updated" ] || { ls -A "$H/state/update-backups/$D"; return 1; }
  [ ! -L "$H/state/update-backups/$D/.updated" ] || { echo "the marker is a symlink"; return 1; }
  [ ! -e "$H/state/update-backups/20250101T000000Z" ] || { echo "A was kept"; return 1; }
  if has_branch 20250101T000000Z; then echo "A's branch was kept"; return 1; fi
  for s in 20250102T000000Z 20250103T000000Z "$D" 20240101T000000Z 20240601T000000Z 20240701T000000Z; do
    [ -d "$H/state/update-backups/$s" ] || { echo "$s was removed"; return 1; }
    has_branch "$s" || { echo "$s's branch was removed"; return 1; }
  done
  [ -d "$H/state/update-backups/notes" ] || { echo "notes was removed"; return 1; }
  [ -L "$H/state/update-backups/20240801T000000Z" ] || { echo "the symlink was removed"; return 1; }
  [ -f "$B/elsewhere/20240801T000000Z/.updated" ] || { echo "what the symlink points at was touched"; return 1; }
  [ -f "$B/outside-marker" ] || { echo "the marker link's target was touched"; return 1; }
  has_branch 20250101T000000Z-x || { echo "a branch not named exactly was removed"; return 1; }
  # recorded in the format leaselib reads, and said once at the next session start
  python3 - "$H" <<'PY'
import json, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1] + "/core")
import leaselib as L
d = json.load(open(sys.argv[1] + "/state/cleanups.json"))
assert [(e["window"], e["kind"], e["seen"]) for e in d] == [("home", "update backups", False)], d
assert isinstance(d[0]["bytes"], int) and d[0]["bytes"] > 0 and len(d[0]["at"]) == 19, d
lines = L.unseen_cleanups(Path(sys.argv[1]))
assert lines == ["Cleaned up since last time: update backups (under 0.1 MB)."], lines
assert L.unseen_cleanups(Path(sys.argv[1])) == []
PY
}

@test "with two or fewer update backups nothing is removed and nothing is printed" {
  fake_backup 20250101T000000Z file
  fake_backup 20240101T000000Z none
  local_edit
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  case "$output" in *"update backup"*|*"safety cop"*) echo "$output"; return 1 ;; esac
  [ "${#lines[@]}" = 2 ] || { echo "$output"; return 1; }
  [ "$(ls "$H/state/update-backups" | grep -c .)" = 3 ] || { ls "$H/state/update-backups"; return 1; }
  [ ! -e "$H/state/cleanups.json" ] || { cat "$H/state/cleanups.json"; return 1; }
}

@test "a restored update's backup, and one whose update failed after the move, carry no .updated and are never removed" {
  local_edit
  DAEDALUS_UPDATE_TEST_RAISE=reset run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "$(ls "$H/state/update-backups" | grep -c .)" = 1 ] || { ls "$H/state/update-backups"; return 1; }
  if ls -A "$H"/state/update-backups/*/ | grep -qx .updated; then echo "a restored update marked its backup"; return 1; fi
  DAEDALUS_UPDATE_TEST_RAISE=finish run upd update
  [ "$status" -eq 1 ] || { echo "status $status: $output"; return 1; }
  [ "$(ls "$H/state/update-backups" | grep -c .)" = 2 ] || { ls "$H/state/update-backups"; return 1; }
  if ls -A "$H"/state/update-backups/*/ | grep -qx .updated; then echo "an update that failed after the move marked its backup"; return 1; fi
  # later successful updates never count or remove either
  for s in 20990101T000000Z 20990102T000000Z 20990103T000000Z; do fake_backup "$s" file; done
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ "$(ls "$H/state/update-backups" | grep -c .)" = 4 ] || { ls "$H/state/update-backups"; return 1; }
  case "$output" in *"Removed 1 older update backup (the newest 2 are kept)."*) : ;; *) echo "$output"; return 1 ;; esac
}

# old_copy <stamp> [missing] — a safety copy, stamped <stamp>, in $H/state/upgrade-snapshot/ of a real repository
# at $B/proj: its main commit and its untracked a.txt, both still there; with "missing" it also holds a commit the
# repository no longer has
old_copy() {
  local s="$1" P="$B/proj" extra=""
  if [ ! -d "$P/.git" ]; then
    git init -q -b main "$P"; printf 'A\n' > "$P/c.txt"; git -C "$P" add -A; git -C "$P" commit -q -m c
    printf 'A\n' > "$P/a.txt"
  fi
  [ "${2:-}" = missing ] && extra=', {"kind": "branch", "name": "refs/heads/gone", "sha": "1111111111111111111111111111111111111111", "type": "commit"}'
  mkdir -p "$H/state/upgrade-snapshot/$s"
  printf '{"format": 1, "stamp": "%s", "version": "0.0.1", "taken_at": "2020-01-01T00:00:00", "repos": [{"n": 1, "label": "target/proj", "path": "%s", "git_dir": "%s/.git", "bundle": null, "refs": [{"kind": "branch", "name": "refs/heads/main", "sha": "%s", "type": "commit"}%s], "files": [{"w": 0, "path": "a.txt", "size": 2, "sha256": "%s", "kind": "untracked", "link": false}], "worktrees": [{"i": 0, "path": "%s"}]}]}\n' \
    "$s" "$P" "$P" "$(git -C "$P" rev-parse HEAD)" "$extra" "$(shasum -a 256 < "$P/a.txt" | cut -d' ' -f1)" "$P" \
    > "$H/state/upgrade-snapshot/$s/manifest.json"
  head -c 300000 /dev/urandom > "$H/state/upgrade-snapshot/$s/1-proj.tar"
}

@test "daedalus update removes the safety copies no longer needed at its end, says it once and records it once" {
  S="$H/state/upgrade-snapshot"
  old_copy 20200101-000000
  # the stub upgrade writes state/upgraded-to as the real one does: the copies are judged with no upgrade pending
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  quiet_start
  [ "$(cat "$H/state/upgraded-to")" = "$N1" ] || { echo "the upgrade is still pending"; return 1; }
  [ "${lines[0]}" = "Daedalus updated $N -> $N1; doctor OK." ] || { echo "$output"; return 1; }
  [ "$(printf '%s\n' "$output" | grep -c 'safety copies')" = 1 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -qxF "Removed the upgrade's safety copies (1, 0.3 MB): the target still has everything they held." || { echo "$output"; return 1; }
  [ -z "$(ls -A "$S")" ] || { ls -A "$S"; return 1; }
  [ "$(python3 -c 'import json,sys; print(sum(1 for e in json.load(open(sys.argv[1])) if e["kind"] == "safety copies"))' "$H/state/cleanups.json")" = 1 ]
  # a copy holding a commit the repository no longer has stays, and the line says why
  old_copy 20200101-000000 missing
  printf '%s\n' "$N1" > "$H/state/upgraded-to"
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"The upgrade's safety copies (1, 0.3 MB) are older than 14 days and were kept"*) : ;; *) echo "$output"; return 1 ;; esac
  [ -f "$S/20200101-000000/manifest.json" ] || { echo "the copy went"; return 1; }
}

@test "an update whose upgrade stopped leaves no marker and removes no older backup and no safety copy; doctor findings alone still count as a finished update" {
  # three marked older backups: a prune that ran anyway would remove the oldest (fix round 2, finding 1)
  fake_backup 20250101T000000Z file
  fake_backup 20250102T000000Z file
  fake_backup 20250103T000000Z file
  old_copy 20200101-000000
  local_edit
  : > "$B/stop"
  STUB_STOP="$B/stop" run upd update
  [ "$status" -eq 2 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"The upgrade stopped:"*) : ;; *) echo "$output"; return 1 ;; esac
  case "$output" in *"update backup"*|*"safety copies"*) echo "$output"; return 1 ;; esac
  [ "$(ls "$H/state/update-backups" | grep -c .)" = 4 ] || { ls "$H/state/update-backups"; return 1; }
  for s in 20250101T000000Z 20250102T000000Z 20250103T000000Z; do
    has_branch "$s" || { echo "$s's branch went"; return 1; }
  done
  D="$(ls "$H/state/update-backups" | sort | tail -1)"
  [ "$D" != 20250103T000000Z ] || { echo "no new backup"; return 1; }
  [ ! -e "$H/state/update-backups/$D/.updated" ] || { echo "a stopped upgrade marked its backup"; return 1; }
  [ -f "$H/state/upgrade-snapshot/20200101-000000/manifest.json" ] || { echo "a safety copy went"; return 1; }
  # doctor findings alone: the update finished, so it marks and prunes
  git -C "$H" reset -q --hard "v$N"; printf '%s\n' "$N" > "$H/state/upgraded-to"; local_edit
  STUB_DOCTOR_MISSING="a thing doctor wants" run upd update
  [ "$status" -eq 2 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"Doctor: a thing doctor wants."*"Removed 2 older update backups (the newest 2 are kept)."*) : ;; *) echo "$output"; return 1 ;; esac
  E="$(ls "$H/state/update-backups" | sort | tail -1)"
  [ -f "$H/state/update-backups/$E/.updated" ] || { echo "doctor findings alone kept the marker off"; return 1; }
  [ ! -e "$H/state/update-backups/20250101T000000Z" ] || { echo "the oldest marked backup stayed"; return 1; }
  [ ! -e "$H/state/update-backups/20250102T000000Z" ] || { echo "the second marked backup stayed"; return 1; }
  [ -d "$H/state/update-backups/20250103T000000Z" ] || { echo "the newest marked backup went"; return 1; }
}

@test "the backup this update made is never removed, even when two marked backups are dated after it" {
  fake_backup 20990101T000000Z file
  fake_backup 20990102T000000Z file
  local_edit
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  D="$(ls "$H/state/update-backups" | grep -v '^2099' | grep -E '^[0-9]{8}T')"
  [ -n "$D" ] || { ls "$H/state/update-backups"; return 1; }
  [ -f "$H/state/update-backups/$D/.updated" ] || { echo "this update's backup is gone or unmarked"; return 1; }
  has_branch "$D" || { echo "this update's branch is gone"; return 1; }
  [ -d "$H/state/update-backups/20990102T000000Z" ] || { echo "the newest other backup went"; return 1; }
  [ ! -e "$H/state/update-backups/20990101T000000Z" ] || { echo "three marked backups stay"; return 1; }
  case "$output" in *"Removed 1 older update backup (the newest 2 are kept)."*) : ;; *) echo "$output"; return 1 ;; esac
}

@test "a backup and its branch go together or stay together: a rename that fails, or a branch checked out elsewhere, leaves both" {
  fake_backup 20250101T000000Z file
  fake_backup 20250102T000000Z file
  local_edit
  STUB_LOCK_BACKUPS=1 run upd update
  chmod 755 "$H/state/update-backups"
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  # the folder could not be moved aside: said once, naming it (fix round 2, finding 6)
  [ "$(printf '%s\n' "$output" | grep -c 'update backup')" = 1 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" | grep -qxF "The update backup in state/update-backups/20250101T000000Z/ was left: it could not be moved aside to be removed (Permission denied)." || { echo "$output"; return 1; }
  [ -d "$H/state/update-backups/20250101T000000Z" ] || { echo "the folder went"; return 1; }
  has_branch 20250101T000000Z || { echo "the branch went without its folder"; return 1; }
  [ ! -e "$H/state/cleanups.json" ] || { cat "$H/state/cleanups.json"; return 1; }
  # the branch checked out in a worktree: git refuses to delete it, so the folder is put back
  git -C "$H" worktree add -q "$B/wt-a" local/before-update-20250101T000000Z
  git -C "$H" reset -q --hard "v$N"; printf '%s\n' "$N" > "$H/state/upgraded-to"; local_edit
  run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [ -d "$H/state/update-backups/20250101T000000Z" ] || { ls -A "$H/state/update-backups"; return 1; }
  [ -f "$H/state/update-backups/20250101T000000Z/.updated" ] || { echo "the marker went"; return 1; }
  has_branch 20250101T000000Z || { echo "the branch went"; return 1; }
  if ls -A "$H/state/update-backups" | grep -q '^\.removing-'; then ls -A "$H/state/update-backups"; return 1; fi
  # the other old one went (the newest 2 kept are this update's and the one before it)
  [ ! -e "$H/state/update-backups/20250102T000000Z" ] || { ls "$H/state/update-backups"; return 1; }
  if has_branch 20250102T000000Z; then echo "its branch stayed"; return 1; fi
}

@test "the safety-copy check run by daedalus update has a time limit: past it the child and its own children are stopped, the copies are safe and the line says so" {
  old_copy 20200101-000000
  mkdir -p "$B/bin"
  real="$(command -v git)"
  # a git that hangs only when the check reads the copy's repository, its pid written first
  printf '#!/bin/bash\ncase " $* " in *" %s "*) echo $$ > "%s/gc.pid"; exec sleep 60 ;; esac\nexec "%s" "$@"\n' "$B/proj" "$B" "$real" > "$B/bin/git"
  chmod +x "$B/bin/git"
  DAEDALUS_UPDATE_FORGET_SECS=3 PATH="$B/bin:$PATH" run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  printf '%s\n' "$output" | grep -qxF "The removal of the upgrade's safety copies did not finish within 3 seconds; nothing they held is lost, and a later update removes what is no longer needed." || { echo "$output"; return 1; }
  [ -f "$H/state/upgrade-snapshot/20200101-000000/manifest.json" ] || { echo "the copy went"; return 1; }
  [ -s "$B/gc.pid" ] || { echo "the check never reached git"; return 1; }
  gc="$(cat "$B/gc.pid")"
  i=0; while kill -0 "$gc" 2>/dev/null && [ "$i" -lt 40 ]; do sleep 0.05; i=$((i + 1)); done
  if kill -0 "$gc" 2>/dev/null; then kill "$gc"; echo "the check's git was left running"; return 1; fi
}

@test "the time limit takes only a finite positive number of seconds; inf or 1e400 is the default and never fails the update" {
  for v in inf 1e400 -5 nan; do
    old_copy 20200101-000000
    printf '%s\n' "$N" > "$H/state/upgraded-to"; git -C "$H" reset -q --hard "v$N"
    DAEDALUS_UPDATE_FORGET_SECS="$v" run upd update
    [ "$status" -eq 0 ] || { echo "$v: status $status: $output"; return 1; }
    case "$output" in *Traceback*|*"Not updated"*) echo "$v: $output"; return 1 ;; esac
    printf '%s\n' "$output" | grep -qxF "Removed the upgrade's safety copies (1, 0.3 MB): the target still has everything they held." || { echo "$v: $output"; return 1; }
  done
}

@test "a backup's branch counts as absent only when git says there is no such ref: a check that fails leaves the folder and the branch" {
  fake_backup 20250101T000000Z file
  fake_backup 20250102T000000Z file
  fake_backup 20250103T000000Z file
  local_edit
  mkdir -p "$B/bin"
  real="$(command -v git)"
  printf '#!/bin/bash\ncase " $* " in *" show-ref "*"before-update-"*|*" rev-parse "*"before-update-"*) exit 128 ;; esac\nexec "%s" "$@"\n' "$real" > "$B/bin/git"
  chmod +x "$B/bin/git"
  PATH="$B/bin:$PATH" run upd update
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  case "$output" in *"Removed"*"update backup"*) echo "$output"; return 1 ;; esac
  for s in 20250101T000000Z 20250102T000000Z 20250103T000000Z; do
    [ -f "$H/state/update-backups/$s/.updated" ] || { ls -A "$H/state/update-backups"; return 1; }
    has_branch "$s" || { echo "$s's branch went"; return 1; }
  done
  if ls -A "$H/state/update-backups" | grep -q '^\.removing-'; then ls -A "$H/state/update-backups"; return 1; fi
}

@test "an update stopped while it waits for the safety-copy check stops that check and the git it runs too" {
  old_copy 20200101-000000
  mkdir -p "$B/bin"
  real="$(command -v git)"
  printf '#!/bin/bash\ncase " $* " in *" %s "*) echo $$ > "%s/gc.pid"; exec sleep 60 ;; esac\nexec "%s" "$@"\n' "$B/proj" "$B" "$real" > "$B/bin/git"
  chmod +x "$B/bin/git"
  PATH="$B/bin:$PATH" python3 "$H/core/update.py" update --home "$H" </dev/null > "$B/upd.out" 2>&1 &
  echo $! > "$B/upd.pid"
  i=0; while [ ! -s "$B/gc.pid" ] && [ "$i" -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$B/gc.pid" ] || { cat "$B/upd.out"; echo "the check never reached git"; return 1; }
  gc="$(cat "$B/gc.pid")"
  kill -TERM "$(cat "$B/upd.pid")"
  wait "$(cat "$B/upd.pid")" || true
  i=0; while kill -0 "$gc" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  if kill -0 "$gc" 2>/dev/null; then cat "$B/upd.out"; echo "the check's git runs on after the update was stopped"; return 1; fi
  [ -f "$H/state/upgrade-snapshot/20200101-000000/manifest.json" ] || { echo "the copy went"; return 1; }
  case "$(cat "$B/upd.out")" in *Traceback*) cat "$B/upd.out"; return 1 ;; esac
}

@test "final review (minor 7): a cut-off removal's leftover goes only when it carries the .updated mark; one without it stays with its branch, and the line says so once" {
  fake_backup 20250101T000000Z file; mv "$H/state/update-backups/20250101T000000Z" "$H/state/update-backups/.removing-20250101T000000Z"
  git -C "$H" branch -q -D local/before-update-20250101T000000Z
  fake_backup 20250102T000000Z none; mv "$H/state/update-backups/20250102T000000Z" "$H/state/update-backups/.removing-20250102T000000Z"
  git -C "$H" branch -q -D local/before-update-20250102T000000Z
  run python3 - "$REPO/core" "$H" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import update as u
print(u.prune_backups(Path(sys.argv[2])))
print(u.prune_backups(Path(sys.argv[2])))
PY
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$H/state/update-backups/.removing-20250101T000000Z" ] || { echo "the marked leftover stayed"; return 1; }
  [ -f "$H/state/update-backups/.removing-20250102T000000Z/CLAUDE.md" ] || { echo "a leftover with no mark went"; return 1; }
  [ "${lines[0]}" = "The update backup in state/update-backups/.removing-20250102T000000Z/ was left: it carries no .updated mark, so nothing shows its update finished; remove it by hand if it is not needed." ] || { echo "$output"; return 1; }
}

@test "wave 2 (item 6): a backup folder is deleted with its .updated mark last, so a delete cut off part-way leaves a leftover the next update can finish" {
  fake_backup 20250101T000000Z file
  d="$H/state/update-backups/20250101T000000Z"
  mkdir -p "$d/a/b"; printf 'x\n' > "$d/a/b/c"; printf 'y\n' > "$d/zz.txt"; printf 'w\n' > "$d/AA.txt"
  run python3 - "$REPO/core" "$d" <<'PY'
import os, shutil, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import update as u
order = []
real_unlink, real_rmdir = os.unlink, os.rmdir
def unlink(p, *a, **k):
    order.append(os.path.basename(str(p))); return real_unlink(p, *a, **k)
os.unlink = unlink
freed, gone = u._purge(Path(sys.argv[2]))
print(gone, order[-1] if order else None)
PY
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$output" = "True .updated" ] || { echo "the mark was not the last file deleted: $output"; return 1; }
}

@test "wave 3 (item 3): when part of a backup folder cannot be deleted, its .updated mark stays, so the leftover can be finished later" {
  fake_backup 20250101T000000Z file
  d="$H/state/update-backups/20250101T000000Z"
  mkdir -p "$d/locked"; printf 'x\n' > "$d/locked/f"; chmod 555 "$d/locked"
  run python3 - "$REPO/core" "$d" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import update as u
print(u._purge(Path(sys.argv[2]))[1])
PY
  chmod 755 "$d/locked"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$output" = False ] || { echo "$output"; return 1; }
  [ -f "$d/.updated" ] || { echo "the mark went while part of the folder stayed"; return 1; }
}
