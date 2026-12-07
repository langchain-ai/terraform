# cloud = aws, azure or gcp, the install's side: the machine it asks hosts/<cloud> for (host_request), the data
# on a disk of its own with daily snapshots, the cost, and the box reached as hosts/<cloud> says. The
# machine itself is hosts/<cloud>'s Terraform and is tested there. No cloud credentials: this root has
# no cloud provider.

variables {
  cloud                 = "aws"
  admin_cidrs           = ["203.0.113.7/32"]
  langsmith_license_key = "test"
  resolved = {
    charts       = { langsmith = "0.18.2", "mission-control" = "1.2.10", prometheus = "30.0.0", grafana = "14.5.0", "redis-exporter" = "6.38.0", "postgres-exporter" = "8.3.0", datastores = "0.6.0-test" }
    app_versions = { "mission-control" = "1.2.10" }
  }
  lite = { size = "s" }
}

run "each_preset_asks_for_its_instance_on_each_provider" {
  command = plan
  assert {
    condition     = output.host_request.instance_type == "r7i.xlarge" && output.host_request.region == "us-east-1" && output.host_request.arch == "amd64"
    error_message = "box s on AWS should ask for r7i.xlarge (4 vCPU, 32 GiB) in us-east-1."
  }
}

run "azure_asks_for_the_vm_with_the_same_vcpus_and_memory" {
  command = plan
  variables {
    cloud = "azure"
  }
  assert {
    condition     = output.host_request.instance_type == "Standard_E4s_v5" && output.host_request.region == "eastus"
    error_message = "box s on Azure should ask for Standard_E4s_v5 (4 vCPU, 32 GiB) in eastus."
  }
}

run "gcp_asks_for_the_machine_with_the_same_vcpus_and_memory_in_its_project" {
  command = plan
  variables {
    cloud   = "gcp"
    project = "lite-test-project"
  }
  assert {
    condition     = output.host_request.instance_type == "n4-highmem-4" && output.host_request.region == "us-central1" && output.host_request.project == "lite-test-project" && output.host_request.zone == null && output.host_request.arch == "amd64"
    error_message = "box s on Google Cloud should ask for n4-highmem-4 (4 vCPU, 32 GiB) in us-central1, in its project, in the first zone that offers it."
  }
}

run "gcp_passes_the_zone_asked_for_and_an_arm_machine_is_arm64" {
  command = plan
  variables {
    cloud         = "gcp"
    project       = "lite-test-project"
    gcp_zone      = "us-central1-f"
    instance_type = "c4a-highmem-4"
  }
  assert {
    condition     = output.host_request.zone == "us-central1-f" && output.host_request.arch == "arm64"
    error_message = "the zone asked for should reach the machine, and an Axion machine should boot arm64."
  }
}

run "gcp_without_a_project_is_refused" {
  command = plan
  variables {
    cloud = "gcp"
  }
  expect_failures = [terraform_data.host]
}

run "an_aws_request_carries_no_project_or_zone" {
  command = plan
  variables {
    project = "lite-test-project"
  }
  assert {
    condition     = output.host_request.project == null && output.host_request.zone == null
    error_message = "the project and zone are Google Cloud's: an AWS request carries neither."
  }
}

run "azure_passes_the_vault_soft_delete_setting_to_the_machine" {
  command = plan
  variables {
    cloud                    = "azure"
    azure_backup_soft_delete = "AlwaysOn"
  }
  assert {
    condition     = output.host_request.backup_soft_delete == "AlwaysOn"
    error_message = "The Azure host request must carry the configured backup vault soft-delete mode."
  }
}

# An account's policies may require tags; they ride to the
# machine's Terraform, which sets them beside langsmith-lite (box/aws/versions.tf, box/azure/main.tf).
run "an_account_s_tags_reach_the_machine" {
  command = plan
  variables {
    tags = { product = "langsmith" }
  }
  assert {
    condition     = output.host_request.tags["product"] == "langsmith" && length(output.host_request.tags) == 1
    error_message = "the box's tags should reach the machine's Terraform."
  }
}

run "tags_may_not_replace_lite_s_own" {
  command = plan
  variables {
    tags = { langsmith-lite = "other" }
  }
  expect_failures = [var.tags]
}

# A provider's system disk holds no volume: a first install needs room for the images alone, not the
# whole 40 GiB free, which a formatted 40 GiB disk with its OS on it never had (EC2, 2026-12-02).
run "a_provider_s_system_disk_needs_room_for_the_images_alone" {
  command = plan
  assert {
    condition     = local.lite_env.DISK_FREE_GI == "20"
    error_message = "with a data disk of its own, the system disk should need only the images' room."
  }
}

# An experiment asks for a sender machine on AWS (install/sizes.yaml, sender); Azure makes none yet.
run "an_experiment_asks_aws_for_its_sender" {
  command = plan
  variables {
    sender = true
  }
  assert {
    condition     = output.host_request.sender_instance_type == "c7i.xlarge"
    error_message = "an experiment on AWS should ask for its sender machine."
  }
}

run "a_plain_install_asks_for_no_sender" {
  command = plan
  assert {
    condition     = output.host_request.sender_instance_type == ""
    error_message = "a plain install should ask for no sender."
  }
}

run "bare_metal_asks_for_no_machine" {
  command = plan
  variables {
    cloud    = "baremetal"
    ssh_host = "box.example"
  }
  assert {
    condition     = output.host_request == null && output.plan.cost_usd_a_month == null
    error_message = "bare metal makes no machine and has no list price."
  }
}

# The data disk holds the plan's volumes at 80% full at most, rounded up to 10 GiB; the system keeps 40.
run "the_data_has_a_disk_of_its_own" {
  command = plan
  assert {
    condition     = output.plan.disks.data_separate && output.plan.disks.system_gi == 40 && output.plan.disks.data_gi * 0.8 >= output.plan.disks.volumes_gi
    error_message = "on a provider's machine the volumes should be on a data disk of their own, at most 80% full."
  }
  assert {
    condition     = output.plan.disks.data_mount == "/var/lib/rancher/k3s/storage" && output.plan.disks.snapshot_days == 7
    error_message = "the data disk should mount at k3s's storage folder, with seven days of daily snapshots."
  }
  assert {
    condition     = output.host_request.data_disk_gi == output.plan.disks.data_gi && output.host_request.system_disk_gi == 40
    error_message = "the machine should be asked for the disks the plan sized."
  }
}

run "snapshots_can_be_turned_off" {
  command = plan
  variables {
    backup_snapshot_days = 0
  }
  assert {
    condition     = output.plan.disks.snapshot_days == 0 && output.plan.cost_usd_a_month.snapshots == 0 && output.host_request.backup_snapshot_days == 0
    error_message = "backup_snapshot_days = 0 should make no snapshots and cost none."
  }
}

# r7i.xlarge at $0.2646 x 730 h ($193), the 40 GiB system on gp3 at $0.08 ($3), the 1,690 GiB data disk on io2
# at $0.125 ($211) with its 3,000 IOPS at $0.065 ($195), snapshots of the 1,352 GiB of volumes at $0.05
# ($68), an address ($4): about $674.
run "the_aws_cost_is_the_instance_the_disks_the_snapshots_and_the_address" {
  command = plan
  assert {
    condition     = output.plan.cost_usd_a_month.total >= 665 && output.plan.cost_usd_a_month.total <= 680
    error_message = "box s on AWS should cost about $674 a month at list prices; got ${output.plan.cost_usd_a_month.total}."
  }
  assert {
    condition     = output.host_request.data_disk_iops == 3000
    error_message = "s's data disk should get io2's floor of 3,000 IOPS (20 a rated run/s is 1,000); got ${output.host_request.data_disk_iops}."
  }
}

# Standard_E4s_v5 at $0.252 x 730 h ($184), a P6 system disk ($10.21) and 1,690 GiB of Premium SSD v2 at
# $0.0803 ($135.71, its IOPS and MB/s inside the free 3,000 and 125), snapshots of 1,352 GiB at $0.05 ($68),
# an address ($4): about $402.
run "the_azure_cost_prices_the_system_disk_by_its_tier_and_the_data_disk_by_what_is_provisioned" {
  command = plan
  variables {
    cloud = "azure"
  }
  assert {
    condition     = output.plan.cost_usd_a_month.total >= 395 && output.plan.cost_usd_a_month.total <= 410 && output.plan.cost_usd_a_month.disks > 145.9 && output.plan.cost_usd_a_month.disks < 146.0
    error_message = "box s on Azure should cost about $402 a month, $145.91 of it the disks; got ${output.plan.cost_usd_a_month.total}."
  }
  assert {
    condition     = output.host_request.data_disk_iops == 3000 && output.host_request.data_disk_mbps == 125 && output.host_request.zone == "1"
    error_message = "box s on Azure should ask for the free 3,000 IOPS and 125 MB/s, in zone 1."
  }
}

# n4-highmem-4 at $0.2380 x 730 h ($174); the 40 GiB system and the 1,690 GiB data disk on Hyperdisk Balanced at
# $0.08 ($138.40), s's 3,000 IOPS and 140 MiB/s free; snapshots of 1,352 GiB at $0.05 ($68); an address ($4):
# about $383.
run "the_gcp_cost_is_the_machine_the_disks_the_snapshots_and_the_address" {
  command = plan
  variables {
    cloud   = "gcp"
    project = "lite-test-project"
  }
  assert {
    condition     = output.plan.cost_usd_a_month.total >= 378 && output.plan.cost_usd_a_month.total <= 388 && output.plan.cost_usd_a_month.disks > 138.3 && output.plan.cost_usd_a_month.disks < 138.5
    error_message = "box s on Google Cloud should cost about $383 a month, $138.40 of it the disks; got ${output.plan.cost_usd_a_month.total}."
  }
  assert {
    condition     = output.host_request.data_disk_iops == 3000 && output.host_request.data_disk_mbps == 140
    error_message = "box s on Google Cloud should ask for the free 3,000 IOPS and 140 MiB/s."
  }
}

# Hyperdisk Balanced holds 64 TiB in one disk: past it, the plan says so before any machine is made.
run "a_gcp_data_disk_past_64_tib_is_refused_at_plan" {
  command = plan
  variables {
    cloud        = "gcp"
    project      = "lite-test-project"
    data_disk_gi = 70000
  }
  expect_failures = [terraform_data.fit]
}

# l's rating asks past the free baseline, and pays for it: 5,000 IOPS and 188 MB/s.
run "an_azure_data_disk_past_the_free_baseline_pays_for_its_iops_and_mbps" {
  command = plan
  variables {
    cloud = "azure"
    lite  = { size = "l" }
  }
  assert {
    condition     = output.host_request.data_disk_iops == 5000 && output.host_request.data_disk_mbps == 188 && output.plan.cost_usd_a_month.disks > 699.8 && output.plan.cost_usd_a_month.disks < 700.0
    error_message = "box l on Azure should ask for 5,000 IOPS and 188 MB/s, its disks about $699.89; got ${output.plan.cost_usd_a_month.disks}."
  }
}

# At the 7-day default, xl's volumes need a 16,860 GiB data disk: past gp3's largest volume (16,384), inside
# io2's (65,536), with 20 IOPS a rated run/s.
run "xl_fits_one_io2_volume_at_the_default" {
  command = plan
  variables {
    lite = { size = "xl" }
  }
  assert {
    condition     = output.plan.disks.data_gi > 16384 && output.plan.disks.data_gi <= 65536 && output.host_request.instance_type == "r7i.8xlarge" && output.host_request.data_disk_iops == 10000
    error_message = "xl at the default TTL should fit one io2 volume of 10,000 IOPS on r7i.8xlarge; got ${output.plan.disks.data_gi} GiB at ${output.host_request.data_disk_iops}."
  }
}

# Past the largest single volume the apply would fail after the instance was made; the plan refuses first.
run "a_data_disk_past_the_largest_volume_is_refused" {
  command = plan
  variables {
    data_disk_gi = 70000
  }
  expect_failures = [terraform_data.fit]
}

run "an_instance_type_with_no_list_price_is_unpriced_not_free" {
  command = plan
  variables {
    instance_type = "r6i.xlarge"
  }
  assert {
    condition     = output.plan.cost_usd_a_month.instance == null && output.plan.cost_usd_a_month.total > 400 && output.plan.cost_usd_a_month.instance_type == "r6i.xlarge"
    error_message = "an instance_type sizes.yaml does not price has no instance cost, and the total counts only what is priced."
  }
}

run "a_negotiated_price_replaces_the_list_price" {
  command = plan
  variables {
    hourly_usd = 0.1
  }
  assert {
    condition     = output.plan.cost_usd_a_month.instance == 73
    error_message = "hourly_usd should price the instance at 0.1 x 730 h."
  }
}

run "the_web_ports_follow_the_access_mode" {
  command = plan
  variables {
    acme_email   = "ops@example.com"
    access_cidrs = ["0.0.0.0/0"]
    lite         = { size = "s", access = "dns", domain = "langsmith.example.com" }
  }
  assert {
    condition     = jsonencode(output.host_request.web_ports) == jsonencode([80, 443]) && jsonencode(output.host_request.access_cidrs) == jsonencode(["0.0.0.0/0"])
    error_message = "dns should request public port 80 for Let's Encrypt, with 443 limited by access_cidrs."
  }
}

run "a_provider_box_needs_an_ssh_source" {
  command = plan
  variables {
    admin_cidrs = []
  }
  expect_failures = [terraform_data.host]
}

run "a_custom_machine_needs_its_instance_type" {
  command = plan
  variables {
    machine = { cpu = 32, memory_gi = 128, disk_gi = 512 }
  }
  expect_failures = [terraform_data.host]
}

run "ssh_is_never_open_to_the_internet" {
  command = plan
  variables {
    admin_cidrs = ["0.0.0.0/0"]
  }
  expect_failures = [var.admin_cidrs]
}

run "ssh_is_never_open_to_the_internet_in_halves" {
  command = plan
  variables {
    admin_cidrs = ["0.0.0.0/1", "128.0.0.0/1"]
  }
  expect_failures = [var.admin_cidrs]
}

# make up writes hosts/<cloud>'s output into var.host: the box is then reached at its address, as its
# user, trusting only its generated key, and its data disk is looked for where that host said.
run "the_box_is_reached_as_its_host_says" {
  command = plan
  variables {
    host = { address = "198.51.100.4", user = "azureuser", host_key = "ssh-ed25519 AAAAhostkey", data_devices = ["/dev/disk/azure/scsi1/lun0", "/dev/disk/azure/data/by-lun/0"] }
  }
  assert {
    condition     = output.ssh.host == "198.51.100.4" && output.ssh.user == "azureuser" && output.ssh.host_key == "ssh-ed25519 AAAAhostkey" && output.ssh.port == null
    error_message = "the box should be reached at the host's address, as its user, trusting its key."
  }
}

# A data disk the system's size keyed both disks the same and stopped every plan, when both were priced by tier.
run "a_data_disk_the_systems_size_still_plans" {
  command = plan
  variables {
    cloud        = "azure"
    data_disk_gi = 40
    lite         = { size = "xs", runs_per_second = 1, short_ttl_days = 1, long_ttl_days = 14 }
  }
  assert {
    condition     = output.plan.cost_usd_a_month.disks > 13.41 && output.plan.cost_usd_a_month.disks < 13.43
    error_message = "a P6 system disk and 40 GiB of Premium SSD v2 should cost $13.42; got ${output.plan.cost_usd_a_month.disks}."
  }
}

run "a_data_path_with_a_shell_metacharacter_is_refused" {
  command = plan
  variables {
    cloud     = "baremetal"
    ssh_host  = "box.example"
    data_path = "/srv/data' && reboot && echo '"
  }
  expect_failures = [var.data_path]
}

run "the_data_disk_never_plans_smaller_than_it_is" {
  command = plan
  variables {
    host = { address = "198.51.100.4", user = "ubuntu", host_key = "ssh-ed25519 AAAAhostkey", data_devices = ["/dev/disk/by-id/*vol0*"], data_disk_gi = 3000 }
  }
  assert {
    condition     = output.host_request.data_disk_gi == 3000 && output.plan.disks.data_gi == 3000
    error_message = "a data disk larger than the plan needs should be kept at its size, never planned smaller."
  }
}

run "a_data_disk_set_smaller_than_it_is_is_refused" {
  command = plan
  variables {
    data_disk_gi = 2000
    host         = { address = "198.51.100.4", user = "ubuntu", host_key = "ssh-ed25519 AAAAhostkey", data_devices = ["/dev/disk/by-id/*vol0*"], data_disk_gi = 3000 }
  }
  expect_failures = [terraform_data.host]
}

run "a_data_device_with_a_shell_metacharacter_is_refused" {
  command = plan
  variables {
    host = { address = "198.51.100.4", user = "ubuntu", host_key = "ssh-ed25519 AAAAhostkey", data_devices = ["/dev/sdb'; touch /tmp/x; '"] }
  }
  expect_failures = [var.host]
}

run "a_named_host_key_is_the_one_ssh_checks" {
  command = plan
  variables {
    cloud        = "baremetal"
    ssh_host     = "box.example"
    ssh_host_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIhostkey"
  }
  assert {
    condition     = output.ssh.host_key == "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIhostkey"
    error_message = "a bare-metal box's named host key should be the one every ssh checks."
  }
}

run "a_host_key_with_a_comment_or_two_keys_is_refused" {
  command = plan
  variables {
    cloud        = "baremetal"
    ssh_host     = "box.example"
    ssh_host_key = "ssh-ed25519 AAAAkey\nssh-rsa AAAAother"
  }
  expect_failures = [var.ssh_host_key]
}

# The sender: each cloud's machine from install/sizes.yaml, beside the box; on bare metal there is none to make.
run "a_sender_is_each_cloud_s_sender_machine" {
  command = plan
  variables {
    cloud   = "gcp"
    project = "lite-test-project"
    sender  = true
  }
  assert {
    condition     = output.host_request.sender_instance_type == "n4-standard-4"
    error_message = "sender = true should ask Google Cloud for its sender machine (install/sizes.yaml, sender)."
  }
}

run "an_azure_sender_is_its_sender_machine" {
  command = plan
  variables {
    cloud  = "azure"
    sender = true
  }
  assert {
    condition     = output.host_request.sender_instance_type == "Standard_F4s_v2"
    error_message = "sender = true should ask Azure for its sender machine."
  }
}

run "a_sender_on_bare_metal_is_refused" {
  command = plan
  variables {
    cloud    = "baremetal"
    ssh_host = "box.example"
    sender   = true
  }
  expect_failures = [terraform_data.host]
}

# dns_zone hands the machine root the domain's record to make at the box's address; without access = dns there
# is no record to make, and the zone is refused.
run "a_dns_zone_hands_the_machine_its_domains_record" {
  command = plan
  variables {
    lite       = { size = "s", access = "dns", domain = "lite.example.com" }
    acme_email = "ops@example.com"
    dns_zone   = "Z0303508EXAMPLE"
  }
  assert {
    condition     = output.host_request.dns == { zone = "Z0303508EXAMPLE", name = "lite.example.com" }
    error_message = "the machine should be asked to make lite.example.com's A record in the zone named."
  }
}

run "no_record_without_a_dns_zone" {
  command = plan
  assert {
    condition     = output.host_request.dns == null
    error_message = "without dns_zone the machine should make no record."
  }
}

run "a_dns_zone_without_dns_access_is_refused" {
  command = plan
  variables {
    dns_zone = "Z0303508EXAMPLE"
  }
  expect_failures = [var.dns_zone]
}

run "a_dns_zone_in_another_clouds_form_is_refused" {
  command = plan
  variables {
    lite       = { size = "s", access = "dns", domain = "lite.example.com" }
    acme_email = "ops@example.com"
    dns_zone   = "dns-rg/example.com"
  }
  expect_failures = [var.dns_zone]
}

# SmithDB's flush follows the disk (sizes.yaml, data_disk): 3 s on each cloud's network disk, where each of a
# flush's object writes is a chain of round trips; a flush set by hand wins.
run "a_cloud_box_flushes_every_3_s" {
  command = plan
  assert {
    condition     = output.plan.smithdb_merge.l0_flush_ms == 3000 && contains([for e in output.values.langsmith.values.smithdb.unified.deployment.extraEnv : e.value if e.name == "SMITHDB_INGESTION__PROCESSOR__MAX_FLUSH_TIME_MS"], "3000")
    error_message = "a box on AWS's io2 should flush every 3 s."
  }
}

run "a_flush_set_by_hand_wins_on_a_cloud_box" {
  command = plan
  variables {
    lite = { size = "s", smithdb_merge = { l0_flush_ms = 2000 } }
  }
  assert {
    condition     = output.plan.smithdb_merge.l0_flush_ms == 2000
    error_message = "smithdb_merge.l0_flush_ms should win over the disk's flush."
  }
}

# SmithDB's write latency (alert 7) waits for the flush: on a cloud box's 3 s flush its levels move with it, or a
# healthy box would sit past the alert. The object writes' own signal is levelled from the disk table.
run "a_cloud_box_s_write_alert_follows_its_flush" {
  command = plan
  assert {
    condition = (
      one([for r in output.values.grafana.values.alerting["rules.yaml"].groups[0].rules : one([for d in r.data : d.model.conditions[0].evaluator.params[0] if d.refId == "C"]) if r.uid == "lite-slow-writes"]) == 4.5 &&
      one([for r in output.values.grafana.values.alerting["rules.yaml"].groups[0].rules : one([for d in r.data : d.model.conditions[0].evaluator.params[0] if d.refId == "C"]) if r.uid == "lite-object-writes"]) == 0.02
    )
    error_message = "on a 3 s flush alert 7 should fire past 4.5 s, and the object writes past 20 ms."
  }
}
