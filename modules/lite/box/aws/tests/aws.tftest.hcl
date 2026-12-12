# The AWS host from the install's host_request: the instance it asks for, its data volume, ssh from the
# operator only, the web ports only for the access modes that serve LangSmith on the address. No AWS
# credentials: every call is mocked.

mock_provider "aws" {
  mock_data "aws_ami" {
    defaults = { id = "ami-0123456789abcdef0" }
  }
  mock_data "aws_ec2_instance_type_offerings" {
    defaults = { locations = ["us-east-1d", "us-east-1b"] }
  }
  mock_data "aws_subnet" {
    defaults = { id = "subnet-0fedcba9876543210", vpc_id = "vpc-0fedcba9876543210", availability_zone = "us-east-1c" }
  }
  mock_resource "aws_vpc" {
    defaults = { id = "vpc-0123456789abcdef0" }
  }
  mock_resource "aws_subnet" {
    defaults = { id = "subnet-0123456789abcdef0" }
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
    admin_cidrs    = ["203.0.113.7/32"]
    web_ports      = [], access_cidrs = ["0.0.0.0/0"]
  }
}

run "the_instance_is_the_one_asked_for_and_reached_as_ubuntu" {
  command = apply
  assert {
    condition     = output.instance_type == "r7i.xlarge" && output.host.user == "ubuntu" && output.host.id == output.instance_id && startswith(nonsensitive(output.login_key), "-----BEGIN OPENSSH PRIVATE KEY-----")
    error_message = "the instance should be the type asked for, reached as ubuntu, named by its id for make up to read its host key."
  }
  assert {
    condition     = aws_instance.this.user_data == null && !can(output.host.host_key)
    error_message = "no host key is made here or sent in user data: the instance makes its own, and make up reads it from the console."
  }
  assert {
    condition     = output.host.data_devices == ["/dev/disk/by-id/*vol0123456789abcdef0*"]
    error_message = "the data volume should be found by its id in the NVMe device's by-id link."
  }
  assert {
    condition     = aws_ebs_volume.data.type == "io2" && aws_ebs_volume.data.iops == 3000 && aws_ebs_volume.data.encrypted
    error_message = "the data volume should be encrypted io2 at the IOPS asked for: on gp3 a sync's latency held SmithDB's flushes back."
  }
}

run "an_offering_change_keeps_the_subnet_and_data_volume_in_their_zone" {
  command = plan
  override_data {
    target = data.aws_ec2_instance_type_offerings.zones[0]
    values = { locations = ["us-east-1d"] }
  }
  variables {
    request = {
      cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r8i.xlarge", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = []
    }
  }
  assert {
    condition     = tolist(data.aws_ec2_instance_type_offerings.zones[0].locations) == tolist(["us-east-1d"]) && aws_subnet.this[0].availability_zone == "us-east-1b" && aws_ebs_volume.data.availability_zone == "us-east-1b"
    error_message = "A change to the instance type's available zones must not move the subnet or its data disk."
  }
}

run "snapshots_run_as_the_account_s_default_dlm_role" {
  command = plan
  assert {
    condition     = data.aws_iam_role.dlm[0].name == "AWSDataLifecycleManagerDefaultRole" && aws_dlm_lifecycle_policy.snapshots[0].execution_role_arn == "arn:aws:iam::123456789012:role/AWSDataLifecycleManagerDefaultRole"
    error_message = "DLM must run as the account's default role, not a role the operator made."
  }
  assert {
    condition = alltrue(flatten([for s in flatten([for f in fileset(path.module, "iam-policy-*.json") : jsondecode(file("${path.module}/${f}")).Statement]) : [
      for a in flatten([s.Action]) : !startswith(lower(a), "iam:") || contains(["iam:GetRole", "iam:PassRole"], a)
    ]]))
    error_message = "The operator must not create roles, change their trust, or attach policies."
  }
  assert {
    condition = alltrue([for s in flatten([for f in fileset(path.module, "iam-policy-*.json") : jsondecode(file("${path.module}/${f}")).Statement]) :
      s.Resource == "arn:aws:iam::*:role/*AWSDataLifecycleManagerDefaultRole" && try(s.Condition.StringEquals["iam:PassedToService"], "") == "dlm.amazonaws.com"
      if contains(flatten([s.Action]), "iam:PassRole")
    ])
    error_message = "Only the default DLM role may be passed, and only to DLM."
  }
}

run "the_operator_policy_matches_the_box_tag_on_create_and_modify" {
  command = plan
  assert {
    condition = alltrue([for statement in flatten([for f in fileset(path.module, "iam-policy-*.json") : jsondecode(file("${path.module}/${f}")).Statement]) :
      try(statement.Condition.StringEquals["aws:RequestTag/langsmith-lite"], statement.Condition.StringEquals["aws:ResourceTag/langsmith-lite"], null) == "$${aws:PrincipalTag/langsmith-lite}"
      if contains(["AwsInstanceRun", "TagOnCreate", "AwsInstance", "AwsEbsVolume", "AwsEbsSnapshot", "AwsVpcSecurityGroupIngressRule", "AwsVpcSecurityGroupEgressRule", "AwsDlmCreate", "AwsDlmLifecyclePolicy", "TagLite"], statement.Sid)
    ])
    error_message = "Creates and changes must match the operator principal's langsmith-lite tag, not just require tag presence."
  }
  assert {
    condition = alltrue([for statement in flatten([for f in fileset(path.module, "iam-policy-*.json") : jsondecode(file("${path.module}/${f}")).Statement]) :
      try(statement.Condition["ForAllValues:StringNotEqualsIgnoreCase"]["aws:TagKeys"], null) == "langsmith-lite"
      if contains(flatten([statement.Action]), "ec2:DeleteTags") || contains(flatten([statement.Action]), "dlm:UntagResource")
    ])
    error_message = "Tag updates must not let the operator transfer ownership of an existing resource."
  }
}

run "snapshots_disabled_need_no_role" {
  command = plan
  variables {
    request = {
      cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r7i.xlarge", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 0, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = ["0.0.0.0/0"]
    }
  }
  assert {
    condition     = length(data.aws_iam_role.dlm) == 0 && length(aws_dlm_lifecycle_policy.snapshots) == 0
    error_message = "Disabling snapshots must not look up a role or create a DLM policy."
  }
}

# No subnet named: a network of its own, in the first zone that offers the instance type, and the data
# volume beside it.
run "without_a_subnet_the_box_makes_its_own_network" {
  command = plan
  assert {
    condition     = length(aws_vpc.this) == 1 && aws_subnet.this[0].availability_zone == "us-east-1b" && aws_ebs_volume.data.availability_zone == "us-east-1b"
    error_message = "with no subnet_id the box should make its own VPC and subnet in an offered zone, its volume in the same zone."
  }
}

run "a_named_subnet_is_used_and_no_network_is_made" {
  command = plan
  variables {
    request = {
      cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r7i.xlarge", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = "subnet-0fedcba9876543210"
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = ["0.0.0.0/0"]
    }
  }
  assert {
    condition     = length(aws_vpc.this) == 0 && aws_network_interface.this.subnet_id == "subnet-0fedcba9876543210" && aws_ebs_volume.data.availability_zone == "us-east-1c"
    error_message = "a named subnet should hold the box, with no network of its own."
  }
}

# EC2 refuses a rule description with any character outside its set; an apostrophe failed a dns box's port 80.
run "every_rule_description_is_one_ec2_accepts" {
  command = plan
  variables {
    request = {
      cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r7i.xlarge", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [80, 443], access_cidrs = ["0.0.0.0/0"]
    }
  }
  assert {
    condition     = alltrue([for r in values(aws_vpc_security_group_ingress_rule.web) : can(regex("^[a-zA-Z0-9. _:/()#,@\\[\\]+=&;{}!$*-]*$", r.description))])
    error_message = "a security group rule's description has a character EC2 refuses."
  }
}

# An experiment's sender: beside the box, ssh from the operator alone, and the box admits its ssh and nothing
# else of it. Without one asked for, nothing of it is made.
run "an_experiment_s_sender_sits_beside_the_box_and_reaches_it_on_ssh_alone" {
  command = plan
  variables {
    request = {
      cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r7i.xlarge", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = ["0.0.0.0/0"], sender_instance_type = "c7i.xlarge"
    }
  }
  assert {
    condition     = aws_instance.sender[0].instance_type == "c7i.xlarge" && length(aws_eip.sender) == 1 && keys(aws_vpc_security_group_ingress_rule.sender_ssh) == ["203.0.113.7/32"]
    error_message = "the sender should be its own instance with a public address, ssh only from the operator."
  }
  assert {
    condition     = aws_vpc_security_group_ingress_rule.box_from_sender[0].from_port == 22 && aws_vpc_security_group_ingress_rule.box_from_sender[0].to_port == 22
    error_message = "the box should admit the sender on ssh alone."
  }
}

run "no_sender_without_an_experiment" {
  command = plan
  assert {
    condition     = length(aws_instance.sender) == 0 && length(aws_vpc_security_group_ingress_rule.box_from_sender) == 0 && output.sender == null
    error_message = "a plain install should make no sender."
  }
}

run "localhost_opens_only_ssh" {
  command = plan
  assert {
    condition     = length(output.web_rules) == 0 && output.ssh_rules == ["203.0.113.7/32"]
    error_message = "localhost should open ssh from admin_cidrs and nothing else."
  }
}

run "dns_opens_80_publicly_and_limits_443_to_access_cidrs" {
  command = plan
  variables {
    request = {
      cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r7i.xlarge", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [80, 443], access_cidrs = ["198.51.100.0/24", "203.0.113.0/24"]
    }
  }
  assert {
    condition     = toset(output.web_rules) == toset(["80-0.0.0.0/0", "443-198.51.100.0/24", "443-203.0.113.0/24"])
    error_message = "dns should open 80 for Let's Encrypt but limit 443 to access_cidrs."
  }
}

run "ip_opens_only_443_to_access_cidrs" {
  command = plan
  variables {
    request = {
      cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r7i.xlarge", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [443], access_cidrs = ["198.51.100.0/24"]
    }
  }
  assert {
    condition     = toset(output.web_rules) == toset(["443-198.51.100.0/24"])
    error_message = "ip should not open any port besides 443, limited to access_cidrs."
  }
}

run "an_azure_request_is_refused_here" {
  command = plan
  variables {
    request = {
      cloud          = "azure", name = "lite-test", region = "eastus", instance_type = "Standard_E4s_v5", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = []
    }
  }
  expect_failures = [var.request]
}

# The instance launches with an interface the box made in its own subnet and security group, never one the
# launch makes: the policy lets a launch use only an interface carrying the install's tag.
run "the_box_launches_with_its_own_network_interface" {
  command = plan
  assert {
    condition     = aws_network_interface.this.subnet_id == aws_subnet.this[0].id && one(aws_instance.this.primary_network_interface).network_interface_id == aws_network_interface.this.id
    error_message = "the box should launch with its own network interface, in its own subnet."
  }
}

# The domain's A record, made with the machine at its address (dns_zone).
run "the_domain_points_at_the_box_when_its_zone_is_named" {
  command = plan
  variables {
    request = merge(var.request, { dns = { zone = "Z0303508EXAMPLE", name = "lite.example.com" } })
  }
  assert {
    condition     = aws_route53_record.domain[0].zone_id == "Z0303508EXAMPLE" && aws_route53_record.domain[0].name == "lite.example.com" && aws_route53_record.domain[0].type == "A" && aws_route53_record.domain[0].allow_overwrite
    error_message = "with a zone named, the box should own its domain's A record in it."
  }
}

run "no_record_without_a_zone" {
  command = plan
  assert {
    condition     = length(aws_route53_record.domain) == 0
    error_message = "without dns_zone the record is the operator's."
  }
}
