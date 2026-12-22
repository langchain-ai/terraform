"""Amazon EKS: the generic Kubernetes adapter (kubeconfig context, metrics-server,
kubelet, pod logs), plus what only AWS knows: managed datastores and buckets from
CloudWatch.

  cluster             eks:ListClusters and eks:DescribeCluster, for the cluster
                      whose endpoint is the kubeconfig context's server (its
                      region comes from the endpoint's host name), and its VPC
  datastores          RDS and Aurora (AWS/RDS), ElastiCache (AWS/ElastiCache),
                      matched by host name
  buckets             AWS/S3 BucketSizeBytes and NumberOfObjects (daily)
  log lines a minute  not available: CloudWatch keeps no counts without
                      Container Insights or a log store

Kubernetes access is the kubeconfig's own (usually `aws eks get-token`, which
`aws eks update-kubeconfig` writes). AWS API calls use boto3's usual chain: the
connection's SERVICE_ACCOUNT is an AWS profile name, or an IAM role ARN to
assume; blank means the default (AWS_PROFILE, SSO, environment, instance role).
Nothing is written to AWS.
"""

from __future__ import annotations

import re
import threading
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from typing import Any

from .. import fmt
from ..config import Config
from ..errors import NoAccess, NotAvailable, NotConfigured, PanelError, PanelFailed
from .base import LogHistory
from .kubeconfig import KubeAPI
from .kubernetes import KubernetesAdapter

EKS_HOST = re.compile(r"\.([a-z]{2}(?:-gov)?-[a-z]+-\d)\.eks\.amazonaws\.com(?::\d+)?$")
ROLE_ARN = re.compile(r"^arn:aws[\w-]*:iam::\d{12}:role/")

VIEW = ("an EKS access entry with AmazonEKSViewPolicy (cluster-wide) and the extra "
        "ClusterRole in the README (nodes, metrics.k8s.io)")
METRICS = ("metrics-server in the cluster, and get/list on pods and nodes in metrics.k8s.io "
           "(the view policy hasn't it: the README's extra ClusterRole)")
CLOUDWATCH = "cloudwatch:GetMetricData"
LOGIN_FIX = "sign in again: aws sso login (with --profile, if the connection names one)"


def aws_session(cfg: Config, region: str | None = None) -> Any:
    """A boto3 session as the connection's profile, or its role, or the default chain."""
    try:
        import boto3
    except ImportError:
        raise NotConfigured("the boto3 package is missing: reinstall smithtop "
                            "(pip install -e . in its folder)") from None
    who = cfg.service_account
    if who and not ROLE_ARN.match(who):
        try:
            return boto3.Session(profile_name=who, region_name=region)
        except Exception as e:  # botocore.exceptions.ProfileNotFound
            raise NotConfigured(f"no AWS profile {who}: {_first_line(e)}") from None
    base = boto3.Session(region_name=region)
    if not who:
        return base
    from botocore.credentials import RefreshableCredentials
    from botocore.session import get_session

    def assume() -> dict[str, Any]:
        c = _call(lambda: base.client("sts").assume_role(
            RoleArn=who, RoleSessionName="smithtop", DurationSeconds=3600)["Credentials"],
            f"sts:AssumeRole {who}")
        return {"access_key": c["AccessKeyId"], "secret_key": c["SecretAccessKey"],
                "token": c["SessionToken"], "expiry_time": c["Expiration"].isoformat()}

    # Static keys from one AssumeRole died after an hour and every panel said "aws sso
    # login"; botocore calls `assume` again before they lapse, for cached clients too.
    bc = get_session()
    bc._credentials = RefreshableCredentials.create_from_metadata(
        assume(), refresh_using=assume, method="sts-assume-role")
    return boto3.Session(botocore_session=bc, region_name=region)


def _first_line(e: BaseException) -> str:
    text = str(e).strip().splitlines()
    return (text[0] if text else type(e).__name__)[:160]


def _call(fn: Callable[[], Any], what: str) -> Any:
    """Runs one AWS API call, raising the PanelError that fits its failure."""
    from botocore import exceptions as bx

    try:
        return fn()
    except bx.ClientError as e:
        code = (e.response.get("Error") or {}).get("Code", "")
        msg = (e.response.get("Error") or {}).get("Message", "")[:140]
        if code in ("AccessDenied", "AccessDeniedException", "UnauthorizedOperation",
                    "UnrecognizedClientException", "AuthorizationError") \
                or "not authorized" in msg:
            raise NoAccess(f"{what}: {code} {msg}".strip()) from None
        if code in ("ExpiredToken", "ExpiredTokenException", "InvalidClientTokenId"):
            raise NoAccess(f"{what}: your AWS credentials have expired; {LOGIN_FIX}") from None
        if code.endswith("NotFound") or code.endswith("NotFoundFault") \
                or code == "ResourceNotFoundException":
            raise NotAvailable(f"{what}: {code}") from None
        raise PanelFailed(f"{what}: {code} {msg}".strip()) from None
    except (bx.NoCredentialsError, bx.SSOTokenLoadError, bx.UnauthorizedSSOTokenError,
            bx.TokenRetrievalError) as e:
        raise NotConfigured(f"{what}: no usable AWS credentials ({_first_line(e)}); "
                            f"{LOGIN_FIX}") from None
    except bx.ProfileNotFound as e:
        raise NotConfigured(f"{what}: {_first_line(e)}") from None
    except (bx.EndpointConnectionError, bx.ConnectTimeoutError, bx.ReadTimeoutError) as e:
        raise PanelFailed(f"{what}: {type(e).__name__}") from None
    except bx.BotoCoreError as e:
        raise PanelFailed(f"{what}: {_first_line(e)}") from None


class AwsAdapter(KubernetesAdapter):
    name = "aws"
    needs = {
        **KubernetesAdapter.needs,
        "kube": VIEW,
        "pod_usage": METRICS,
        "pod_history": METRICS,
        "cluster_resources": METRICS,
        "node_history": METRICS,
        "volume_usage": "nodes/proxy get, for the kubelet's stats (optional; the view policy hasn't it)",
        "recent_logs": "pods/log get (the view policy has it)",
        "log_history": "CloudWatch Container Insights or a log store; not read yet",
        "managed_datastore": f"eks:DescribeCluster, {CLOUDWATCH}; rds:Describe* or "
                             "elasticache:Describe* to match a host",
        "bucket_metrics": CLOUDWATCH,
        "managed_postgres": "rds:DescribeDBInstances and rds:DescribeDBClusters",
        "managed_redis": "elasticache:DescribeReplicationGroups and "
                         "elasticache:DescribeCacheClusters",
    }

    def __init__(self, cfg: Config, api: KubeAPI | None = None, session: Any = None,
                 clock: Callable[[], float] | None = None):
        super().__init__(cfg, api, **({"clock": clock} if clock else {}))
        self._aws = session
        self._lock = threading.Lock()
        self.region = ""
        self.cluster = ""
        self.identity = ""
        self._vpc = ""
        self._found = False
        self._clients: dict[str, Any] = {}

    # ------------------------------------------------------------- plumbing

    def _region_hint(self) -> str | None:
        m = EKS_HOST.search(urlsplit_host(self.creds.server))
        return m.group(1) if m else None

    def _session(self) -> Any:
        if self._aws is None:
            self._aws = aws_session(self.cfg, self._region_hint())
        return self._aws

    def client(self, service: str) -> Any:
        with self._lock:
            if service not in self._clients:
                self._clients[service] = self._session().client(
                    service, region_name=self.region or self._region_hint())
            return self._clients[service]

    def describe(self) -> str:
        who = f", AWS as {self.identity}" if self.identity else ""
        if self.cluster:
            return f"{super().describe()} · EKS {self.region}/{self.cluster}{who}"
        return super().describe()

    def _resolve(self) -> None:
        """Finds the EKS cluster behind the kubeconfig's server, for CloudWatch and the
        datastores in its VPC; Kubernetes reads never wait on it."""
        with self._lock:
            if self._found:
                return
        session = self._session()
        region = self._region_hint() or session.region_name
        if not region:
            raise NotConfigured("cannot tell the AWS region: the kubeconfig's server isn't "
                                "an …eks.amazonaws.com endpoint, and the profile sets none")
        eks = session.client("eks", region_name=region)
        want = urlsplit_host(self.creds.server).split(":")[0]
        names = []
        for page in _call(lambda: list(eks.get_paginator("list_clusters").paginate()),
                          "eks:ListClusters"):
            names += page.get("clusters") or []
        for name in names:
            c = _call(lambda n=name: eks.describe_cluster(name=n)["cluster"],
                      f"eks:DescribeCluster {name}")
            if urlsplit_host(c.get("endpoint") or "") != want:
                continue
            arn = _call(lambda: session.client("sts", region_name=region)
                        .get_caller_identity()["Arn"], "sts:GetCallerIdentity")
            with self._lock:
                self.region, self.cluster = region, c.get("name", name)
                self.identity = _short_arn(arn)
                self._vpc = (c.get("resourcesVpcConfig") or {}).get("vpcId", "")
                self._found = True
            return
        raise NotAvailable(f"no EKS cluster in {region} has endpoint {want} (check the AWS "
                           "account the profile signs in to)")

    def log_history(self, namespaces: list[str], minutes: int = 60) -> LogHistory:
        raise NotAvailable("EKS keeps no log-line counts without Container Insights or a log "
                           "store; the logs chart counts the pod logs read since smithtop "
                           "started")

    # ------------------------------------------------------------ CloudWatch

    def _latest(self, namespace: str, queries: list[tuple[str, str, dict[str, str], str]],
                minutes: int = 15, period: int = 60) -> dict[str, float | None]:
        """The newest value of each (key, metric, dimensions, statistic) query."""
        self._resolve()
        end = datetime.now(UTC)
        body = [{"Id": f"m{i}", "ReturnData": True,
                 "MetricStat": {"Metric": {"Namespace": namespace, "MetricName": metric,
                                           "Dimensions": [{"Name": k, "Value": v}
                                                          for k, v in dims.items()]},
                                "Period": period, "Stat": stat}}
                for i, (_, metric, dims, stat) in enumerate(queries)]
        cw = self.client("cloudwatch")
        data = _call(lambda: cw.get_metric_data(
            MetricDataQueries=body, StartTime=end - timedelta(minutes=minutes), EndTime=end,
            ScanBy="TimestampDescending"), f"CloudWatch {namespace}")
        by_id = {r["Id"]: (r.get("Values") or [None])[0]
                 for r in data.get("MetricDataResults") or []}
        return {key: by_id.get(f"m{i}") for i, (key, *_rest) in enumerate(queries)}

    # ------------------------------------------------------------ datastores

    def managed_datastore(self, ref) -> tuple[str, dict[str, str]]:
        """The RDS instance or ElastiCache cluster at a datastore's host: its name,
        state ("ok" while available) and metrics."""
        self._resolve()
        host = (ref.host or "").lower()
        if not host:
            raise NotAvailable("no host to match to an AWS resource")
        if ref.kind == "postgres":
            return self._rds(host)
        if ref.kind == "redis":
            return self._elasticache(host)
        raise NotAvailable(f"no AWS metrics for {ref.kind}")

    def _rds(self, host: str) -> tuple[str, dict[str, str]]:
        rds = self.client("rds")
        pages = _call(lambda: list(rds.get_paginator("describe_db_instances").paginate()),
                      "rds:DescribeDBInstances")
        for page in pages:
            for db in page.get("DBInstances") or []:
                if ((db.get("Endpoint") or {}).get("Address") or "").lower() == host:
                    return self._rds_metrics(db["DBInstanceIdentifier"], "DBInstanceIdentifier",
                                             db.get("DBInstanceStatus"),
                                             db.get("AllocatedStorage"))
        clusters = _call(lambda: list(rds.get_paginator("describe_db_clusters").paginate()),
                         "rds:DescribeDBClusters")
        for page in clusters:
            for c in page.get("DBClusters") or []:
                if host in ((c.get("Endpoint") or "").lower(),
                            (c.get("ReaderEndpoint") or "").lower()):
                    return self._rds_metrics(c["DBClusterIdentifier"], "DBClusterIdentifier",
                                             c.get("Status"), None)
        raise NotAvailable(f"{host} is not an RDS instance or Aurora cluster in {self.region}")

    def _rds_metrics(self, ident: str, dim: str, status: str | None,
                     allocated_gib: int | None) -> tuple[str, dict[str, str]]:
        d = {dim: ident}
        v = self._latest("AWS/RDS", [("conns", "DatabaseConnections", d, "Average"),
                                     ("cpu", "CPUUtilization", d, "Average"),
                                     ("free_mem", "FreeableMemory", d, "Average"),
                                     ("free_disk", "FreeStorageSpace", d, "Average")])
        disk = "-"
        if allocated_gib and v["free_disk"] is not None:
            disk = fmt.pct(1 - v["free_disk"] / (allocated_gib * 2**30))
        mem = f"{fmt.size(v['free_mem'])} free" if v["free_mem"] is not None else "-"
        return (f"RDS {ident}",
                {"conns": fmt.num(v["conns"]), "cpu": fmt.pct(v["cpu"], fraction=False),
                 "mem": mem, "disk": disk, "state": _available(status)})

    def _elasticache(self, host: str) -> tuple[str, dict[str, str]]:
        ec = self.client("elasticache")
        groups = _call(lambda: list(ec.get_paginator("describe_replication_groups").paginate()),
                       "elasticache:DescribeReplicationGroups")
        for page in groups:
            for g in page.get("ReplicationGroups") or []:
                ends = [(g.get("ConfigurationEndpoint") or {}).get("Address")]
                for ng in g.get("NodeGroups") or []:
                    ends += [(ng.get("PrimaryEndpoint") or {}).get("Address"),
                             (ng.get("ReaderEndpoint") or {}).get("Address")]
                    ends += [((m.get("ReadEndpoint") or {}).get("Address"))
                             for m in ng.get("NodeGroupMembers") or []]
                if host in {(e or "").lower() for e in ends}:
                    members = g.get("MemberClusters") or []
                    return self._redis_metrics(g["ReplicationGroupId"], members,
                                               g.get("Status"))
        clusters = _call(lambda: list(ec.get_paginator("describe_cache_clusters")
                                      .paginate(ShowCacheNodeInfo=True)),
                         "elasticache:DescribeCacheClusters")
        for page in clusters:
            for c in page.get("CacheClusters") or []:
                ends = [((n.get("Endpoint") or {}).get("Address") or "").lower()
                        for n in c.get("CacheNodes") or []]
                if host in ends:
                    return self._redis_metrics(c["CacheClusterId"], [c["CacheClusterId"]],
                                               c.get("CacheClusterStatus"))
        raise NotAvailable(f"{host} is not an ElastiCache cluster in {self.region}")

    def _redis_metrics(self, name: str, members: list[str],
                       status: str | None) -> tuple[str, dict[str, str]]:
        """Connections summed over the nodes; CPU and memory of the busiest one."""
        queries = []
        for i, m in enumerate(members[:10]):
            d = {"CacheClusterId": m}
            queries += [(f"conns{i}", "CurrConnections", d, "Average"),
                        (f"cpu{i}", "EngineCPUUtilization", d, "Average"),
                        (f"mem{i}", "DatabaseMemoryUsagePercentage", d, "Average")]
        v = self._latest("AWS/ElastiCache", queries) if queries else {}

        def pick(prefix: str, combine: Callable[[list[float]], float]) -> float | None:
            got = [x for k, x in v.items() if k.startswith(prefix) and x is not None]
            return combine(got) if got else None

        return (f"ElastiCache {name}",
                {"conns": fmt.num(pick("conns", sum)),
                 "cpu": fmt.pct(pick("cpu", max), fraction=False),
                 "mem": fmt.pct(pick("mem", max), fraction=False), "disk": "-",
                 "state": _available(status)})

    def datastore_candidates(self) -> list[tuple[str, str]]:
        """RDS Postgres instances and Aurora PostgreSQL clusters, and ElastiCache
        Redis or Valkey, in the cluster's VPC."""
        self._resolve()
        if not self._vpc:
            return []
        out: list[tuple[str, str]] = []
        rds = self.client("rds")
        for page in _call(lambda: list(rds.get_paginator("describe_db_instances").paginate()),
                          "rds:DescribeDBInstances"):
            for db in page.get("DBInstances") or []:
                vpc = (db.get("DBSubnetGroup") or {}).get("VpcId")
                host = (db.get("Endpoint") or {}).get("Address")
                if vpc == self._vpc and host and db.get("Engine") == "postgres":
                    out.append(("postgres", host))
        for page in _call(lambda: list(rds.get_paginator("describe_db_clusters").paginate()),
                          "rds:DescribeDBClusters"):
            for c in page.get("DBClusters") or []:
                if c.get("Engine") == "aurora-postgresql" and c.get("Endpoint") \
                        and self._in_vpc_subnets(c.get("DBSubnetGroup")):
                    out.append(("postgres", c["Endpoint"]))
        ec = self.client("elasticache")
        groups = {g["CacheSubnetGroupName"]: g.get("VpcId") for page in _call(
            lambda: list(ec.get_paginator("describe_cache_subnet_groups").paginate()),
            "elasticache:DescribeCacheSubnetGroups") for g in page.get("CacheSubnetGroups") or []}
        seen: set[str] = set()
        clusters = _call(lambda: list(ec.get_paginator("describe_cache_clusters")
                                      .paginate(ShowCacheNodeInfo=True)),
                         "elasticache:DescribeCacheClusters")
        primaries = {}
        for page in _call(lambda: list(ec.get_paginator("describe_replication_groups")
                                       .paginate()), "elasticache:DescribeReplicationGroups"):
            for g in page.get("ReplicationGroups") or []:
                ends = [(g.get("ConfigurationEndpoint") or {}).get("Address")] + [
                    (ng.get("PrimaryEndpoint") or {}).get("Address")
                    for ng in g.get("NodeGroups") or []]
                primaries[g["ReplicationGroupId"]] = next((e for e in ends if e), "")
        for page in clusters:
            for c in page.get("CacheClusters") or []:
                if groups.get(c.get("CacheSubnetGroupName")) != self._vpc \
                        or c.get("Engine") not in ("redis", "valkey"):
                    continue
                group = c.get("ReplicationGroupId")
                host = primaries.get(group) if group else next(
                    ((n.get("Endpoint") or {}).get("Address")
                     for n in c.get("CacheNodes") or []), "")
                if host and host not in seen:
                    seen.add(host)
                    out.append(("redis", host))
        return out

    def _in_vpc_subnets(self, subnet_group: str | None) -> bool:
        if not subnet_group:
            return False
        rds = self.client("rds")
        got = _call(lambda: rds.describe_db_subnet_groups(DBSubnetGroupName=subnet_group),
                    "rds:DescribeDBSubnetGroups")
        return any(g.get("VpcId") == self._vpc for g in got.get("DBSubnetGroups") or [])

    def bucket_metrics(self, buckets) -> dict[str, dict[str, str]]:
        """Size and object count of each S3 bucket; S3 reports them once a day."""
        out: dict[str, dict[str, str]] = {}
        s3 = [b for b in buckets if b.engine == "S3"]
        if not s3:
            return out
        queries = []
        for i, b in enumerate(s3):
            queries += [(f"size{i}", "BucketSizeBytes",
                         {"BucketName": b.name, "StorageType": "StandardStorage"}, "Average"),
                        (f"objects{i}", "NumberOfObjects",
                         {"BucketName": b.name, "StorageType": "AllStorageTypes"}, "Average")]
        try:
            v = self._latest("AWS/S3", queries, minutes=3 * 24 * 60, period=86400)
        except PanelError as e:
            return {b.name: {"size": e.status, "objects": "-", "req": "-", "err": "-"}
                    for b in s3}
        for i, b in enumerate(s3):
            size, objects = v.get(f"size{i}"), v.get(f"objects{i}")
            # Request counts need request metrics turned on per bucket, so they're left out.
            out[b.name] = {"size": fmt.size(size) if size is not None else "not yet",
                           "objects": fmt.num(objects), "req": "-", "err": "-"}
        return out


def _available(status: str | None) -> str:
    return "ok" if status == "available" else (status or "unknown").lower()


SSO_ROLE = re.compile(r"^AWSReservedSSO_(.+)_[0-9a-f]{16}$")


def _short_arn(arn: str) -> str:
    """Who an ARN is, briefly: a role's name and session (an SSO permission set's
    name, marked sso), or user/name."""
    tail = arn.split(":", 5)[-1]
    if not tail.startswith("assumed-role/"):
        return tail
    role, _, session = tail.removeprefix("assumed-role/").partition("/")
    m = SSO_ROLE.match(role)
    return f"{m.group(1)} (sso) {session}" if m else f"{role}/{session}"


def urlsplit_host(url: str) -> str:
    """The lower-case host[:port] of a URL or bare endpoint."""
    return url.lower().removeprefix("https://").removeprefix("http://").rstrip("/")
