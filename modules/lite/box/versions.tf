#------------------------------------------------------------------------------
# Terraform for a box. No provider here signs in anywhere: a provider's machine is box/<cloud>'s own
# Terraform (hosts.tf says why), and the box installs itself from the bundle, so the laptop never talks to
# its Kubernetes API from Terraform.
#------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.11.0"
}
