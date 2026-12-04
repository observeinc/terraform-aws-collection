# CI test tag (OIDC test only)
provider "aws" {
  default_tags {
    tags = {
      "aayoubi-test-ci-oidc" = "true"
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

run "create_bucket" {
  module {
    source = "../testing/s3_bucket"
  }

  variables {
    setup = run.setup
  }
}

run "install" {
  variables {
    name = run.setup.id
    destination = {
      arn    = run.create_bucket.access_point.arn
      bucket = run.create_bucket.access_point.alias
      prefix = ""
    }

    configsubscription = {
      delivery_bucket_name = run.create_bucket.access_point.bucket
    }

    config = {
      include_resource_types = ["*"]
    }

    logwriter = {
      log_group_name_patterns         = ["*"]
      exclude_log_group_name_patterns = ["^/aws/elasticbeanstalk"]
      lambda_timeout                  = 600
    }

    metricstream = {
      include_filters = [
        {
          namespace = "AWS/RDS"
        }
      ]
    }
  }
}
