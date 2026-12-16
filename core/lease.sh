#!/usr/bin/env bash
# Leases: one numbered window per Daedalus session (spec §4.2). Every write to
# state/leases/ goes through core/leaselib.py; this file only names the
# calling session and hands over. Usage:
#   core/lease.sh create [--note "..."] [--criteria <file>]
#   core/lease.sh claim <NN> | alias <NN> <word> [--clear] | note <NN> "..." | task <NN> "..." [--clear] | update <NN> --criteria <file>
#   core/lease.sh spawn "<task>" [--note "..."] | list [--stale] | status
#   core/lease.sh release <NN> [--remove [--force]] | release <NN> <NN> … --remove [--force] | done <NN> --summary "..." | sweep [--force <NN>]
#   core/lease.sh prime take [--reason "..."] | rebase <NN> | split <NN> --repo <nested rel | sibling name>
#   core/lease.sh adopt <branch> [--repo <nested rel | sibling name>] [--note "..."]
#   core/lease.sh adopt --all-unfinished     ("pick it up": all the unfinished work the upgrade stopped on)
#   core/lease.sh log                        (this session's log path for today; the number is reserved, never counted)
#   core/lease.sh clean [--dry-run] [PATH ...]  (PROP-049: this window's scratch and build output, and nothing else)
# A direct-call session (DIRECT_CALL_ID set — spec §4.8, a visitor) is refused
# every command that changes state/leases/, and clean (it deletes); list and status still work.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[ $# -ge 1 ] || die "usage: core/lease.sh <create|claim|alias|note|task|update|spawn|list|status|log|unpromoted|release|done|sweep|prime|rebase|split|adopt|clean> ..."
cmd="$1"; shift
case "$cmd" in
  create|claim|alias|note|task|update|spawn|list|status|log|unpromoted|release|done|sweep|prime|rebase|split|adopt|clean) ;;
  *) die "unknown command: $cmd" ;;
esac
# Spec §14: a home that pulled a release and has not started a session since has no state/leases/ yet; the
# upgrade makes it at the next session start. Only when VERSION says a release is waiting (plan 5 Decision 13).
if [ ! -d "$DAEDALUS_HOME/state/leases" ] && upgrade_pending; then
  case "$cmd" in
    # the close of a session holding no window: only the log number waits for the upgrade (leaselib NO_LEASES_YET)
    log|prime) die "$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import leaselib; print(leaselib.NO_LEASES_YET)' "$DAEDALUS_HOME/core")" ;;
  esac
  die "the upgrade has not run; start a session in this home"
fi
exec python3 "$DAEDALUS_HOME/core/leaselib.py" "$cmd" "$@"
