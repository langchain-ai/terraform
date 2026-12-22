# Keep tag composition independent of provider and Git access. The caller
# supplies a deployment identifier when it doesn't have a branch name.
variable "name_prefix" {
  type = string
}

variable "environment" {
  type = string
}

variable "branch" {
  type = string
}

variable "owner" {
  type = string
}

variable "cost_center" {
  type    = string
  default = ""
}

variable "product" {
  type    = string
  default = ""
}

variable "tags" {
  type    = map(string)
  default = {}
}

output "tags" {
  description = "Common deployment tags, with caller-supplied tags taking precedence."
  value = tomap(merge(
    {
      app         = "langsmith"
      branch      = var.branch
      environment = var.environment
      managed-by  = "terraform"
      name-prefix = var.name_prefix
      owner       = var.owner
    },
    var.cost_center != "" ? { "cost-center" = var.cost_center } : {},
    var.product != "" ? { product = var.product } : {},
    var.tags,
  ))
}
