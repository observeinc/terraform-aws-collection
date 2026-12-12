# Name shapes the integration tests generate. Sourced by the cleanup scripts and
# checked by test-ci-name-patterns.sh, so a later edit can't silently widen them.
#   tac-<run id>-...           examples/*        (test_run_id)
#   <word>-<word>-<hex{8,}>... modules/*/tests   (testing/setup: random_pet + random_id)
# Bare <word>-<word> (examples/simple random_pet) is deliberately NOT matched:
# it cannot be told apart from real names such as order-processor.
CI_NAME_RE='(tac-[0-9]+-[a-z0-9-]+|[a-z]+-[a-z]+-[0-9a-f]{8,}[a-z0-9-]*)'
CI_LOG_GROUP_RE="^/aws/(lambda|firehose)/${CI_NAME_RE}\$"
CI_SCHEDULE_RE="^${CI_NAME_RE}\$"
