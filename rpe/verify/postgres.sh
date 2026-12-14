# V1, V2: inbox rows published. V5, V6: no alerts raised.
# Env: RUN_ID, ACCEPTED. Exit: 0 pass, 1 fail, 2 bad input.
set -u
case "$RUN_ID" in ''|*[!A-Za-z0-9]*) echo "FAIL invalid RUN_ID"; exit 2;; esac   # used in SQL
case "$ACCEPTED" in ''|0*|*[!0-9]*) echo "FAIL invalid ACCEPTED"; exit 2;; esac

# Read-only default guards accidental writes; not a security boundary.
export PGCONNECT_TIMEOUT=5 PGOPTIONS="-c statement_timeout=10000 -c default_transaction_read_only=on"
rc=0

# check <id> <description> <expected> <sql>
check() {
    got=$(timeout 20 psql -h postgres.rpe.internal -U rpe -d rpe -tAc "$4") || got="query failed"
  if [ "$got" = "$3" ]; then echo "PASS $1 $2"
  else echo "FAIL $1 $2: expected $3, got ${got:-<empty>}"; rc=1; fi
}

rows="SELECT count(*) FROM ingest.inbox WHERE event_id LIKE '$RUN_ID-%'"
check V1 "all events PUBLISHED" "$ACCEPTED" "$rows AND status='PUBLISHED'"
check V2 "no extra or PENDING rows" "$ACCEPTED" "$rows"
check V5 "no detection alerts queued" 0 "SELECT count(*) FROM detection.outbox WHERE account_id LIKE 'acct-$RUN_ID-%'"
check V6 "no alerts persisted" 0 "SELECT count(*) FROM alert.processed_alerts WHERE account_id LIKE 'acct-$RUN_ID-%'"
exit $rc
