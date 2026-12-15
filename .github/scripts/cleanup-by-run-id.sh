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

CI_TAG_KEY="${CI_TAG_KEY:-obs-tf-aws-collection-ci}"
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

CALLER_ARN=$(aws sts get-caller-identity --query Arn --output text) || exit 1
ACCOUNT=$(cut -d: -f5 <<<"$CALLER_ARN")
# Role this script runs as (arn:aws:sts::<acct>:assumed-role/<role>/<session>).
# It is never a test leftover, and the CI policy denies it IAM calls on itself.
SELF_ROLE=""
[[ "$CALLER_ARN" == *:assumed-role/* ]] && SELF_ROLE=$(cut -d/ -f2 <<<"$CALLER_ARN")
[[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::${ACCOUNT}"

FAILURES=0
LOOKUP_ERRORS=0   # AWS/GitHub lookups that failed (not "not found")
UNKNOWN_RUNS=0    # runs whose status could not be read (skipped, kept)
lookup_failed() { echo "::error::lookup failed: $1"; LOOKUP_ERRORS=$((LOOKUP_ERRORS + 1)); }
NOT_FOUND_RE='NotFound|NoSuch|does not exist|NonExistentQueue|QueueDoesNotExist|404'
short() { echo "${1##*:}"; }   # last ARN segment, no account ID
WORK_DIR=$(mktemp -d); trap 'rm -rf "$WORK_DIR"' EXIT
# listing <var> <description> <aws cli args...>: stdout into <var>.
# "Not found" means empty; any other error is a lookup error (not "none").
listing() {
  local __var="$1" __desc="$2" __out; shift 2
  if __out=$("$@" 2>"$WORK_DIR/err"); then printf -v "$__var" '%s' "$__out"; return 0; fi
  printf -v "$__var" '%s' ""
  grep -qE "$NOT_FOUND_RE" "$WORK_DIR/err" && return 0
  lookup_failed "${__desc}: $(tail -n1 "$WORK_DIR/err")"; return 1
}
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
# Fails (non-zero) if the lookup itself fails, so callers can tell
# "nothing tagged" from "could not look".
tagged_arns() {
  local out
  out=$(aws resourcegroupstaggingapi get-resources --region "$REGION" \
    --tag-filters "Key=${CI_TAG_KEY},Values=true" "Key=${RUN_TAG_KEY},Values=$1" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text 2>&1) || { echo "$out" >&2; return 1; }
  tr '\t' '\n' <<<"$out" | grep -v '^None$' | grep -v '^$' || true
}

# IAM roles/policies (global) with CI tag; prints "<kind> <name-or-arn> <run id>"
iam_tagged() {
  local since
  since=$(date -u -d "-${IAM_LOOKBACK_DAYS} days" +%Y-%m-%dT%H:%M:%S 2>/dev/null \
    || date -u -v-"${IAM_LOOKBACK_DAYS}"d +%Y-%m-%dT%H:%M:%S)
  local name tags run
  local roles policies
  roles=$(aws iam list-roles --query "Roles[?CreateDate>='${since}'].RoleName" --output text 2>&1) \
    || { echo "ERROR iam list-roles: $(tail -n1 <<<"$roles")"; roles=""; }
  for name in $(tr '\t' '\n' <<<"$roles" | grep -v '^None$'); do
    [[ -n "$SELF_ROLE" && "$name" == "$SELF_ROLE" ]] && continue
    tags=$(aws iam list-role-tags --role-name "$name" --output json 2>&1) || {
      grep -qE "$NOT_FOUND_RE" <<<"$tags" || echo "ERROR iam list-role-tags $name: $(tail -n1 <<<"$tags")"
      continue
    }
    [[ $(jq -r --arg k "$CI_TAG_KEY" '.Tags[]|select(.Key==$k)|.Value' <<<"$tags") == "true" ]] || continue
    run=$(jq -r --arg k "$RUN_TAG_KEY" '.Tags[]|select(.Key==$k)|.Value' <<<"$tags")
    [[ -n "$run" ]] && echo "role $name $run"
  done
  local arn
  policies=$(aws iam list-policies --scope Local --query "Policies[?CreateDate>='${since}'].Arn" --output text 2>&1) \
    || { echo "ERROR iam list-policies: $(tail -n1 <<<"$policies")"; policies=""; }
  for arn in $(tr '\t' '\n' <<<"$policies" | grep -v '^None$'); do
    tags=$(aws iam list-policy-tags --policy-arn "$arn" --output json 2>&1) || {
      grep -qE "$NOT_FOUND_RE" <<<"$tags" || echo "ERROR iam list-policy-tags ${arn##*/}: $(tail -n1 <<<"$tags")"
      continue
    }
    [[ $(jq -r --arg k "$CI_TAG_KEY" '.Tags[]|select(.Key==$k)|.Value' <<<"$tags") == "true" ]] || continue
    run=$(jq -r --arg k "$RUN_TAG_KEY" '.Tags[]|select(.Key==$k)|.Value' <<<"$tags")
    [[ -n "$run" ]] && echo "policy $arn $run"
  done
}

# ---- deletion for one run --------------------------------------------------

cleanup_run() {
  local run="$1" arns
  echo "=== run ${run} (region ${REGION}, dry-run ${DRY_RUN})"
  if ! arns=$(tagged_arns "$run"); then
    lookup_failed "tagging API for run ${run}"
    return
  fi
  RUN_ARNS="$arns"
  printf '%s' "$arns" > "$WORK_DIR/arns.$run"
  of_type() { grep -E "^arn:aws:$1" <<<"$arns" || true; }

  local fns buckets groups dests
  fns=$(of_type 'lambda:[^:]+:[0-9]+:function:')
  buckets=$(of_type 's3:::')
  groups=$(of_type 'logs:[^:]+:[0-9]+:log-group:')
  dests=$(printf '%s\n%s\n' "$fns" "$(of_type 'firehose:')")

  # 1. schedules targeting anything of this run (Scheduler schedules can't be
  #    tagged; tests point them at our SQS queues and Lambdas)
  if [[ -n "$arns" ]]; then
    local g n t scheds
    listing scheds "scheduler list-schedules" aws scheduler list-schedules --region "$REGION" --query 'Schedules[].[GroupName,Name]' --output text
    while read -r g n; do
      [[ -z "$n" ]] && continue
      listing t "scheduler get-schedule $g/$n" aws scheduler get-schedule --region "$REGION" --group-name "$g" --name "$n" --query Target.Arn --output text
      [[ -n "$t" ]] && grep -qxF "$t" <<<"$arns" && act "schedule $g/$n" aws scheduler delete-schedule --region "$REGION" --group-name "$g" --name "$n"
    done <<<"$scheds"
  fi

  # 2. event source mappings of our functions, plus tagged ones whose function
  #    is gone (each UUID once; deletes are asynchronous)
  local fn u esms done_esm=""
  for fn in $fns; do
    listing esms "lambda list-event-source-mappings $(short "$fn")" aws lambda list-event-source-mappings --region "$REGION" --function-name "$fn" --query 'EventSourceMappings[].UUID' --output text
    for u in $(tr '\t' '\n' <<<"$esms" | grep -v '^None$'); do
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
    local lg f d lgs subs
    listing lgs "logs describe-log-groups" aws logs describe-log-groups --region "$REGION" --query 'logGroups[].logGroupName' --output text
    while read -r lg; do
      [[ -z "$lg" ]] && continue
      listing subs "logs describe-subscription-filters $lg" aws logs describe-subscription-filters --region "$REGION" --log-group-name "$lg" --query 'subscriptionFilters[].[filterName,destinationArn]' --output text
      while read -r f d; do
        [[ -z "$f" ]] && continue
        if grep -qxF "arn:aws:logs:${REGION}:${ACCOUNT}:log-group:${lg}" <<<"$groups" || grep -qxF "$d" <<<"$dests"; then
          act "subscription filter $f on $lg" aws logs delete-subscription-filter --region "$REGION" --log-group-name "$lg" --filter-name "$f"
        fi
      done <<<"$subs"
    done < <(tr '\t' '\n' <<<"$lgs")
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
  local ch b rec chans recs keep_buckets=""
  listing chans "configservice describe-delivery-channels" aws configservice describe-delivery-channels --region "$REGION" --query 'DeliveryChannels[].[name,s3BucketName]' --output text
  while read -r ch b; do
    [[ -z "$ch" ]] && continue
    if grep -qxF "arn:aws:s3:::${b}" <<<"$buckets"; then
      listing recs "configservice describe-configuration-recorders" aws configservice describe-configuration-recorders --region "$REGION" --query 'ConfigurationRecorders[].name' --output text
      # Channel deleted once, outside the recorder loop, so it is still
      # removed on a later pass after its recorder is already gone.
      for rec in $recs; do
        act "Config recorder $rec (stop)" aws configservice stop-configuration-recorder --region "$REGION" --configuration-recorder-name "$rec"
      done
      local before=$FAILURES
      act "Config delivery channel $ch" aws configservice delete-delivery-channel --region "$REGION" --delivery-channel-name "$ch"
      # Keep the bucket if the channel survived: it is how the next pass
      # finds the channel again.
      (( FAILURES > before )) && keep_buckets+=" ${b} "
      for rec in $recs; do
        act "Config recorder $rec" aws configservice delete-configuration-recorder --region "$REGION" --configuration-recorder-name "$rec"
      done
    fi
  done <<<"$chans"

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
  local ap aps keys
  for a in $buckets; do
    b="${a#arn:aws:s3:::}"
    [[ "$keep_buckets" == *" ${b} "* ]] && { echo "SKIP S3 bucket $b (Config channel still uses it)"; continue; }
    listing aps "s3control list-access-points $b" aws s3control list-access-points --region "$REGION" --account-id "$ACCOUNT" --bucket "$b" --query 'AccessPointList[].Name' --output text
    for ap in $(grep -v '^None$' <<<"$aps"); do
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

# check <aws cli args...>: 0 = call succeeded, 1 = AWS said not found, 2 = other error
check() {
  local out
  out=$("$@" 2>&1) && { CHECK_OUT="$out"; return 0; }
  grep -qE "$NOT_FOUND_RE" <<<"$out" && return 1
  echo "  (could not check: $(tail -n1 <<<"$out"))" >&2
  return 2
}

# Does a tagged ARN still exist? (the tagging API lags behind deletes)
# 0 = exists, 1 = gone, 2 = could not tell (treated as still there)
exists() {
  local a="$1" n rc
  CHECK_OUT=""
  case "$a" in
    arn:aws:kms:*)
      check aws kms describe-key --region "$REGION" --key-id "$a" --query 'KeyMetadata.KeyState' --output text; rc=$?
      [[ $rc -ne 0 ]] && return $rc
      [[ "$CHECK_OUT" == "PendingDeletion" ]] && return 1 || return 0 ;;
    arn:aws:s3:::*) check aws s3api head-bucket --bucket "${a#arn:aws:s3:::}" ;;
    arn:aws:lambda:*:function:*) check aws lambda get-function --region "$REGION" --function-name "$a" ;;
    arn:aws:lambda:*:event-source-mapping:*) check aws lambda get-event-source-mapping --region "$REGION" --uuid "$(short "$a")" ;;
    arn:aws:logs:*)
      n="${a#*:log-group:}"; n="${n%:\*}"
      check aws logs describe-log-groups --region "$REGION" --log-group-name-prefix "$n" --query "length(logGroups[?logGroupName=='${n}'])" --output text; rc=$?
      [[ $rc -ne 0 ]] && return $rc
      [[ "$CHECK_OUT" == 1 ]] && return 0 || return 1 ;;
    arn:aws:sqs:*) check aws sqs get-queue-url --region "$REGION" --queue-name "$(short "$a")" ;;
    arn:aws:sns:*) check aws sns get-topic-attributes --region "$REGION" --topic-arn "$a" ;;
    arn:aws:firehose:*) check aws firehose describe-delivery-stream --region "$REGION" --delivery-stream-name "${a##*/}" ;;
    arn:aws:events:*) check aws events describe-rule --region "$REGION" --name "${a##*/}" ;;
    arn:aws:cloudwatch:*) check aws cloudwatch get-metric-stream --region "$REGION" --name "${a##*/}" ;;
    arn:aws:cloudtrail:*) check aws cloudtrail get-trail --region "$REGION" --name "$a" ;;
    arn:aws:cloudformation:*)
      check aws cloudformation describe-stacks --region "$REGION" --stack-name "$a" --query 'Stacks[0].StackStatus' --output text; rc=$?
      [[ $rc -ne 0 ]] && return $rc
      [[ "$CHECK_OUT" == "DELETE_COMPLETE" ]] && return 1 || return 0 ;;
    *) return 0 ;;   # unknown type: report it
  esac
}

# Anything still tagged for this run (ignores KMS keys pending deletion)
leftovers() {
  local run="$1" a n=0 arns rc
  if ! arns=$(tagged_arns "$run"); then
    lookup_failed "tagging API for run ${run} (verify)"
    LEFT=0; return
  fi
  for a in $arns; do
    exists "$a"; rc=$?
    [[ $rc -eq 1 ]] && continue
    [[ $rc -eq 2 ]] && echo "LEFTOVER? (could not check) $(cut -d: -f3 <<<"$a") $(short "${a//\//:}")" \
                    || echo "LEFTOVER $(cut -d: -f3 <<<"$a") $(short "${a//\//:}")"
    n=$((n + 1))
  done
  local g sn t
  if [[ -n "${RUN_ARNS:-}" ]]; then
    local scheds
    if scheds=$(aws scheduler list-schedules --region "$REGION" --query 'Schedules[].[GroupName,Name]' --output text 2>&1); then
      while read -r g sn; do
        [[ -z "$sn" ]] && continue
        listing t "scheduler get-schedule $g/$sn (verify)" aws scheduler get-schedule --region "$REGION" --group-name "$g" --name "$sn" --query Target.Arn --output text
        [[ -n "$t" ]] && grep -qxF "$t" <<<"$RUN_ARNS" && { echo "LEFTOVER scheduler schedule $g/$sn"; n=$((n + 1)); }
      done <<<"$scheds"
    else
      lookup_failed "scheduler list-schedules (verify): $(tail -n1 <<<"$scheds")"
    fi
    # Config delivery channel still writing to one of this run's buckets
    # (untaggable; only one recorder per region, so it blocks later runs)
    local ch b chans
    if listing chans "configservice describe-delivery-channels (verify)" aws configservice describe-delivery-channels --region "$REGION" --query 'DeliveryChannels[].[name,s3BucketName]' --output text; then
      while read -r ch b; do
        [[ -z "$ch" ]] && continue
        grep -qxF "arn:aws:s3:::${b}" <<<"$RUN_ARNS" && { echo "LEFTOVER Config delivery channel $ch"; n=$((n + 1)); }
      done <<<"$chans"
    fi
  fi
  local kind id r
  load_iam_list
  while read -r kind id r; do
    [[ "$r" == "$run" ]] || continue
    if [[ "$kind" == role ]]; then check aws iam get-role --role-name "$id"; rc=$?
    else check aws iam get-policy --policy-arn "$id"; rc=$?; fi
    [[ $rc -eq 1 ]] && continue
    echo "LEFTOVER iam ${kind} ${id##*/}"; n=$((n + 1))
  done <<<"$IAM_LIST"
  LEFT=$n
}

# Load IAM_LIST from iam_tagged, counting lookup errors.
load_iam_list() {
  local raw
  raw=$(iam_tagged)
  while read -r line; do
    [[ "$line" == ERROR* ]] && lookup_failed "${line#ERROR }"
  done <<<"$raw"
  IAM_LIST=$(grep -v '^ERROR' <<<"$raw" || true)
}

is_active() {
  local s
  s=$(gh run view "$1" --repo "$REPO" --json status --jq '.status' 2>/dev/null || echo unknown)
  RUN_STATUS="$s"
  [[ "$s" == "in_progress" || "$s" == "queued" || "$s" == "waiting" || "$s" == "pending" || "$s" == "unknown" ]]
}

# ---- main -------------------------------------------------------------------

if [[ "$MODE" == run ]]; then
  IAM_LOOKBACK_DAYS="${IAM_LOOKBACK_DAYS:-2}"
  load_iam_list
  cleanup_run "$RUN_ID"
  if ! $DRY_RUN; then
    sleep 20   # tagging API is eventually consistent
    echo "=== verify run ${RUN_ID}"
    LEFT=0; leftovers "$RUN_ID"
    echo "leftovers: ${LEFT}, failed deletes: ${FAILURES}, lookup errors: ${LOOKUP_ERRORS}"
    [[ $LEFT -eq 0 && $FAILURES -eq 0 && $LOOKUP_ERRORS -eq 0 ]] || exit 1
  elif [[ $LOOKUP_ERRORS -gt 0 ]]; then
    echo "lookup errors: ${LOOKUP_ERRORS}"; exit 1
  fi
else
  IAM_LOOKBACK_DAYS="${IAM_LOOKBACK_DAYS:-90}"
  : "${REPO:?REPO must be set for --orphans}"
  load_iam_list
  if ! tagged_runs=$(aws resourcegroupstaggingapi get-resources --region "$REGION" \
        --tag-filters "Key=${CI_TAG_KEY},Values=true" \
        --query "ResourceTagMappingList[].Tags[?Key=='${RUN_TAG_KEY}'].Value[]" --output text 2>&1); then
    lookup_failed "tagging API (orphan run list): $(tail -n1 <<<"$tagged_runs")"
    tagged_runs=""
  fi
  runs=$( { tr '\t' '\n' <<<"$tagged_runs"; awk '{print $3}' <<<"$IAM_LIST"; } | grep -E '^[0-9]+$' | sort -u)
  cleaned=""
  for r in $runs; do
    if is_active "$r"; then
      if [[ "$RUN_STATUS" == unknown ]]; then
        echo "::warning::run $r status unknown (GitHub API error, no access, or run deleted) - kept, not cleaned"
        UNKNOWN_RUNS=$((UNKNOWN_RUNS + 1))
      else
        echo "SKIP run $r (${RUN_STATUS})"
      fi
      continue
    fi
    cleanup_run "$r"
    cleaned+=" $r"
  done
  total_left=0
  if ! $DRY_RUN && [[ -n "${cleaned// /}" ]]; then
    sleep 20   # tagging API is eventually consistent
    for r in $cleaned; do
      echo "=== verify run ${r}"
      RUN_ARNS=$(cat "$WORK_DIR/arns.$r" 2>/dev/null || true)
      LEFT=0; leftovers "$r"
      total_left=$((total_left + LEFT))
    done
  fi
  [[ -z "$runs" && $LOOKUP_ERRORS -eq 0 ]] && echo "No tagged CI resources found"
  echo "leftovers: ${total_left}, failed deletes: ${FAILURES}, lookup errors: ${LOOKUP_ERRORS}, runs with unknown status: ${UNKNOWN_RUNS}"
  [[ $total_left -eq 0 && $FAILURES -eq 0 && $LOOKUP_ERRORS -eq 0 && $UNKNOWN_RUNS -eq 0 ]] || exit 1
fi
