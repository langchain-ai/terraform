# The Google Cloud host from the install's host_request: the machine type it asks for in its zone, a data
# disk of its own attached by name and snapshotted daily, no host key of Terraform's making, ssh from the
# operator only, the web ports only for the access modes that serve LangSmith on the address, no service
# account, and a network of its own outside k3s's ranges. No Google credentials: every call is mocked.

mock_provider "google" {
  mock_data "google_compute_zones" {
    defaults = { names = ["us-central1-c", "us-central1-a", "us-central1-b"] }
  }
  mock_data "google_compute_machine_types" {
    defaults = { machine_types = [{ name = "n4-highmem-4" }] }
  }
  mock_data "google_compute_image" {
    defaults = { self_link = "https://www.googleapis.com/compute/v1/projects/ubuntu-os-cloud/global/images/ubuntu-2404-noble-amd64-v20261201" }
  }
  mock_data "google_compute_subnetwork" {
    defaults = {
      id      = "projects/shared-net/regions/us-central1/subnetworks/apps"
      network = "https://www.googleapis.com/compute/v1/projects/shared-net/global/networks/shared"
    }
  }
  mock_resource "google_compute_network" {
    defaults = { id = "projects/lite-test-project/global/networks/lite-test" }
  }
  mock_resource "google_compute_subnetwork" {
    defaults = { id = "projects/lite-test-project/regions/us-central1/subnetworks/lite-test" }
  }
  mock_resource "google_compute_address" {
    defaults = { address = "198.51.100.4" }
  }
  mock_resource "google_compute_instance" {
    defaults = { id = "projects/lite-test-project/zones/us-central1-a/instances/lite-test" }
  }
  mock_resource "google_compute_disk" {
    defaults = { id = "projects/lite-test-project/zones/us-central1-a/disks/lite-test-data" }
  }
}

variables {
  request = {
    cloud          = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", instance_type = "n4-highmem-4", arch = "amd64"
    system_disk_gi = 40, data_disk_gi = 130, data_disk_iops = 3000, data_disk_mbps = 140, backup_snapshot_days = 7, subnet_id = ""
    admin_cidrs    = ["203.0.113.7/32"]
    web_ports      = [], access_cidrs = ["0.0.0.0/0"]
  }
}

run "the_instance_is_the_type_asked_for_in_the_first_zone_reached_as_ubuntu" {
  command = apply
  assert {
    condition     = output.machine_type == "n4-highmem-4" && output.instance.zone == "us-central1-a" && output.host.user == "ubuntu" && output.host.address == "198.51.100.4" && output.host.id == "projects/lite-test-project/zones/us-central1-a/instances/lite-test" && startswith(nonsensitive(output.login_key), "-----BEGIN OPENSSH PRIVATE KEY-----")
    error_message = "the instance should be the type asked for, in the region's first zone, at its fixed address, reached as ubuntu, named by the id make up reads its host key with."
  }
  assert {
    condition     = output.host.data_devices == ["/dev/disk/by-id/google-lite-data"] && output.host.data_disk_gi == 130
    error_message = "the data disk should be looked for by the name it is attached under, at the size asked for."
  }
  assert {
    condition     = google_compute_instance.this.metadata["ssh-keys"] == "ubuntu:${trimspace(tls_private_key.login.public_key_openssh)}" && google_compute_instance.this.metadata["block-project-ssh-keys"] == "TRUE" && google_compute_instance.this.metadata["enable-oslogin"] == "FALSE"
    error_message = "only the login key made here should reach the instance: not the project's keys, not OS Login."
  }
}

run "no_secret_or_token_is_on_the_metadata_server_and_the_pods_never_reach_its_api" {
  command = plan
  assert {
    condition     = length(google_compute_instance.this.service_account) == 0
    error_message = "the instance should run with no service account: nothing on it calls a Google API."
  }
  assert {
    condition     = strcontains(google_compute_instance.this.metadata["user-data"], "-s 10.42.0.0/16 -d 169.254.169.254/32 -p tcp ! --dport 53 -j DROP") && !strcontains(google_compute_instance.this.metadata["user-data"], "PRIVATE KEY") && strcontains(google_compute_instance.this.metadata["user-data"], "-----BEGIN SSH HOST KEY KEYS-----") && strcontains(google_compute_instance.this.metadata["user-data"], "/etc/ssh/ssh_host_ed25519_key.pub") && strcontains(google_compute_instance.this.metadata["user-data"], ">/dev/ttyS0")
    error_message = "no private key should be in the instance's metadata: the instance makes its own host key and writes its public half to the serial port. The pods should be kept from the metadata server's API but not its DNS, which CoreDNS forwards to."
  }
  assert {
    condition     = google_compute_instance.this.shielded_instance_config[0].enable_secure_boot && google_compute_instance.this.boot_disk[0].initialize_params[0].size == 40
    error_message = "the instance should boot shielded, from a system disk of the size asked for."
  }
}

run "the_data_disk_is_its_own_ssd_snapshotted_daily_and_kept_after_the_disk" {
  command = plan
  assert {
    condition     = google_compute_disk.data.type == "hyperdisk-balanced" && google_compute_disk.data.size == 130 && google_compute_disk.data.provisioned_iops == 3000 && google_compute_disk.data.provisioned_throughput == 140 && google_compute_disk.data.zone == "us-central1-a" && google_compute_attached_disk.data.device_name == "lite-data"
    error_message = "the data disk should be its own Hyperdisk Balanced at the IOPS and MiB/s asked for, in the instance's zone, attached as lite-data."
  }
  assert {
    condition     = google_compute_instance.this.boot_disk[0].initialize_params[0].type == "hyperdisk-balanced" && google_compute_instance.this.boot_disk[0].initialize_params[0].provisioned_iops == 3000 && google_compute_instance.this.boot_disk[0].initialize_params[0].provisioned_throughput == 140
    error_message = "N4 takes Hyperdisk only: the system disk should be Hyperdisk Balanced at the free 3,000 IOPS and 140 MiB/s."
  }
  assert {
    condition = (
      google_compute_resource_policy.snapshots[0].snapshot_schedule_policy[0].retention_policy[0].max_retention_days == 7 &&
      google_compute_resource_policy.snapshots[0].snapshot_schedule_policy[0].retention_policy[0].on_source_disk_delete == "KEEP_AUTO_SNAPSHOTS" &&
      google_compute_disk_resource_policy_attachment.snapshots[0].disk == "lite-test-data"
    )
    error_message = "the data disk should be snapshotted daily, kept seven days, and the snapshots outlive the disk."
  }
}

run "a_zone_asked_for_is_the_instances_and_the_disks" {
  command = plan
  # A state of its own: over the first run's instance the zone it was made in holds, as it should.
  state_key = "zone_asked"
  variables {
    request = {
      cloud          = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", zone = "us-central1-f", instance_type = "n4-highmem-4", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, data_disk_iops = 3000, data_disk_mbps = 140, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"], web_ports = [], access_cidrs = []
    }
  }
  assert {
    condition     = google_compute_instance.this.zone == "us-central1-f" && google_compute_disk.data.zone == "us-central1-f"
    error_message = "a zonal disk attaches only in its zone: the instance and the disk should both be in the zone asked for."
  }
}

run "a_zone_that_does_not_offer_the_machine_is_passed_over" {
  command = plan
  # A state of its own: over the first run's instance the zone it was made in holds, as it should.
  state_key = "zone_offered"
  override_data {
    target = data.google_compute_machine_types.offered["us-central1-a"]
    values = { machine_types = [] }
  }
  assert {
    condition     = google_compute_instance.this.zone == "us-central1-b" && google_compute_disk.data.zone == "us-central1-b"
    error_message = "N4 is not in every zone: the instance and its disk should go to the first zone, by name, that offers the machine type."
  }
}

run "no_zone_offering_the_machine_is_refused" {
  command   = plan
  state_key = "zone_none"
  override_data {
    target = data.google_compute_machine_types.offered
    values = { machine_types = [] }
  }
  expect_failures = [google_compute_instance.this]
}

run "backups_can_be_turned_off" {
  command = plan
  variables {
    request = {
      cloud          = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", instance_type = "n4-highmem-4", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, data_disk_iops = 3000, data_disk_mbps = 140, backup_snapshot_days = 0, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"], web_ports = [], access_cidrs = []
    }
  }
  assert {
    condition     = length(google_compute_resource_policy.snapshots) == 0 && length(google_compute_disk_resource_policy_attachment.snapshots) == 0
    error_message = "backup_snapshot_days = 0 should make no snapshot schedule."
  }
}

run "localhost_opens_only_ssh_and_the_network_is_outside_k3s" {
  command = plan
  assert {
    condition     = length(google_compute_firewall.web) == 0 && google_compute_firewall.ssh.source_ranges == toset(["203.0.113.7/32"]) && google_compute_firewall.ssh.target_tags == toset(["langsmith-lite-lite-test"])
    error_message = "localhost should open ssh from admin_cidrs, to this instance's tag, and nothing else."
  }
  assert {
    condition     = google_compute_subnetwork.this[0].ip_cidr_range == "10.200.0.0/24"
    error_message = "the install's own network should sit outside k3s's 10.42 and 10.43 ranges."
  }
}

run "dns_opens_80_publicly_and_limits_443_to_access_cidrs" {
  command = apply
  variables {
    request = {
      cloud          = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", instance_type = "n4-highmem-4", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, data_disk_iops = 3000, data_disk_mbps = 140, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [80, 443], access_cidrs = ["198.51.100.0/24", "203.0.113.0/24"]
    }
  }
  assert {
    condition     = output.web_rules == tolist(["443-198.51.100.0/24", "443-203.0.113.0/24", "80-0.0.0.0/0"])
    error_message = "dns should open 80 for Let's Encrypt but limit 443 to access_cidrs."
  }
}

run "ip_with_no_access_cidrs_opens_nothing" {
  command = plan
  variables {
    request = {
      cloud          = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", instance_type = "n4-highmem-4", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, data_disk_iops = 3000, data_disk_mbps = 140, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"], web_ports = [443], access_cidrs = []
    }
  }
  assert {
    condition     = length(google_compute_firewall.web) == 0
    error_message = "443 with no access_cidrs should make no rule: nobody but make access, as on AWS and Azure."
  }
}

run "a_given_subnet_is_used_and_no_network_is_made" {
  command = plan
  variables {
    request = {
      cloud          = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", instance_type = "n4-highmem-4", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, data_disk_iops = 3000, data_disk_mbps = 140, backup_snapshot_days = 7, subnet_id = "projects/shared-net/regions/us-central1/subnetworks/apps"
      admin_cidrs    = ["203.0.113.7/32"], web_ports = [], access_cidrs = []
    }
  }
  assert {
    condition     = length(google_compute_network.this) == 0 && google_compute_instance.this.network_interface[0].subnetwork == "projects/shared-net/regions/us-central1/subnetworks/apps" && google_compute_firewall.ssh.network == "https://www.googleapis.com/compute/v1/projects/shared-net/global/networks/shared"
    error_message = "a given subnet should hold the instance, its network the firewall rules, and no network be made."
  }
}

run "an_arm_machine_boots_the_arm_image" {
  command = plan
  variables {
    request = {
      cloud          = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", instance_type = "t2a-standard-4", arch = "arm64"
      system_disk_gi = 40, data_disk_gi = 130, data_disk_iops = 3000, data_disk_mbps = 140, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"], web_ports = [], access_cidrs = []
    }
  }
  assert {
    condition     = data.google_compute_image.ubuntu.family == "ubuntu-2404-lts-arm64"
    error_message = "an Arm machine should boot Ubuntu's arm64 image."
  }
}

run "an_azure_request_is_refused_here" {
  command = plan
  variables {
    request = {
      cloud          = "azure", name = "lite-test", project = "lite-test-project", region = "eastus", instance_type = "Standard_E4s_v5", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, data_disk_iops = 3000, data_disk_mbps = 140, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"], web_ports = [], access_cidrs = []
    }
  }
  expect_failures = [var.request]
}

run "a_request_without_a_project_is_refused" {
  command = plan
  variables {
    request = {
      cloud          = "gcp", name = "lite-test", project = "", region = "us-central1", instance_type = "n4-highmem-4", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, data_disk_iops = 3000, data_disk_mbps = 140, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"], web_ports = [], access_cidrs = []
    }
  }
  expect_failures = [var.request]
}

run "a_made_box_keeps_its_zone_when_the_first_offering_zone_changes" {
  command = plan
  override_data {
    target = data.google_compute_machine_types.offered["us-central1-a"]
    values = { machine_types = [] }
  }
  assert {
    condition     = google_compute_instance.this.zone == "us-central1-a" && google_compute_disk.data.zone == "us-central1-a"
    error_message = "a box already made should stay in its zone when the zones offering its machine change: moving it would replace its data disk."
  }
}

# The sender: a throwaway instance in the box's network and zone, ssh from the operator alone, and the box
# admitting the sender's ssh and nothing else of it.
run "a_sender_sits_beside_the_box_and_reaches_it_on_ssh_alone" {
  command   = plan
  state_key = "sender"
  variables {
    request = {
      cloud          = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", instance_type = "n4-highmem-4", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, data_disk_iops = 3000, data_disk_mbps = 140, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = [], sender_instance_type = "n4-standard-4"
    }
  }
  assert {
    condition     = google_compute_instance.sender[0].machine_type == "n4-standard-4" && google_compute_instance.sender[0].zone == google_compute_instance.this.zone && length(google_compute_instance.sender[0].service_account) == 0
    error_message = "the sender should be its own instance of the sender's type, in the box's zone, with no service account."
  }
  assert {
    condition     = google_compute_firewall.sender_ssh[0].source_ranges == toset(["203.0.113.7/32"]) && google_compute_firewall.box_from_sender[0].source_tags == toset(["langsmith-lite-lite-test-sender"]) && google_compute_firewall.box_from_sender[0].target_tags == toset(["langsmith-lite-lite-test"]) && tolist(one(google_compute_firewall.box_from_sender[0].allow).ports) == tolist(["22"])
    error_message = "only the operator's ssh should reach the sender, and the box should admit the sender on ssh alone."
  }
}

run "no_sender_unless_asked_for" {
  command   = plan
  state_key = "no-sender"
  assert {
    condition     = length(google_compute_instance.sender) == 0 && length(google_compute_firewall.box_from_sender) == 0 && output.sender == null
    error_message = "a plain install should make no sender."
  }
}

# The domain's A record, made with the machine at its address (dns_zone).
run "the_domain_points_at_the_box_when_its_zone_is_named" {
  command = plan
  variables {
    request = merge(var.request, { dns = { zone = "example-zone", name = "lite.example.com" } })
  }
  assert {
    condition     = google_dns_record_set.domain[0].managed_zone == "example-zone" && google_dns_record_set.domain[0].name == "lite.example.com." && google_dns_record_set.domain[0].rrdatas == tolist(["198.51.100.4"])
    error_message = "with a zone named, the box should own its domain's A record in it, at its address."
  }
}
