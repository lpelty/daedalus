#!/usr/bin/env bats

setup() {
  DAEDALUS_HOME="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export DAEDALUS_HOME
  TESTCFG="$BATS_TEST_TMPDIR/config.yaml"
  cat > "$TESTCFG" <<'EOF'
target:
  repo: https://github.com/example/thing.git
  branch: main
vault:
  repo: https://github.com/example/thing-kb.git
gates:
  - echo one
  - echo two
proposals:
  budget: 5
EOF
  export DAEDALUS_CONFIG="$TESTCFG"
  source "$DAEDALUS_HOME/core/lib.sh"
}

@test "cfg reads a nested scalar" {
  run cfg target.repo
  [ "$status" -eq 0 ]
  [ "$output" = "https://github.com/example/thing.git" ]
}

@test "cfg reads a second nested scalar" {
  run cfg vault.repo
  [ "$output" = "https://github.com/example/thing-kb.git" ]
}

@test "cfg reads a numeric value" {
  run cfg proposals.budget
  [ "$output" = "5" ]
}

@test "cfg fails on a missing key" {
  run cfg target.nonexistent
  [ "$status" -eq 1 ]
}

@test "cfg_list reads a list" {
  run cfg_list gates
  [ "${lines[0]}" = "echo one" ]
  [ "${lines[1]}" = "echo two" ]
}

@test "die exits 1 with the message on stderr" {
  run bash -c "source '$DAEDALUS_HOME/core/lib.sh'; die 'boom' 2>&1"
  [ "$status" -eq 1 ]
  case "$output" in
    *boom*) : ;;
    *) echo "expected 'boom' in output; got: $output"; return 1 ;;
  esac
}

@test "cfg_pairs splits a single path=url mapping" {
  cat > "$BATS_TEST_TMPDIR/c.yaml" <<'EOF'
target:
  nested: agents/one=https://example.com/id.git
EOF
  DAEDALUS_CONFIG="$BATS_TEST_TMPDIR/c.yaml" run cfg_pairs target.nested
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "agents/one	https://example.com/id.git" ]
}

@test "cfg_pairs splits several mappings and trims spaces" {
  cat > "$BATS_TEST_TMPDIR/c.yaml" <<'EOF'
target:
  nested: agents/one=https://example.com/id.git, vaults/one=https://example.com/v.git
EOF
  DAEDALUS_CONFIG="$BATS_TEST_TMPDIR/c.yaml" run cfg_pairs target.nested
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "agents/one	https://example.com/id.git" ]
  [ "${lines[1]}" = "vaults/one	https://example.com/v.git" ]
}

@test "cfg_pairs fails when the key is absent" {
  cat > "$BATS_TEST_TMPDIR/c.yaml" <<'EOF'
target:
  repo: https://example.com/ship.git
EOF
  DAEDALUS_CONFIG="$BATS_TEST_TMPDIR/c.yaml" run cfg_pairs target.nested
  [ "$status" -ne 0 ]
}

@test "cfg_pairs rejects a mapping with no equals sign" {
  cat > "$BATS_TEST_TMPDIR/c.yaml" <<'EOF'
target:
  nested: agents/one
EOF
  DAEDALUS_CONFIG="$BATS_TEST_TMPDIR/c.yaml" run cfg_pairs target.nested
  [ "$status" -ne 0 ]
}

@test "cfg_pairs rejects an entry with an empty url" {
  cat > "$BATS_TEST_TMPDIR/c.yaml" <<'EOF'
target:
  nested: agents/one=
EOF
  DAEDALUS_CONFIG="$BATS_TEST_TMPDIR/c.yaml" run cfg_pairs target.nested
  [ "$status" -ne 0 ]
}

@test "cfg_pairs rejects an entry with an empty path" {
  cat > "$BATS_TEST_TMPDIR/c.yaml" <<'EOF'
target:
  nested: =https://example.com/x.git
EOF
  DAEDALUS_CONFIG="$BATS_TEST_TMPDIR/c.yaml" run cfg_pairs target.nested
  [ "$status" -ne 0 ]
}

@test "cfg_pairs accepts a single-character path and url" {
  cat > "$BATS_TEST_TMPDIR/c.yaml" <<'EOF'
target:
  nested: a=b
EOF
  DAEDALUS_CONFIG="$BATS_TEST_TMPDIR/c.yaml" run cfg_pairs target.nested
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "a	b" ]
}

@test "target_path uses the repo URL basename when target.dir is absent" {
  run target_path
  [ "$status" -eq 0 ]
  [ "$output" = "$DAEDALUS_HOME/target/thing" ]
}

@test "target_path honors target.dir when a deployment names its checkout differently than its repo" {
  cat > "$TESTCFG" <<'EOF'
target:
  repo: https://github.com/example/thing-harness.git
  dir: thing
  branch: main
vault:
  repo: https://github.com/example/thing-kb.git
gates:
  - echo one
proposals:
  budget: 5
EOF
  run target_path
  [ "$status" -eq 0 ]
  [ "$output" = "$DAEDALUS_HOME/target/thing" ]
}

@test "target_path falls back to the basename when target.dir is blank" {
  cat > "$TESTCFG" <<'EOF'
target:
  repo: https://github.com/example/thing.git
  dir:
  branch: main
vault:
  repo: https://github.com/example/thing-kb.git
gates:
  - echo one
proposals:
  budget: 5
EOF
  run target_path
  [ "$status" -eq 0 ]
  [ "$output" = "$DAEDALUS_HOME/target/thing" ]
}

@test "target_path falls back to the basename when target.dir is null" {
  cat > "$TESTCFG" <<'EOF'
target:
  repo: https://github.com/example/thing.git
  dir: null
  branch: main
vault:
  repo: https://github.com/example/thing-kb.git
gates:
  - echo one
proposals:
  budget: 5
EOF
  run target_path
  [ "$status" -eq 0 ]
  [ "$output" = "$DAEDALUS_HOME/target/thing" ]
}

@test "target_path rejects a target.dir that attempts a parent-directory escape" {
  cat > "$TESTCFG" <<'EOF'
target:
  repo: https://github.com/example/thing.git
  dir: ../../escaped
  branch: main
vault:
  repo: https://github.com/example/thing-kb.git
gates:
  - echo one
proposals:
  budget: 5
EOF
  run target_path
  [ "$status" -ne 0 ]
}

@test "target_path rejects a bare .. target.dir with no slash" {
  cat > "$TESTCFG" <<'EOF'
target:
  repo: https://github.com/example/thing.git
  dir: ..
  branch: main
vault:
  repo: https://github.com/example/thing-kb.git
gates:
  - echo one
proposals:
  budget: 5
EOF
  run target_path
  [ "$status" -ne 0 ]
}

@test "target_path rejects an absolute target.dir" {
  cat > "$TESTCFG" <<'EOF'
target:
  repo: https://github.com/example/thing.git
  dir: /tmp/daedalus-abs-escape
  branch: main
vault:
  repo: https://github.com/example/thing-kb.git
gates:
  - echo one
proposals:
  budget: 5
EOF
  run target_path
  [ "$status" -ne 0 ]
}

@test "target_name is the checkout's directory name from config alone: repo basename, or target.dir under the same single-segment rule" {
  run target_name; [ "$status" -eq 0 ]; [ "$output" = "thing" ]
  cat > "$TESTCFG" <<'EOF'
target:
  repo: https://github.com/example/thing.git
  dir: other
  branch: main
vault:
  repo: https://github.com/example/thing-kb.git
gates:
  - echo one
proposals:
  budget: 5
EOF
  run target_name; [ "$output" = "other" ]
  run target_path; [ "$output" = "$DAEDALUS_HOME/target/other" ]
  sed -i '' 's#  dir: other#  dir: a/b#' "$TESTCFG"
  run target_name; [ "$status" -ne 0 ]; case "$output" in *"must be a single directory name"*) : ;; *) echo "$output"; return 1 ;; esac
}

# --- memory: block and memory_env (spec §4.7 "one place", §8.1) --------------
clear_mem_env() {
  unset TENANT_HOME TENANT_BANK HINDSIGHT_API_URL TRANSCRIPT_DIR CAPTURE_INTERVAL \
        HINDSIGHT_API_TENANT_API_KEY TENANT_USER_LABEL TENANT_ASSISTANT_LABEL
}

@test "memory_env: no memory: block and no TENANT_BANK -> returns 1, prints no export, and names memory.bank and TENANT_BANK" {
  clear_mem_env
  run memory_env
  [ "$status" -eq 1 ]
  case "$output" in *"memory.bank"*"TENANT_BANK"*"README"*) : ;; *) echo "$output"; return 1 ;; esac
  case "$output" in *"export "*) echo "printed exports: $output"; return 1 ;; *) : ;; esac
  run memory_configured; [ "$status" -ne 0 ]
}

@test "memory_env: the memory: block is the source — every field exported, TENANT_HOME is the Daedalus home, no key when none is configured" {
  clear_mem_env
  cat >> "$TESTCFG" <<'EOF'
memory:
  bank: testbank
  api_url: http://127.0.0.1:9
  capture_interval: 90
  transcript_dir: /tmp/transcripts-x
  user_label: OPERATOR
  assistant_label: Daedalus
EOF
  run memory_configured; [ "$status" -eq 0 ]
  run memory_env; [ "$status" -eq 0 ]
  eval "$output"
  [ "$TENANT_BANK" = testbank ]; [ "$HINDSIGHT_API_URL" = http://127.0.0.1:9 ]; [ "$CAPTURE_INTERVAL" = 90 ]
  [ "$TRANSCRIPT_DIR" = /tmp/transcripts-x ]; [ "$TENANT_USER_LABEL" = OPERATOR ]; [ "$TENANT_ASSISTANT_LABEL" = Daedalus ]
  [ "$TENANT_HOME" = "$DAEDALUS_HOME" ]
  [ -z "${HINDSIGHT_API_TENANT_API_KEY:-}" ]
}

@test "memory_env: an environment variable overrides its field, field by field" {
  clear_mem_env
  printf 'memory:\n  bank: testbank\n  api_url: http://127.0.0.1:9\n  capture_interval: 90\n' >> "$TESTCFG"
  export TENANT_BANK=envbank CAPTURE_INTERVAL=30
  run memory_env; [ "$status" -eq 0 ]
  clear_mem_env; eval "$output"
  [ "$TENANT_BANK" = envbank ]; [ "$CAPTURE_INTERVAL" = 30 ]; [ "$HINDSIGHT_API_URL" = http://127.0.0.1:9 ]
}

@test "memory_env: defaults — 127.0.0.1:8888, 120 s, and a transcript directory derived from the home (every character but letters and digits as -) under CLAUDE_CONFIG_DIR" {
  clear_mem_env
  printf 'memory:\n  bank: b\n' >> "$TESTCFG"
  export DAEDALUS_HOME=/srv/dae.home CLAUDE_CONFIG_DIR=/cfg
  run memory_env; [ "$status" -eq 0 ]
  eval "$output"
  [ "$HINDSIGHT_API_URL" = http://127.0.0.1:8888 ]; [ "$CAPTURE_INTERVAL" = 120 ]
  [ "$TRANSCRIPT_DIR" = /cfg/projects/-srv-dae-home ]; [ "$TENANT_HOME" = /srv/dae.home ]
}

@test "memory_env: the derived transcript directory follows Claude Code's rule on the physical path — every character but letters and digits becomes -" {
  clear_mem_env
  printf 'memory:\n  bank: b\n' >> "$TESTCFG"
  H="$BATS_TEST_TMPDIR/my_home.d"; mkdir -p "$H"
  export DAEDALUS_HOME="$H" CLAUDE_CONFIG_DIR=/cfg
  run memory_env; [ "$status" -eq 0 ]
  eval "$output"
  # An independent spelling of the rule (sed, not the implementation's), on
  # the resolved path: the bats temp dir sits behind /var -> /private/var.
  want="/cfg/projects/$(cd "$H" && pwd -P | sed 's/[^A-Za-z0-9]/-/g')"
  [ "$TRANSCRIPT_DIR" = "$want" ] || { echo "$TRANSCRIPT_DIR != $want"; return 1; }
  case "$TRANSCRIPT_DIR" in */projects/*_*|*/projects/*.*) echo "kept punctuation: $TRANSCRIPT_DIR"; return 1 ;; *) : ;; esac
}

@test "memory_env: capture_interval must be whole seconds > 0" {
  clear_mem_env
  printf 'memory:\n  bank: b\n  capture_interval: 2m\n' >> "$TESTCFG"
  run memory_env; [ "$status" -eq 1 ]
  case "$output" in *"memory.capture_interval must be a whole number of seconds"*) : ;; *) echo "$output"; return 1 ;; esac
}

@test "memory_env: api_key_file is read from under the home when 0600; refused when others can read it, when absolute, with .., or missing" {
  clear_mem_env
  H="$BATS_TEST_TMPDIR/h"; mkdir -p "$H/state/hindsight"
  printf 'not-a-real-key\n' > "$H/state/hindsight/api-key"; chmod 600 "$H/state/hindsight/api-key"
  printf 'memory:\n  bank: b\n  api_key_file: state/hindsight/api-key\n' >> "$TESTCFG"
  export DAEDALUS_HOME="$H"
  run memory_env; [ "$status" -eq 0 ]
  eval "$output"; [ "$HINDSIGHT_API_TENANT_API_KEY" = not-a-real-key ]; unset HINDSIGHT_API_TENANT_API_KEY
  chmod 644 "$H/state/hindsight/api-key"
  run memory_env; [ "$status" -eq 1 ]
  case "$output" in *"memory.api_key_file state/hindsight/api-key is readable by others (mode 644); run chmod 600"*) : ;; *) echo "$output"; return 1 ;; esac
  case "$output" in *not-a-real-key*) echo "the key leaked into a message: $output"; return 1 ;; *) : ;; esac
  for bad in /etc/key ../key state/../../key; do
    sed -i '' "s#^  api_key_file: .*#  api_key_file: $bad#" "$TESTCFG"
    run memory_env; [ "$status" -eq 1 ]
    case "$output" in *"must be a path under the Daedalus home"*) : ;; *) echo "$bad: $output"; return 1 ;; esac
  done
  sed -i '' 's#^  api_key_file: .*#  api_key_file: state/none#' "$TESTCFG"
  run memory_env; [ "$status" -eq 1 ]
  case "$output" in *"memory.api_key_file state/none does not exist"*) : ;; *) echo "$output"; return 1 ;; esac
  # A configured key file that yields no key is refused, never treated as "no key".
  sed -i '' 's#^  api_key_file: .*#  api_key_file: state/hindsight/api-key#' "$TESTCFG"
  chmod 600 "$H/state/hindsight/api-key"
  for body in '' '\nkey-on-second-line\n' '   \n'; do
    printf "$body" > "$H/state/hindsight/api-key"
    run memory_env; [ "$status" -eq 1 ] || { echo "body [$body] rc=$status: $output"; return 1; }
    case "$output" in *"memory.api_key_file state/hindsight/api-key is empty — put the REST API key on its first line"*) : ;; *) echo "body [$body]: $output"; return 1 ;; esac
    case "$output" in *HINDSIGHT_API_TENANT_API_KEY*|*key-on-second-line*) echo "body [$body] leaked: $output"; return 1 ;; *) : ;; esac
  done
}

@test "config.example.yaml ships a memory: block commented out, and memory_env reads it once uncommented" {
  clear_mem_env
  ex="$DAEDALUS_HOME/config.example.yaml"
  grep -q '^# memory:' "$ex"
  run grep -q '^memory:' "$ex"; [ "$status" -ne 0 ]
  { cat "$TESTCFG"; sed -n '/^# memory:/,/^$/p' "$ex" | sed 's/^# //'; } > "$BATS_TEST_TMPDIR/c2.yaml"
  H="$BATS_TEST_TMPDIR/h2"; mkdir -p "$H/state/hindsight"
  printf 'k\n' > "$H/state/hindsight/api-key"; chmod 600 "$H/state/hindsight/api-key"
  export DAEDALUS_CONFIG="$BATS_TEST_TMPDIR/c2.yaml" DAEDALUS_HOME="$H"
  run memory_env; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  eval "$output"
  [ "$TENANT_BANK" = daedalus ]; [ "$CAPTURE_INTERVAL" = 120 ]; [ "$HINDSIGHT_API_URL" = http://127.0.0.1:8888 ]
  [ "$HINDSIGHT_API_TENANT_API_KEY" = k ]
}

@test "config.example.yaml ships boundary.edit_brief false, which cfg reads; verifylib.edit_brief is true only for the word true, false when absent" {
  ex="$DAEDALUS_HOME/config.example.yaml"
  grep -q '^boundary:$' "$ex"
  export DAEDALUS_CONFIG="$ex"
  run cfg boundary.edit_brief; [ "$status" -eq 0 ]; [ "$output" = false ]
  H="$BATS_TEST_TMPDIR/h"; mkdir -p "$H/core"; cp "$DAEDALUS_HOME/core/lib.sh" "$DAEDALUS_HOME/core/verifylib.py" "$H/core/"
  for pair in "absent:False" "true:True" "false:False" "yes:False" "'true':True"; do
    val="${pair%%:*}"; want="${pair##*:}"
    { cat "$TESTCFG"; [ "$val" = absent ] || printf 'boundary:\n  edit_brief: %s\n' "$val"; } > "$H/config.yaml"
    got="$(env -u DAEDALUS_CONFIG DAEDALUS_HOME="$H" PYTHONDONTWRITEBYTECODE=1 python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import verifylib as v; from pathlib import Path; print(v.edit_brief(Path(sys.argv[2])))' "$H/core" "$H")"
    [ "$got" = "$want" ] || { echo "$val: $got"; return 1; }
  done
}

@test ".gitignore keeps the local layer out of the release: CLAUDE.local.md, .claude/settings.local.json and the two mods' tsconfig.json" {
  for p in CLAUDE.local.md .claude/settings.local.json mods/lease-board/tsconfig.json mods/service-status/tsconfig.json; do
    git -C "$DAEDALUS_HOME" check-ignore -q --no-index "$p" || { echo "not ignored: $p"; return 1; }
  done
  run git -C "$DAEDALUS_HOME" check-ignore -q --no-index CLAUDE.md; [ "$status" -ne 0 ]
}

@test "config.example.yaml ships a context: block commented out, which cfg and cfg_pairs read once uncommented; recall.ruff is gone" {
  ex="$DAEDALUS_HOME/config.example.yaml"
  grep -q '^# context:' "$ex"
  run grep -q '^context:' "$ex"; [ "$status" -ne 0 ]
  run grep -q 'ruff' "$ex"; [ "$status" -ne 0 ]
  { cat "$TESTCFG"; sed -n '/^# context:/,/^$/p' "$ex" | sed 's/^# //; s/^#$//'; } > "$BATS_TEST_TMPDIR/c3.yaml"
  export DAEDALUS_CONFIG="$BATS_TEST_TMPDIR/c3.yaml"
  [ "$(cfg context.graph)" = "/abs/path/to/crg/.venv/bin/code-review-graph" ]
  [ "$(cfg context.module_roots)" = "engine" ]
  [ "$(cfg_pairs context.placeholders)" = "$(printf 'ENGINE\tengine')" ]
  [ "$(cfg context.graph_budget)" = "90" ]
  [ "$(cfg context.build_timeout)" = "80" ]
}

# --- sibling repos (v0.13.0): repo keys, kinds and the tree each is tested in ---

sib_cfg() {   # sib_cfg [siblings-line] — a config with the primary, a nested repo and (by default) one sibling
  cat > "$BATS_TEST_TMPDIR/s.yaml" <<EOF2
target:
  repo: https://example.com/thing.git
  branch: main
  nested: sub=https://example.com/sub.git
  ${1-siblings: portico=https://example.com/portico.git}
gates:
  - true
EOF2
  export DAEDALUS_CONFIG="$BATS_TEST_TMPDIR/s.yaml"
}

@test "sibling_names prints each configured sibling, nothing (exit 0) when target.siblings is unset" {
  sib_cfg "siblings: portico=https://example.com/portico.git, other=https://example.com/other.git"
  run sibling_names; [ "$status" -eq 0 ]; [ "${lines[0]}" = portico ]; [ "${lines[1]}" = other ]
  sib_cfg ""
  run sibling_names; [ "$status" -eq 0 ]; [ -z "$output" ]
}

@test "repo_kind: the primary, a nested repo by its mirrored key, a sibling by its bare name; anything else exits 1 naming the repos" {
  sib_cfg
  run repo_kind thing;     [ "$status" -eq 0 ]; [ "$output" = primary ]
  run repo_kind thing/sub; [ "$status" -eq 0 ]; [ "$output" = nested ]
  run repo_kind portico;   [ "$status" -eq 0 ]; [ "$output" = sibling ]
  run repo_kind sub;       [ "$status" -eq 1 ]
  [[ "$output" == *"daedalus: sub is not one of this target's repos (thing, thing/sub, portico)"* ]]
  run repo_kind nope;      [ "$status" -eq 1 ]
}

@test "repo_tree_rels: the primary's tree holds the nested repos; a sibling's and a nested repo's hold none" {
  sib_cfg
  run repo_tree_rels thing;     [ "$status" -eq 0 ]; [ "$output" = sub ]
  run repo_tree_rels portico;   [ "$status" -eq 0 ]; [ -z "$output" ]
  run repo_tree_rels thing/sub; [ "$status" -eq 0 ]; [ -z "$output" ]
}

@test "a sibling name that is a path, ., .., .git or the target's own name is refused when read" {
  for bad in a/b . .. .git thing; do
    sib_cfg "siblings: $bad=https://example.com/x.git"
    run sibling_names; [ "$status" -ne 0 ] || { echo "sibling '$bad' should be refused"; return 1; }
    [[ "$output" == *"config target.siblings: $bad must be a single directory name, not a path, and not the target's own name"* ]]
  done
}

@test "verifylib.sibling_names, repo_kind and tree_rels read the same config; an unknown key's kind is the empty string" {
  H="$BATS_TEST_TMPDIR/h"; mkdir -p "$H/core"; cp "$DAEDALUS_HOME/core/lib.sh" "$DAEDALUS_HOME/core/verifylib.py" "$H/core/"
  sib_cfg; cp "$BATS_TEST_TMPDIR/s.yaml" "$H/config.yaml"
  got="$(env -u DAEDALUS_CONFIG DAEDALUS_HOME="$H" PYTHONDONTWRITEBYTECODE=1 python3 -c '
import sys; sys.path.insert(0, sys.argv[1]); import verifylib as v; from pathlib import Path
r = Path(sys.argv[2])
print(v.sibling_names(r), v.repo_kind(r, "thing"), v.repo_kind(r, "thing/sub"), v.repo_kind(r, "portico"), repr(v.repo_kind(r, "nope")), v.tree_rels(r, "thing"), v.tree_rels(r, "portico"))' "$H/core" "$H")"
  [ "$got" = "['portico'] primary nested sibling '' ['sub'] []" ]
}

@test "staging_branch prints the configured branch, and returns 1 printing nothing when the key is unset" {
  printf 'promote:\n  commits_must_be_on: next\n' >> "$TESTCFG"
  run staging_branch
  [ "$status" -eq 0 ]
  [ "$output" = "next" ]
  grep -v 'promote:\|commits_must_be_on' "$TESTCFG" > "$TESTCFG.new"; mv "$TESTCFG.new" "$TESTCFG"
  run staging_branch
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}
