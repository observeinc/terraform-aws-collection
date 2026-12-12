#!/usr/bin/env bash
# Delete untagged Lambda/Firehose log groups that test functions recreate after
# Terraform has already deleted them (a still-running invocation writes a log
# line and AWS auto-creates the group without tags).
#
# Region-scoped (AWS_REGION only; log groups are regional). A group is deleted
# only if ALL hold:
#   - name is /aws/lambda/<n> or /aws/firehose/<n> with <n> in a CI test name
#     shape (ci-name-patterns.sh: tac-<run id>-... or word-word-<hex{8,}>...)
#   - it has no tags at all
#   - AWS answers "not found" for a Lambda function / Firehose stream named <n>
#     (any other error, e.g. throttling or access denied, keeps the group)
#   - it is older than MIN_AGE_HOURS (default 24)
#
# Also deletes EventBridge Scheduler schedules (can't be tagged) in the default
# group whose target SQS queue / Lambda no longer exists, with a test-style
# name (same shapes), older than MIN_AGE_HOURS. Same "not found" rule.
#
# Usage: cleanup-untagged-log-groups.sh [--dry-run]
set -uo pipefail
. "$(dirname "$0")/ci-name-patterns.sh"

REGION="${AWS_REGION:?AWS_REGION must be set}"
MIN_AGE_HOURS="${MIN_AGE_HOURS:-24}"
DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

ACCOUNT=$(aws sts get-caller-identity --query Account --output text) || exit 1
[[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::${ACCOUNT}"

FAILURES=0   # failed deletes or lookups (reported, job goes red)
fail() { echo "::error::$1"; FAILURES=$((FAILURES + 1)); }

# gone <aws cli args...>: 0 = AWS says it does not exist, 1 = it exists,
# 2 = could not tell (kept, counted as a failure)
gone() {
  local out
  out=$("$@" 2>&1) && return 1
  grep -qE 'ResourceNotFoundException|NonExistentQueue|QueueDoesNotExist' <<<"$out" && return 0
  fail "could not check $3 ${!#}: $(tail -n1 <<<"$out")"
  return 2
}

cutoff=$(( ($(date +%s) - MIN_AGE_HOURS * 3600) * 1000 ))

for prefix in /aws/lambda/ /aws/firehose/; do
  if ! groups=$(aws logs describe-log-groups --region "$REGION" --log-group-name-prefix "$prefix" \
      --query "logGroups[?creationTime<\`${cutoff}\`].logGroupName" --output text 2>&1); then
    fail "describe-log-groups ${prefix}: $(tail -n1 <<<"$groups")"; continue
  fi
  while read -r lg; do
    [[ -z "$lg" ]] && continue
    n="${lg##*/}"
    if ! tags=$(aws logs list-tags-for-resource --region "$REGION" \
        --resource-arn "arn:aws:logs:${REGION}:${ACCOUNT}:log-group:${lg}" \
        --query 'length(keys(tags))' --output text 2>&1); then
      fail "list-tags ${lg}: $(tail -n1 <<<"$tags")"; continue
    fi
    [[ "$tags" == "0" ]] || continue
    if [[ "$prefix" == /aws/lambda/ ]]; then
      gone aws lambda get-function --region "$REGION" --function-name "$n" || continue
    else
      gone aws firehose describe-delivery-stream --region "$REGION" --delivery-stream-name "$n" || continue
    fi
    if $DRY_RUN; then
      echo "WOULD DELETE log group $lg"
    else
      echo "DELETE log group $lg"
      aws logs delete-log-group --region "$REGION" --log-group-name "$lg" || fail "delete log group $lg"
    fi
  done < <(tr '\t' '\n' <<<"$groups" | grep -E "$CI_LOG_GROUP_RE" || true)
done

# Orphaned schedules
cutoff_s=$(( $(date +%s) - MIN_AGE_HOURS * 3600 ))
if ! scheds=$(aws scheduler list-schedules --region "$REGION" --group-name default \
    --query 'Schedules[].Name' --output text 2>&1); then
  fail "list-schedules: $(tail -n1 <<<"$scheds")"; scheds=""
fi
while read -r sn; do
  [[ -z "$sn" ]] && continue
  if ! info=$(aws scheduler get-schedule --region "$REGION" --group-name default --name "$sn" \
      --query '[Target.Arn,CreationDate]' --output text 2>&1); then
    fail "get-schedule ${sn}: $(tail -n1 <<<"$info")"; continue
  fi
  t=$(cut -f1 <<<"$info"); created=$(cut -f2 <<<"$info")
  c=$(python3 -c 'import sys,datetime;print(int(datetime.datetime.fromisoformat(sys.argv[1]).timestamp()))' "$created" 2>/dev/null) \
    || { fail "unparseable CreationDate for ${sn}"; continue; }
  (( c < cutoff_s )) || continue
  case "$t" in
    arn:aws:sqs:*) gone aws sqs get-queue-url --region "$REGION" --queue-name "${t##*:}" || continue ;;
    arn:aws:lambda:*) gone aws lambda get-function --region "$REGION" --function-name "$t" || continue ;;
    *) continue ;;   # other target types: leave alone
  esac
  if $DRY_RUN; then
    echo "WOULD DELETE schedule default/$sn (target gone)"
  else
    echo "DELETE schedule default/$sn (target gone)"
    aws scheduler delete-schedule --region "$REGION" --group-name default --name "$sn" || fail "delete schedule $sn"
  fi
done < <(tr '\t' '\n' <<<"$scheds" | grep -E "$CI_SCHEDULE_RE" || true)

echo "untagged sweep failures: ${FAILURES}"
exit $(( FAILURES > 0 ))
