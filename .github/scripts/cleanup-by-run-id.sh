#!/usr/bin/env bash
# Delete AWS resources left behind by integration test runs.
#
# Only resources carrying BOTH tags are touched:
#   ${CI_TAG_KEY}=true  and  ci-run-id=<run id>
# Untaggable children (event source mappings, subscription filters, schedules,
# access points, Config recorder) are only removed when they belong to a tagged
# parent from the same run.
#
# Usage:
#   cleanup-by-run-id.sh --run-id <id> [--dry-run]   # one run (end of workflow)
#   cleanup-by-run-id.sh --orphans     [--dry-run]   # every finished run
#
# Env: AWS_REGION (required), CI_TAG_KEY, GH_TOKEN + REPO (for --orphans),
#      IAM_LOOKBACK_DAYS (default 2 for --run-id, 90 for --orphans).
# Resource names are printed, never full ARNs (public logs).
set -uo pipefail

CI_TAG_KEY="${CI_TAG_KEY:-aayoubi-test-ci-oidc}"
RUN_TAG_KEY="ci-run-id"
REGION="${AWS_REGION:?AWS_REGION must be set}"
DRY_RUN=false
MODE=""
RUN_ID=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-id) MODE=run; RUN_ID="${2:?}"; shift 2 ;;
    --orphans) MODE=orphans; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -z "$MODE" ]] && { echo "need --run-id <id> or --orphans" >&2; exit 2; }

ACCOUNT=$(aws sts get-caller-identity --query Account --output text) || exit 1
[[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::${ACCOUNT}"

FAILURES=0
short() { echo "${1##*:}"; }   # last ARN segment, no account ID
act() {
  # act <description> <command...>
  local desc="$1"; shift
  if $DRY_RUN; then echo "WOULD DELETE $desc"; return 0; fi
  local out
  if out=$("$@" 2>&1); then
    echo "DELETE $desc"
  elif grep -qiE 'NotFound|NoSuch|does not exist|ResourceNotFound|being deleted|in progress' <<<"$out"; then
    echo "SKIP $desc (already gone or being deleted)"
  else
    echo "FAILED $desc: $(tail -n1 <<<"$out")"
    FAILURES=$((FAILURES + 1))
  fi
}

# ---- discovery ------------------------------------------------------------

# Regional ARNs tagged for run $1 (CI tag + run tag)
tagged_arns() {
  aws resourcegroupstaggingapi get-resources --region "$REGION" \
    --tag-filters "Key=${CI_TAG_KEY},Values=true" "Key=${RUN_TAG_KEY},Values=$1" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null \
    | tr '\t' '\n' | grep -v '^None$' | grep -v '^$' || true
}

# IAM roles/policies (global) with CI tag; prints "<kind> <name-or-arn> <run id>"
iam_tagged() {
  local since
  since=$(date -u -d "-${IAM_LOOKBACK_DAYS} days" +%Y-%m-%dT%H:%M:%S 2>/dev/null \
    || date -u -v-"${IAM_LOOKBACK_DAYS}"d +%Y-%m-%dT%H:%M:%S)
  local name tags run
  for name in $(aws iam list-roles --query "Roles[?CreateDate>='${since}'].RoleName" --output text | tr '\t' '\n' | grep -v '^None$'); do
    tags=$(aws iam list-role-tags --role-name "$name" --output json 2>/dev/null) || continue
    [[ $(jq -r --arg k "$CI_TAG_KEY" '.Tags[]|select(.Key==$k)|.Value' <<<"$tags") == "true" ]] || continue
    run=$(jq -r --arg k "$RUN_TAG_KEY" '.Tags[]|select(.Key==$k)|.Value' <<<"$tags")
    [[ -n "$run" ]] && echo "role $name $run"
  done
  local arn
  for arn in $(aws iam list-policies --scope Local --query "Policies[?CreateDate>='${since}'].Arn" --output text | tr '\t' '\n' | grep -v '^None$'); do
    tags=$(aws iam list-policy-tags --policy-arn "$arn" --output json 2>/dev/null) || continue
    [[ $(jq -r --arg k "$CI_TAG_KEY" '.Tags[]|select(.Key==$k)|.Value' <<<"$tags") == "true" ]] || continue
    run=$(jq -r --arg k "$RUN_TAG_KEY" '.Tags[]|select(.Key==$k)|.Value' <<<"$tags")
    [[ -n "$run" ]] && echo "policy $arn $run"
  done
}

# ---- deletion for one run --------------------------------------------------

cleanup_run() {
  local run="$1" arns
  echo "=== run ${run} (region ${REGION}, dry-run ${DRY_RUN})"
  arns=$(tagged_arns "$run")
  RUN_ARNS="$arns"
  of_type() { grep -E "^arn:aws:$1" <<<"$arns" || true; }

  local fns buckets groups dests
  fns=$(of_type 'lambda:[^:]+:[0-9]+:function:')
  buckets=$(of_type 's3:::')
  groups=$(of_type 'logs:[^:]+:[0-9]+:log-group:')
  dests=$(printf '%s\n%s\n' "$fns" "$(of_type 'firehose:')")

  # 1. schedules targeting anything of this run (Scheduler schedules can't be
  #    tagged; tests point them at our SQS queues and Lambdas)
  if [[ -n "$arns" ]]; then
    local g n t
    while read -r g n; do
      [[ -z "$n" ]] && continue
      t=$(aws scheduler get-schedule --region "$REGION" --group-name "$g" --name "$n" --query Target.Arn --output text 2>/dev/null)
      [[ -n "$t" ]] && grep -qxF "$t" <<<"$arns" && act "schedule $g/$n" aws scheduler delete-schedule --region "$REGION" --group-name "$g" --name "$n"
    done < <(aws scheduler list-schedules --region "$REGION" --query 'Schedules[].[GroupName,Name]' --output text 2>/dev/null)
  fi

  # 2. event source mappings of our functions, plus tagged ones whose function
  #    is gone (each UUID once; deletes are asynchronous)
  local fn u done_esm=""
  for fn in $fns; do
    for u in $(aws lambda list-event-source-mappings --region "$REGION" --function-name "$fn" --query 'EventSourceMappings[].UUID' --output text 2>/dev/null | tr '\t' '\n' | grep -v '^None$'); do
      act "event source mapping $u ($(short "$fn"))" aws lambda delete-event-source-mapping --region "$REGION" --uuid "$u"
      done_esm+=" $u "
    done
  done
  for a in $(of_type 'lambda:[^:]+:[0-9]+:event-source-mapping:'); do
    u=$(short "$a")
    [[ "$done_esm" == *" $u "* ]] && continue
    act "event source mapping $u" aws lambda delete-event-source-mapping --region "$REGION" --uuid "$u"
  done

  # 3. subscription filters on our log groups, or sending to our Lambda/Firehose
  if [[ -n "$(tr -d '\n' <<<"$dests$groups")" ]]; then
    local lg f d
    while read -r lg; do
      [[ -z "$lg" ]] && continue
      while read -r f d; do
        [[ -z "$f" ]] && continue
        if grep -qxF "arn:aws:logs:${REGION}:${ACCOUNT}:log-group:${lg}" <<<"$groups" || grep -qxF "$d" <<<"$dests"; then
          act "subscription filter $f on $lg" aws logs delete-subscription-filter --region "$REGION" --log-group-name "$lg" --filter-name "$f"
        fi
      done < <(aws logs describe-subscription-filters --region "$REGION" --log-group-name "$lg" --query 'subscriptionFilters[].[filterName,destinationArn]' --output text 2>/dev/null)
    done < <(aws logs describe-log-groups --region "$REGION" --query 'logGroups[].logGroupName' --output text 2>/dev/null | tr '\t' '\n')
  fi

  # 4. EventBridge rules (targets first)
  local a rule bus ids
  for a in $(of_type 'events:[^:]+:[0-9]+:rule/'); do
    rule="${a##*/}"; bus=default
    [[ "${a#*:rule/}" == */* ]] && bus="${a#*:rule/}" && bus="${bus%/*}"
    ids=$(aws events list-targets-by-rule --region "$REGION" --rule "$rule" --event-bus-name "$bus" --query 'Targets[].Id' --output text 2>/dev/null | grep -v '^None$')
    [[ -n "$ids" ]] && act "targets of rule $rule" aws events remove-targets --region "$REGION" --rule "$rule" --event-bus-name "$bus" --ids $ids
    act "EventBridge rule $rule" aws events delete-rule --region "$REGION" --name "$rule" --event-bus-name "$bus"
  done

  # 5. CloudFormation stacks
  local s
  for a in $(of_type 'cloudformation:[^:]+:[0-9]+:stack/'); do
    s=$(cut -d/ -f2 <<<"$a")
    act "CloudFormation stack $s" aws cloudformation delete-stack --region "$REGION" --stack-name "$a"
    $DRY_RUN || aws cloudformation wait stack-delete-complete --region "$REGION" --stack-name "$a" 2>/dev/null || true
  done

  # 6. Config recorder + delivery channel, only if the channel writes to one of our buckets
  local ch b rec
  while read -r ch b; do
    [[ -z "$ch" ]] && continue
    if grep -qxF "arn:aws:s3:::${b}" <<<"$buckets"; then
      for rec in $(aws configservice describe-configuration-recorders --region "$REGION" --query 'ConfigurationRecorders[].name' --output text 2>/dev/null); do
        act "Config recorder $rec (stop)" aws configservice stop-configuration-recorder --region "$REGION" --configuration-recorder-name "$rec"
        act "Config delivery channel $ch" aws configservice delete-delivery-channel --region "$REGION" --delivery-channel-name "$ch"
        act "Config recorder $rec" aws configservice delete-configuration-recorder --region "$REGION" --configuration-recorder-name "$rec"
      done
    fi
  done < <(aws configservice describe-delivery-channels --region "$REGION" --query 'DeliveryChannels[].[name,s3BucketName]' --output text 2>/dev/null)

  # 7. regional resources with simple deletes
  for a in $(of_type 'cloudwatch:[^:]+:[0-9]+:metric-stream/'); do
    act "metric stream ${a##*/}" aws cloudwatch delete-metric-stream --region "$REGION" --name "${a##*/}"
  done
  for a in $(of_type 'firehose:'); do
    act "Firehose ${a##*/}" aws firehose delete-delivery-stream --region "$REGION" --delivery-stream-name "${a##*/}"
  done
  for a in $fns; do
    act "Lambda $(short "$a")" aws lambda delete-function --region "$REGION" --function-name "$a"
  done
  for a in $(of_type 'sns:'); do
    act "SNS topic $(short "$a")" aws sns delete-topic --region "$REGION" --topic-arn "$a"
  done
  for a in $(of_type 'sqs:'); do
    act "SQS queue $(short "$a")" aws sqs delete-queue --region "$REGION" \
      --queue-url "https://sqs.${REGION}.amazonaws.com/${ACCOUNT}/$(short "$a")"
  done
  for a in $(of_type 'cloudtrail:'); do
    act "CloudTrail trail ${a##*/}" aws cloudtrail delete-trail --region "$REGION" --name "$a"
  done

  # 8. S3: access points, then empty and delete buckets
  local ap keys
  for a in $buckets; do
    b="${a#arn:aws:s3:::}"
    for ap in $(aws s3control list-access-points --region "$REGION" --account-id "$ACCOUNT" --bucket "$b" --query 'AccessPointList[].Name' --output text 2>/dev/null | grep -v '^None$'); do
      act "S3 access point $ap" aws s3control delete-access-point --region "$REGION" --account-id "$ACCOUNT" --name "$ap"
    done
    if ! $DRY_RUN; then
      while :; do
        keys=$(aws s3api list-object-versions --bucket "$b" --max-items 500 --output json 2>/dev/null \
          | jq -c '{Objects: ([(.Versions // [])[], (.DeleteMarkers // [])[]] | map({Key, VersionId})), Quiet: true}')
        [[ -z "$keys" || $(jq '.Objects|length' <<<"$keys") -eq 0 ]] && break
        aws s3api delete-objects --bucket "$b" --delete "$keys" >/dev/null 2>&1 || break
      done
    fi
    act "S3 bucket $b" aws s3api delete-bucket --region "$REGION" --bucket "$b"
  done

  # 9. log groups
  for a in $groups; do
    lg="${a#*:log-group:}"; lg="${lg%:\*}"
    act "log group $lg" aws logs delete-log-group --region "$REGION" --log-group-name "$lg"
  done

  # 10. KMS keys: schedule deletion (minimum window)
  local st
  for a in $(of_type 'kms:'); do
    st=$(aws kms describe-key --region "$REGION" --key-id "$a" --query 'KeyMetadata.KeyState' --output text 2>/dev/null)
    [[ "$st" == "PendingDeletion" || -z "$st" ]] && continue
    act "KMS key ${a##*/} (schedule deletion, 7 days)" aws kms schedule-key-deletion --region "$REGION" --key-id "$a" --pending-window-in-days 7
  done

  # 11. IAM roles then policies (global)
  local kind id r p v
  while read -r kind id r; do
    [[ "$r" == "$run" ]] || continue
    if [[ "$kind" == role ]]; then
      if ! $DRY_RUN; then
        for p in $(aws iam list-role-policies --role-name "$id" --query PolicyNames --output text | tr '\t' '\n' | grep -v '^None$'); do
          act "inline policy $p on $id" aws iam delete-role-policy --role-name "$id" --policy-name "$p"
        done
        for p in $(aws iam list-attached-role-policies --role-name "$id" --query 'AttachedPolicies[].PolicyArn' --output text | tr '\t' '\n' | grep -v '^None$'); do
          act "detach ${p##*/} from $id" aws iam detach-role-policy --role-name "$id" --policy-arn "$p"
        done
      fi
      act "IAM role $id" aws iam delete-role --role-name "$id"
    fi
  done <<<"$IAM_LIST"
  while read -r kind id r; do
    [[ "$r" == "$run" && "$kind" == policy ]] || continue
    if ! $DRY_RUN; then
      for v in $(aws iam list-policy-versions --policy-arn "$id" --query 'Versions[?!IsDefaultVersion].VersionId' --output text | tr '\t' '\n' | grep -v '^None$'); do
        act "policy version $v of ${id##*/}" aws iam delete-policy-version --policy-arn "$id" --version-id "$v"
      done
    fi
    act "IAM policy ${id##*/}" aws iam delete-policy --policy-arn "$id"
  done <<<"$IAM_LIST"
}

# Does a tagged ARN still exist? (the tagging API lags behind deletes)
exists() {
  local a="$1" n
  case "$a" in
    arn:aws:kms:*)
      n=$(aws kms describe-key --region "$REGION" --key-id "$a" --query 'KeyMetadata.KeyState' --output text 2>/dev/null)
      [[ -n "$n" && "$n" != "PendingDeletion" ]] ;;
    arn:aws:s3:::*) aws s3api head-bucket --bucket "${a#arn:aws:s3:::}" >/dev/null 2>&1 ;;
    arn:aws:lambda:*:function:*) aws lambda get-function --region "$REGION" --function-name "$a" >/dev/null 2>&1 ;;
    arn:aws:lambda:*:event-source-mapping:*) aws lambda get-event-source-mapping --region "$REGION" --uuid "$(short "$a")" >/dev/null 2>&1 ;;
    arn:aws:logs:*)
      n="${a#*:log-group:}"; n="${n%:\*}"
      [[ $(aws logs describe-log-groups --region "$REGION" --log-group-name-prefix "$n" --query "length(logGroups[?logGroupName=='${n}'])" --output text 2>/dev/null) == 1 ]] ;;
    arn:aws:sqs:*) aws sqs get-queue-url --region "$REGION" --queue-name "$(short "$a")" >/dev/null 2>&1 ;;
    arn:aws:sns:*) aws sns get-topic-attributes --region "$REGION" --topic-arn "$a" >/dev/null 2>&1 ;;
    arn:aws:firehose:*) aws firehose describe-delivery-stream --region "$REGION" --delivery-stream-name "${a##*/}" >/dev/null 2>&1 ;;
    arn:aws:events:*) aws events describe-rule --region "$REGION" --name "${a##*/}" >/dev/null 2>&1 ;;
    arn:aws:cloudwatch:*) aws cloudwatch get-metric-stream --region "$REGION" --name "${a##*/}" >/dev/null 2>&1 ;;
    arn:aws:cloudtrail:*) aws cloudtrail get-trail --region "$REGION" --name "$a" >/dev/null 2>&1 ;;
    arn:aws:cloudformation:*)
      n=$(aws cloudformation describe-stacks --region "$REGION" --stack-name "$a" --query 'Stacks[0].StackStatus' --output text 2>/dev/null)
      [[ -n "$n" && "$n" != "DELETE_COMPLETE" ]] ;;
    *) return 0 ;;   # unknown type: report it
  esac
}

# Anything still tagged for this run (ignores KMS keys pending deletion)
leftovers() {
  local run="$1" a n=0
  for a in $(tagged_arns "$run"); do
    exists "$a" || continue
    echo "LEFTOVER $(cut -d: -f3 <<<"$a") $(short "${a//\//:}")"; n=$((n + 1))
  done
  local g sn t
  while read -r g sn; do
    [[ -z "$sn" || -z "${RUN_ARNS:-}" ]] && continue
    t=$(aws scheduler get-schedule --region "$REGION" --group-name "$g" --name "$sn" --query Target.Arn --output text 2>/dev/null)
    [[ -n "$t" ]] && grep -qxF "$t" <<<"$RUN_ARNS" && { echo "LEFTOVER scheduler schedule $g/$sn"; n=$((n + 1)); }
  done < <(aws scheduler list-schedules --region "$REGION" --query 'Schedules[].[GroupName,Name]' --output text 2>/dev/null)
  local kind id r
  while read -r kind id r; do
    [[ "$r" == "$run" ]] || continue
    if [[ "$kind" == role ]]; then aws iam get-role --role-name "$id" >/dev/null 2>&1 || continue
    else aws iam get-policy --policy-arn "$id" >/dev/null 2>&1 || continue; fi
    echo "LEFTOVER iam ${kind} ${id##*/}"; n=$((n + 1))
  done < <(iam_tagged)
  LEFT=$n
}

is_active() {
  local s
  s=$(gh run view "$1" --repo "$REPO" --json status --jq '.status' 2>/dev/null || echo unknown)
  [[ "$s" == "in_progress" || "$s" == "queued" || "$s" == "waiting" || "$s" == "pending" || "$s" == "unknown" ]]
}

# ---- main -------------------------------------------------------------------

if [[ "$MODE" == run ]]; then
  IAM_LOOKBACK_DAYS="${IAM_LOOKBACK_DAYS:-2}"
  IAM_LIST=$(iam_tagged)
  cleanup_run "$RUN_ID"
  if ! $DRY_RUN; then
    sleep 20   # tagging API is eventually consistent
    echo "=== verify run ${RUN_ID}"
    LEFT=0; leftovers "$RUN_ID"
    echo "leftovers: ${LEFT}, failed deletes: ${FAILURES}"
    [[ $LEFT -eq 0 && $FAILURES -eq 0 ]] || exit 1
  fi
else
  IAM_LOOKBACK_DAYS="${IAM_LOOKBACK_DAYS:-90}"
  : "${REPO:?REPO must be set for --orphans}"
  IAM_LIST=$(iam_tagged)
  runs=$( { aws resourcegroupstaggingapi get-resources --region "$REGION" \
              --tag-filters "Key=${CI_TAG_KEY},Values=true" \
              --query "ResourceTagMappingList[].Tags[?Key=='${RUN_TAG_KEY}'].Value[]" --output text 2>/dev/null | tr '\t' '\n'
            awk '{print $3}' <<<"$IAM_LIST"; } | grep -E '^[0-9]+$' | sort -u)
  [[ -z "$runs" ]] && echo "No tagged CI resources found" && exit 0
  for r in $runs; do
    if is_active "$r"; then echo "SKIP run $r (active or unknown)"; continue; fi
    cleanup_run "$r"
  done
  echo "failed deletes: ${FAILURES}"
  [[ $FAILURES -eq 0 ]] || exit 1
fi
