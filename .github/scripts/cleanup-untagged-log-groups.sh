#!/usr/bin/env bash
# Delete untagged Lambda/Firehose log groups that test functions recreate after
# Terraform has already deleted them (a still-running invocation writes a log
# line and AWS auto-creates the group without tags).
#
# Region-scoped (AWS_REGION only; log groups are regional). A group is deleted
# only if ALL hold:
#   - name is /aws/lambda/<n> or /aws/firehose/<n> with <n> = random test name
#     (word-word or word-word-<hex>)
#   - it has no tags at all
#   - no Lambda function / Firehose stream named <n> exists
#   - it is older than MIN_AGE_HOURS (default 24)
#
# Also deletes EventBridge Scheduler schedules (can't be tagged) in the default
# group whose target SQS queue / Lambda no longer exists, with a test-style
# name (tac-<run id>-... or word-word-<hex>...), older than MIN_AGE_HOURS.
#
# Usage: cleanup-untagged-log-groups.sh [--dry-run]
set -uo pipefail

REGION="${AWS_REGION:?AWS_REGION must be set}"
MIN_AGE_HOURS="${MIN_AGE_HOURS:-24}"
DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

ACCOUNT=$(aws sts get-caller-identity --query Account --output text) || exit 1
[[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::${ACCOUNT}"

cutoff=$(( ($(date +%s) - MIN_AGE_HOURS * 3600) * 1000 ))
name_re='^/aws/(lambda|firehose)/[a-z]+-[a-z]+(-[0-9a-f]+)?$'

for prefix in /aws/lambda/ /aws/firehose/; do
  aws logs describe-log-groups --region "$REGION" --log-group-name-prefix "$prefix" \
    --query "logGroups[?creationTime<\`${cutoff}\`].logGroupName" --output text \
    | tr '\t' '\n' | grep -E "$name_re" \
    | while read -r lg; do
        n="${lg##*/}"
        tags=$(aws logs list-tags-for-resource --region "$REGION" \
          --resource-arn "arn:aws:logs:${REGION}:${ACCOUNT}:log-group:${lg}" \
          --query 'length(keys(tags))' --output text 2>/dev/null) || continue
        [[ "$tags" == "0" ]] || continue
        if [[ "$prefix" == /aws/lambda/ ]]; then
          aws lambda get-function --region "$REGION" --function-name "$n" >/dev/null 2>&1 && continue
        else
          aws firehose describe-delivery-stream --region "$REGION" --delivery-stream-name "$n" >/dev/null 2>&1 && continue
        fi
        if $DRY_RUN; then
          echo "WOULD DELETE log group $lg"
        else
          echo "DELETE log group $lg"
          aws logs delete-log-group --region "$REGION" --log-group-name "$lg" || echo "FAILED to delete $lg"
        fi
      done || true
done

# Orphaned schedules
sched_re='^(tac-[0-9]+-|[a-z]+-[a-z]+-[0-9a-f]+)'
cutoff_s=$(( $(date +%s) - MIN_AGE_HOURS * 3600 ))
aws scheduler list-schedules --region "$REGION" --group-name default \
  --query 'Schedules[].Name' --output text 2>/dev/null | tr '\t' '\n' | grep -E "$sched_re" \
  | while read -r sn; do
      info=$(aws scheduler get-schedule --region "$REGION" --group-name default --name "$sn" \
        --query '[Target.Arn,CreationDate]' --output text 2>/dev/null) || continue
      t=$(cut -f1 <<<"$info"); created=$(cut -f2 <<<"$info")
      c=$(python3 -c 'import sys,datetime;print(int(datetime.datetime.fromisoformat(sys.argv[1]).timestamp()))' "$created" 2>/dev/null) || continue
      (( c < cutoff_s )) || continue
      case "$t" in
        arn:aws:sqs:*) aws sqs get-queue-url --region "$REGION" --queue-name "${t##*:}" >/dev/null 2>&1 && continue ;;
        arn:aws:lambda:*) aws lambda get-function --region "$REGION" --function-name "$t" >/dev/null 2>&1 && continue ;;
        *) continue ;;   # other target types: leave alone
      esac
      if $DRY_RUN; then
        echo "WOULD DELETE schedule default/$sn (target gone)"
      else
        echo "DELETE schedule default/$sn (target gone)"
        aws scheduler delete-schedule --region "$REGION" --group-name default --name "$sn" || echo "FAILED to delete schedule $sn"
      fi
    done || true
exit 0
