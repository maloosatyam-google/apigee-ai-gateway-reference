# -----------------------------------------------------------------------------
# Core Project & Apigee X Configuration
# -----------------------------------------------------------------------------
variable "project_id" {
  description = "Google Cloud project ID. The Apigee organization is created with the same name."
  type        = string
}

variable "region" {
  description = "GCP region for the Apigee instance, Analytics, and PSC networking (e.g., asia-southeast1, us-central1)."
  type        = string
  default     = "asia-southeast1"
  validation {
    condition     = !can(regex("-[a-z]$", var.region))
    error_message = "region must be a GCP region (e.g., asia-southeast1), not a zone (e.g., asia-southeast1-a)."
  }
}

variable "billing_type" {
  description = "Apigee billing type: PAYG (Pay-as-you-go) or SUBSCRIPTION."
  type        = string
  default     = "PAYG"
  validation {
    condition     = contains(["PAYG", "SUBSCRIPTION"], var.billing_type)
    error_message = "billing_type must be PAYG or SUBSCRIPTION."
  }
}

variable "environments" {
  description = "Apigee environments to create. Defaults to PAYG INTERMEDIATE environments 'dev' and 'prod' with Analytics enabled."
  type = map(object({
    type         = optional(string, "INTERMEDIATE")
    analytics    = optional(bool, true)
    envgroup     = optional(string)
    display_name = optional(string)
    description  = optional(string)
  }))
  default = {
    dev  = {}
    prod = {}
  }
  validation {
    condition     = alltrue([for e in values(var.environments) : contains(["BASE", "INTERMEDIATE", "COMPREHENSIVE"], e.type)])
    error_message = "environment type must be BASE, INTERMEDIATE, or COMPREHENSIVE."
  }
}

# -----------------------------------------------------------------------------
# Northbound Routing (PSC + Global External HTTPS Load Balancer)
# -----------------------------------------------------------------------------
variable "routing" {
  description = "Northbound access: external (PSC + global external HTTPS LB + nip.io), internal (PSC endpoint), or none."
  type        = string
  default     = "external"
  validation {
    condition     = contains(["external", "internal", "none"], var.routing)
    error_message = "routing must be external, internal, or none."
  }
}

variable "envgroup_hostnames" {
  description = "Optional custom hostnames per envgroup. When empty and routing='external', uses <group>.<lb-ip-dashed>.nip.io."
  type        = map(list(string))
  default     = {}
}

variable "lb_name_prefix" {
  description = "Prefix for load balancer and PSC networking resource names."
  type        = string
  default     = "apigee"
}

variable "psc_subnet_cidr" {
  description = "CIDR range for the dedicated PSC consumer subnetwork."
  type        = string
  default     = "10.0.0.0/28"
}
