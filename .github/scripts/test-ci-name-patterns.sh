#!/usr/bin/env bash
# Table test for ci-name-patterns.sh. Run in CI on every PR.
set -uo pipefail
. "$(dirname "$0")/ci-name-patterns.sh"
fail=0
check() { # check <regex> <name> <expect: match|nomatch>
  if grep -qE "$1" <<<"$2"; then got=match; else got=nomatch; fi
  [[ "$got" == "$3" ]] || { echo "FAIL: '$2' expected $3, got $got"; fail=1; }
}
for n in /aws/lambda/tac-47755271157-forwarder-kms \
         /aws/firehose/tac-47755271157-logwriter-auto-subscription \
         /aws/lambda/creative-sparrow-a8e7be812f106f5ff4977af459cc8a397 \
         /aws/lambda/grateful-hermit-8a48739b7aae8f5bfcdce505bbf260666d-logwriter \
         /aws/firehose/next-thrush-ff2e23ae33855c520f0d; do check "$CI_LOG_GROUP_RE" "$n" match; done
for n in /aws/lambda/order-processor /aws/firehose/log-archive /aws/lambda/glowing-mallard \
         /aws/lambda/payments-api-v2 /aws/lambda/tac-forwarder /aws/lambda/creative-sparrow-1234567 \
         /aws/lambda/Creative-Sparrow-a8e7be812f106f5f /aws/eks/astro-shop/cluster \
         /aws/lambda/creative-sparrow-a8e7be812f106f5f/extra /test/x/group-a; do check "$CI_LOG_GROUP_RE" "$n" nomatch; done
for n in tac-47762323203-logwriter-auto-subscr-454393d513665388a5cd44a3fa \
         grateful-hermit-8a48739b7aae8f5bfcdce-e0dae8edf81c17add447affc9d; do check "$CI_SCHEDULE_RE" "$n" match; done
for n in nightly-backup order-sync weekly-report-v2; do check "$CI_SCHEDULE_RE" "$n" nomatch; done
[[ $fail -eq 0 ]] && echo "name pattern tests passed"
exit $fail
