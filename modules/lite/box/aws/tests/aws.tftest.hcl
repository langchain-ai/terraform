# The AWS host from the install's host_request: the instance it asks for, its data volume, ssh from the
# operator only, the web ports only for the access modes that serve LangSmith on the address. No AWS
# credentials: every call is mocked.

mock_provider "aws" {
  mock_data "aws_ami" {
    defaults = { id = "ami-0123456789abcdef0" }
  }
  mock_data "aws_subnets" {
    defaults = { ids = ["subnet-0123456789abcdef0"] }
  }
  mock_data "aws_subnet" {
    defaults = { id = "subnet-0123456789abcdef0", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1a" }
  }
  mock_data "aws_vpc" {
    defaults = { id = "vpc-0123456789abcdef0" }
  }
  mock_data "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/AWSDataLifecycleManagerDefaultRole" }
  }
  mock_resource "aws_ebs_volume" {
    defaults = { id = "vol-0123456789abcdef0" }
  }
}

variables {
  request = {
    cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r7i.xlarge", arch = "amd64"
    system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
    ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIQjnXb1N5NHNrIyNHlx0TTQ8T7GDO6/JO7tP7zP7H72 test", admin_cidrs = ["203.0.113.7/32"]
    web_ports      = [], access_cidrs = ["0.0.0.0/0"]
  }
}

run "the_instance_is_the_one_asked_for_and_reached_as_ubuntu" {
  command = apply
  assert {
    condition     = output.instance_type == "r7i.xlarge" && output.host.user == "ubuntu" && startswith(output.host.host_key, "ssh-ed25519 ")
    error_message = "the instance should be the type asked for, reached as ubuntu with its generated host key."
  }
  assert {
    condition     = output.host.data_devices == ["/dev/disk/by-id/*vol0123456789abcdef0*"]
    error_message = "the data volume should be found by its id in the NVMe device's by-id link."
  }
}

# The operator makes no role: snapshots run as the account's default DLM role, which an administrator makes
# once (terraform#609, David Cisneros).
run "snapshots_run_as_the_account_s_default_dlm_role" {
  command = plan
  assert {
    condition     = data.aws_iam_role.dlm[0].name == "AWSDataLifecycleManagerDefaultRole" && aws_dlm_lifecycle_policy.snapshots[0].execution_role_arn == "arn:aws:iam::123456789012:role/AWSDataLifecycleManagerDefaultRole"
    error_message = "DLM must run as the account's default role, not a role the operator made."
  }
  assert {
    condition = alltrue(flatten([for s in jsondecode(file("${path.module}/iam-policy.json")).Statement : [
      for a in flatten([s.Action]) : !startswith(lower(a), "iam:") || contains(["iam:GetRole", "iam:PassRole"], a)
    ]]))
    error_message = "The operator must not create roles, change their trust, or attach policies."
  }
  assert {
    condition = alltrue([for s in jsondecode(file("${path.module}/iam-policy.json")).Statement :
      s.Resource == "arn:aws:iam::*:role/*AWSDataLifecycleManagerDefaultRole" && try(s.Condition.StringEquals["iam:PassedToService"], "") == "dlm.amazonaws.com"
      if contains(flatten([s.Action]), "iam:PassRole")
    ])
    error_message = "Only the default DLM role may be passed, and only to DLM."
  }
}

run "snapshots_disabled_need_no_role" {
  command = plan
  variables {
    request = {
      cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r7i.xlarge", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 0, subnet_id = ""
      ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIQjnXb1N5NHNrIyNHlx0TTQ8T7GDO6/JO7tP7zP7H72 test", admin_cidrs = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = ["0.0.0.0/0"]
    }
  }
  assert {
    condition     = length(data.aws_iam_role.dlm) == 0 && length(aws_dlm_lifecycle_policy.snapshots) == 0
    error_message = "Disabling snapshots must not look up a role or create a DLM policy."
  }
}

run "localhost_opens_only_ssh" {
  command = plan
  assert {
    condition     = length(output.web_rules) == 0 && output.ssh_rules == ["203.0.113.7/32"]
    error_message = "localhost should open ssh from admin_cidrs and nothing else."
  }
}

run "dns_opens_80_and_443_to_access_cidrs" {
  command = plan
  variables {
    request = {
      cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r7i.xlarge", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIQjnXb1N5NHNrIyNHlx0TTQ8T7GDO6/JO7tP7zP7H72 test", admin_cidrs = ["203.0.113.7/32"]
      web_ports      = [80, 443], access_cidrs = ["0.0.0.0/0"]
    }
  }
  assert {
    condition     = toset(output.web_rules) == toset(["80-0.0.0.0/0", "443-0.0.0.0/0"])
    error_message = "dns should open 80 (redirect and Let's Encrypt) and 443."
  }
}

run "an_azure_request_is_refused_here" {
  command = plan
  variables {
    request = {
      cloud          = "azure", name = "lite-test", region = "eastus", instance_type = "Standard_E4s_v5", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIQjnXb1N5NHNrIyNHlx0TTQ8T7GDO6/JO7tP7zP7H72 test", admin_cidrs = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = []
    }
  }
  expect_failures = [var.request]
}
