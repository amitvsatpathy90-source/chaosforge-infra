# Waits for all consumer groups to drain, then checks the DLTs.
set -u
B="brokers=redpanda.rpe.internal:9092"
rc=0

# lag <group>: committed total lag, fails if rpk fails
lag() {
  raw=$(timeout 10 rpk -X "$B" group describe "$1") || return 1
  printf '%s\n' "$raw" | awk '$1=="TOTAL-LAG"{print $2}'
}

deadline=$(( $(date +%s) + 45 ))   # one deadline for all groups
for g in rpe-payment-consumer rpe-alert-consumer rpe-triage-agent; do
  while :; do
    got=$(lag "$g") || got=""
    [ "$got" = "0" ] && { echo "PASS V4 $g lag=0"; break; }
    [ "$(date +%s)" -ge "$deadline" ] && { echo "FAIL V4 $g lag: ${got:-<empty>}"; rc=1; break; }
    sleep 2
  done
done

for t in payment.events.DLT payment.alerts.DLT payment.alerts.triage.DLT; do
  n=""   # stays empty if rpk fails
  if raw=$(timeout 10 rpk -X "$B" topic describe -p "$t"); then
    n=$(printf '%s\n' "$raw" | awk '
      $1=="PARTITION" {h=1; next}
      h && $1 ~ /^[0-9]+$/ { if ($5 !~ /^[0-9]+$/ || $6 !~ /^[0-9]+$/) bad=1; s+=$6-$5; p++ }
      END { if (p && !bad) print s+0 }')
  fi
    $1=="PARTITION" {h=1; next}
    h && $1 ~ /^[0-9]+$/ { if ($5 !~ /^[0-9]+$/ || $6 !~ /^[0-9]+$/) bad=1; s+=$6-$5; p++ }
    END { if (p && !bad) print s+0 }')
  if [ "$n" = "0" ]; then echo "PASS DLT $t empty"
  else echo "FAIL DLT $t: ${n:-<unreadable>}"; rc=1; fi
done
exit $rc
