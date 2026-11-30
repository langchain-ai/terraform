# The AWS and azurerm rulesets at the versions the aws and azure modules pin, for hosts/aws and hosts/azure;
# the bundled Terraform rules for the rest (scripts/check.sh reads modules/<provider>/.tflint.hcl).
plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "aws" {
  enabled = true
  version = "0.38.0"
  source  = "github.com/terraform-linters/tflint-ruleset-aws"
}

plugin "azurerm" {
  enabled = true
  version = "0.28.0"
  source  = "github.com/terraform-linters/tflint-ruleset-azurerm"
}
