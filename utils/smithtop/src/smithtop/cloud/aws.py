"""Amazon EKS: the Kubernetes API with an IAM token, CPU and memory from
metrics-server, and managed datastores and buckets from CloudWatch.

  cluster             eks:ListClusters and eks:DescribeCluster, for the cluster
                      whose endpoint this is, and its region and CA
  Kubernetes reads    a token made the way `aws eks get-token` makes it: a
                      presigned sts:GetCallerIdentity URL, so no kubeconfig or
                      exec plugin is needed
  CPU and memory      metrics-server (metrics.k8s.io), which reports only the
                      present: charts fill in from the samples taken since
                      smithtop started
  volumes             the kubelet's stats summary, through nodes/proxy
  what pods are doing pods/log, a few lines from each running container
  log lines a minute  not available: CloudWatch keeps no counts without
                      Container Insights or a log store
  datastores          RDS and Aurora (AWS/RDS), ElastiCache (AWS/ElastiCache),
                      matched by host name
  buckets             AWS/S3 BucketSizeBytes and NumberOfObjects (daily)

Credentials come from boto3's usual chain: the connection's SERVICE_ACCOUNT is
an AWS profile name, or an IAM role ARN to assume; blank means the default
(AWS_PROFILE, SSO, environment, instance role). Nothing is written to AWS.
"""

from __future__ import annotations

import atexit
import base64
import os
import re
import tempfile
import threading
import time
from collections import deque
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from typing import Any

import requests

from .. import fmt
from ..config import Config
from ..errors import NoAccess, NotAvailable, NotConfigured, PanelError, PanelFailed, check_status, request_json
from ..kube import parse_quantity
from . import podlogs
from .base import CloudAdapter, ClusterResources, LogBatch, LogHistory, PodHistory, PodUsage, ResourceHistory

EKS_HOST = re.compile(r"\.([a-z]{2}(?:-gov)?-[a-z]+-\d)\.eks\.amazonaws\.com(?::\d+)?$")
ROLE_ARN = re.compile(r"^arn:aws[\w-]*:iam::\d{12}:role/")
TOKEN_LIFE = 10 * 60      # seconds a Kubernetes token is reused; EKS accepts them for 15
SAMPLE_EVERY = 10.0       # seconds between metrics-server reads, however many panels ask
KEEP = 2 * 3600           # seconds of samples kept for the charts

VIEW = ("an EKS access entry with AmazonEKSViewPolicy (or a RoleBinding to view), "
        "and eks:DescribeCluster")
METRICS = "metrics-server in the cluster (the view policy can read it)"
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
    creds = _call(lambda: base.client("sts").assume_role(
        RoleArn=who, RoleSessionName="smithtop", DurationSeconds=3600)["Credentials"],
        f"sts:AssumeRole {who}")
    return boto3.Session(aws_access_key_id=creds["AccessKeyId"],
                         aws_secret_access_key=creds["SecretAccessKey"],
                         aws_session_token=creds["SessionToken"], region_name=region)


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


def eks_token(session: Any, cluster: str, region: str) -> str:
    """A bearer token for an EKS cluster, as `aws eks get-token` makes it."""
    from botocore.signers import RequestSigner

    sts = session.client("sts", region_name=region)
    signer = RequestSigner(sts.meta.service_model.service_id, region, "sts", "v4",
                           session.get_credentials(), session.events)
    url = signer.generate_presigned_url(
        {"method": "GET", "body": {}, "context": {}, "headers": {"x-k8s-aws-id": cluster},
         "url": f"https://sts.{region}.amazonaws.com/?Action=GetCallerIdentity"
                "&Version=2011-06-15"},
        region_name=region, expires_in=60, operation_name="")
    return "k8s-aws-v1." + base64.urlsafe_b64encode(url.encode()).decode().rstrip("=")


def _ago(minutes: int, now: float) -> float:
    return now - minutes * 60


def _stamp(t: float) -> str:
    return fmt.rfc3339(datetime.fromtimestamp(t, UTC))


class AwsAdapter(CloudAdapter):
    name = "aws"
    needs = {
        "kube": VIEW,
        "pod_usage": METRICS,
        "pod_history": METRICS,
        "cluster_resources": METRICS,
        "node_history": METRICS,
        "volume_usage": "nodes/proxy get, for the kubelet's stats (the view policy hasn't it)",
        "recent_logs": "pods/log get (the view policy has it)",
        "log_history": "CloudWatch Container Insights or a log store; not read yet",
        "managed_datastore": f"{CLOUDWATCH}; rds:Describe* or elasticache:Describe* to match "
                             "a host",
        "bucket_metrics": CLOUDWATCH,
        "managed_postgres": "rds:DescribeDBInstances and rds:DescribeDBClusters",
        "managed_redis": "elasticache:DescribeReplicationGroups and "
                         "elasticache:DescribeCacheClusters",
    }

    def __init__(self, cfg: Config, session: Any = None, http: Any = None,
                 clock: Callable[[], float] = time.time, timeout: float = 15.0,
                 token_factory: Callable[[Any, str, str], str] = eks_token):
        self.cfg = cfg
        self._aws, self._http = session, http
        self._clock, self._timeout = clock, timeout
        self._token_factory = token_factory
        self._lock = threading.Lock()
        self._sample_lock = threading.Lock()
        self.region = ""
        self.cluster = ""
        self.identity = ""
        self._server = ""
        self._vpc = ""
        self._verify: bool | str = True
        self._token, self._token_at = "", 0.0
        self._clients: dict[str, Any] = {}
        # (epoch, {(ns, pod): (cores, bytes)}), (epoch, {node: (cores, bytes)}),
        # (epoch, cpu used, mem used, cpu limits, mem limits, cpu requests, mem requests)
        self._pods: deque = deque()
        self._nodes: deque = deque()
        self._totals: deque = deque()
        self._sampled = 0.0
        self._allocatable: tuple[float | None, float | None] = (None, None)

    # ------------------------------------------------------------- plumbing

    def _region_hint(self) -> str | None:
        m = EKS_HOST.search(self.cfg.cluster_endpoint.lower())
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
        who = f", as {self.identity}" if self.identity else ""
        if self.cluster:
            return f"EKS {self.region}/{self.cluster}{who}"
        return f"EKS cluster at {self.cfg.cluster_endpoint}"

    def _resolve(self) -> None:
        with self._lock:
            if self._server:
                return
        session = self._session()
        region = self._region_hint() or session.region_name
        if not region:
            raise NotConfigured("cannot tell the AWS region: give the cluster's API server "
                                "endpoint (…eks.amazonaws.com), or set a region in the profile")
        eks = session.client("eks", region_name=region)
        want = self.cfg.cluster_endpoint.lower().split(":")[0]
        names = []
        for page in _call(lambda: list(eks.get_paginator("list_clusters").paginate()),
                          "eks:ListClusters"):
            names += page.get("clusters") or []
        for name in names:
            c = _call(lambda n=name: eks.describe_cluster(name=n)["cluster"],
                      f"eks:DescribeCluster {name}")
            if (c.get("endpoint") or "").removeprefix("https://").lower() != want:
                continue
            ca = (c.get("certificateAuthority") or {}).get("data")
            if not ca:
                raise PanelFailed(f"EKS cluster {name} has no CA certificate")
            fd, path = tempfile.mkstemp(prefix="smithtop-", suffix=".crt")
            with os.fdopen(fd, "wb") as f:
                f.write(base64.b64decode(ca))
            atexit.register(lambda p=path: os.path.exists(p) and os.unlink(p))
            arn = _call(lambda: session.client("sts", region_name=region)
                        .get_caller_identity()["Arn"], "sts:GetCallerIdentity")
            with self._lock:
                self.region, self.cluster = region, c.get("name", name)
                self.identity = _short_arn(arn)
                self._server, self._verify = c["endpoint"].rstrip("/"), path
                self._vpc = (c.get("resourcesVpcConfig") or {}).get("vpcId", "")
            return
        raise NotAvailable(f"no EKS cluster in {region} has endpoint {self.cfg.cluster_endpoint}"
                           " (check the region and the AWS account the profile signs in to)")

    def _kube(self) -> tuple[Any, str]:
        self._resolve()
        with self._lock:
            now = self._clock()
            if not self._token or now - self._token_at > TOKEN_LIFE:
                self._token = self._token_factory(self._aws, self.cluster, self.region)
                self._token_at = now
            if self._http is None:
                self._http = requests.Session()
            return self._http, self._token

    def kube_get(self, path: str, what: str, params: dict | None = None) -> dict[str, Any]:
        http, token = self._kube()
        return request_json(http, "GET", self._server + path, what=what, params=params,
                            headers={"Authorization": f"Bearer {token}"}, verify=self._verify,
                            timeout=self._timeout, secrets=[token]) or {}

    def _kube_text(self, path: str, what: str, params: dict) -> str:
        http, token = self._kube()
        try:
            resp = http.request("GET", self._server + path, params=params,
                                headers={"Authorization": f"Bearer {token}"},
                                verify=self._verify, timeout=self._timeout)
        except requests.RequestException:
            return ""  # one container's logs; the rest still count
        check_status(resp, what, [token])
        return resp.text or ""

    # ------------------------------------------------------- metrics-server

    def _sample(self) -> None:
        """Reads metrics-server and the pods' requests and limits, at most once every
        SAMPLE_EVERY seconds, keeping KEEP seconds of samples."""
        with self._sample_lock:
            now = self._clock()
            if self._pods and now - self._sampled < SAMPLE_EVERY:
                return
            pods = self.kube_get("/apis/metrics.k8s.io/v1beta1/pods", "metrics-server pods")
            nodes = self.kube_get("/apis/metrics.k8s.io/v1beta1/nodes", "metrics-server nodes")
            per_pod: dict[tuple[str, str], tuple[float, float]] = {}
            for item in pods.get("items") or []:
                meta = item.get("metadata") or {}
                cpu = mem = 0.0
                for c in item.get("containers") or []:
                    usage = c.get("usage") or {}
                    cpu += parse_quantity(usage.get("cpu")) or 0.0
                    mem += parse_quantity(usage.get("memory")) or 0.0
                per_pod[(meta.get("namespace", ""), meta.get("name", ""))] = (cpu, mem)
            per_node = {}
            for item in nodes.get("items") or []:
                usage = item.get("usage") or {}
                per_node[(item.get("metadata") or {}).get("name", "")] = (
                    parse_quantity(usage.get("cpu")) or 0.0,
                    parse_quantity(usage.get("memory")) or 0.0)
            totals = self._specs()
            self._pods.append((now, per_pod))
            self._nodes.append((now, per_node))
            self._totals.append((now, sum(v[0] for v in per_pod.values()),
                                 sum(v[1] for v in per_pod.values()), *totals))
            self._sampled = now
            for q in (self._pods, self._nodes, self._totals):
                while q and now - q[0][0] > KEEP:
                    q.popleft()

    def _specs(self) -> tuple[float, float, float, float]:
        """Summed CPU and memory limits and requests of the pods still running, and
        what the nodes can give (kept for cluster_resources)."""
        pods = self.kube_get("/api/v1/pods", "Kubernetes pods list (all namespaces)",
                             params={"fieldSelector": "status.phase!=Succeeded,"
                                                      "status.phase!=Failed"})
        sums = {"limits": [0.0, 0.0], "requests": [0.0, 0.0]}
        for item in pods.get("items") or []:
            for c in (item.get("spec") or {}).get("containers") or []:
                res = c.get("resources") or {}
                for kind in sums:
                    got = res.get(kind) or {}
                    sums[kind][0] += parse_quantity(got.get("cpu")) or 0.0
                    sums[kind][1] += parse_quantity(got.get("memory")) or 0.0
        nodes = self.kube_get("/api/v1/nodes", "Kubernetes nodes list")
        cpu = mem = 0.0
        for n in nodes.get("items") or []:
            alloc = (n.get("status") or {}).get("allocatable") or {}
            cpu += parse_quantity(alloc.get("cpu")) or 0.0
            mem += parse_quantity(alloc.get("memory")) or 0.0
        self._allocatable = (cpu or None, mem or None)
        return sums["limits"][0], sums["limits"][1], sums["requests"][0], sums["requests"][1]

    def cluster_resources(self, minutes: int = 60) -> ClusterResources:
        self._sample()
        since = _ago(minutes, self._clock())
        rows = [r for r in self._totals if r[0] >= since]

        def series(i: int) -> list[tuple[str, float]]:
            return [(_stamp(r[0]), r[i]) for r in rows]

        cpu = ResourceHistory(usage=series(1), limits=series(3), requests=series(5),
                              allocatable=self._allocatable[0])
        mem = ResourceHistory(usage=series(2), limits=series(4), requests=series(6),
                              allocatable=self._allocatable[1])
        return ClusterResources(cpu, mem, minutes)

    def pod_usage(self, namespaces: list[str]) -> dict[tuple[str, str], PodUsage]:
        self._sample()
        latest = self._pods[-1][1] if self._pods else {}
        return {k: PodUsage(cpu, mem) for k, (cpu, mem) in latest.items() if k[0] in namespaces}

    def pod_history(self, namespaces: list[str], minutes: int = 15) -> PodHistory:
        self._sample()
        since = _ago(minutes, self._clock())
        out = PodHistory()
        for t, per_pod in self._pods:
            if t < since:
                continue
            stamp = _stamp(t)
            for k, (cpu, mem) in per_pod.items():
                if k[0] in namespaces:
                    out.cpu.setdefault(k, []).append((stamp, cpu))
                    out.memory.setdefault(k, []).append((stamp, mem))
        return out

    def node_history(self, minutes: int = 30) -> dict[str, tuple[list, list]]:
        self._sample()
        since = _ago(minutes, self._clock())
        out: dict[str, tuple[list, list]] = {}
        for t, per_node in self._nodes:
            if t < since:
                continue
            stamp = _stamp(t)
            for name, (cpu, mem) in per_node.items():
                cpus, mems = out.setdefault(name, ([], []))
                cpus.append((stamp, cpu))
                mems.append((stamp, mem))
        return out

    def volume_usage(self, namespaces: list[str]) -> dict[tuple[str, str], float]:
        """The fullest persistent volume of each pod, from each node's kubelet."""
        out: dict[tuple[str, str], float] = {}
        nodes = self.kube_get("/api/v1/nodes", "Kubernetes nodes list")
        for n in nodes.get("items") or []:
            name = (n.get("metadata") or {}).get("name", "")
            summary = self.kube_get(f"/api/v1/nodes/{name}/proxy/stats/summary",
                                    "kubelet stats summary")
            for pod in summary.get("pods") or []:
                ref = pod.get("podRef") or {}
                key = (ref.get("namespace", ""), ref.get("name", ""))
                if key[0] not in namespaces:
                    continue
                for v in pod.get("volume") or []:
                    if not v.get("pvcRef") or not v.get("capacityBytes"):
                        continue
                    used = (v.get("usedBytes") or 0) / v["capacityBytes"]
                    out[key] = max(out.get(key, 0.0), used)
        return out

    # ------------------------------------------------------------- logs

    def log_history(self, namespaces: list[str], minutes: int = 60) -> LogHistory:
        raise NotAvailable("EKS keeps no log-line counts without Container Insights or a log "
                           "store; the logs chart counts the pod logs read since smithtop "
                           "started")

    def recent_logs(self, namespaces: list[str], since: str, until: str | None = None,
                    pages: int = 3) -> LogBatch:
        return podlogs.read(self.kube_get, self._kube_text, namespaces, since, until, pages)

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
