# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

"""What a plan does, in the form every Lite command prints: read from `terraform show -json` on stdin.

Standard library only. Colour as lib/ui.sh decides it: on a terminal, never with NO_COLOR.
"""

import json
import os
import sys

COLOUR = sys.stdout.isatty() and not os.environ.get("NO_COLOR")
DIM, GREEN, YELLOW, RED, BOLD, OFF = ("\033[2m", "\033[32m", "\033[33m", "\033[31m", "\033[1m", "\033[0m") if COLOUR else ("",) * 6


def field(name: str, value: str, *, file=None) -> None:
    print(f"  {DIM}{name:<18}{OFF} {value}", file=file)


def share(used: float, allowed: float, unit: str) -> str:
    pct = round(100 * used / allowed) if allowed else 0
    colour = GREEN if pct <= 85 else YELLOW if pct <= 100 else RED
    return f"{used:.1f} of {allowed:.1f} {unit} {colour}({pct}%){OFF}"


def machine(p: dict, outputs: dict, cloud: str) -> None:
    """Where it runs, the load it is sized for, and its requests against what the machine allows."""
    m, req, allowed = p["machine"], p["requested"], p["allowed"]
    host = outputs.get("ssh", {}).get("value", {}).get("host") or f"(the {cloud} machine, once made)"
    field("box", f"size {p['size']}: {m['cpu']} vCPU, {m['memory_gi']} GiB, on {host}")
    field("sized for", f"{p['runs_per_second']} runs/s at peak, {p['readers']} reader{'s' if p['readers'] != 1 else ''}; {p['data']['runs_a_day']:,} runs a day "
          f"of {p['data']['payload_kib_per_run']:g} KiB")
    field("rated", f"{p['rated']['runs_per_second']:g} runs/s of application traffic at peak, {p['rated']['readers']} reader{'s' if p['rated']['readers'] != 1 else ''}  {DIM}(SIZING.md, What each size carries){OFF}")
    field("cpu", share(req["cpu_m"] / 1000, allowed["cpu_m"] / 1000, "vCPU requested"))
    field("memory", share(req["mem_mi"] / 1024, allowed["mem_mi"] / 1024, "GiB requested"))


def stores(p: dict) -> None:
    """The volumes, the disk they fill, and the bounds on Redis and Postgres."""
    disks, data, vols = p["disks"], p["data"], p["volumes_gi"]
    prometheus = f", Prometheus {vols['prometheus']}" if vols["prometheus"] else ""
    field("volumes", f"{disks['volumes_gi']} GiB: object store {vols['object_store']}, SmithDB cache {vols['smithdb_cache']}, "
          f"Postgres {vols['postgres']}, Redis {vols['redis']}{prometheus}")
    where = f"a data disk of {disks['data_gi']} GiB at {disks['data_mount']}" if disks["data_separate"] else f"the system's {p['machine']['disk_gi']} GiB disk"
    snap = f"; daily snapshots kept {disks['snapshot_days']} days" if disks["snapshot_days"] else ""
    field("disk", f"on {where}, {disks['used_pct']}% used{snap}")
    # A store of the operator's own (lite.stores) is sized by its provider: the plan gives the bound to size it to.
    own = p["stores"]["own"]
    if own:
        field("your stores", f"{', '.join(own)}: no volume here; size and back them up at the provider  {DIM}(OPERATE.md, Stores of your own){OFF}")
    # RustFS expired the blobs itself; a store of your own keeps them until its own rules do.
    if "object_store" in own:
        ret = p["retention"]
        field("blob expiry", f"{YELLOW}yours to set{OFF}: on the blobs bucket, expire ttl_s/ after {ret['short_days']} days and ttl_l/ after {ret['long_days']}")
    field("redis", f"{data['redis_maxmemory_mi'] / 1024:.1f} GiB maxmemory: a record a run for {data['redis_expiry_hours']} h, "
          f"and {data['redis_stall_hours']} h of {data['kb_a_run']['redis']} KB payloads at the peak if ingest stalls")
    field("postgres", f"max_connections {data['postgres_max_connections']}")


def retention_text(ret: dict) -> str:
    return f"{ret['short_days']} days, {ret['long_days']} for the {ret['extended_pct']}% on extended retention; metrics {ret['metrics_days']} days"


def retention(ret: dict) -> None:
    """The TTLs, loudly when they are still the defaults: they size the disk more than anything else."""
    text = retention_text(ret)
    if ret["set_by_person"]:
        field("retention", text)
        return
    field("retention", f"{BOLD}{YELLOW}{text}: the defaults{OFF}")
    field("", f"{YELLOW}set short_ttl_days and long_ttl_days in the install's terraform.tfvars (lite block) to what you must keep: they size the disk{OFF}")


def the_rest(p: dict, outputs: dict, cloud: str) -> None:
    """The cost on AWS, Azure or Google Cloud, what is not running, the versions, and where LangSmith answers."""
    cost = p.get("cost_usd_a_month")
    if cost and cost["instance"] is None:
        field("cost", f"{YELLOW}about ${cost['total']:,} a month without the machine{OFF}: no list price for {cost['instance_type']} "
              f"in sizes.yaml; set hourly_usd. Disks ${cost['disks']:.0f}, snapshots ${cost['snapshots']:.0f}, address ${cost['address']:.0f}")
    elif cost:
        field("cost", f"about ${cost['total']:,} a month: {cost['instance_type']} ${cost['instance']:.0f}, disks ${cost['disks']:.0f}, "
              f"snapshots ${cost['snapshots']:.0f}, address ${cost['address']:.0f}  {DIM}({cloud}'s on-demand list prices, sizes.yaml){OFF}")
    off = [name.replace("_", " ") for name, on in p["features"].items() if not on and name not in ("tunnel", "k3s")]
    if off:
        field("not running", ", ".join(off))
    v = p["versions"]
    mission_control = f", mission-control {v['mission-control']}" if "mission-control" in p["releases"] else ""
    field("versions", f"langsmith {v['langsmith']}, k3s {v['k3s']}{mission_control}")
    url = outputs.get("url", {}).get("value", "")
    field("langsmith at", url + (f"  {DIM}(while make access runs){OFF}" if url.startswith("http://localhost") else ""))


def changes(plan: dict) -> dict:
    """What the plan adds, changes and destroys, and how many outputs change. The outputs count: the
    Helm values and the bundle are outputs, and a plan that changed only them read as nothing to apply,
    so make up sent the bundle of the last apply."""
    counts = {"create": 0, "update": 0, "delete": 0}
    for change in plan.get("resource_changes", []):
        for action in change["change"]["actions"]:
            if action in counts:
                counts[action] += 1
    counts["outputs"] = sum(o["actions"] != ["no-op"] for o in plan.get("output_changes", {}).values())
    return counts


# What holds data, or the credentials its stores were made with. A machine, disk, subnet, cluster or node pool
# replaced starts with empty stores; a tenant's namespace or release removed takes its stores with it; a
# password replaced locks LangSmith out of a Postgres that keeps the old one. Removing a tenant from
# tenants destroyed its namespace and stores on YES=1 with no name asked, as make down TENANT= asks it. An
# Azure backup vault or instance deleted takes its recovery points with it, the only copy off the machine
# (AWS refuses to delete a vault that holds any, and a GKE plan is abandoned, never deleted).
GUARDED = {
    "aws_instance", "aws_ebs_volume", "aws_subnet", "aws_eks_cluster", "aws_eks_node_group",
    "azurerm_linux_virtual_machine", "azurerm_managed_disk", "azurerm_kubernetes_cluster",
    "azurerm_kubernetes_cluster_node_pool", "google_compute_instance", "google_compute_disk", "google_compute_subnetwork",
    "google_container_cluster", "google_container_node_pool",
    "azurerm_data_protection_backup_vault", "azurerm_data_protection_backup_instance_disk",
    "azurerm_data_protection_backup_instance_kubernetes_cluster",
    "kubernetes_namespace_v1", "helm_release", "random_password",
}


def destructive() -> int:
    """Each delete and replace by address, on stderr; on stdout the plan's count of changes, then the guarded
    addresses comma-joined (or -), last so an address with a space stays whole for make up's read."""
    plan = json.load(sys.stdin)
    guarded = []
    for resource in plan.get("resource_changes", []):
        actions = resource["change"]["actions"]
        if "delete" in actions:
            action = "replace" if "create" in actions else "delete"
            requires_confirmation = resource["type"] in GUARDED
            hint = " (name confirmation required)" if requires_confirmation else ""
            field(action, resource["address"] + hint, file=sys.stderr)
            if requires_confirmation:
                guarded.append(resource["address"])
    print(sum(changes(plan).values()), ",".join(sorted(guarded)) or "-")
    return 0


def main() -> int:
    plan = json.load(sys.stdin)
    outputs = plan.get("planned_values", {}).get("outputs", {})
    p = outputs.get("plan", {}).get("value")
    if p is None:
        print(f"  {RED}the plan has no sizing output{OFF}")
        return 1
    cloud = outputs.get("instance", {}).get("value", {}).get("cloud", "")
    print()
    machine(p, outputs, cloud)
    stores(p)
    retention(p["retention"])
    the_rest(p, outputs, cloud)
    counts = changes(plan)
    outputs = f"; {counts['outputs']} outputs change (the install's values)" if counts["outputs"] else ""
    field("changes", f"{counts['create']} to add, {counts['update']} to change, {counts['delete']} to destroy{outputs}")
    return 0


def cluster() -> int:
    """A cluster's plan: each tenant on a line, where its pods run, what it asks and keeps, where it answers."""
    plan = json.load(sys.stdin)
    outputs = plan.get("planned_values", {}).get("outputs", {})
    tenants = outputs.get("tenants", {}).get("value")
    if tenants is None:
        print(f"  {RED}the plan has no tenants output{OFF}")
        return 1
    print()
    for name, t in sorted(tenants.items()):
        req, ret = t["requested"], t["retention"]
        field(name, f"size {t['size']}, {t['nodes']} nodes: {req['cpu_m'] / 1000:.1f} vCPU, {req['mem_mi'] / 1024:.1f} GiB requested, "
              f"{t['volumes_gi']} GiB of volumes; {t['url']}")
        field("retention", retention_text(ret) + (" (defaults)" if not ret["set_by_person"] else ""))
    counts = changes(plan)
    field("changes", f"{counts['create']} to add, {counts['update']} to change, {counts['delete']} to destroy")
    return 0




if __name__ == "__main__":
    sys.exit({"--cluster": cluster, "--destructive": destructive}.get(sys.argv[1] if sys.argv[1:] else "", main)())
