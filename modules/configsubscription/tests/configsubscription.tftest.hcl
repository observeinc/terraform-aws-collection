# CI tags (OIDC test only). ci-run-id lets the cleanup jobs find this run's
# resources; set via TF_VAR_ci_run_id=github.run_id, "local" otherwise.
variable "ci_run_id" {
  type    = string
  default = "local"
}

provider "aws" {
  default_tags {
    tags = {
      "aayoubi-test-ci-oidc" = "true"
      "ci-run-id"            = var.ci_run_id
    }
  }
}

run "setup" {
  module {
    source = "../testing/setup"
  }

  variables {
    id_length = 50
  }
}

run "create_sqs" {
  module {
    source = "../testing/sqs_queue"
  }

  variables {
    setup = run.setup
  }
}

run "install" {
  variables {
    name_prefix = run.setup.short
    target_arn  = run.create_sqs.queue.arn
  }
}
