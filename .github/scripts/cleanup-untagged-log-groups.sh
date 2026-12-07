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
      done
done
