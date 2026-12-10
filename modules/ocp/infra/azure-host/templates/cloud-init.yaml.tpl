#cloud-config
# Deliberately minimal. An earlier version also handled package install and data-disk
# partitioning/mounting here, but both failed in practice: cloud-init's package module
# raced with unattended-upgrades holding the dpkg lock at first boot, and disk_setup ran
# before the data disk attachment API call was guaranteed to have completed (the disk
# didn't exist yet from the guest's point of view). infra/scripts/00-check-prereqs.sh
# does both instead, over SSH once the VM is fully up and the disk is definitely attached —
# see that script for why doing it there is reliable where this wasn't.

runcmd:
  - "grep -qm1 vmx /proc/cpuinfo && echo 'nested virt: vmx present' || echo 'nested virt: vmx NOT present — check VM size/host'"
