output "apigee_org" {
  description = "Apigee organization name."
  value       = google_apigee_organization.org.name
}

output "apigee_instance" {
  description = "Apigee runtime instance name."
  value       = google_apigee_instance.instance.name
}

output "environment_hosts" {
  description = "Primary hostname per Apigee environment."
  value       = { for env, grp in local.env_group_of : env => local.hostnames[grp][0] }
}

output "ingress_ip" {
  description = "External Load Balancer IP (routing=external) or internal PSC IP (routing=internal)."
  value       = local.lb_ip
}
