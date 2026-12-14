# CI role for integration tests

IAM role `obs-tf-aws-collection-gha-ci`, assumed by GitHub Actions (OIDC) in
`tests-integration.yaml`, `cleanup-after-tests.yaml` and
`cleanup-orphaned-resources.yaml`. Separate from
`infrastructure/` (which manages the `update-deps` role).

- `trust-policy.json`: `StringEquals` on the OIDC `sub` for the two GitHub
  Environments of this repository only (no wildcards). A job only gets this
  `sub` when it references the environment, so every AWS job must set
  `environment:`.
- `policy.json` (inline policy `ci-least-privilege`): the services the tests
  use, locked to eu-west-2. IAM roles/policies can only be created with, and
  changed or deleted when they carry, the tag `obs-tf-aws-collection-ci=true`
  (set by `default_tags` in every `*.tftest.hcl`). The role cannot change itself
  and cannot pass sensitive account roles. Account-level S3 settings (public
  access block, Storage Lens, Multi-Region Access Points, Access Grants, Batch
  Operations) are denied despite `s3:*`.
- The role ARN goes into the repository secret `AWS_CI_ROLE_ARN`.
- Manual (`workflow_dispatch`) runs only work from `main`. Runs from other
  branches are blocked by the `aws-ci-main` branch rule. To test from a branch,
  open a pull request.

## GitHub Environments

Create both in the repository settings (Settings > Environments) before
changing the trust policy:

| Environment | Used by | Protection |
|---|---|---|
| `aws-ci-pr` | `pull_request` runs of `tests-integration.yaml` | Required reviewers; prevent self-review; deployment branches: no restriction |
| `aws-ci-main` | scheduled, manual and called runs, `cleanup-after-tests.yaml` and `cleanup-orphaned-resources.yaml` | No reviewers; deployment branches: `main` only |

PR code is not reviewed yet, so a reviewer approves each PR run before it gets
AWS access. Scheduled and manual runs only run code already merged to `main`.

Cleanup of a PR run happens in `cleanup-after-tests.yaml`, triggered by
`workflow_run` when the test run finishes. It always uses the copy on `main`,
so PR code can't change it, and it needs no second approval. It deletes by
default; set the repository variable `CI_CLEANUP_AFTER_TESTS_DRY_RUN` to `true`
to only list what it would delete. It skips a run that is active again (a
re-run reuses the run ID). The nightly `cleanup-orphaned-resources.yaml`
sweep is the backstop.

`ACCOUNT_ID` in the JSON files is a placeholder, filled in from your own AWS
session when you run the commands. No state, credentials or account IDs are
stored in this repository.

## Create

Run with an admin session in the CI account:

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
cd infrastructure/ci-role

aws iam create-role \
  --role-name obs-tf-aws-collection-gha-ci \
  --description "Observe by Snowflake - GitHub Actions OIDC role for observeinc/terraform-aws-collection integration tests. Least privilege, eu-west-2 only." \
  --max-session-duration 3600 \
  --tags Key=Principal,Value="GitHub Actions" Key=Repository,Value=observeinc/terraform-aws-collection \
  --assume-role-policy-document "$(sed "s/ACCOUNT_ID/${ACCOUNT_ID}/g" trust-policy.json)"

aws iam put-role-policy \
  --role-name obs-tf-aws-collection-gha-ci \
  --policy-name ci-least-privilege \
  --policy-document "$(sed "s/ACCOUNT_ID/${ACCOUNT_ID}/g" policy.json)"
```

Do not add the `obs-tf-aws-collection-ci` tag to this role: CI may change any
role that carries it.

## Update

Edit the JSON file in a pull request, then after merge:

```bash
aws iam update-assume-role-policy --role-name obs-tf-aws-collection-gha-ci \
  --policy-document "$(sed "s/ACCOUNT_ID/${ACCOUNT_ID}/g" trust-policy.json)"
aws iam put-role-policy --role-name obs-tf-aws-collection-gha-ci \
  --policy-name ci-least-privilege \
  --policy-document "$(sed "s/ACCOUNT_ID/${ACCOUNT_ID}/g" policy.json)"
```

## Check that AWS matches this directory

```bash
diff <(aws iam get-role-policy --role-name obs-tf-aws-collection-gha-ci \
        --policy-name ci-least-privilege --query PolicyDocument --output json | jq -S .) \
     <(sed "s/ACCOUNT_ID/${ACCOUNT_ID}/g" policy.json | jq -S .) && echo "policy matches"
diff <(aws iam get-role --role-name obs-tf-aws-collection-gha-ci \
        --query Role.AssumeRolePolicyDocument --output json | jq -S .) \
     <(sed "s/ACCOUNT_ID/${ACCOUNT_ID}/g" trust-policy.json | jq -S .) && echo "trust matches"
```
