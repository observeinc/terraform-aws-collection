resource "random_pet" "run" {}

module "observe_collection" {
  #source           = "github.com/observeinc/terraform-aws-collection"
  source           = "../../"
  name             = random_pet.run.id
  observe_customer = var.observe_customer
  observe_token    = var.observe_token
  observe_domain   = var.observe_domain
  tags             = { "ci-run-id" = var.test_run_id }

  cloudtrail_is_multi_region_trail = var.cloudtrail_is_multi_region_trail
}
