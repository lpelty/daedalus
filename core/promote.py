#!/usr/bin/env python3
"""promote (spec §7): the one way a window's work reaches trunk.

    core/promote.sh <NN>                     prepare (§7.1)
    core/promote.sh <NN> --skip-review [--reason "..."]   prepare without the review; the operator's words since
                                             the window's last promote recorded as the reason (§7.1 step 8; v0.12.5;
                                             in tty mode the reason is typed at the terminal)
    core/promote.sh <NN> --quick [--reason "..."]   quick promote (v0.12.9): the targeted tests for the test
                                             files the window changed (config gates_quick), or nothing; no full
                                             suite, no reviewer; confirmed and pushed at the operator's words in
                                             the same call; the full suite then runs in the background
    core/promote.sh <NN> --background-run --id <promote-id>   the background full run itself (started by --quick)
    core/promote.sh <NN> --clean             remove window NN's promote scratch trees (records kept): the
                                             prime, any promotion; a session holding no window, or a shell,
                                             pushed promotions only; never one a confirm holds
    core/promote.sh <NN> --confirm [--operator-said "..."] [--id <promote-id>]   confirm and push (§7.2)
    python3 core/promote.py --doctor         doctor's promote lines (§15), one per state

core/promote.sh has already run the distribution-integrity check
(core/distcheck.py) before this file was read. Run by the prime — the session
prime.json names — or an operator shell; a window NUMBER, never an alias.
Prepare fetches trunk, trial-merges lease/<NN> onto it in a scratch worktree
under state/promote/<promote-id>/, fingerprints the merged tree, runs the gates
(gates.sh --no-refute --promote) and the fresh-context reviewer (refute.sh
--mode promote, through the direct-call launcher) on exactly that merge,
checks that nothing moved while they ran, writes prepared.json and prints the
decision block: two paragraphs, the decision in plain words and the record.
Prepare pushes nothing.
Confirm re-derives everything from the primary artifacts, records the
operator's yes, and pushes the merge commit the evidence names — nothing else.

Exit: 0 ready (or done); 1 the work is not ready (gates FAIL or INVALID,
REFUTED, the review could not be completed); 2 refused. Every refusal ends
"Nothing was pushed." or "Nothing changed on origin." (§11.3).
Python 3.9, standard library; distcheck, leaselib, transcriptlib and verifylib
from core/.
"""
from __future__ import annotations

import calendar
import contextlib
import fcntl
import json
import os
import pwd
import re
import secrets
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

# Nothing this runs reads a bytecode cache — the integrity check skips
# __pycache__/ — the launcher's rule (spec §6.1).
NO_PYCACHE = "/dev/null/daedalus-no-pycache"
sys.dont_write_bytecode = True
sys.pycache_prefix = NO_PYCACHE
os.environ.update(PYTHONDONTWRITEBYTECODE="1", PYTHONPYCACHEPREFIX=NO_PYCACHE)

sys.path.insert(0, str(Path(__file__).resolve().parent))
import distcheck as dc  # noqa: E402
import leaselib as ll  # noqa: E402
import transcriptlib as tl  # noqa: E402
import verifylib as v  # noqa: E402

PUSHED, ON_ORIGIN = "Nothing was pushed.", "Nothing changed on origin."
ELSE_ON_ORIGIN = "Nothing else changed on origin."     # after a merge landed and its tag did not (v0.13.0)
LOCK_ERR = re.compile(r"cannot lock ref|Unable to create '[^']*\.lock'")
RECORDS = ("prepared.json", "context.json", "pushed", "announced", ".confirm.lock", "background.json", "background.log",
           "tag-unpushed")
FINDING = re.compile(r"^#{1,4}\s*F\d+\b.*[—-]\s*(HIGH|MEDIUM|LOW)\s*$", re.M)


class Stop(Exception):
    """A refusal or a not-ready outcome: one sentence, ending with the §11.3
    suffix (added when the sentence does not already end with one), and the
    exit code (2 refused, 1 not ready)."""

    def __init__(self, sentence: str, code: int = 2, suffix: str = PUSHED) -> None:
        sentence = sentence.rstrip()
        if not sentence.endswith((PUSHED, ON_ORIGIN)):
            sentence = sentence + " " + suffix
        super().__init__(sentence)
        self.code = code


# --- small helpers -----------------------------------------------------------------------------------

def run(cmd: List[str], env: Optional[dict] = None, timeout: Optional[float] = 300) -> Tuple[int, str, str]:
    try:
        p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except (OSError, subprocess.SubprocessError) as e:
        return 127, "", str(e)


def last_line(text: str) -> str:
    lines = [ln.strip() for ln in (text or "").splitlines() if ln.strip()]
    return lines[-1] if lines else "no output"


def git(repo: Path, *args: str, env: Optional[dict] = None, timeout: Optional[float] = 300,
        stop: bool = True) -> Tuple[int, str, str]:
    """git in one repo, with the shared-.git lock retry (§7.1 step 3): a "cannot
    lock ref" / "Unable to create '….lock'" is retried three times, one second
    apart, and then stops the promotion — never a null fingerprint or an
    INVALID run. With stop=False (the push and every step after it, which must
    never say "Nothing was pushed."), the fourth failure is returned instead."""
    err = ""
    for attempt in range(4):
        code, out, err = run(["git", "-C", str(repo)] + list(args), env=env, timeout=timeout)
        if code == 0 or not LOCK_ERR.search(err or ""):
            return code, out, err
        if attempt < 3:
            time.sleep(1)
    if not stop:
        return code, out, err
    raise Stop("promote did nothing — git could not take a lock in the target (%s); another session is "
               "mid-operation, run promote again." % last_line(err))


def rev(repo: Path, spec: str) -> str:
    code, out, _ = git(repo, "rev-parse", "--verify", "-q", spec + "^{commit}")
    return out.strip() if code == 0 else ""


def read_json(p: Path) -> Optional[dict]:
    try:
        d = json.loads(Path(p).read_text())
        return d if isinstance(d, dict) else None
    except (OSError, ValueError):
        return None


def write_json(p: Path, data: dict) -> None:
    tmp = p.with_name(p.name + ".tmp")
    tmp.write_text(json.dumps(data, indent=2))
    os.replace(str(tmp), str(p))


def rel(root: Path, p: object) -> str:
    try:
        return Path(str(p)).resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        return str(p)


def user_name() -> str:
    try:
        return pwd.getpwuid(os.getuid()).pw_name
    except KeyError:
        return str(os.getuid())


def config(root: Path, key: str) -> str:
    return v._lib(root, "cfg %s 2>/dev/null || true" % key).strip()


def home_check(root: Path) -> None:
    """The home and the config are this promote's own (the launcher's rule,
    plan 3 Decision 15): an inherited DAEDALUS_HOME or DAEDALUS_CONFIG must not
    point promote at another deployment's gates or trunk."""
    mine = Path(__file__).resolve().parent.parent
    if root.resolve() != mine:
        raise Stop("DAEDALUS_HOME is %s, but this promote belongs to %s — refusing." % (root, mine))
    conf = Path(os.environ.get("DAEDALUS_CONFIG") or (mine / "config.yaml")).resolve()
    if conf != mine / "config.yaml":
        raise Stop("config %s is not %s/config.yaml — refusing: the gates and the trunk come from this "
                   "deployment's config only." % (conf, mine))


def update_run(root: Path, run_id: str, change: Callable[[dict], None]) -> dict:
    p = root / "state" / "evidence" / run_id / "run.json"
    rec = read_json(p) or {}
    change(rec)
    write_json(p, rec)
    return rec


# --- who and what (§7.1 steps 1–2) -----------------------------------------------------------------

def read_leases(root: Path) -> Dict[str, dict]:
    if not (root / "state" / "leases").is_dir():
        return {}
    with ll.lock(root, shared=True):
        return ll.read_all(root)


PROMOTE_WAITS = ("This session holds the pen but no window, and the upgrade to %s has not finished: promote changes "
                 "target/, which the upgrade's safety copy protects, so it waits until the upgrade finishes. hot.md "
                 "and `core/vault-commit.sh` work now.")
PROMOTE_WAITS_TAKEN = ("This session took the pen at a vault commit while the upgrade to %s was pending: promote "
                       "changes target/, which the upgrade's safety copy protects, so it waits until the upgrade "
                       "finishes.")


def who(root: Path, leases: Dict[str, dict]) -> dict:
    """§7.1 step 1. On one POSIX user every one of these is a claim; the check
    stops the honest mistake (a clone that forgot it is not prime). The gate an
    agent cannot pass alone is the recorded yes (§7.4); git's pre-push hook
    refuses a trunk push no promotion confirmed (§7.3)."""
    sid = ll.session_id_from_env()
    claude = os.environ.get("CLAUDECODE") == "1" or bool(os.environ.get("CLAUDE_CODE_SESSION_ID"))
    if sid is None and not claude:
        return {"kind": "operator-shell", "session_id": None, "pid": os.getpid(), "lease": None, "user": user_name()}
    if sid is None:
        raise Stop("This is a Claude Code session, but its session id is not in the environment, so I cannot tell "
                   "whether it holds the pen. Run promote from the prime window, or from your own shell.")
    mine, mlease = ll.lease_of_session(leases, sid)
    if (leases.get("prime") or {}).get("session_id") != sid:
        me = ll.window_label(mine, mlease) if mine else "a session that holds no window"
        raise Stop("Only the prime window runs promote. You are %s; ask the prime (marked prime on the board), "
                   "or take the pen first." % me)
    if mine is None and ll.pending_version(root):
        raise Stop(PROMOTE_WAITS % ll.pending_version(root))
    pending = ll.pending_version(root)
    if pending and (leases.get("prime") or {}).get("taken_while_pending") == pending:
        # a window from before the pull that picked up the pen at a vault commit (leaselib pen_for_commit)
        raise Stop(PROMOTE_WAITS_TAKEN % pending)
    hint = os.environ.get("DAEDALUS_LEASE", "").strip()
    if hint and hint != (mine or ""):
        raise Stop("`DAEDALUS_LEASE=%s`, but this session is %s (the lease files are the truth). Unset the "
                   "variable." % (hint, ll.window_label(mine, mlease) if mine else "the prime with no window"))
    return {"kind": "prime-session", "session_id": sid, "pid": os.getpid(), "lease": mine, "user": user_name()}


def window(leases: Dict[str, dict], token: str) -> Tuple[str, dict]:
    try:
        nn = ll.number_of(leases, token, "promote")
    except ll.Refused as e:
        raise Stop(str(e) + ".")
    lease = leases.get(nn)
    if lease is None or nn == "prime":
        raise Stop("No window %s. `core/lease.sh list` shows the live ones." % nn)
    return nn, lease


def trunks(root: Path, nn: str, lease: dict) -> Dict[str, str]:
    """repo -> trunk, outer first: the trunks the window's lease file recorded at
    create/adopt (§7 preamble) — the same ones `lease.sh rebase` brings the
    window up to date with. The current config target.branch and each nested
    repo's origin/HEAD must still name them: a trunk moved since the window was
    cut is refused, naming both, rather than promoted onto a branch the window
    was never built or rebased against. A lease with no trunks recorded (cut
    before they were) takes the current ones, as rebase does."""
    now = current_trunks(root)
    rec = lease.get("trunks") or {}
    if not rec:
        return now
    if set(rec) != set(now):
        raise Stop("Window %s was cut for the repos %s, but config now names %s. Promote merges only onto the trunks "
                   "a window was cut from. Put config target.nested or target.siblings back, or move window %s's work "
                   "to a new window; then run promote again." % (nn, ", ".join(sorted(rec)), ", ".join(sorted(now)), nn))
    outer = next(iter(now))
    for repo, trunk in now.items():
        if rec[repo] == trunk:
            continue
        if repo == outer:
            fix = "Set config target.branch back to %s" % rec[repo]
            moved = "config target.branch now says %s" % trunk
        else:
            fix = "Point it back (`git -C target/%s remote set-head origin %s`)" % (repo, rec[repo])
            moved = "that repo's origin/HEAD now points at %s" % trunk
        raise Stop("Window %s was cut from %s in %s, but %s. Promote merges only onto the trunk a window was cut "
                   "from, the one `core/lease.sh rebase` brings it up to date with (%s). %s, or move window %s's "
                   "work to a window cut from %s; then run promote again."
                   % (nn, rec[repo], repo, moved, rec[repo], fix, nn, trunk))
    return {repo: rec[repo] for repo in now}


def current_trunks(root: Path) -> Dict[str, str]:
    """repo -> trunk, outer first: config target.branch for the outer repo, each
    nested repo's origin/HEAD (§7 preamble), read now — fail closed."""
    try:
        name = ll.target_name(root)
    except ll.Refused as e:
        raise Stop(str(e) + ".")
    out = {name: v.target_branch(root)}
    # a nested repo's trunk and a sibling's (v0.13.0) are both origin/HEAD, read now
    for repo, kind, rel in ([("%s/%s" % (name, n), "nested", n) for n in v.nested_relpaths(root)]
                            + [(sb, "sibling", sb) for sb in v.sibling_names(root)]):
        code, head, _ = run(["git", "-C", str(root / "target" / repo), "symbolic-ref", "--short", "refs/remotes/origin/HEAD"])
        head = head.strip()
        if code != 0 or not head.startswith("origin/"):
            raise Stop("%s repo %s has no origin/HEAD; run `git -C target/%s remote set-head origin -a` and "
                       "try again." % (kind, rel, repo))
        out[repo] = head[len("origin/"):]
    return out


def outer_of(tr: Dict[str, str]) -> str:
    return next(iter(tr))


def tree_repo_of(tr: Dict[str, str], repo: str) -> str:
    """The repo whose scratch tree a promotion of <repo> is tested in (v0.13.0): a sibling's own tree — a bare key
    that is not the outer; the outer's tree for the outer and for a nested repo (which sits inside it)."""
    outer = outer_of(tr)
    return repo if (repo != outer and "/" not in repo) else outer


def repo_flag(repo: str) -> str:
    """The --repo word for a repo key: a nested repo's rel, a sibling's bare name."""
    return repo.split("/", 1)[1] if "/" in repo else repo


def fetch_trunks(root: Path, tr: Dict[str, str]) -> Dict[str, str]:
    """§7.1 step 3: fetch origin in every repo and resolve origin/<trunk> to a sha."""
    shas: Dict[str, str] = {}
    for repo, trunk in tr.items():
        code, _, err = git(root / "target" / repo, "fetch", "--quiet", "origin")
        sha = rev(root / "target" / repo, "origin/" + trunk) if code == 0 else ""
        if not sha:
            raise Stop("Cannot resolve origin/%s: %s. Fix config target.branch or the remote; promote did nothing."
                       % (trunk, last_line(err) if code != 0 else "origin has no branch by that name"))
        shas[repo] = sha
    return shas


def dirty(root: Path, nn: str, tr: Dict[str, str]) -> None:
    for repo in tr:
        try:
            files = ll.dirty_files(root / "worktrees" / nn / repo)
        except ll.Refused as e:
            raise Stop(str(e) + ".")
        if files:
            raise Stop("Window %s has uncommitted changes in worktrees/%s/%s. Commit them on `lease/%s` first; "
                       "promote only merges commits." % (nn, nn, repo, nn))


def commits_by_repo(root: Path, nn: str, tr: Dict[str, str], shas: Dict[str, str]) -> Dict[str, List[str]]:
    """repo -> subjects (oldest first) of lease/<NN>'s commits not on the fetched trunk."""
    out: Dict[str, List[str]] = {}
    for repo in tr:
        src = root / "target" / repo
        if not rev(src, "lease/%s" % nn):
            continue
        _, log, _ = git(src, "log", "--reverse", "--format=%s", "%s..lease/%s" % (shas[repo], nn))
        subjects = [s for s in log.splitlines() if s.strip()]
        if subjects:
            out[repo] = subjects
    return out


# --- the scratch and the trial merge (§7.1 steps 4–5) --------------------------------------------

def promote_root(root: Path) -> Path:
    d = root / "state" / "promote"
    d.mkdir(mode=0o700, parents=True, exist_ok=True)
    return d


def remove_scratch(root: Path, pdir: Path, tr: Dict[str, str], strict: bool = False) -> None:
    """One promotion's scratch worktrees — nested first, they sit inside the
    outer — never its records (prepared.json, context.json, the stamps).
    strict (the confirm's last step, update-command Decision 7): a scratch
    still there afterwards raises, naming git's reason, so the caller can
    say so; every other caller removes what it can and goes on."""
    failed: List[str] = []
    for repo in sorted(tr, key=len, reverse=True):
        dest = pdir / repo
        if dest.exists():
            code, _, err = run(["git", "-C", str(root / "target" / repo), "worktree", "remove", "--force", str(dest)])
            if code != 0:
                failed.append("%s: %s" % (repo, last_line(err)))
        # only promote's own scratch records: never a worktree the operator made elsewhere (review 3, finding 2)
        ll.prune_under(root / "target" / repo, promote_root(root))
    if pdir.is_dir():
        for child in pdir.iterdir():
            if child.name in RECORDS:
                continue
            if child.is_dir() and not child.is_symlink():
                shutil.rmtree(str(child), ignore_errors=True)
            else:
                child.unlink()
    left = [repo for repo in tr if (pdir / repo).exists()]
    if strict and left:
        raise RuntimeError("; ".join(failed) or "%s is still there" % ", ".join(rel(root, pdir / r) for r in left))


def was_pushed(pdir: Path) -> bool:
    return (pdir / "pushed").exists() or (pdir / "announced").exists()


def clean_window(root: Path, nn: str, tr: Dict[str, str], pushed_only: bool = False) -> Tuple[List[str], List[str]]:
    """Every scratch of window NN's promotions (plan 4 Decision 22): (removed
    ids, kept sentences). pushed_only (any caller but the prime, update-command
    Decision 10b): a promotion with no pushed or announced record is kept and
    named — its content is not on trunk. Every caller takes each promotion's
    .confirm.lock (the lock confirm_lock takes) without waiting, and keeps a
    promotion whose lock is held: a clean never removes a scratch mid-confirm."""
    removed: List[str] = []
    kept: List[str] = []
    base = root / "state" / "promote"
    for pdir in sorted(base.glob("%s-*" % nn)) if base.is_dir() else []:
        if not pdir.is_dir() or not any((pdir / repo).exists() for repo in tr):
            continue
        if pushed_only and not was_pushed(pdir):
            kept.append("Kept %s: prepared but not pushed; only the prime removes it." % pdir.name)
            continue
        if background_alive(pdir):
            kept.append("Kept %s: its background full run is still running." % pdir.name)
            continue
        if (pdir / "tag-unpushed").exists() and not was_pushed(pdir):
            kept.append("Kept %s: its merge is on trunk but its tag is not; `core/promote.sh %s --confirm` pushes it."
                        % (pdir.name, nn))
            continue
        with open(str(pdir / ".confirm.lock"), "a") as fh:
            try:
                fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                kept.append("Kept %s: being confirmed now." % pdir.name)
                continue
            remove_scratch(root, pdir, tr)
        removed.append(pdir.name)
    return removed, kept


def cut_scratch(root: Path, pdir: Path, tr: Dict[str, str], shas: Dict[str, str]) -> None:
    for repo in tr:        # outer first: the nested worktrees go inside it
        code, _, err = git(root / "target" / repo, "worktree", "add", "--detach", str(pdir / repo), shas[repo])
        if code != 0:
            remove_scratch(root, pdir, tr)
            raise Stop("Could not create the promote scratch for %s (%s)." % (repo, last_line(err)))
    outer = pdir / outer_of(tr)
    for ln in v._lib(root, "cfg target.scaffold >/dev/null 2>&1 && cfg_pairs target.scaffold | cut -f1").splitlines():
        if ln.strip():
            (outer / ln.strip()).mkdir(parents=True, exist_ok=True)


def trial_merge(root: Path, nn: str, lease: dict, pdir: Path, repo: str, trunk: str, tr: Dict[str, str],
                pid: str) -> Tuple[str, str, str]:
    """git merge --no-ff lease/<NN> in the scratch of <repo>; (merge, trunk_sha,
    lease_tip) read from the merge commit itself (§7.1 step 4)."""
    alias = lease.get("alias")
    msg = "promote: merge lease/%s (window %s%s) into %s (%s)" % (nn, nn, (", " + alias) if alias else "", trunk, pid)
    wt = pdir / repo
    code, _, err = git(wt, "merge", "--no-ff", "--no-edit", "-m", msg, "lease/%s" % nn)
    if code != 0:
        _, unmerged, _ = git(wt, "diff", "--name-only", "--diff-filter=U")
        conflicts = [f for f in unmerged.splitlines() if f.strip()]
        remove_scratch(root, pdir, tr)
        if conflicts:
            raise Stop("Window %s's work does not merge cleanly onto current %s (conflicts in: %s). Tell window %s to "
                       "bring its work up to date with %s; then run promote again."
                       % (nn, trunk, ", ".join(conflicts), nn, trunk))
        raise Stop("The trial merge of window %s's work failed (%s)." % (nn, last_line(err)))
    return rev(wt, "HEAD"), rev(wt, "HEAD^1"), rev(wt, "HEAD^2")


# --- fingerprint, gates, review (§7.1 steps 6–9) ---------------------------------------------------

def fingerprint(root: Path, tree: Path, repo_key: Optional[str] = None) -> Tuple[str, str]:
    """fingerprint.sh of the merged tree (every repo in it; --repo names whose tree it is, v0.13.0); ("null", reason)
    on failure."""
    env = dict(os.environ, DAEDALUS_TARGET_OVERRIDE=str(tree))
    code, out, err = run(["bash", str(root / "core" / "fingerprint.sh")] + (["--repo", repo_key] if repo_key else []),
                         env=env, timeout=600)
    fp = (out.strip().splitlines() or ["null"])[-1]
    why = "; ".join(ln for ln in err.splitlines() if ln.strip() and not ln.startswith("fingerprint_secs="))
    return (fp if re.fullmatch(r"[0-9a-f]{64}", fp) else "null"), why


def run_gates(root: Path, pid: str, tree: Path, trunk: str, quick: Optional[dict] = None,
              repo_key: Optional[str] = None) -> dict:
    """The promotion's gate run (spec §7.1 step 7). `quick` (v0.12.9, spec 2026-10-21 §E): the run executes only the
    targeted command quick_plan derived, or nothing, and records itself as quick — unless a promote-grade PASS of
    this exact tree is on record, which gates.sh reuses as for any promote."""
    env = dict(os.environ, DAEDALUS_TARGET_OVERRIDE=str(tree))
    for k in ("GATES_QUICK", "GATES_QUICK_COMMAND", "GATES_QUICK_WHY"):
        env.pop(k, None)
    if quick is not None:
        env.update(GATES_QUICK="1", GATES_QUICK_COMMAND=quick.get("command") or "", GATES_QUICK_WHY=quick.get("why") or "")
    _code, out, err = run(["bash", str(root / "core" / "gates.sh")] + (["--repo", repo_key] if repo_key else [])
                          + ["--no-refute", "--promote", pid], env=env, timeout=None)
    ev = root / "state" / "evidence"
    runs = [p for p in (ev.glob("*/run.json") if ev.is_dir() else []) if (read_json(p) or {}).get("promote_id") == pid]
    if not runs:
        raise Stop("Gates were INVALID on the merged tree (gates.sh did not start a run: %s). An invalid run is "
                   "not a pass." % last_line(err or out), code=1)
    rec = read_json(max(runs, key=lambda p: p.stat().st_mtime)) or {}
    result = rec.get("result")
    if result == "PASS":
        return rec
    if result == "FAIL":
        g = next((g for g in rec.get("gates") or [] if g.get("exit") != 0), None)
        if g and g.get("exit") in (126, 127):
            # The gate never ran (2026-10-14): a merge is not what failed, and saying so sent an
            # operator looking for a merge problem that did not exist.
            raise Stop("Gates could not run on the merged tree (gate %s: `%s` exit %s — %s; log at %s). The scratch "
                       "holds only tracked files; build output such as a virtual environment is not there. Add a "
                       "`gates_setup:` step to config.yaml that builds it, or change the gate. config.yaml is read when a "
                       "session starts, so that is a change that needs a restart (CLAUDE.md, \"Changes that need a "
                       "restart\"): give the operator one command to run after exiting, never one to run in this "
                       "session."
                       % (g["n"], g["command"], g["exit"],
                          "command not found" if g["exit"] == 127 else "not executable", rel(root, g["log"])), code=1)
        where = ("gate %s: `%s` exit %s; log at %s" % (g["n"], g["command"], g["exit"], rel(root, g["log"]))
                 if g else "see state/evidence/%s" % rec.get("run_id"))
        if rec.get("quick"):
            raise Stop("The targeted tests FAIL on the merged tree (%s). Quick promote pushed nothing; fix the window's "
                       "work, or promote it in full." % where, code=1)
        raise Stop("Gates FAIL on the merged tree (%s). The lease was green on its own branch; the merge with current "
                   "%s is what fails." % (where, trunk), code=1)
    reason = rec.get("invalid_reason") or (      # a setup step failed or changed the tree: gates.sh names it
        "the fingerprint was null" if rec.get("fingerprint") in (None, "null") else
        "the tree changed while the gates ran" if result == "INVALID" else "the run never finished (%s)" % result)
    raise Stop("Gates were INVALID on the merged tree (%s). An invalid run is not a pass." % reason, code=1)


def quick_plan(root: Path, wt: Path, trunk_sha: str, merge: str, repo_key: Optional[str] = None) -> dict:
    """v0.12.9 (spec 2026-10-21 §E): what a quick promote runs instead of the gates — the deployment's `gates_quick`
    command (config.yaml, top level, one command with a `{files}` placeholder) over the test files the merge adds or
    changes; nothing, with the reason, when there is no such command or no such file."""
    import shlex
    import amilib
    code, out, _ = git(wt, "diff", "--name-only", "--diff-filter=AM", "%s..%s" % (trunk_sha, merge))
    files = sorted(f for f in out.splitlines() if f.strip() and amilib.is_test_file(f) and (wt / f).is_file()) if code == 0 else []
    qkey = "gates_quick_%s" % repo_key if repo_key else "gates_quick"       # v0.13.0: a sibling's own quick command
    tpl = config(root, qkey)
    if not tpl:
        return {"files": files, "command": None, "why": "no %s command in config.yaml" % qkey}
    if "{files}" not in tpl:
        raise Stop("config %s has no {files} placeholder, so it cannot name the test files the window changed; "
                   "quick promote did nothing." % qkey)
    if not files:
        return {"files": [], "command": None, "why": "no test file changed"}
    return {"files": files, "command": tpl.replace("{files}", " ".join(shlex.quote(f) for f in files)), "why": None}


def must_be_on(root: Path, nn: str, repo: str) -> None:
    """v0.12.9, optional config `promote.commits_must_be_on: <branch>`: every commit promote would merge is already on
    origin's <branch>, else promote refuses before the scratch is cut. For a deployment whose changes go to a
    staging branch first and are checked there. Since v0.13.2 the branch review reads it too (lib.sh staging_branch:
    the review's base, and when the refutation count and the findings ledger start again)."""
    ref = config(root, "promote.commits_must_be_on")
    if not ref:
        return
    src = root / "target" / repo
    code, _, err = git(src, "fetch", "--quiet", "origin", ref, stop=False)
    if code != 0:
        raise Stop("config promote.commits_must_be_on names %s, but origin has no such branch (%s). Fix the config, or "
                   "push that branch first." % (ref, last_line(err)))
    code, out, err = run(["git", "-C", str(src), "rev-list", "--count", "FETCH_HEAD..lease/%s" % nn])
    if code != 0 or not out.strip().isdigit():
        raise Stop("Could not tell which of window %s's commits are on origin/%s (%s)." % (nn, ref, last_line(err or out)))
    n = int(out.strip())
    if n:
        _, log, _ = git(src, "log", "--reverse", "--format=%h %s", "FETCH_HEAD..lease/%s" % nn)
        names = [ln.strip() for ln in log.splitlines() if ln.strip()]
        raise Stop("Window %s has %s not yet on origin/%s (config promote.commits_must_be_on): %s. Push the window's "
                   "branch to %s first — the deployment checks its changes there — then run promote again."
                   % (nn, n_words(n, "commit"), ref, "; ".join('"%s"' % c for c in names), ref))


def review(root: Path, run_id: str, tree: Path, repo_key: Optional[str] = None) -> dict:
    """§7.1 step 8: refute.sh --mode promote on the merged diff (the launcher runs
    the reviewer; the verdict file is written once)."""
    env = dict(os.environ, DAEDALUS_TARGET_OVERRIDE=str(tree))
    code, _out, err = run(["bash", str(root / "core" / "refute.sh"), run_id, "--mode", "promote"]
                          + (["--repo", repo_key] if repo_key else []), env=env, timeout=None)
    vf = root / "vault" / "evidence" / ("%s-review.md" % run_id)
    if code not in (0, 1) or not vf.is_file():
        raise Stop("The review could not be completed (%s). A missing review is not a pass." % last_line(err), code=1)
    text = vf.read_text()
    fm = v.parse_frontmatter(text)
    counts, live = review_counts(root, vf, text)
    return {"call_id": fm.get("call-id"), "verdict": "STANDS" if code == 0 else "REFUTED", "file": rel(root, vf),
            "fingerprint": fm.get("fingerprint"), "request_sha": fm.get("request-sha"),
            "findings": counts, "live_checks": live}


def review_counts(root: Path, vf: Path, text: str) -> Tuple[dict, List[str]]:
    """high/medium/low among the findings that are real, and set_aside: refute.sh --counts-of, the same reading of
    the labels the verdict came from, so the decision block never says "STANDS — 2 high findings" over two
    hypothetical ones (2026-10-19). A review labelled with reach (v0.12.4) gives the counted findings by severity,
    the backlog candidates and the live checks instead of set_aside, and the live checks' places and words. A
    review that cannot be read that way is counted as before, by severity."""
    _code, out, _err = run(["bash", str(root / "core" / "refute.sh"), "--counts-of", str(vf)])
    try:
        c = json.loads(out.strip().splitlines()[-1])
        keys = ("high", "medium", "low") + (("backlog", "live") if "backlog" in c else ("set_aside",))
        return ({k: int(c.get(k) or 0) for k in keys},
                [str(x) for x in (c.get("live_checks") or []) if isinstance(x, str)])
    except (ValueError, IndexError, AttributeError, TypeError):
        sev = FINDING.findall(text)
        return {s.lower(): sev.count(s) for s in ("HIGH", "MEDIUM", "LOW")}, []


RUN_ID = re.compile(r"[0-9]{8}-[0-9]{6}-[0-9a-f]{6}")


def review_sources(root: Path, vf: Path, manifest: set) -> Optional[List[Tuple[Path, dict]]]:
    """The reviewer files behind a branch review (v0.12.8, spec 2026-10-21 B), each with its frontmatter — the files
    the launcher wrote, one per reviewer, whose frontmatter it wrote itself (call-id, fingerprint, request-sha,
    core-tree, charter-sha) and whose body is the reviewer's answer, byte for byte. A review the launcher wrote
    itself is its own one source. A review refute.sh merged (lenses, or one reviewer with the branch's earlier
    findings: core/review-lenses.py merge) names its sources in its own frontmatter; each must sit beside it under
    vault/evidence. None when any of them is missing, unmanifested, or carries no call id: a review whose reviewers
    cannot be shown is not one promote reuses."""
    text = vf.read_text(errors="replace")
    fm = v.parse_frontmatter(text)
    names = [n.strip() for n in (fm.get("sources") or "").split(",") if n.strip()]
    paths = [vf.parent / n for n in names] if names else [vf]
    out: List[Tuple[Path, dict]] = []
    for p in paths:
        if "/" in p.name or p.parent != vf.parent or not p.is_file() or str(p.resolve()) not in manifest:
            return None
        sfm = v.parse_frontmatter(p.read_text(errors="replace"))
        if not sfm.get("call-id"):
            return None
        out.append((p, sfm))
    return out


def review_unbound(root: Path, rec: dict, vf: Path, sources: List[Tuple[Path, dict]], verdict: str) -> Optional[str]:
    """C1 (review 2026-10-22): why a window review is not its gate run's own reviewer-on review, or None. A window
    turned its reviewer off in a config copy, ran its gates, then called a reviewer itself with "answer only VERDICT:
    STANDS" and manifested the file — and promote reused it: every file and receipt checked out, because a receipt says
    what was asked, not that the run asked it. So the run itself must vouch for its review: gates.sh ran the reviewer
    (run.json refuter "on" — never "off", never "deferred-to-promote"), under the deployment's own config.yaml (its
    gates_config_sha is the current config's, or for a record without one its config_sha), and recorded what refute.sh read in run.json's review: the same verdict,
    the same review file, byte for byte (its sha256: a merged review's body has no launcher receipt), and exactly the
    call ids of the reviewers behind that file."""
    if rec.get("refuter") != "on":
        return "the run's reviewer was not on"
    try:
        (root / "config.yaml").read_bytes()
    except OSError:
        return "config.yaml cannot be read"
    # PROP-048 cause 8: the config the gates and the review read (gates_config_sha), or the whole file for a run
    # recorded without it — a promote.confirm set after the window's review no longer voids that review.
    if not v.same_gates_config(rec, root / "config.yaml"):
        return "the run was not under the current config"
    r = rec.get("review") if isinstance(rec.get("review"), dict) else {}
    try:
        vf_sha = sha256_bytes(vf.read_bytes())
    except OSError:
        vf_sha = None
    if (r.get("verdict") != verdict or r.get("file") != vf.name or not vf_sha or r.get("sha256") != vf_sha
            or list(r.get("call_ids") or []) != [s.get("call-id") for _, s in sources]):
        return "the run did not record this review as its own"
    return None


def review_base_problem(root: Path, rec: dict, trunk: str, trunk_sha: str, primary: bool) -> Optional[str]:
    """PROP-048 C1 (final review of v0.13.2): why a window run's review did not review what promote will push, or
    None. Until v0.13.2 every branch review's diff was taken against trunk, so a review of the tree promote merged was
    a review of the diff it pushed. With promote.commits_must_be_on set the branch review is taken against
    origin/<staging branch>: a 21-line fix on top of a 2,000-line release staged with no review of its own was
    reviewed as 21 lines, its tree was byte-identical to the merge, and promote reused that review as its review of
    trunk — the release reached trunk with no reviewer having seen it in a diff. So refute.sh records the review's
    base (run.json review.base_ref, review.base_sha), and the review is reused only when (a) its ref is trunk —
    origin/<trunk>, or the local trunk where no origin ref resolved — as every review was before, or (b) the commit
    its diff started from is trunk's tip at prepare, so the diff reviewed is exactly the diff pushed. A record with no
    base (v0.13.1 or earlier) is reused as before only while no staging branch is set. Otherwise promote runs its own
    review of trunk..merge.

    <primary> is False for a promotion of a nested or sibling repo. The record names only the primary repo's base;
    with a staging branch set, refute.sh measures a nested or sibling repo against origin/<staging branch> first, so
    whether that repo's diff was trunk's cannot be checked — and an unchecked reuse is the hole above. So with a
    staging branch set such a promotion never reuses a window's review (final review of v0.13.2); with none set it
    reuses as before."""
    if not primary and config(root, "promote.commits_must_be_on"):
        return "the promotion is of a nested or sibling repo, and promote.commits_must_be_on is set"
    r = rec.get("review") if isinstance(rec.get("review"), dict) else {}
    if "base_ref" not in r:
        if config(root, "promote.commits_must_be_on"):
            return "the review records no base, and promote.commits_must_be_on is set"
        return None
    if r.get("base_ref") in ("origin/" + trunk, trunk):
        return None
    if r.get("base_sha") and r.get("base_sha") == trunk_sha:
        return None
    return "the review was measured against %s, not against trunk" % (r.get("base_ref") or "no base")


def window_review(root: Path, nn: str, fp: str, trunk: str, trunk_sha: str, primary: bool) -> Optional[dict]:
    """v0.12.8, spec 2026-10-21 B: the window's latest branch review (refute.sh run mode, from its own gate runs) of
    exactly the tree promote has just merged, or None. On 2026-10-21, after the third refutation of one window's
    branch, the operator chose to promote, and promote's prepare launched a fresh reviewer on a merged tree
    byte-identical to the one the window's reviews had just judged; a cold reviewer always finds something, and it
    sends the work back into the windows. A review is reused here when:

    - its gate run is window NN's own (run.json's lease; never a promotion's run), manifested, and records exactly
      fp_merged as its fingerprint;
    - the review file is the run's (vault/evidence/<run>-review.md), manifested, written in branch mode for that run,
      and refute.sh --verdict-of reads STANDS or REFUTED from it — the run's result agreeing (PASS for STANDS, FAIL
      for REFUTED: gates.sh folds the verdict into it);
    - every reviewer behind it (review_sources) fingerprinted exactly fp_merged when it was launched, its receipt
      vouches for its file, and it ran the distribution's current core/ and charter (reviewer_problem, the confirm's
      own check) — so promote never offers a review the confirm would refuse.

    - the run vouches for the review as its own (review_unbound, C1 of the 2026-10-22 review);
    - the review's diff is the one promote will push: taken against trunk, or from trunk's tip at prepare
      (review_base_problem, PROP-048 C1 of the v0.13.2 final review) — <trunk> and <trunk_sha> are the trunk name and
      commit of the tree under test, <primary> whether the promotion is of the primary repo.

    The newest review of the tree decides (run ids sort by time): when it fails any check, nothing is reused — never an
    older review of the same tree, which a newer one may have overturned (REVATTACK-2). No such review — trunk moved,
    the window added commits since its last review, it was never reviewed, or it was written by older distribution
    code — and promote runs the fresh reviewer, as before."""
    ev = root / "state" / "evidence"
    if not re.fullmatch(r"[0-9a-f]{64}", fp or "") or not ev.is_dir():
        return None
    manifest = v.manifest_paths(root)
    for name in sorted((n for n in os.listdir(str(ev)) if RUN_ID.fullmatch(n)), reverse=True):
        rj = ev / name / "run.json"
        try:
            raw = rj.read_text()
        except OSError:
            continue
        if fp not in raw:
            continue
        rec = read_json(rj) or {}
        vf = root / "vault" / "evidence" / ("%s-review.md" % name)
        if (rec.get("run_id") != name or rec.get("lease") != nn or rec.get("promote_id")
                or rec.get("fingerprint") != fp or not vf.is_file()):
            continue
        # The newest review of this tree decides (REVATTACK-2, review 2026-10-22): when it fails any check below, no
        # review is reused — never an older one of the same tree, which a newer REFUTED one may have overturned.
        if str(rj.resolve()) not in manifest or str(vf.resolve()) not in manifest:
            return None
        text = vf.read_text(errors="replace")
        fm = v.parse_frontmatter(text)
        if fm.get("mode") != "branch" or fm.get("run-id") != name:
            return None
        _, out, _ = run(["bash", str(root / "core" / "refute.sh"), "--verdict-of", str(vf)])
        verdict = out.strip()
        if (verdict, rec.get("result")) not in (("STANDS", "PASS"), ("REFUTED", "FAIL")):
            return None
        sources = review_sources(root, vf, manifest)
        if (not sources or review_unbound(root, rec, vf, sources, verdict) or reviewer_problem(root, sources, fp, name)
                or review_base_problem(root, rec, trunk, trunk_sha, primary)):
            return None
        counts, live = review_counts(root, vf, text)
        return {"call_id": ",".join(s["call-id"] for _, s in sources), "verdict": verdict, "file": rel(root, vf),
                "fingerprint": fp, "request_sha": ",".join(str(s.get("request-sha")) for _, s in sources),
                "findings": counts, "live_checks": live, "reused": {"lease": nn, "run_id": name}}
    return None


def ledger_live_checks(root: Path, nn: str) -> List[str]:
    """The window's open live checks — findings its branch reviews flagged live-only, kept in the findings ledger
    (core/review-lenses.py live) — as "<file>:<line> — <what>". Nothing readable is an empty list: the block then
    shows only the merged review's own."""
    code, out, _err = run(["python3", str(root / "core" / "review-lenses.py"), "live", str(root), nn, "lease/%s" % nn])
    try:
        rows = json.loads(out) if code == 0 else []
    except ValueError:
        return []
    return ["%s%s — %s" % (r.get("file"), ":%s" % r["line"] if r.get("line") else "", r.get("what") or "(see the review)")
            for r in rows if isinstance(r, dict)]


def ledger_unsettled(root: Path, nn: str) -> List[str]:
    """PROP-048 cause 5 (field report, v0.13.1): the window's findings no review settled — open when its work went to
    the staging branch (`left open`), or recorded with no text (`unchecked`) — kept in the findings ledger
    (core/review-lenses.py unsettled), as "<file>:<line> — <what> (<why>)". Restarting the ledger once the work is
    staged must not drop them silently, so the decision block names them. Nothing readable is an empty list."""
    code, out, _err = run(["python3", str(root / "core" / "review-lenses.py"), "unsettled", str(root), nn,
                           "lease/%s" % nn])
    try:
        rows = json.loads(out) if code == 0 else []
    except ValueError:
        return []
    return ["%s%s — %s (%s)" % (r.get("file"), ":%s" % r["line"] if r.get("line") else "",
                                r.get("what") or "(no description)", r.get("why") or "no review settled it")
            for r in rows if isinstance(r, dict)]


# --- the decision block (§7.1 step 10) --------------------------------------------------------------

def n_words(n: int, noun: str) -> str:
    return "no %ss" % noun if n == 0 else "one %s" % noun if n == 1 else "%d %ss" % (n, noun)


def reviewer_line(rv: Optional[dict], skipped: Optional[str], quick: Optional[dict] = None) -> str:
    if rv is None and quick is not None:
        return "Reviewer: none — quick promote at the operator's word: %s" % skipped
    if rv is None:
        return "Reviewer: skipped by the operator because: %s" % skipped
    counted = findings_words(rv)
    if rv.get("reused"):
        # v0.12.8 (spec 2026-10-21 B): the window's own review of this exact tree, not repeated. The run id goes in
        # the record paragraph, never here: the decision paragraph carries no id (the plain-language test).
        return "Review %s — window %s's review of this exact tree, not repeated; %s." % (
            rv["verdict"], rv["reused"]["lease"], counted)
    return "Reviewer on the merged change: %s — %s." % (rv["verdict"], counted)


def findings_words(rv: dict) -> str:
    f = rv.get("findings") or {}
    rest = [("one" if f.get(s) == 1 else str(f.get(s))) + " " + s for s in ("medium", "low") if f.get(s)]
    counted = n_words(f.get("high", 0), "high finding") + (", " + " and ".join(rest) if rest else "")
    if f.get("set_aside"):
        counted += "; %d set aside (hypothetical or out of scope)" % f["set_aside"]
    if f.get("backlog"):
        counted += "; %s (not counted: reach none, hypothetical, out of scope or LOW)" % (
            "one backlog candidate" if f["backlog"] == 1 else "%d backlog candidates" % f["backlog"])
    return counted


def live_line(p: dict) -> List[str]:
    """v0.12.4: the open live checks for the window — what review cannot settle — named, never a gate: the
    operator's yes covers them."""
    lc = p.get("live_checks") or []
    if not lc:
        return []
    return ["Live checks still open (only a live run can settle these; a yes covers them): %s."
            % "; ".join(c.rstrip(" .") for c in lc)]


def unsettled_lines(p: dict) -> List[str]:
    """PROP-048 cause 5: below the live checks, the findings no review settled, one line each; none prints nothing."""
    us = [str(u) for u in (p.get("unsettled") or []) if isinstance(u, str)]
    return ["Findings no review settled:"] + us if us else []


def release_words(root: Path) -> Optional[str]:
    """None unless config promote.release_note is true (a deployment where a
    promote is a release, spec §7.1 step 10); then the deployment's own update
    command in backticks (promote.update_command), or "" for the generic words.
    Core never names a product (Decision 1; the §8.4 generalization rule)."""
    if config(root, "promote.release_note") != "true":
        return None
    cmd = config(root, "promote.update_command")
    return "`%s`" % cmd if cmd else ""


def release_rules(root: Path) -> Dict[str, Tuple[str, str]]:
    """v0.13.0: config promote.tags (repo key = version file, comma separated) and promote.update_commands
    (repo key = the words its users type to receive a release): repo key -> (version file, update command or "").
    A promote of a repo named here is a release — it pushes an annotated v<version> tag with the merge — whatever
    promote.release_note says (that key describes the untagged repos). Core names no product: the keys are the
    operator's."""
    out: Dict[str, Tuple[str, str]] = {}
    cmds: Dict[str, str] = {}
    for ln in v._lib(root, "cfg promote.update_commands >/dev/null 2>&1 && cfg_pairs promote.update_commands").splitlines():
        if "\t" in ln:
            k, c = ln.split("\t", 1)
            cmds[k.strip()] = c.strip()
    for ln in v._lib(root, "cfg promote.tags >/dev/null 2>&1 && cfg_pairs promote.tags").splitlines():
        if "\t" in ln:
            k, f = ln.split("\t", 1)
            out[k.strip()] = (f.strip(), cmds.get(k.strip(), ""))
    return out


def check_release_rules(root: Path) -> Dict[str, Tuple[str, str]]:
    """Every repo promote.tags names is one of this target's repos — refused at prepare, never at a push."""
    rules = release_rules(root)
    repos = ll.repos_of(root)
    for k in rules:
        if k not in repos:
            raise Stop("config promote.tags names %s, which is not one of this target's repos (%s)." % (k, ", ".join(repos)))
    return rules


VERSION_RE = re.compile(r"^[0-9]+(\.[0-9]+)+$")


def read_version(wt: Path, vfile: str, trunk_sha: str) -> str:
    """The version the merged tree carries in <vfile> (trimmed: a trailing newline, a carriage return, spaces),
    refused when missing or empty, not a dotted number (a leading v lands here, so a tag is never vv1.2.3), or
    equal to what the trunk already carries (a release must bump)."""
    f = wt / vfile
    raw = f.read_text(errors="replace") if f.is_file() else ""
    ver = raw.strip()
    if not ver:
        raise Stop("%s is missing or empty in the merged tree." % vfile)
    if not VERSION_RE.match(ver):
        raise Stop("%s holds \"%s\", not a dotted version." % (vfile, ver))
    code, on_trunk, _ = git(wt, "show", "%s:%s" % (trunk_sha, vfile))
    if code == 0 and on_trunk.strip() == ver:
        _c, name, _ = git(wt, "rev-parse", "--abbrev-ref", "HEAD^1")   # the trunk's name is the caller's; say the sha's branch plainly
        raise Stop("%s is still %s on %s; a release must bump it." % (vfile, ver, trunk_name_of(wt)))
    return ver


def trunk_name_of(wt: Path) -> str:
    """The trunk the scratch's merge is onto, from its own merge message ("into <trunk> (")."""
    _c, msg, _ = git(wt, "log", "-1", "--format=%s")
    m = re.search(r" into (\S+) \(", msg or "")
    return m.group(1) if m else "the trunk"


def tag_on_origin(wt: Path, tag: str) -> Optional[str]:
    """The commit origin's tag <tag> points at: "" when there is none, None when origin could not be asked (fail
    closed: a tag that cannot be checked is never "free"); the peeled line of ls-remote when the tag is annotated,
    the plain line otherwise."""
    code, out, _ = run(["git", "-C", str(wt), "ls-remote", "--tags", "origin", "refs/tags/%s" % tag,
                        "refs/tags/%s^{}" % tag], timeout=120)
    if code != 0:
        return None
    plain = peeled = ""
    for ln in out.splitlines():
        parts = ln.split()
        if len(parts) == 2 and parts[1] == "refs/tags/%s^{}" % tag:
            peeled = parts[0]
        elif len(parts) == 2 and parts[1] == "refs/tags/%s" % tag:
            plain = parts[0]
    return peeled or plain


def check_tag_free(root: Path, wt: Path, repo: str, tag: str, merge: str, vfile: str) -> List[str]:
    """At prepare: the tag must be nowhere yet — not on origin (at the merge: already released; elsewhere: taken),
    not local at another commit (made by hand); a local tag at the merge commit with none on origin is a leftover
    of an earlier attempt and is removed. Returns the notes for the decision block."""
    notes: List[str] = []
    on_origin = tag_on_origin(wt, tag)
    if on_origin is None:
        raise Stop("cannot read origin's tags for %s (git ls-remote failed), so %s cannot be shown to be free; "
                   "check the remote and run promote again." % (repo, tag))
    if on_origin == merge:
        raise Stop("already released as %s (origin's tag is at this merge commit)." % tag)
    if on_origin:
        raise Stop("tag %s is already on origin at %s; bump %s." % (tag, on_origin[:7], vfile))
    code, local, _ = git(wt, "rev-parse", "-q", "--verify", "refs/tags/%s^{commit}" % tag)
    local = local.strip() if code == 0 else ""
    if local and local != merge:
        raise Stop("a local tag %s in target/%s points at %s; delete it (git -C target/%s tag -d %s) or bump %s."
                   % (tag, repo, local[:7], repo, tag, vfile))
    if local:
        git(wt, "tag", "-d", tag)
        notes.append("A local tag %s at this merge commit, left by an earlier attempt, was removed." % tag)
    return notes


def first_line(p: dict, ready: bool, root: Path) -> str:
    alias = " (%s)" % p["alias"] if p.get("alias") else ""
    if not ready:
        return "Window %s's work%s is not ready to promote onto %s." % (p["lease"], alias, p["trunk"])
    line = "Ready to promote window %s's work%s onto %s" % (p["lease"], alias, p["trunk"])
    if p.get("tag"):                        # v0.13.0: a repo in promote.tags is a release by definition
        cmd = p.get("update_command") or ""
        return line + " — this is a release: it tags %s and the next %s ships it." % (p["tag"], ("`%s`" % cmd) if cmd else "update")
    rel_ = release_words(root)
    if rel_ is None:
        return line + "."
    return line + " — this is a release: the next %s ships it." % (rel_ or "update")


def block_opening(p: dict) -> str:
    """The block's ready first line without its ending, so the release clause (Task 8) may follow."""
    alias = " (%s)" % p["alias"] if p.get("alias") else ""
    return "Ready to promote window %s's work%s onto %s" % (p["lease"], alias, p["trunk"])


def invitation(p: dict) -> str:
    """The block's closing question, asked only when the result holds something the operator has not seen. v0.12.5:
    nothing checks its wording or the answer's; the tool checks only that the operator typed something since the
    window's last promote (transcribed_yes)."""
    return "Push window %s's work to %s?" % (p["lease"], p["trunk"])


def earlier_line(p: dict) -> List[str]:
    """Decision 39: a STANDS review of a change an earlier review REFUTED says so."""
    er, rv = p.get("earlier_refuted") or [], p.get("review")
    if not er or not rv or rv["verdict"] != "STANDS":
        return []
    if len(er) == 1:
        h = int(er[0].get("high") or 0)
        return ["An earlier review of this same change REFUTED it (%d high finding%s); this review STANDS."
                % (h, "" if h == 1 else "s")]
    return ["%d earlier reviews of this same change REFUTED it; this review STANDS." % len(er)]


def decision_block(root: Path, p: dict) -> Tuple[str, str]:
    rv = p.get("review")
    ready = (rv is None and bool(p.get("review_skipped_reason"))) or (rv is not None and rv["verdict"] == "STANDS")
    n = len(p["commits"])
    g = p["gates"]
    q = p.get("quick")
    if g.get("reused_from"):
        tests = ("Tests on the merged result: PASS (%s; this exact tree already passed them, nothing re-ran)."
                 % ("1 gate" if g["count"] == 1 else "%d gates" % g["count"]))
    elif q and q.get("command"):
        tests = ("Tests on the merged result: quick promote — the %s the window changed ran and passed (%s); the full "
                 "suite has not run on this commit yet." % (n_words(len(q.get("files") or []), "test file"), q["command"]))
    elif q:
        tests = ("Tests on the merged result: quick promote — nothing ran (%s); the full suite has not run on this "
                 "commit yet." % (q.get("why") or "no targeted command"))
    else:
        tests = "Tests on the merged result: PASS (%s, %s)." % (
            "1 gate" if g["count"] == 1 else "%d gates" % g["count"],
            "1 second" if g["seconds"] == 1 else "%d seconds" % g["seconds"])
    if ready and q and q.get("reused"):
        closing = "Nothing has been pushed yet; pushing now at the operator's word."
    elif ready and q:
        closing = "Nothing has been pushed yet; pushing now at the operator's word. The full suite runs in the background after the push."
    elif ready:
        closing = "Nothing has been pushed. %s" % invitation(p)
    else:
        closing = "Nothing has been pushed. Ask me to ask the reviewer why, or tell me to promote it without the review."
    decision = "\n".join([
        first_line(p, ready, root),
        "Window %s: %s — %s." % (p["lease"], "1 commit" if n == 1 else "%d commits" % n,
                                  ", ".join('"%s"' % s for s in p["commits"])),
        tests,
        reviewer_line(rv, p.get("review_skipped_reason"), q),
    ] + earlier_line(p) + live_line(p) + unsettled_lines(p) + list(p.get("tag_notes") or []) + [closing])
    if rv is not None and rv.get("reused"):
        review_part = "review %s (window %s's review of run %s, reused);" % (
            rv["file"], rv["reused"]["lease"], rv["reused"]["run_id"])
    elif rv is not None:
        review_part = "review %s;" % rv["file"]
    elif p.get("quick"):
        review_part = "review: none (quick promote);"
    else:
        o = p.get("overrode_review")
        review_part = "review skipped by the operator%s;" % (
            " (it sets aside review %s of run %s)" % (o["call_id"], o["run_id"]) if o else "")
    fp = p["fp_merged"]
    record = "\n".join([
        "For the record: merge commit %s onto trunk %s (origin/%s, fetched %s);"
        % (p["merge_sha"][:7], p["trunk_sha_at_prepare"][:7], p["trunk"], p["fetched_at"]),
        "evidence run %s%s; %s" % (p["run_id"], " (gates reused from run %s)" % g["reused_from"]
                                    if g.get("reused_from") else "", review_part),
        "fingerprint of what will be pushed %s…%s; promotion id %s." % (fp[:4], fp[-4:], p["promote_id"]),
    ] + ([p["context_line"]] if p.get("context_line") else []))     # rendered as stored, never recomputed (§9)
    return decision, record


def code_context(root: Path, p: dict, pdir: Path) -> Tuple[str, dict]:
    """Code-context design §9: the files the window changed and the tests that failed in its gate runs, set
    against what its queries named. core/context.py, imported by path like leaselib; never a Stop."""
    try:
        import context as cc
        return cc.misses(root, p, pdir)
    except Exception as e:
        return ("Code context: misses not computed (%s); promote is unaffected." % (one_line(e) or type(e).__name__),
                {"count": None, "kinds": {}})


def refuted_sentence(p: dict) -> str:
    rv = p["review"]
    f = rv.get("findings") or {}
    high = f.get("high", 0) + f.get("medium", 0)
    if rv.get("reused"):
        # v0.12.8 (spec 2026-10-21 B): no reviewer was launched; the window's own review stands as its verdict, and
        # "promote it anyway" is the same written-reason route, which with gate reuse re-runs nothing.
        return ("Window %s's own review of this exact tree REFUTED it (%d HIGH or MEDIUM finding%s; the review is at %s); "
                "promote asked no new reviewer. If the operator wants to ask the reviewer about a finding, run "
                "`core/call-agent.sh --resume-review %s \"<the operator's question>\"` and repeat the answer. To promote "
                "anyway, show the operator the findings once; when they say to go ahead, in any words: `promote %s "
                "--skip-review --reason \"<their words>\"` — the gates that passed on this tree are not run again."
                % (rv["reused"]["lease"], high, "" if high == 1 else "s", rv["file"], p["lease"], p["lease"]))
    return ("The reviewer REFUTED the merged change (%d HIGH or MEDIUM finding%s; the review is at %s). If the operator wants to "
            "ask the reviewer about a finding, run `core/call-agent.sh --resume-review %s \"<the operator's question>\"` "
            "and repeat the answer. To promote anyway, show the operator the findings once; when they say to go ahead, "
            "in any words: `promote %s --skip-review --reason \"<their words>\"`." % (high, "" if high == 1 else "s", rv["file"], p["lease"], p["lease"]))


# --- prepare (§7.1) ---------------------------------------------------------------------------------

def scratch_heads(tr: Dict[str, str], repo: str, merge: str, shas: Dict[str, str]) -> Dict[str, str]:
    """What each scratch repo's HEAD must be: the merge in the pushed repo, its trunk in the others."""
    return {r: (merge if r == repo else shas[r]) for r in tr}


def scratch_is(pdir: Path, heads: Dict[str, str]) -> bool:
    """Decision 37: every scratch repo's HEAD is its recorded commit and nothing in
    it differs from that commit — so the working tree fingerprint.sh describes is
    the tree of the commit that is pushed."""
    for r, sha in heads.items():
        if not sha or rev(pdir / r, "HEAD") != sha:
            return False
        try:
            if ll.dirty_files(pdir / r):
                return False
        except ll.Refused:
            return False
    return True


def earlier_refuted(root: Path, nn: str, pid: str, fp: str, tip: str, trunk_sha: str) -> List[dict]:
    """Decision 39: earlier prepares of this same change (same fp_merged, or same
    lease tip on the same trunk) whose review REFUTED it."""
    out = []
    base = root / "state" / "promote"
    for f in sorted(base.glob("%s-*/prepared.json" % nn)) if base.is_dir() else []:
        q = read_json(f) or {}
        rv = q.get("review") or {}
        if q.get("promote_id") == pid or q.get("lease") != nn or rv.get("verdict") != "REFUTED":
            continue
        if q.get("fp_merged") == fp or (q.get("lease_tip") == tip and q.get("trunk_sha_at_prepare") == trunk_sha):
            out.append({"call_id": rv.get("call_id"), "run_id": q.get("run_id"),
                        "high": int((rv.get("findings") or {}).get("high", 0))})
    return out


def occupant_prepares(root: Path, nn: str, lease: dict) -> List[dict]:
    """Decision 51: the prepared.json files of window NN's current occupant, oldest
    first — those carrying the lease file's own `created` stamp (compared as a
    string, never parsed), after the newest one a confirm pushed (its `pushed` or
    `announced` stamp): a promotion settles every review before it."""
    base = root / "state" / "promote"
    found = []
    for f in (base.glob("%s-*/prepared.json" % nn) if base.is_dir() else []):
        p = read_json(f)
        if p and p.get("lease") == nn and p.get("lease_created") == lease.get("created"):
            found.append((float(p.get("prepared_ts") or 0), f.parent, p))
    found.sort(key=lambda x: x[0])
    done = [i for i, (_, d, _) in enumerate(found) if (d / "pushed").exists() or (d / "announced").exists()]
    return [p for _, _, p in found[(done[-1] + 1 if done else 0):]]


SKIP_QUESTION = "Promote window %s's work without the review?"


def marker_started(root: Path, sid: Optional[str], nn: str) -> float:
    """When this session started, as an absolute instant (Decisions 45, 51): the
    SessionStart marker's `started_epoch`; for a marker from an older build
    without it, the marker file's modification time (the marker is written once
    per session, so a later write only moves the cut-off later). No readable
    marker is a refusal, never a cut-off of 0 — the prime always has one."""
    m = v.read_marker(root, sid) if sid else None
    if m is not None:
        try:
            return float(m["started_epoch"])
        except (KeyError, TypeError, ValueError):
            try:
                return v.marker_path(root, sid).stat().st_mtime
            except OSError:
                pass
    raise Stop("This session has no start record (state/session-%s.json), so I cannot tell which of the operator's "
               "words came after it started. Restart the prime window, or set `promote.confirm: tty` and run "
               "`core/promote.sh %s --skip-review` in your own shell." % (sid, nn))


def skip_reason(root: Path, me: dict, nn: str, lease: dict, reason: Optional[str], mode: str,
                kind: str = "skip") -> dict:
    """§7.1 step 8, before any git work: the operator's words for skipping the review — in transcribed mode a turn
    they typed since the window's last promote, in any words and any length (v0.12.5), recorded as they typed it
    (transcribed_yes; --reason is the agent's citation, and optional); in tty mode typed at a terminal — and the
    REFUTED review it sets aside (Decision 31): the latest REFUTED review of this window's current occupant that no
    promotion has settled, however many prepares came after it (Decision 51)."""
    mine = occupant_prepares(root, nn, lease)
    refuted = next((q for q in reversed(mine) if (q.get("review") or {}).get("verdict") == "REFUTED"), None)
    # A reused review (v0.12.8) was the window's own run's: that run is the one whose review is set aside.
    overrode = ({"call_id": refuted["review"]["call_id"],
                 "run_id": (refuted["review"].get("reused") or {}).get("run_id") or refuted["run_id"]}
                if refuted else None)
    flag = "--quick" if kind == "quick" else "--skip-review"
    paste = "Paste this line in your own shell: `cd %s && core/promote.sh %s %s`" % (root, nn, flag)
    if mode == "tty":
        if reason is not None:
            raise Stop("In tty mode the reason for %s is typed in a terminal, not passed as --reason. %s"
                       % ("a quick promote" if kind == "quick" else "skipping the review", paste))
        question = ("Why push window %s's work without the full suite and the review? (the operator's words): " % nn
                    if kind == "quick" else
                    "Why promote window %s's work without the review? (the operator's words): " % nn)
        try:
            text, name = tl.tty_answer(question, root)
        except tl.NotAPerson as e:
            raise Stop("The reason to skip the review must be typed by a person in their own terminal: %s. %s"
                       % (e, paste))
        except tl.NoTerminal:
            raise Stop("The reason to skip the review must be typed by a person in a terminal. This session has none. "
                       + paste)
        if not text.strip():
            raise Stop("Nothing was typed; promote did nothing.")
        return {"reason": text.strip(), "transcript_ref": None, "session_id": None,
                "typed": {"text": text.strip(), "tty": name, "pid": os.getpid()}, "overrode": overrode}
    yes = transcribed_yes(root, me, reason or "", nn, lease)
    return {"reason": yes["text"].strip(), "transcript_ref": yes["transcript_ref"], "session_id": me["session_id"],
            "typed": None, "overrode": overrode}


def since_last_promote(root: Path, me: dict, nn: str, lease: dict) -> float:
    """v0.12.5, the one boundary the operator's words must come after: the later of this session's start
    (marker_started, an absolute instant — a lease stamp is local time, and a reader in another TZ would move it) and
    the time of window NN's last pushed promotion, whoever occupied it (a window re-created under the same number
    does not inherit the words before its predecessor's push). So "promote window 2" said before the prepare is the
    yes, and words from before the last push are not a yes for the next one."""
    t = marker_started(root, me.get("session_id"), nn)
    base = root / "state" / "promote"
    for f in (base.glob("%s-*/prepared.json" % nn) if base.is_dir() else []):
        q = read_json(f) or {}
        if q.get("lease") != nn:
            continue
        for name in ("pushed", "announced"):
            stamp = read_json(f.parent / name) or {}
            t = max(t, tl.parse_ts(stamp.get("at")) or 0.0)
    return t


def prepare(root: Path, a: dict) -> int:
    leases = read_leases(root)
    me = who(root, leases)
    nn, lease = window(leases, a["token"])
    quick = bool(a.get("quick"))
    if a.get("skip") and quick:
        raise Stop("--quick and --skip-review are two different promotes; give one.")
    if a.get("reason") is not None and not (a.get("skip") or quick):
        raise Stop("--reason goes with --skip-review or --quick.")
    skip = (skip_reason(root, me, nn, lease, a.get("reason"), confirm_mode(root), kind="quick" if quick else "skip")
            if (a.get("skip") or quick) else None)
    if quick and skip and skip.get("typed"):
        a["_typed"] = skip["typed"]            # tty mode: the words typed once are the yes as well
    rules = check_release_rules(root)      # v0.13.0: a key promote.tags names must be one of the repos, before any git work
    tr = trunks(root, nn, lease)
    dirty(root, nn, tr)
    shas = fetch_trunks(root, tr)
    fetched_at = time.strftime("%H:%M")
    by_repo = commits_by_repo(root, nn, tr, shas)
    outer = outer_of(tr)
    if not by_repo:
        raise Stop("Window %s has no commits that are not already on %s. Nothing to promote." % (nn, tr[outer]))
    if len(by_repo) > 1:
        names = sorted(by_repo, key=len)
        other = [r for r in names if r != outer]        # a nested repo or a sibling (v0.13.0): never the outer
        raise Stop("Window %s has commits in both %s. v1 promotes one repo per run. Tell window %s to split its work "
                   "so the %s commits get their own window (`core/lease.sh split %s --repo %s`), then promote them "
                   "one at a time." % (nn, " and ".join(names), nn, other[0], nn, repo_flag(other[0])))
    repo = next(iter(by_repo))
    trunk = tr[repo]
    must_be_on(root, nn, repo)                 # v0.12.9: optional, before any scratch is cut
    clean_window(root, nn, tr)                 # the prime: every earlier scratch of the window but one mid-confirm
    pid = "%s-%s-%s" % (nn, time.strftime("%Y%m%d-%H%M%S"), secrets.token_hex(2)[:3])
    pdir = promote_root(root) / pid
    pdir.mkdir(mode=0o700)
    cut_scratch(root, pdir, tr, shas)
    merge, trunk_sha, tip = trial_merge(root, nn, lease, pdir, repo, trunk, tr, pid)
    # Decision 40: the commits the block names are the merge's own, read from the merge commit.
    _, log, _ = git(pdir / repo, "log", "--reverse", "--format=%s", "HEAD^1..HEAD^2")
    commits = [s for s in log.splitlines() if s.strip()]
    # v0.13.0: a release — the version the merged tree carries, the tag it will push, and that the tag is free
    rule = rules.get(repo)
    version = tag = version_file = update_cmd = None
    tag_notes: List[str] = []
    if rule:
        version_file, update_cmd = rule
        version = read_version(pdir / repo, version_file, trunk_sha)
        tag = "v" + version
        tag_notes = check_tag_free(root, pdir / repo, repo, tag, merge, version_file)
    tree_repo = tree_repo_of(tr, repo)        # v0.13.0: a sibling is tested in its own scratch
    tree = pdir / tree_repo
    tree_key = tree_repo if tree_repo != outer else None
    fp, why = fingerprint(root, tree, tree_key)
    if fp == "null":
        raise Stop("Could not fingerprint the merged tree (%s); promote did nothing." % (why or "fingerprint.sh printed null"))
    if not scratch_is(pdir, scratch_heads(tr, repo, merge, shas)):
        raise Stop("The promote scratch is not the merge commit it was cut for (its HEAD moved or a file in it changed "
                   "right after the trial merge). Run promote again.")
    er = earlier_refuted(root, nn, pid, fp, tip, trunk_sha)
    nested = {}
    for r in tr:
        if r != outer and "/" in r:               # the repos inside the outer's tree; a sibling is not one
            m = merge if r == repo else shas[r]
            nested[r.split("/", 1)[1]] = {"trunk_sha_at_prepare": trunk_sha if r == repo else shas[r], "merge_sha": m}
    # trunk_sha_at_prepare / merge_sha name the TREE under test's commit (the outer's, or the sibling's own);
    # heads is every scratch's commit, what the confirm re-derives against (v0.13.0; before: rebuilt from nested)
    write_json(pdir / "context.json", {
        "promote_id": pid, "lease": nn, "repo": repo, "nested": nested, "tree_repo": tree_repo,
        "trunk_sha_at_prepare": trunk_sha if repo == tree_repo else shas[tree_repo],
        "merge_sha": merge if repo == tree_repo else shas[tree_repo],
        "heads": scratch_heads(tr, repo, merge, shas)})
    quick_rec = quick_plan(root, pdir / repo, trunk_sha, merge, tree_key) if quick else None
    run_rec = run_gates(root, pid, tree, trunk, quick=quick_rec, repo_key=tree_key)
    run_id = run_rec["run_id"]
    if quick_rec is not None and run_rec.get("reused_from"):
        quick_rec = dict(quick_rec, reused=True)       # a full PASS was on record: nothing quick about this promote
    elif quick_rec is not None:
        quick_rec = dict(quick_rec, reused=False)
    # v0.12.8 (spec 2026-10-21 B): the window's own review of exactly this tree is promote's review, STANDS or
    # REFUTED; only a tree no review of the window has judged gets a fresh reviewer (window_review says when).
    # PROP-048 C1: against the trunk of the tree under test (the outer's for a nested repo, as its review's base was).
    rv = ((window_review(root, nn, fp, tr[tree_repo], trunk_sha if repo == tree_repo else shas[tree_repo], repo == outer)
           or review(root, run_id, tree, tree_key)) if skip is None else None)
    fp_after, _ = fingerprint(root, tree, tree_key)
    seen = [fp, fp_after, run_rec.get("fingerprint")] + ([rv["fingerprint"]] if rv else [])
    if len(set(seen)) != 1:
        raise Stop("The tree changed while promote was running (fingerprint before %s, after %s). Run promote again."
                   % (fp[:12], (fp_after if fp_after != fp else next(s for s in seen if s != fp) or "null")[:12]))
    ctx_line, ctx_misses = code_context(root, {"promote_id": pid, "lease": nn, "lease_created": lease.get("created"),
                                               "repo": repo, "trunk_sha_at_prepare": trunk_sha, "merge_sha": merge},
                                        pdir)
    at, ts = tl.iso_utc(time.time()), time.time()
    dist = dc.committed_dist(root)
    secs = sum(int(g.get("duration_s") or 0) for g in run_rec.get("gates") or [])
    p = {"promote_id": pid, "lease": nn, "lease_created": lease.get("created"), "alias": lease.get("alias"),
         "repo": repo, "trunk": trunk,
         "tag": tag, "tag_sha": merge if tag else None, "version": version, "version_file": version_file,
         "update_command": update_cmd or None, "tag_notes": tag_notes,
         "merge_sha": merge, "trunk_sha_at_prepare": trunk_sha, "lease_tip": tip, "fp_merged": fp, "run_id": run_id,
         "review": ({k: rv[k] for k in ("call_id", "verdict", "file", "fingerprint", "request_sha", "findings", "reused")
                     if k in rv} if rv else None),
         "review_skipped_reason": skip["reason"] if skip else None,
         "skip_transcript_ref": skip["transcript_ref"] if skip else None,
         "skip_transcript_session_id": skip["session_id"] if skip else None,
         "skip_typed": skip["typed"] if skip else None,
         "overrode_review": skip["overrode"] if skip else None, "earlier_refuted": er,
         "live_checks": list(dict.fromkeys(ledger_live_checks(root, nn) + list((rv or {}).get("live_checks") or []))),
         "unsettled": ledger_unsettled(root, nn),
         "core_tree": dist.get("core_tree"), "charter_sha": dist.get("charter_sha"), "commits": commits,
         "quick": quick_rec,
         "gates": {"count": len(run_rec.get("gates") or []), "seconds": secs,
                   "reused_from": run_rec.get("reused_from")}, "fetched_at": fetched_at,
         "prepared_at": at, "prepared_ts": ts,
         "prepared_by": {"session_id": me["session_id"], "lease": me["lease"], "pid": me["pid"], "user": me["user"]},
         "context_line": ctx_line, "context_misses": ctx_misses}
    write_json(pdir / "prepared.json", p)

    def record(rec: dict) -> None:
        rec["invoked_by"] = {"kind": me["kind"], "session_id": me["session_id"], "pid": me["pid"], "lease": me["lease"]}
        rec["promotion"] = {"promote_id": pid, "prepared_at": at, "review_skipped_reason": p["review_skipped_reason"],
                            "skip_transcript_ref": p["skip_transcript_ref"],
                            "skip_transcript_session_id": p["skip_transcript_session_id"],
                            "overrode_review": p["overrode_review"]}
        if quick_rec is not None and not quick_rec.get("reused"):
            rec["promotion"]["quick"] = True
        if p["skip_typed"]:
            rec["promotion"]["skip_typed"] = p["skip_typed"]
    update_run(root, run_id, record)
    if skip:
        with open(str(root / "vault" / "evidence" / ("%s.md" % run_id)), "a") as fh:
            fh.write("\n%s: %s\n" % ("Quick promote at the operator's word" if quick else
                                      "Review skipped by the operator because", one_line(skip["reason"])))
    decision, rec_text = decision_block(root, p)
    print(decision + "\n\n" + rec_text)
    sys.stdout.flush()
    if rv and rv["verdict"] == "REFUTED":
        raise Stop(refuted_sentence(p), code=1)
    return 0


VISITOR_SENTENCE = ("This is a direct-call session (a visitor): it never runs promote, --clean included. The prime, "
                    "a session holding no window, or your own shell can.")


def who_may_clean(root: Path, leases: Dict[str, dict]) -> str:
    """Who may run --clean (update-command Decision 10b): 'prime', 'operator' (a
    shell, as who() decides it) or 'no-window' (a Claude Code session holding
    no lease and not the pen). A visitor, and a session holding a window that
    is not the prime, are refused. Removing pushed scratch moves nothing, so it
    needs no pen — and an upgrade stop, which leaves no window and no pen, can
    name it."""
    if os.environ.get("DIRECT_CALL_ID"):
        raise Stop(VISITOR_SENTENCE)
    sid = ll.session_id_from_env()
    claude = os.environ.get("CLAUDECODE") == "1" or bool(os.environ.get("CLAUDE_CODE_SESSION_ID"))
    if sid is None and not claude:
        return "operator"
    if sid is None:
        who(root, leases)                      # its refusal: a session whose id is not in the environment
    mine, mlease = ll.lease_of_session(leases, sid)
    if (leases.get("prime") or {}).get("session_id") == sid:
        # a pen with no window while the upgrade is pending removes only what a session holding no window may
        return "no-window" if mine is None and ll.pending_version(root) else "prime"
    if mine:
        raise Stop("Only the prime window runs promote. You are %s; ask the prime (marked prime on the board), or "
                   "take the pen first." % ll.window_label(mine, mlease))
    return "no-window"


def clean_target(root: Path, leases: Dict[str, dict], token: str) -> Tuple[str, Dict[str, str]]:
    """Window NN and its repos for --clean: the trunks its lease file recorded
    (else the current config's) — never a trunk check: removing scratch moves
    nothing. A number whose lease file is gone is accepted while
    state/promote/NN-* exists, with the current config's repos."""
    try:
        nn = ll.number_of(leases, token, "promote")
    except ll.Refused as e:
        raise Stop(str(e) + ".")
    lease = leases.get(nn)
    if nn != "prime" and lease is not None:
        return nn, lease.get("trunks") or current_trunks(root)
    base = root / "state" / "promote"
    if nn == "prime" or not (base.is_dir() and any(base.glob("%s-*" % nn))):
        raise Stop("No window %s. `core/lease.sh list` shows the live ones." % nn)
    return nn, current_trunks(root)


def clean(root: Path, a: dict) -> int:
    """`promote <NN> --clean` (§7.1 step 7): the scratch worktrees of window NN's
    promotions go; prepared.json, context.json and the stamps stay (Decision 22).
    The prime removes any promotion's; a session holding no window, or a shell,
    only a pushed promotion's (update-command Decision 10b); a promotion a
    confirm holds is kept, for every caller."""
    leases = read_leases(root)
    kind = who_may_clean(root, leases)
    nn, tr = clean_target(root, leases, a["token"])
    removed, kept = clean_window(root, nn, tr, pushed_only=kind != "prime")
    lines = (["Removed the promote scratch of window %s (%s); the promotion records are kept." % (nn, ", ".join(removed))]
             if removed else [] if kept else ["Window %s has no promote scratch to remove." % nn])
    print("\n".join(lines + kept))
    return 0


# --- confirm (§7.2) ---------------------------------------------------------------------------------

def latest_prepared(root: Path, nn: str, pid: Optional[str] = None) -> Tuple[Path, dict]:
    base = root / "state" / "promote"
    if pid:
        p = read_json(base / pid / "prepared.json") if re.fullmatch(r"[0-9A-Za-z-]+", pid) else None
        if p is None:
            raise Stop("No prepared promotion %s; run `promote %s` first." % (pid, nn))
        if p.get("lease") != nn:
            raise Stop("Promotion %s was prepared for window %s, not window %s." % (pid, p.get("lease"), nn))
        return base / pid, p
    found = []
    for f in (base.glob("%s-*/prepared.json" % nn) if base.is_dir() else []):
        p = read_json(f)
        if p and p.get("lease") == nn:
            found.append((float(p.get("prepared_ts") or 0), f.parent, p))
    if not found:
        raise Stop("No prepared promotion for window %s; run `promote %s` first." % (nn, nn))
    _, pdir, p = max(found, key=lambda x: x[0])
    return pdir, p


def confirm_mode(root: Path) -> str:
    try:
        return tl.confirm_mode(root)
    except ValueError as e:
        raise Stop(str(e) + ".")


def transcribed_yes(root: Path, me: dict, said: str, nn: str, lease: dict) -> dict:
    """The operator's words, found in the confirming session's own transcript (§7.2 step 2; v0.12.5): a turn they
    typed since since_last_promote, in any words and any length. Whether they consent is the agent's
    judgment; the tool checks only that they are the operator's (transcriptlib.find_consent). `said` is the agent's
    citation: the turn holding it is recorded, else the operator's latest. A turn the model wrote, or a line added to
    the file, never counts; an unreadable transcript, or one outside the denied directories (Decision 36), is never
    a pass (A12)."""
    if me["kind"] != "prime-session":
        raise Stop("In transcribed mode the prime window records the operator's yes; from a shell, set "
                   "`promote.confirm: tty` and run the confirm there.")
    after = since_last_promote(root, me, nn, lease)
    try:
        path = tl.transcript_for(root, me["session_id"])
        found = tl.find_consent(path, after, quote=said or None)
    except tl.Unprotected as e:
        raise Stop("This session's transcript (%s) is outside every directory nothing may write, so it is not evidence "
                   "of the operator's words. Set memory.transcript_dir in config.yaml, or set `promote.confirm: tty` "
                   "and paste the confirm line in your own shell." % e)
    except tl.Missing as e:
        raise Stop("I cannot find this session's transcript (%s), so the operator's words cannot be checked. If it "
                   "lives elsewhere, set memory.transcript_dir in config.yaml; or set `promote.confirm: tty` and paste "
                   "the confirm line in your own shell." % e)
    except tl.Unreadable as e:
        # critic finding 4 (A12): the doctor's sentence, so the refusal and the doctor line read alike
        d = tl.DRIFT[:1].upper() + tl.DRIFT[1:]
        cut = d.index(";")
        raise Stop("%s (%s)%s. Until then, set `promote.confirm: tty` and paste the confirm line in your own shell."
                   % (d[:cut], e, d[cut:]))
    except tl.NotSubmitted as e:
        raise Stop("Those words are in this session's transcript, but %s. Nothing was recorded; cite what the operator "
                   "typed." % str(e).replace("the words are", "they are", 1))
    except tl.NotWritten:
        raise Stop("Those words are in this session's transcript, but not as a turn Claude Code wrote there: nothing "
                   "in the conversation follows from them, so they were added to the file afterwards. Nothing was "
                   "recorded; cite what the operator typed.")
    except tl.NotCited:
        raise Stop("The words cited (\"%s\") are in nothing the operator typed since window %s's last promote. Cite a "
                   "few of their words exactly, or leave the citation out." % (" ".join(said.split()), nn))
    except tl.NotFound:
        raise Stop("The operator has typed nothing in this session since window %s's last promote (or since this "
                   "session started); ask them." % nn)
    return {"transcript_session_id": me["session_id"], "transcript_ref": found["transcript_ref"],
            "shown_ref": found["shown_ref"], "text": found["text"]}


def cutoff(root: Path, p: dict, pdir: Path) -> float:
    """Decision 35: the transcript cut-off is the latest of the promotion's
    primaries — prepared_ts, run.json's promotion.prepared_at, the merge commit's
    committer time, the end of the review's first attempt — never prepared.json's
    word alone; a prepared_ts earlier than the merge commit is a disagreement."""
    ts = float(p.get("prepared_ts") or 0)
    run_rec = read_json(root / "state" / "evidence" / str(p["run_id"]) / "run.json") or {}
    times = [ts, tl.parse_ts((run_rec.get("promotion") or {}).get("prepared_at")) or 0.0]
    code, ct, _ = git(pdir / p["repo"], "show", "-s", "--format=%ct", p["merge_sha"])
    if code == 0 and ct.strip().isdigit():
        if ts + 1 < float(ct.strip()):
            raise Stop("Evidence disagrees with the prepared promotion (the prepared time is earlier than the merge "
                       "commit).")
        times.append(float(ct.strip()))
    rv = p.get("review") or {}
    if rv.get("call_id"):
        launch = read_json(root / "state" / "direct-calls" / str(rv["call_id"]) / "launch.json") or {}
        first = (launch.get("attempts") or [{}])[0]
        try:
            started = calendar.timegm(time.strptime(str(first.get("started"))[:15], "%Y%m%dT%H%M%S"))
            times.append(started + float(first.get("duration_ms") or 0) / 1000.0)
        except ValueError:
            pass
    return max(times)


def tty_yes(root: Path, p: dict) -> dict:
    """§7.2 step 2, tty: the decision paragraph again, then one line read from
    /dev/tty that must be an acknowledgement (§7.4; is_assent) — from a process that descends from
    a terminal login and from no agent (Decision 32)."""
    decision, _ = decision_block(root, p)
    paste = "Paste this line in your own shell: `cd %s && core/promote.sh %s --confirm`" % (root, p["lease"])
    try:
        text, name = tl.tty_answer("%s\n\nPush window %s's work to %s? " % (decision, p["lease"], p["trunk"]),
                                   root)
    except tl.NotAPerson as e:
        raise Stop("The confirm must be typed by a person in their own terminal: %s. %s" % (e, paste))
    except tl.NoTerminal:
        raise Stop("The confirm must be typed by a person in a terminal. This session has none. " + paste)
    if not tl.is_assent(text):
        raise Stop("The operator's words are not an acknowledgement (typed: \"%s\")." % text.strip())
    return {"typed": {"text": text.strip(), "tty": name, "pid": os.getpid()}}


def pair_of(run_rec: dict, p: dict) -> Tuple[str, str]:
    """(trunk_sha_at_prepare, merge_sha) that run.json records for the pushed repo."""
    if "/" not in p["repo"]:
        return str(run_rec.get("trunk_sha_at_prepare") or ""), str(run_rec.get("merge_sha") or "")
    n = (run_rec.get("nested") or {}).get(p["repo"].split("/", 1)[1]) or {}
    return str(n.get("trunk_sha_at_prepare") or ""), str(n.get("merge_sha") or "")


def sha256_bytes(b: bytes) -> str:
    import hashlib
    return hashlib.sha256(b).hexdigest()


def check_review(root: Path, p: dict, run_rec: dict, tree: Path, repo_key: Optional[str] = None,
                 tree_trunk: Tuple[str, str] = ("", ""), primary: bool = False) -> str:
    """§7.2 step 3: the review, the receipt and the re-rendered prompt, each
    against the others; nothing taken from prepared.json that a primary can
    contradict. Returns the review's call id, read from its own frontmatter
    (Decision 48)."""
    if (p.get("review") or {}).get("reused") is not None:
        return check_reused_review(root, p, run_rec, tree_trunk, primary)
    vf = root / "vault" / "evidence" / ("%s-review.md" % p["run_id"])
    _, verdict, _ = run(["bash", str(root / "core" / "refute.sh"), "--verdict-of", str(vf)])
    if verdict.strip() != "STANDS" or (p.get("review") or {}).get("verdict") != "STANDS":
        raise Stop("Evidence disagrees with the prepared promotion (review verdict).")
    text = vf.read_text()
    fm = v.parse_frontmatter(text)
    if not fm.get("call-id") or fm.get("call-id") != (p.get("review") or {}).get("call_id"):
        raise Stop("Evidence disagrees with the prepared promotion (the review's call id).")
    if fm.get("fingerprint") != run_rec.get("fingerprint"):
        raise Stop("Evidence disagrees with the prepared promotion (the review's fingerprint and the gate run's).")
    env = dict(os.environ, DAEDALUS_TARGET_OVERRIDE=str(tree))
    r = subprocess.run(["bash", str(root / "core" / "refute.sh"), p["run_id"], "--mode", "promote", "--render-only"]
                       + (["--repo", repo_key] if repo_key else []), env=env, capture_output=True, timeout=600)
    launch = read_json(root / "state" / "direct-calls" / str(fm.get("call-id")) / "launch.json") or {}
    rendered = sha256_bytes(r.stdout) if r.returncode == 0 else None
    if not (rendered and fm.get("request-sha") == launch.get("request_sha256") == rendered):
        raise Stop("The review did not see the change that will be pushed.")
    head = dc.committed_dist(root)
    if fm.get("core-tree") != head.get("core_tree") or fm.get("charter-sha") != head.get("charter_sha"):
        raise Stop("Distribution code changed since the review.")
    first = (launch.get("attempts") or [{}])[0]
    body = text.split("---\n", 2)[2] if text.startswith("---\n") and text.count("---\n") >= 2 else ""
    try:
        answer = Path(first.get("answer") or "").read_bytes()
    except OSError:
        answer = b""
    if (first.get("exit_code") != 0 or first.get("advisory") or launch.get("core_tree") != fm.get("core-tree")
            or sha256_bytes(answer) != sha256_bytes(body.encode())):
        raise Stop("Evidence disagrees with the prepared promotion (the review's receipt and the review).")
    return str(fm["call-id"])


def reviewer_problem(root: Path, sources: List[Tuple[Path, dict]], fp: str, wrid: str) -> Optional[str]:
    """The confirm's sentence for the first reviewer file behind a reused review (review_sources) that its receipt
    does not vouch for, or None when every one holds: the gate run's fingerprint in its frontmatter and in its
    receipt (launch.json, which the launcher wrote before the call), its request-sha equal to the receipt's, the
    receipt naming the window's run, a clean first attempt, its answer the file's body byte for byte, and the
    distribution's current core/ and charter. prepare (window_review) asks the same question before it offers a review,
    so a review the confirm would refuse is never offered — a prepare that offered one would offer it again on every
    run, and the confirm would refuse every time."""
    head = dc.committed_dist(root)
    for path, sfm in sources:
        if sfm.get("fingerprint") != fp:
            return "Evidence disagrees with the prepared promotion (the review's fingerprint and the gate run's)."
        launch = read_json(root / "state" / "direct-calls" / str(sfm["call-id"]) / "launch.json") or {}
        if (launch.get("fingerprint") != fp or not sfm.get("request-sha")
                or sfm.get("request-sha") != launch.get("request_sha256")
                or str(launch.get("tag") or "") != sfm.get("run-id") or not str(sfm.get("run-id")).startswith(wrid)):
            return "The review did not see the change that will be pushed."
        if sfm.get("core-tree") != head.get("core_tree") or sfm.get("charter-sha") != head.get("charter_sha"):
            return "Distribution code changed since the review."
        text = path.read_text()
        first = (launch.get("attempts") or [{}])[0]
        body = text.split("---\n", 2)[2] if text.startswith("---\n") and text.count("---\n") >= 2 else ""
        try:
            answer = Path(first.get("answer") or "").read_bytes()
        except OSError:
            answer = b""
        if (first.get("exit_code") != 0 or first.get("advisory") or launch.get("core_tree") != sfm.get("core-tree")
                or sha256_bytes(answer) != sha256_bytes(body.encode())):
            return "Evidence disagrees with the prepared promotion (the review's receipt and the review)."
    return None


def check_reused_review(root: Path, p: dict, run_rec: dict, tree_trunk: Tuple[str, str], primary: bool) -> str:
    """§7.2 step 3 for a reused review (v0.12.8, spec 2026-10-21 B): the window's own branch review of exactly the
    tree that will be pushed, re-derived from its primaries as a fresh review is. A fresh review's prompt is
    re-rendered and its sha compared with the receipt's; a branch review's prompt cannot be rendered again — it was
    built from the window's worktree, its earlier findings and its lenses at that moment — so what stands in for it is
    what that comparison proves: that the reviewer saw this tree. Each reviewer's receipt (launch.json) recorded the
    fingerprint the launcher took of the tree under review before the call, and it must be the gate run's, which
    rederive then checks against the scratch itself. Everything else is checked as for a fresh review:
    - the review file is the window run's, manifested, branch mode, and refute.sh --verdict-of still reads STANDS;
    - the window's run.json is manifested, window NN's, not a promotion's, PASS, with the same fingerprint;
    - each reviewer file (review_sources) is manifested, carries the recorded call id (in order), the gate run's
      fingerprint, and a request-sha equal to its receipt's; its receipt names the same run, the same fingerprint,
      a clean first attempt and the same core tree, and its answer is the file's body byte for byte;
    - the distribution's core/ and charter are the ones every reviewer ran;
    - the review's diff is the one that will be pushed (review_base_problem, PROP-048 C1): the rule prepare applied,
      so a promotion prepared on a reused review cannot be confirmed on a record that fails it. <tree_trunk> is the
      trunk name and the trunk commit at prepare of the tree under test."""
    rv = p.get("review") or {}
    reused = rv.get("reused") or {}
    wrid = str(reused.get("run_id") or "")
    if not RUN_ID.fullmatch(wrid) or reused.get("lease") != p.get("lease"):
        raise Stop("Evidence disagrees with the prepared promotion (the reused review's run).")
    manifest = v.manifest_paths(root)
    vf = root / "vault" / "evidence" / ("%s-review.md" % wrid)
    if rv.get("file") != rel(root, vf) or not vf.is_file() or str(vf.resolve()) not in manifest:
        raise Stop("Evidence disagrees with the prepared promotion (the reused review's file).")
    _, verdict, _ = run(["bash", str(root / "core" / "refute.sh"), "--verdict-of", str(vf)])
    if verdict.strip() != "STANDS" or rv.get("verdict") != "STANDS":
        raise Stop("Evidence disagrees with the prepared promotion (review verdict).")
    fm = v.parse_frontmatter(vf.read_text(errors="replace"))
    if fm.get("mode") != "branch" or fm.get("run-id") != wrid:
        raise Stop("Evidence disagrees with the prepared promotion (the reused review's mode or run).")
    fp = run_rec.get("fingerprint")
    wj = root / "state" / "evidence" / wrid / "run.json"
    wrec = read_json(wj) or {}
    if (str(wj.resolve()) not in manifest or wrec.get("run_id") != wrid or wrec.get("lease") != p.get("lease")
            or wrec.get("promote_id") or wrec.get("result") != "PASS" or wrec.get("fingerprint") != fp):
        raise Stop("Evidence disagrees with the prepared promotion (the reused review's gate run).")
    sources = review_sources(root, vf, manifest)
    if not sources or ",".join(s["call-id"] for _, s in sources) != rv.get("call_id"):
        raise Stop("Evidence disagrees with the prepared promotion (the review's call id).")
    if review_unbound(root, wrec, vf, sources, "STANDS"):
        raise Stop("Evidence disagrees with the prepared promotion (the reused review is not its gate run's own).")
    if not tree_trunk[0] or review_base_problem(root, wrec, tree_trunk[0], tree_trunk[1], primary):
        raise Stop("Evidence disagrees with the prepared promotion (the reused review did not review the change that "
                   "will be pushed).")
    problem = reviewer_problem(root, sources, fp, wrid)
    if problem:
        raise Stop(problem)
    return str(rv["call_id"])


def check_skip(root: Path, p: dict, promo: dict) -> None:
    """Decision 31: a skipped review's reason, re-read from its primary — the
    terminal record in tty mode, else the transcript entry by uuid, which must be
    operator-typed with the recorded text — never trusted from a ref's presence."""
    reason = promo.get("review_skipped_reason")
    if not reason or reason != p.get("review_skipped_reason"):
        raise Stop("Evidence disagrees with the prepared promotion (the reason for skipping the review).")
    typed, ref, sid = promo.get("skip_typed"), promo.get("skip_transcript_ref") or {}, promo.get("skip_transcript_session_id")
    if typed and typed.get("text") == reason:
        return
    text = None
    if ref.get("uuid") and sid:
        try:
            text = tl.operator_entry(tl.transcript_for(root, sid), ref["uuid"])
        except (tl.Missing, tl.Unreadable, tl.Unprotected):
            text = None
    if text is None or tl.normalize(text) != tl.normalize(reason):
        raise Stop("Evidence disagrees with the prepared promotion (the reason for skipping the review).")


def rederive(root: Path, p: dict, pdir: Path, tr: Dict[str, str]) -> dict:
    """§7.2 step 3, in order. Returns what the ledger records, each from its
    primary (Decision 48): the review's call id from its frontmatter, the
    override from run.json, the earlier refutations recomputed as prepare
    computes them."""
    ctx = read_json(pdir / "context.json") or {}
    # Where the push goes: the repo and trunk the window's lease file recorded, and the repo prepare merged in.
    if (p.get("repo") not in tr or p.get("trunk") != tr[p["repo"]] or ctx.get("repo") != p["repo"]
            or ctx.get("promote_id") != p.get("promote_id") or ctx.get("lease") != p.get("lease")
            or p.get("promote_id") != pdir.name):
        raise Stop("Evidence disagrees with the prepared promotion (the repo or the trunk).")
    run_rec = read_json(root / "state" / "evidence" / str(p["run_id"]) / "run.json") or {}
    base, merge = pair_of(run_rec, p)
    if (run_rec.get("result") != "PASS" or run_rec.get("promote_id") != p["promote_id"] or merge != p["merge_sha"]
            or base != p["trunk_sha_at_prepare"] or run_rec.get("refuter") != "deferred-to-promote"
            or run_rec.get("fingerprint") in (None, "", "null")):
        raise Stop("Evidence disagrees with the prepared promotion (the gate run's record).")
    promo = run_rec.get("promotion") or {}
    if (promo.get("overrode_review") or None) != (p.get("overrode_review") or None):
        raise Stop("Evidence disagrees with the prepared promotion (the review it sets aside).")
    tree_repo = ctx.get("tree_repo") or outer_of(tr)
    tree = pdir / tree_repo
    tree_key = tree_repo if tree_repo != outer_of(tr) else None
    call_id = None
    if p.get("review") is None:
        check_skip(root, p, promo)
    else:
        call_id = check_review(root, p, run_rec, tree, tree_key,
                               (tr.get(tree_repo, ""), str(ctx.get("trunk_sha_at_prepare") or "")),
                               p["repo"] == outer_of(tr))
    state, detail = dc.distribution_state(root)
    if state != "clean":
        raise Stop(dc.refusal(state, detail, PUSHED))
    repo, trunk, nn = p["repo"], p["trunk"], p["lease"]
    src = root / "target" / repo
    code, _, err = git(src, "fetch", "--quiet", "origin")
    now_sha = rev(src, "origin/" + trunk) if code == 0 else ""
    if now_sha != p["trunk_sha_at_prepare"]:
        raise Stop("Trunk moved since the trial merge (was %s, now %s). The tested merge is stale. Run `promote %s` "
                   "again." % (p["trunk_sha_at_prepare"][:7], now_sha[:7] or last_line(err), nn))
    tip = rev(src, "lease/%s" % nn)
    if tip != p["lease_tip"]:
        _, log, _ = git(src, "log", "--reverse", "--format=%s", "%s..lease/%s" % (p["lease_tip"], nn))
        new = [s for s in log.splitlines() if s.strip()]
        raise Stop("Window %s's branch changed after the trial merge — %s: %s. Run `promote %s` again."
                   % (nn, "1 new commit" if len(new) == 1 else "%d new commits" % len(new),
                      ", ".join('"%s"' % s for s in new) or "its tip moved", nn))
    wt = pdir / repo
    if rev(wt, p["merge_sha"] + "^2") != p["lease_tip"] or rev(wt, p["merge_sha"] + "^1") != p["trunk_sha_at_prepare"]:
        raise Stop("Evidence disagrees with the prepared promotion (the merge commit's parents).")
    outer = outer_of(tr)
    heads = ctx.get("heads") if isinstance(ctx.get("heads"), dict) else None
    if not heads:        # a context written before v0.13.0: the outer's and each nested repo's commit
        heads = {outer: ctx.get("merge_sha")}
        heads.update({"%s/%s" % (outer, rel): (n or {}).get("merge_sha") for rel, n in (ctx.get("nested") or {}).items()})
    if heads.get(repo) != p["merge_sha"] or not scratch_is(pdir, heads):
        raise Stop("Evidence disagrees with the prepared promotion (the scratch is not the merge commit).")
    if p.get("tag"):
        # v0.13.0: the release is re-derived here, before the yes is recorded and before any push (spec §5.2):
        # the version the scratch carries is the prepared one, and the tag is still free — on origin and locally.
        vfile = p.get("version_file") or ""
        raw = (wt / vfile).read_text(errors="replace").strip() if vfile and (wt / vfile).is_file() else ""
        if not vfile or raw != p.get("version") or "v" + raw != p["tag"]:
            raise Stop("Evidence disagrees with the prepared promotion (the version file in the scratch holds \"%s\", "
                       "the prepared release is %s)." % (raw, p["tag"]))
        check_tag_free(root, wt, repo, p["tag"], p["merge_sha"], vfile)
    fp, _ = fingerprint(root, tree, tree_key)
    if not (fp == p["fp_merged"] == run_rec.get("fingerprint")
            and (p.get("review") is None or p["review"].get("fingerprint") == fp)):
        raise Stop("Evidence disagrees with the prepared promotion (the fingerprint of the scratch).")
    return {"call_id": call_id, "overrode": promo.get("overrode_review"),
            "earlier_refuted": earlier_refuted(root, p["lease"], p["promote_id"], fp, p["lease_tip"],
                                               p["trunk_sha_at_prepare"])}


def one_line(text: object) -> str:
    """A field of a one-line record (the ledger, the summary line): every run of
    whitespace — newlines and tabs included — one space (Decision 49)."""
    return " ".join(str(text).split())


def record_yes(root: Path, p: dict, pdir: Path, me: dict, mode: str, yes: dict, said: Optional[str],
               ev: dict) -> None:
    """§7.2 step 4, before the push. The quote is the operator's own words — the
    transcript entry's text, or what was typed at the terminal — never the
    agent's transcription of them (Decision 49); `ev` is what rederive verified."""
    at = tl.iso_utc(time.time())
    words = yes["text"] if mode == "transcribed" else yes["typed"]["text"]
    extra = {"confirmed_at": at, "confirm_mode": mode,
             "confirmed_by": {"session_id": me["session_id"], "lease": me["lease"], "pid": me["pid"], "user": me["user"]},
             "transcript_session_id": yes.get("transcript_session_id"), "transcript_ref": yes.get("transcript_ref"),
             "shown_ref": yes.get("shown_ref")}
    if mode == "transcribed":
        extra["operator_said"] = yes["text"]
        extra["operator_said_as_transcribed"] = said
    else:
        extra["typed"] = yes["typed"]
    update_run(root, p["run_id"], lambda rec: rec.setdefault("promotion", {}).update(extra))
    ev_dir = root / "vault" / "evidence"
    with open(str(ev_dir / ("%s.md" % p["run_id"])), "a") as fh:
        fh.write('\nPromoted to %s at %s after the operator said: "%s"\n'
                 % (p["trunk"], time.strftime("%H:%M"), one_line(words)))
    o = ev.get("overrode")
    fields = [at, "window %s" % p["lease"], "merge %s" % p["merge_sha"]] + (["tag %s" % p["tag"]] if p.get("tag") else []) + \
             ["run %s" % p["run_id"],
              ("STANDS (review %s)" % ev["call_id"]) if ev.get("call_id") else
              ("quick promote: %s" if p.get("quick") else "skipped: %s") % p.get("review_skipped_reason"),
              'operator: "%s"' % words, "confirm: %s" % mode] + \
             (["overrode: %s" % (o.get("call_id") if isinstance(o, dict) else o)] if o else []) + \
             (["earlier refuted: %s" % ",".join(str(e.get("call_id")) for e in ev["earlier_refuted"])]
              if ev.get("earlier_refuted") else []) + \
             (["full suite: pending (runs in the background after the push)"]
              if p.get("quick") and not p["quick"].get("reused") else [])
    ledger_append(root, fields)
    p["confirmed_at"] = at
    write_json(pdir / "prepared.json", p)


def ledger_append(root: Path, fields: List[object]) -> None:
    """One tab-separated line on vault/evidence/promotions.log (append-only; manifested when first created)."""
    log = root / "vault" / "evidence" / "promotions.log"
    new = not log.exists()
    with open(str(log), "a") as fh:
        fh.write("\t".join(one_line(f) for f in fields) + "\n")
    if new:
        run(["python3", str(root / "core" / "manifest-append.py"), str(log)])


def push(root: Path, p: dict, pdir: Path) -> None:
    """§7.2 step 5: the merge commit the evidence names, from the scratch, to
    <repo>'s origin — nothing else. DAEDALUS_PROMOTE_ID is what the pre-push
    hook checks against prepared.json's confirmed_at and merge_sha (§7.3)."""
    seam = os.environ.get("PROMOTE_TEST_BEFORE_PUSH")
    if seam:                                   # test seam: move trunk in the race the next sentence names
        subprocess.run(["bash", "-c", seam], capture_output=True)
    env = dict(os.environ, DAEDALUS_PROMOTE_ID=p["promote_id"])
    if p.get("tag"):
        # v0.13.0: the stamp goes down BEFORE the merge push, so a confirm cut off between the two pushes leaves
        # a resumable, doctor-visible record (review 2026-11-11, finding 2); push_tag removes it when the tag lands.
        write_json(pdir / "tag-unpushed", {"at": tl.iso_utc(time.time()), "tag": p["tag"], "tag_sha": p["merge_sha"],
                                           "pending": True})
    code, _, err = git(pdir / p["repo"], "push", "origin", "%s:refs/heads/%s" % (p["merge_sha"], p["trunk"]),
                       env=env, timeout=600, stop=False)
    if code != 0 and origin_trunk(pdir / p["repo"], p["trunk"]) == p["merge_sha"]:
        code = 0                               # git failed after origin took it (a local ref's lock): it is pushed
    if code != 0 and p.get("tag"):
        (pdir / "tag-unpushed").unlink()       # the merge never landed: nothing to resume, promote again
    if code != 0:
        # Decision 34: a promotion whose push failed is never pushable again — the hook refuses it.
        p["push_failed_at"] = tl.iso_utc(time.time())
        write_json(pdir / "prepared.json", p)
        # With the hook installed (Task 12) a push onto a trunk that moved is refused by the hook
        # (the remote is no longer at the tested base) before git reports "[rejected]" — measured
        # by the review — so the race is judged from origin itself, not from git's wording.
        moved = origin_trunk(pdir / p["repo"], p["trunk"]) not in ("", p["trunk_sha_at_prepare"])
        if moved or re.search(r"non-fast-forward|fetch first|\[rejected\]", err or ""):
            raise Stop("Push rejected: trunk moved during confirm. Run promote again.", suffix=ON_ORIGIN)
        raise Stop("The push to origin failed (%s). Run promote again." % last_line(err), suffix=ON_ORIGIN)
    if p.get("tag"):
        if os.environ.get("PROMOTE_TEST_DIE_BEFORE_TAG"):      # test seam: a confirm cut off between the two pushes
            os._exit(99)
        push_tag(root, p, pdir)


def push_tag(root: Path, p: dict, pdir: Path) -> str:
    """v0.13.0: the release tag, annotated ("<repo dir> v<version>", the scratch's own git identity — the merge's),
    made immediately before its push and deleted locally when the push fails, so no stray tag waits in
    target/<repo>'s common git dir. A tag origin already holds at the merge commit is the release, already there.
    Failure stamps tag-unpushed; `--confirm` again pushes only the tag. Returns what was done, for the closing line."""
    wt = pdir / p["repo"]
    tag, sha = p["tag"], p["merge_sha"]
    on_origin = tag_on_origin(wt, tag)
    if on_origin is None:
        _tag_failed(root, p, pdir, "origin's tags could not be read (git ls-remote failed)")
    if on_origin == sha:
        (pdir / "tag-unpushed").unlink(missing_ok=True)
        return "already"
    if on_origin:
        raise Stop("Tag %s is on origin at %s, not at merge %s; the release is not consistent. Bump %s in a new "
                   "window." % (tag, on_origin[:7], sha[:7], p.get("version_file") or "the version file"),
                   suffix=ELSE_ON_ORIGIN)
    code, local, _ = git(wt, "rev-parse", "-q", "--verify", "refs/tags/%s^{commit}" % tag)
    local = local.strip() if code == 0 else ""
    if local and local != sha:                 # made by hand since the confirm began: refused, never deleted
        _tag_failed(root, p, pdir, "a local tag %s in target/%s points at %s; delete it (git -C target/%s tag -d %s)"
                    % (tag, p["repo"], local[:7], p["repo"], tag))
    if local:
        git(wt, "tag", "-d", tag)              # this promotion's own earlier attempt, at this very commit
    code, _, err = git(wt, "tag", "-a", tag, "-m", "%s %s" % (p["repo"].split("/")[-1], tag), sha, stop=False)
    if code != 0:
        _tag_failed(root, p, pdir, "the tag could not be made: %s" % last_line(err))
    env = dict(os.environ, DAEDALUS_PROMOTE_ID=p["promote_id"])
    code, _, err = git(wt, "push", "origin", "refs/tags/%s" % tag, env=env, timeout=600, stop=False)
    if code != 0 and tag_on_origin(wt, tag) == sha:
        code = 0                                                         # git failed after origin took it
    if code != 0:
        git(wt, "tag", "-d", tag)
        _tag_failed(root, p, pdir, push_words(err))
    (pdir / "tag-unpushed").unlink(missing_ok=True)
    return "pushed"


def push_words(err: str) -> str:
    """Why a push failed, in the remote's own words when it gave any (a hook's "remote: …" line), else git's last line."""
    remote = [ln[len("remote:"):].strip() for ln in (err or "").splitlines() if ln.strip().startswith("remote:")]
    remote = [ln for ln in remote if ln and not ln.startswith("error:") and "hook declined" not in ln]
    return remote[-1] if remote else last_line(err)


def _tag_failed(root: Path, p: dict, pdir: Path, why: str) -> None:
    write_json(pdir / "tag-unpushed", {"at": tl.iso_utc(time.time()), "tag": p["tag"], "tag_sha": p["merge_sha"],
                                       "error": why})
    raise Stop("Merge %s is on %s. Tag %s was not pushed: %s. Run `core/promote.sh %s --confirm` again to push the "
               "tag." % (p["merge_sha"][:7], p["trunk"], p["tag"], why, p["lease"]), suffix=ELSE_ON_ORIGIN)


def guarded(root: Path, repo: str) -> None:
    """§14: promote refuses while git's own gate is gone from the window's repo. A deployment set up
    before the hook existed gets it now (§7.3); a foreign pre-push hook or a core.hooksPath (husky sets
    one when a target's gates run npm install) is named, never overwritten, and nothing is recorded."""
    try:
        import prepush
        s, sentence = prepush.install(root / "target" / repo)
    except (ImportError, OSError, ValueError) as e:
        s, sentence = "failed", "the pre-push hook could not be installed in target/%s (%s); run core/setup.sh" % (repo, e)
    if s not in ("installed", "unchanged"):
        raise Stop("The trunk is unguarded in git: %s. The yes was not recorded; run promote --confirm again "
                   "once the hook is in place." % sentence.rstrip("."))


def origin_trunk(repo: Path, trunk: str) -> str:
    """The sha origin's trunk has now, asked of origin itself ("" when it cannot be read)."""
    code, out, _ = run(["git", "-C", str(repo), "ls-remote", "origin", "refs/heads/" + trunk], timeout=120)
    return out.split()[0] if code == 0 and out.split() else ""


def reason(e: BaseException) -> str:
    """A refusal's sentence as a reason inside a note: no "Nothing was pushed." after a push."""
    text = str(e).strip()
    for suffix in (PUSHED, ON_ORIGIN):
        if text.endswith(suffix):
            text = text[:-len(suffix)].rstrip()
    return text.rstrip(".") or type(e).__name__


def bring_forward(root: Path, p: dict) -> List[str]:
    """§7.2 step 6 (a), by whichever process ran the confirm: fetch the trunk
    into target/<repo>; fast-forward the checkout only when it is on trunk and
    clean. Never raises; what it could not do is a note."""
    repo, trunk = p["repo"], p["trunk"]
    src = root / "target" / repo
    code, _, err = git(src, "fetch", "--quiet", "origin", trunk, stop=False)
    if code != 0:
        return ["target/%s could not fetch the new %s (%s); its checkout is untouched. `git -C target/%s fetch "
                "origin` brings the trunk ref up to date." % (repo, trunk, last_line(err), repo)]
    code, head, _ = run(["git", "-C", str(src), "symbolic-ref", "--short", "-q", "HEAD"])
    branch = head.strip() if code == 0 and head.strip() else "a detached HEAD"
    if branch != trunk:
        return ["target/%s is on %s; the trunk ref is updated, the checkout is untouched." % (repo, branch)]
    try:
        clean_tree = not ll.dirty_files(src)
    except ll.Refused:
        clean_tree = False
    if not clean_tree:
        return ["target/%s has uncommitted changes; the trunk ref is updated, the checkout is untouched." % repo]
    code, _, err = git(src, "merge", "--ff-only", "--quiet", "origin/" + trunk, stop=False)
    if code != 0:
        return ["target/%s could not be fast-forwarded (%s); the trunk ref is updated, the checkout is untouched."
                % (repo, last_line(err))]
    return []


def tell_marker(root: Path, p: dict, tr: Dict[str, str]) -> List[str]:
    """§7.2 step 6 (b): the prime session's marker told (target_base, promotions) — once per promotion.
    What it could not tell is a note (the announcement repeats it, never "brought forward")."""
    repo = p["repo"]
    sid = (p.get("prepared_by") or {}).get("session_id") or (read_leases(root).get("prime") or {}).get("session_id")
    if not sid:
        return ["No prime session is known, so no session's marker records the promotion."]
    mp = v.marker_path(root, sid)
    m = read_json(mp)
    if m is None:
        return ["The prime session's marker was not found, so it does not record the promotion; its next Stop may "
                "report the trunk as moved."]
    if any(x.get("id") == p["promote_id"] for x in m.get("promotions") or [] if isinstance(x, dict)):
        return []
    if repo == outer_of(tr):
        m["target_base"] = p["merge_sha"]
    m["promotions"] = (m.get("promotions") or []) + [{"id": p["promote_id"], "sha": p["merge_sha"],
                                                      "at": tl.iso_utc(time.time()), "repo": repo}]
    write_json(mp, m)
    return []


def after_push(root: Path, p: dict, pdir: Path, tr: Dict[str, str], mode: str, yes: dict,
               keep_scratch: bool = False) -> List[str]:
    """Everything after a push that landed (Decision 47): the pushed stamp and the
    lease's promoted entry first — they are what a second confirm and the board
    read — then the checkout and the marker. Each step is best-effort: a failure
    is a note that says what was not done, never a refusal saying nothing was
    pushed."""
    nn = p["lease"]
    notes: List[str] = []

    def step(fn: Callable[[], object], note: str) -> object:
        try:
            return fn()
        except Exception as e:                 # noqa: BLE001 — the push landed; say what did not follow it
            notes.append(note % reason(e))
            return None

    stamp = {"at": tl.iso_utc(time.time()), "hhmm": time.strftime("%H:%M"), "lease": nn, "merge_sha": p["merge_sha"],
             "confirm_mode": mode, "tty": (yes.get("typed") or {}).get("tty"), "tag": p.get("tag")}
    stamped = step(lambda: write_json(pdir / "pushed", stamp) or True,
                   "The pushed stamp could not be written (%s); a second confirm of this promotion is still refused, "
                   "because the yes is recorded.")
    step(lambda: ll.record_promotion(root, nn, p["promote_id"]),
         "Window " + nn + "'s lease file could not record the promotion (%s).")
    notes.extend(step(lambda: bring_forward(root, p),
                      "target/" + p["repo"] + " could not be brought forward (%s); the checkout is untouched.") or [])
    notes.extend(step(lambda: tell_marker(root, p, tr),
                      "The prime session's marker could not record the promotion (%s); its next Stop may report the "
                      "trunk as moved.") or [])
    # Decision 7 (update-command design): the scratch is detached at the merge commit just pushed, so it holds
    # nothing trunk lacks; left behind, it is copied into every later safety copy. This confirm holds the
    # promotion's .confirm.lock, so no clean is removing it too. The records stay: a second confirm is refused.
    if not keep_scratch:               # v0.12.9: a quick promote's scratch stays for the background full run
        step(lambda: remove_scratch(root, pdir, tr, strict=True) or True,
             "The promote scratch of promotion " + p["promote_id"] + " could not be removed (%s); `core/promote.sh "
             + nn + " --clean` removes it.")
    if stamped:
        # The stamp is rewritten with how the follow-ups went: the prime's announcement (§4.3) waits for
        # finished_at and repeats these notes, so it never says "brought forward" before or instead of it.
        step(lambda: write_json(pdir / "pushed", dict(stamp, followups=list(notes),
                                                      finished_at=tl.iso_utc(time.time()))),
             "The pushed stamp could not record how the confirm finished (%s); the prime is not told of this push.")
    return notes


@contextlib.contextmanager
def confirm_lock(pdir: Path, nn: str):
    """One confirm of a promotion at a time (Decision 47): an exclusive lock on
    state/promote/<id>/.confirm.lock, held from reading prepared.json to the
    pushed stamp; a second confirm is refused, never queued behind the first."""
    fh = open(str(pdir / ".confirm.lock"), "a")
    try:
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            raise Stop("Promotion %s of window %s is being confirmed by another process." % (pdir.name, nn))
        yield
    finally:
        fh.close()


def confirm(root: Path, a: dict) -> int:
    leases = read_leases(root)
    me = who(root, leases)
    nn, lease = window(leases, a["token"])
    mode = confirm_mode(root)
    pdir, _ = latest_prepared(root, nn, a.get("id"))
    with confirm_lock(pdir, nn):
        p = read_json(pdir / "prepared.json") or {}   # re-read under the lock
        quick = bool(p.get("quick")) and not (p.get("quick") or {}).get("reused")   # a quick prepare gets its background full run; one that reused a full PASS needs none
        if (pdir / "tag-unpushed").exists() and not was_pushed(pdir):
            return resume_tag(root, p, pdir, nn, lease, mode, quick)
        if (pdir / "pushed").exists() or (pdir / "announced").exists():
            raise Stop("Promotion %s of window %s was already pushed. Run `promote %s` for anything newer."
                       % (pdir.name, nn, nn))
        if p.get("push_failed_at"):
            raise Stop("Promotion %s of window %s already failed to push (%s). Run `promote %s` again."
                       % (pdir.name, nn, p["push_failed_at"], nn))
        if p.get("confirmed_at"):
            raise Stop("Promotion %s of window %s was already confirmed (%s) by a confirm that did not finish. Run "
                       "`promote %s` again." % (pdir.name, nn, p["confirmed_at"], nn))
        tr = trunks(root, nn, lease)
        if p.get("repo") in tr:                # before the yes: no confirmed_at for a push that will not happen
            guarded(root, p["repo"])           # (a repo the window does not have is refused by rederive)
        if mode == "transcribed":
            cutoff(root, p, pdir)              # Decision 35's evidence check; the words' boundary is the last promote
            yes = transcribed_yes(root, me, a.get("said") or "", nn, lease)
        else:
            if a.get("said") is not None:
                raise Stop("In tty mode the operator types the yes in a terminal; --operator-said is not accepted. "
                           "Paste this line in your own shell: `cd %s && core/promote.sh %s --confirm`" % (root, nn))
            yes = {"typed": a["_typed"]} if quick and a.get("_typed") else tty_yes(root, p)
        ev = rederive(root, p, pdir, tr)
        record_yes(root, p, pdir, me, mode, yes, a.get("said"), ev)
        push(root, p, pdir)
        notes = after_push(root, p, pdir, tr, mode, yes, keep_scratch=quick)
        if p.get("quick") and not quick:
            notes.append("This exact tree had already passed the full suite; nothing runs in the background.")
        if quick:
            try:
                spawn_background(root, p, pdir)
                notes.append("The full suite is now running in the background on merge commit %s (promotion %s); "
                             "core/doctor.sh says PASS or FAIL when it finishes." % (p["merge_sha"][:7], p["promote_id"]))
            except Exception as e:             # noqa: BLE001 — the push landed; say what did not follow it
                notes.append("The background full run could not be started (%s); run `core/gates.sh` on the trunk "
                             "yourself." % reason(e))
    alias = " (%s)" % p["alias"] if p.get("alias") else ""
    lines = ([("Pushed merge %s to %s and tag %s." % (p["merge_sha"][:7], p["trunk"], p["tag"]))] if p.get("tag") else []) + \
        notes + ["Promoted window %s's work%s to %s (merge commit %s; evidence %s). The window's worktree is still "
                 "there; say \"release window %d\" when you are done with it, or keep working — the next promote "
                 "takes only what is new." % (nn, alias, p["trunk"], p["merge_sha"][:7], p["run_id"], int(nn))]
    lines += release_line(root, p)
    print("\n".join(lines))
    return 0


def release_line(root: Path, p: dict) -> List[str]:
    """The closing sentence of a release: a tagged repo's own update command (v0.13.0), else promote.release_note."""
    if p.get("tag"):
        cmd = p.get("update_command") or ""
        return ["This is a release: run %s to receive it." % (("`%s`" % cmd) if cmd else "the update")]
    try:
        rel_ = release_words(root)
    except Exception:                          # noqa: BLE001 — the push landed; the release sentence is a courtesy
        rel_ = None
    return ["This is a release: run %s to receive it." % (rel_ or "the update")] if rel_ is not None else []


def resume_tag(root: Path, p: dict, pdir: Path, nn: str, lease: dict, mode: str, quick: bool) -> int:
    """v0.13.0: `--confirm` of a promotion whose merge pushed and whose tag did not (stamped tag-unpushed): the
    operator's yes is already recorded, so this pushes only the tag, then finishes the record as any confirm does
    (the pushed stamp, the lease, the checkout, the marker, the ledger line, the scratch). The merge must still be
    where the push left it."""
    tr = trunks(root, nn, lease)
    wt = pdir / p["repo"]
    if not (pdir / p["repo"]).is_dir():
        raise Stop("Promotion %s's scratch is gone, so its tag %s cannot be made; tag merge %s by hand in a clone "
                   "(git tag -a %s -m \"%s %s\" %s && git push origin refs/tags/%s)."
                   % (pdir.name, p["tag"], p["merge_sha"][:7], p["tag"], p["repo"].split("/")[-1], p["tag"],
                      p["merge_sha"][:7], p["tag"]), suffix=ELSE_ON_ORIGIN)
    code, _, _ = git(wt, "fetch", "--quiet", "origin")
    if origin_trunk(wt, p["trunk"]) != p["merge_sha"]:
        now = origin_trunk(wt, p["trunk"])
        code, ok, _ = git(wt, "merge-base", "--is-ancestor", p["merge_sha"], now) if now else (1, "", "")
        if code != 0:
            # the merge never landed (a confirm cut off before its push): nothing to resume — promote again
            (pdir / "tag-unpushed").unlink(missing_ok=True)
            raise Stop("Merge %s is not on origin's %s (it is at %s), so there is no release to finish. Run "
                       "`promote %s` again." % (p["merge_sha"][:7], p["trunk"], now[:7] or "nothing", nn))
    done = push_tag(root, p, pdir)
    (pdir / "tag-unpushed").unlink(missing_ok=True)
    ledger_append(root, [tl.iso_utc(time.time()), "window %s" % nn, "merge %s" % p["merge_sha"], "tag %s" % p["tag"],
                         "run %s" % p["run_id"], "tag pushed after a failed tag push", "confirm: %s" % mode])
    notes = after_push(root, p, pdir, tr, mode, {}, keep_scratch=quick)
    first = ("Tag %s was already on origin at merge %s." if done == "already" else
             "Pushed tag %s at merge %s (the merge was already on %s).")
    lines = [first % ((p["tag"], p["merge_sha"][:7]) if done == "already" else (p["tag"], p["merge_sha"][:7], p["trunk"]))]
    lines += notes + release_line(root, p)
    print("\n".join(lines))
    return 0

# --- quick promote and its background full run (v0.12.9, spec 2026-10-21 §E) -------------------------

def quick(root: Path, a: dict) -> int:
    """`promote <NN> --quick [--reason "…"]`: prepare without the gates and the reviewer (the targeted command, or
    nothing), then confirm and push at the operator's word — the same words, read the way --skip-review reads
    them — and start the full suite in the background on what was pushed. One command for one tiny change."""
    a = dict(a, quick=True)
    code = prepare(root, a)
    if code != 0:
        return code
    return confirm(root, dict(a, confirm=True, said=a.get("reason")))


def spawn_background(root: Path, p: dict, pdir: Path) -> int:
    """Start the background full run of a pushed quick promotion, detached from this process and its session.
    background.json says running until the run writes its result."""
    started = tl.iso_utc(time.time())
    write_json(pdir / "background.json", {"state": "running", "pid": None, "started": started, "run_id": None})
    env = dict(os.environ)
    for k in ("DIRECT_CALL_ID", "GATES_QUICK", "GATES_QUICK_COMMAND", "GATES_QUICK_WHY"):
        env.pop(k, None)
    with open(str(pdir / "background.log"), "ab") as log:
        child = subprocess.Popen(["bash", str(root / "core" / "promote.sh"), p["lease"], "--background-run", "--id",
                                  p["promote_id"]], cwd=str(root), stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                 start_new_session=True, env=env)
    # the pid with its start time (PROP-041 fix round): the boundary hook excuses this run's files only while the
    # pid is still this process, never a later one that reused it
    write_json(pdir / "background.json", {"state": "running", "pid": child.pid, "proc_started": ll.proc_started_of(child.pid),
                                          "started": started, "run_id": None})
    return child.pid


def background_run(root: Path, a: dict) -> int:
    """`promote <NN> --background-run --id <promotion>`, started by spawn_background: the promotion's ordinary gate
    run (gates.sh --no-refute --promote, in the scratch that was pushed; a full PASS of the tree on record is reused),
    its result in background.json and on the ledger, then the scratch goes. Not a promote: nothing is pushed."""
    pid = a.get("id") or ""
    if not re.fullmatch(r"[0-9A-Za-z-]+", pid):
        raise Stop("--background-run needs --id <promotion id>.")
    pdir = promote_root(root) / pid
    p = read_json(pdir / "prepared.json") or {}
    if not p or p.get("promote_id") != pid:
        raise Stop("No promotion %s." % pid)
    if not was_pushed(pdir):
        raise Stop("Promotion %s was not pushed; the background full run follows a push." % pid)
    bg = read_json(pdir / "background.json") or {}
    if bg.get("state") not in (None, "running"):
        raise Stop("Promotion %s's background full run already finished (%s)." % (pid, bg.get("state")))
    ctx = read_json(pdir / "context.json") or {}
    try:
        outer = ll.target_name(root)           # the primary by name — a sibling's bare key has no "/" to split on
    except ll.Refused:
        outer = p["repo"].split("/", 1)[0]
    tree_repo = ctx.get("tree_repo") or outer
    tree = pdir / tree_repo
    tree_key = tree_repo if tree_repo != outer else None
    started = bg.get("started") or tl.iso_utc(time.time())
    if not tree.is_dir():
        write_json(pdir / "background.json", {"state": "INVALID", "pid": os.getpid(), "started": started,
                                              "finished": tl.iso_utc(time.time()), "run_id": None,
                                              "detail": "the promote scratch was gone before the full run started"})
        raise Stop("Promotion %s's scratch is gone; the full suite did not run." % pid)
    write_json(pdir / "background.json", {"state": "running", "pid": os.getpid(),
                                          "proc_started": ll.proc_started_of(os.getpid()), "started": started,
                                          "run_id": None})
    env = dict(os.environ, DAEDALUS_TARGET_OVERRIDE=str(tree))
    for k in ("GATES_QUICK", "GATES_QUICK_COMMAND", "GATES_QUICK_WHY"):
        env.pop(k, None)
    _code, out, err = run(["bash", str(root / "core" / "gates.sh")] + (["--repo", tree_key] if tree_key else [])
                          + ["--no-refute", "--promote", pid], env=env, timeout=None)
    ev = root / "state" / "evidence"
    runs = [(f.stat().st_mtime, read_json(f) or {}) for f in (ev.glob("*/run.json") if ev.is_dir() else [])]
    runs = [r for _, r in sorted(runs, key=lambda x: x[0]) if r.get("promote_id") == pid and not r.get("quick")
            and r.get("run_id") != p.get("run_id")]
    rec = runs[-1] if runs else {}
    result = rec.get("result") or "INVALID"
    detail = None if result == "PASS" else (rec.get("invalid_reason") or last_line(err or out) or None)
    write_json(pdir / "background.json", {"state": result, "pid": os.getpid(), "started": started,
                                          "finished": tl.iso_utc(time.time()), "run_id": rec.get("run_id"),
                                          "reused_from": rec.get("reused_from"), "detail": detail})
    ledger_append(root, [tl.iso_utc(time.time()), "window %s" % p["lease"], "merge %s" % p["merge_sha"],
                         "run %s" % (rec.get("run_id") or "none"), "background full run: %s%s" % (
                             result, " (reused from run %s)" % rec["reused_from"] if rec.get("reused_from") else "")]
                 + (["detail: %s" % detail] if detail else []))
    lease = read_leases(root).get(p["lease"]) or {}
    tr = lease.get("trunks") or current_trunks(root)
    remove_scratch(root, pdir, tr)
    print("background full run of promotion %s: %s%s" % (pid, result, " (run %s)" % rec["run_id"] if rec.get("run_id") else ""))
    return 0 if result == "PASS" else 1


def background_alive(pdir: Path) -> bool:
    """A background full run that is still running: background.json says so and its pid answers."""
    bg = read_json(pdir / "background.json") or {}
    if bg.get("state") != "running":
        return False
    pid = bg.get("pid")
    if not isinstance(pid, int) or pid <= 0:
        return True                            # spawned, pid not yet written: treat as alive
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def background_lines(root: Path) -> List[str]:
    """Doctor: each window's newest pushed quick promotion and how its background full run went."""
    base = root / "state" / "promote"
    newest: Dict[str, Tuple[float, Path, dict]] = {}
    for f in (base.glob("*/prepared.json") if base.is_dir() else []):
        pdir = f.parent
        p = read_json(f) or {}
        if not p.get("lease") or not was_pushed(pdir):
            continue
        ts = float(p.get("prepared_ts") or 0)
        if p["lease"] not in newest or ts > newest[p["lease"]][0]:
            newest[p["lease"]] = (ts, pdir, p)
    out = []
    for nn, (_, pdir, p) in sorted(newest.items()):
        bg = read_json(pdir / "background.json")       # an ordinary promote after a quick one settles the window
        if not bg:
            continue
        state, rid = bg.get("state"), bg.get("run_id")
        if state == "running":
            hhmm = str(bg.get("started") or "?")[11:16]
            if background_alive(pdir):
                out.append("NOTE     promote: window %s's quick promote %s — the full suite is running in the background "
                           "(started %s)" % (nn, pdir.name, hhmm))
            else:
                out.append("NOTE     promote: window %s's quick promote %s — the full suite was recorded as running in the "
                           "background (started %s) but its process is gone; run `core/gates.sh` on %s yourself, then "
                           "`core/promote.sh %s --clean`" % (nn, pdir.name, hhmm, p.get("trunk"), nn))
        elif state == "PASS":
            out.append("OK       promote: window %s's quick promote %s passed its full suite in the background (run %s)"
                       % (nn, pdir.name, rid))
        elif state:
            out.append("MISSING  promote: window %s's quick promote %s %s its full suite in the background (run %s%s) — %s "
                       "carries merge %s; fix forward in a window and promote again"
                       % (nn, pdir.name, "FAILED" if state == "FAIL" else "did not finish (%s)" % state, rid or "none",
                          "; " + str(bg["detail"]) if bg.get("detail") else "", p.get("trunk"), str(p.get("merge_sha"))[:7]))
    return out


# --- doctor (§15) -----------------------------------------------------------------------------------

def leftover_scratch(root: Path) -> List[str]:
    """The ids of pushed (or announced) promotions whose directory still holds
    anything but its records: scratch a confirm or the upgrade should have
    removed (update-command Decisions 7, 10a). Read-only."""
    base = root / "state" / "promote"
    held: List[str] = []
    try:
        for pdir in sorted(base.iterdir()) if base.is_dir() else []:
            if pdir.is_dir() and not pdir.is_symlink() and was_pushed(pdir) and not background_alive(pdir) \
                    and any(c.name not in RECORDS for c in pdir.iterdir()):
                held.append(pdir.name)
    except OSError:
        return held
    return held


def doctor(root: Path) -> int:
    """The §15 lines for promote, one per state; doctor.sh counts the MISSING
    ones. Never fails on its own: a line it cannot compute is not printed."""
    held = leftover_scratch(root)
    if held:
        print("NOTE     promote scratch: %d pushed promotion%s still hold%s scratch (%s) — core/promote.sh NN --clean "
              "removes it (NN its window: %s)" % (len(held), "" if len(held) == 1 else "s", "s" if len(held) == 1 else "",
                                                  ", ".join(held), ", ".join(sorted({h[:2] for h in held}))))
    try:
        for line in background_lines(root):
            print(line)
    except Exception:               # a line doctor cannot compute is not printed
        pass
    try:
        mode = tl.confirm_mode(root)
        print("OK       promote: the operator's yes is transcribed and checked against the session transcript"
              if mode == "transcribed" else "OK       promote: the operator types yes in a terminal (tty)")
        if mode == "transcribed":
            # critic finding 4 (A12): the installed build's shape, read from its newest interactive transcript
            try:
                state, detail = tl.shape_report(root)
            except Exception:           # a line doctor cannot compute is not printed
                state, detail = "", ""
            if state == "ok":
                print("OK       promote: this Claude Code build's transcript shape (%s) reads as the one Daedalus was "
                      "tested against" % detail)
            elif state == "drift":
                print("MISSING  promote: %s (%s)" % (tl.DRIFT, detail))
            elif state == "none":
                print("NOTE     promote: no interactive session transcript of this deployment yet, so this Claude Code "
                      "build's transcript shape is not measured")
    except ValueError as e:
        print("MISSING  %s" % e)
    try:
        name = ll.target_name(root)
    except ll.Refused:
        return 0
    if (root / "target" / name).is_dir():
        nested = v.nested_relpaths(root)
        siblings = v.sibling_names(root)
        repos = [name] + ["%s/%s" % (name, n) for n in nested] + siblings
        heads, missing_head = ["%s=%s" % (name, v.target_branch(root))], False
        # a nested repo's trunk and a sibling's are both origin/HEAD, read locally (never the network)
        for key, kind, rel in ([("%s/%s" % (name, n), "nested", n) for n in nested]
                               + [(s, "sibling", s) for s in siblings]):
            code, head, _ = run(["git", "-C", str(root / "target" / key), "symbolic-ref", "--short",
                                 "refs/remotes/origin/HEAD"])
            if code == 0 and head.strip().startswith("origin/"):
                heads.append("%s=%s" % (key, head.strip()[len("origin/"):]))
            else:
                missing_head = True
                print("MISSING  %s repo %s has no origin/HEAD — run git -C target/%s remote set-head origin -a"
                      % (kind, rel, key))
        if not missing_head:
            print("OK       trunk: %s" % ", ".join(heads))
        import prepush
        ok = []
        for repo in repos:
            s, where = prepush.state(root / "target" / repo)
            if s == "installed":
                ok.append("target/" + repo)
            elif s == "noexec":
                print("MISSING  pre-push hook in target/%s is not executable, so git never runs it — run core/setup.sh "
                      "(the trunk is unguarded in git until it is)" % repo)
            elif s == "differs":
                print("NOTE     pre-push hook in target/%s differs from this release's — run core/setup.sh to refresh it"
                      % repo)
            elif s == "foreign":
                print("MISSING  target/%s has a pre-push hook Daedalus did not install (%s) — the trunk is unguarded in "
                      "git until Daedalus's hook runs there; merge the two by hand" % (repo, where))
            elif s == "hookspath":
                print("MISSING  target/%s sets core.hooksPath (%s), so its pre-push hook never runs — unset it (git -C "
                      "target/%s config --unset core.hooksPath); the trunk is unguarded in git until then"
                      % (repo, where, repo))
            else:
                print("MISSING  pre-push hook in target/%s — run core/setup.sh (the trunk is unguarded in git until it "
                      "is installed)" % repo)
        if ok:
            print("OK       pre-push hook: %s" % ", ".join(ok))
        for sb in siblings:          # v0.13.0: a sibling with no gates list cannot pass a gate run — say so here
            if not v._lib(root, "cfg_list gates_%s" % sb).strip():
                print("MISSING  sibling %s has no gates list — add gates_%s: to config.yaml" % (sb, sb))
    # Only the live windows' current occupants (Decision 51's occupant_prepares):
    # a released window, or an earlier occupant of a reused number, has nothing
    # left for the operator to confirm; its records are kept, not reported.
    try:
        leases = read_leases(root)
    except (ll.Refused, OSError):
        leases = {}   # an unreadable lease file is the leases block's line, not this one's
    for nn, lease in sorted(leases.items()):
        if nn == "prime":
            continue
        mine = occupant_prepares(root, nn, lease)
        for q in mine:          # v0.13.0: a release whose merge landed and whose tag did not (from the stamp, no network)
            qdir = promote_root(root) / str(q.get("promote_id") or "")
            if q.get("promote_id") and (qdir / "tag-unpushed").exists() and not was_pushed(qdir):
                print("MISSING  promotion %s of window %s: merge pushed, tag %s not on origin — run core/promote.sh %s "
                      "--confirm" % (q["promote_id"], nn, q.get("tag"), nn))
        pending = [p for p in mine if not p.get("confirmed_at")]
        if not pending:
            continue
        p = pending[-1]
        at = time.strftime("%H:%M", time.localtime(float(p.get("prepared_ts") or 0)))
        if (p.get("review") or {}).get("verdict") == "REFUTED":
            print("NOTE     promote: window %s's last prepare (%s) was refuted by the review, so it cannot be confirmed "
                  "— fix the work and run promote %s again, or, when the operator says to, promote it without the review "
                  "(promote %s --skip-review --reason \"<their words>\")" % (nn, at, nn, nn))
        else:
            print("NOTE     promote: window %s prepared at %s, not confirmed — say yes to the prime or run promote again"
                  % (nn, at))
    return 0


# --- the command line -----------------------------------------------------------------------------

USAGE = ("Usage: core/promote.sh <NN> [--skip-review [--reason \"...\"]] | <NN> --quick [--reason \"...\"] | "
         "<NN> --confirm [--operator-said \"...\"] [--id <promote-id>] | <NN> --clean (the prime: any promotion; a "
         "session holding no window, or a shell: pushed promotions only)")
VALUE_FLAGS: Dict[str, str] = {"--operator-said": "said", "--id": "id", "--reason": "reason"}   # flags with a value
SWITCHES: Dict[str, str] = {"--clean": "clean", "--confirm": "confirm", "--skip-review": "skip",
                            "--doctor": "doctor", "--quick": "quick",
                            "--background-run": "background"}   # flags without one


def parse(argv: List[str]) -> dict:
    a: dict = {"token": None}
    i = 0
    while i < len(argv):
        x = argv[i]
        if x in VALUE_FLAGS:
            if i + 1 >= len(argv):
                raise Stop("%s needs a value. %s" % (x, USAGE))
            a[VALUE_FLAGS[x]] = argv[i + 1]
            i += 2
            continue
        if x in SWITCHES:
            a[SWITCHES[x]] = True
        elif x.startswith("-"):
            raise Stop("Unknown option %s. %s" % (x, USAGE))
        elif a["token"] is None:
            a["token"] = x
        else:
            raise Stop("One window number only (got %s and %s). %s" % (a["token"], x, USAGE))
        i += 1
    return a


def dispatch(root: Path, a: dict) -> int:
    if a.get("doctor"):
        return doctor(root)
    if not a["token"]:
        raise Stop(USAGE)
    if a.get("background"):
        return background_run(root, a)
    if a.get("confirm"):
        return confirm(root, a)
    if a.get("clean"):
        return clean(root, a)
    if a.get("quick"):
        return quick(root, a)
    return prepare(root, a)


def main(argv: List[str]) -> int:
    root = v.ROOT
    try:
        home_check(root)
        return dispatch(root, parse(argv))
    except ll.Refused as e:
        err: Stop = Stop(str(e) + ".")
    except Stop as e:
        err = e
    sys.stderr.write("daedalus: %s\n" % err)
    return err.code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
