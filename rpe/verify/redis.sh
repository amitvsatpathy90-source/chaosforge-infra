# V3: detection counted every accepted event.
# Env: RUN_ID, ACCOUNTS, ACCEPTED. Exit: 0 pass, 1 fail, 2 bad input.
set -u
case "$RUN_ID" in ''|*[!A-Za-z0-9]*) echo "FAIL invalid RUN_ID"; exit 2;; esac
for v in "$ACCOUNTS" "$ACCEPTED"; do
  case "$v" in ''|0*|*[!0-9]*) echo "FAIL invalid count: $v"; exit 2;; esac
done
deadline=$(( $(date +%s) + 75 ))   # stays under startTimeout
while :; do
  got=$(timeout 5 redis-cli -h redis.rpe.internal eval \
    "local s=0 for i=0,tonumber(ARGV[2])-1 do s=s+tonumber(redis.call('HGET','stats:acct-'..ARGV[1]..'-'..i,'count') or 0) end return s" \
    0 "$RUN_ID" "$ACCOUNTS") || got=""   # failed call never matches
  [ "$got" = "$ACCEPTED" ] && { echo "PASS V3 processed=$got"; exit 0; }
  [ "$(date +%s)" -ge "$deadline" ] && break
  sleep 2
done
echo "FAIL V3 processed: expected $ACCEPTED, got ${got:-<empty>}"
exit 1
