variable "observe_customer" {
  description = "Observe Customer ID"
  type        = string
}

variable "observe_token" {
  description = "Observe token"
  type        = string
}

variable "observe_domain" {
  description = "Observe domain"
  type        = string
  default     = null
}

variable "test_run_id" {
  description = "CI run ID used to tag resources for orphan detection and cleanup."
  type        = string
  default     = "local"
}

variable "cloudtrail_is_multi_region_trail" {
  description = "Whether the CloudTrail trail records all regions. CI sets false to stay in the test region."
  type        = bool
  default     = true
}
