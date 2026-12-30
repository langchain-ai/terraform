import base64
from datetime import UTC, datetime, timedelta

import boto3
import pytest
from botocore.exceptions import ClientError, SSOTokenLoadError

from smithtop.cloud.aws import AwsAdapter, aws_session
from smithtop.config import Config
from smithtop.errors import NoAccess, NotAvailable, NotConfigured
from smithtop.kube import BucketRef, DatastoreRef

from .conftest import FakeSession
from .fake_cluster import kube_api

HOST = "abc123.gr7.us-west-2.eks.amazonaws.com"
TOKEN = "k8s-aws-v1.test-token-do-not-print"
CONTEXT = "arn:aws:eks:us-west-2:123456789012:cluster/dev"
CA = base64.b64encode(b"-----BEGIN CERTIFICATE-----\n").decode()
VPC = "vpc-1"


class Pages:
    def __init__(self, pages):
        self.pages = pages

    def paginate(self, **_):
        return iter(self.pages)


class Client:
    """A boto3 client: methods and paginators return canned data, or raise."""

    def __init__(self, **calls):
        self.calls = calls
        self.made: list[tuple[str, dict]] = []

    def __getattr__(self, name):
        if name not in self.calls:
            raise AttributeError(name)

        def call(**kwargs):
            self.made.append((name, kwargs))
            got = self.calls[name]
            if isinstance(got, Exception):
                raise got
            return got(**kwargs) if callable(got) else got
        return call

    def get_paginator(self, name):
        got = self.calls[name]
        if isinstance(got, Exception):
            raise got
        return Pages(got)


class Session:
    region_name = "us-west-2"

    def __init__(self, **clients):
        self.clients = clients

    def client(self, name, region_name=None):
        return self.clients[name]


def cluster(name, host):
    return {"cluster": {"name": name, "endpoint": f"https://{host}",
                        "certificateAuthority": {"data": CA},
                        "resourcesVpcConfig": {"vpcId": VPC}}}


def eks(**more):
    clusters = {"other": cluster("other", "zzz.gr7.us-west-2.eks.amazonaws.com"),
                "dev": cluster("dev", HOST)}
    return Client(list_clusters=[{"clusters": ["other", "dev"]}],
                  describe_cluster=lambda name: clusters[name], **more)


def sts():
    return Client(get_caller_identity={
        "Arn": "arn:aws:sts::123456789012:assumed-role/"
               "AWSReservedSSO_ReadOnly_0123456789abcdef/someone@example.com"})


def adapter(tmp_path, endpoint=HOST, http=None, clock=None, kubelet_stats=False, **clients):
    http = http or FakeSession()
    api = kube_api(tmp_path, http, server=f"https://{endpoint}", context=CONTEXT,
                   user={"token": TOKEN})
    return AwsAdapter(Config(cloud="aws", kubelet_stats=kubelet_stats), api, session=Session(eks=eks(), sts=sts(), **clients),
                      clock=clock or (lambda: 1000.0))


def denied(op):
    return ClientError({"Error": {"Code": "AccessDenied",
                                  "Message": "User is not authorized to perform " + op}}, op)


def test_the_cluster_is_found_by_the_kubeconfig_servers_host(tmp_path):
    a = adapter(tmp_path)
    a._resolve()
    assert (a.region, a.cluster) == ("us-west-2", "dev")
    assert a.describe().endswith("EKS us-west-2/dev, AWS as ReadOnly (sso) someone@example.com")


def test_kubernetes_reads_never_call_aws(tmp_path):
    # Kubernetes access is the kubeconfig's; AWS is asked only for CloudWatch and datastores.
    http = FakeSession().add("GET", "/api/v1/nodes", (200, {"items": [{"metadata": {}}]}))
    a = adapter(tmp_path, http=http)
    assert a.kube_get("/api/v1/nodes", "nodes")["items"]
    _, url, kw = http.calls[0]
    assert url == f"https://{HOST}/api/v1/nodes"
    assert kw["headers"] == {"Authorization": f"Bearer {TOKEN}"}
    assert a._aws.clients["eks"].made == [] and a.cluster == ""


def test_an_endpoint_no_cluster_has_is_unavailable(tmp_path):
    with pytest.raises(NotAvailable, match="no EKS cluster in us-west-2"):
        adapter(tmp_path, endpoint="nope.gr7.us-west-2.eks.amazonaws.com")._resolve()


def test_a_refused_read_says_so_without_the_token(tmp_path):
    http = FakeSession().add("GET", "/api/v1/pods", (403, {"message": f"bad token {TOKEN}"}))
    with pytest.raises(NoAccess) as e:
        adapter(tmp_path, http=http).kube_get("/api/v1/pods", "pods")
    assert TOKEN not in str(e.value)


def test_aws_errors_map_to_panel_states(tmp_path):
    a = adapter(tmp_path)
    a._aws.clients["eks"].calls["list_clusters"] = denied("eks:ListClusters")
    with pytest.raises(NoAccess, match="AccessDenied"):
        a._resolve()
    b = adapter(tmp_path)
    b._aws.clients["eks"].calls["list_clusters"] = SSOTokenLoadError(error_msg="expired")
    with pytest.raises(NotConfigured, match="aws sso login"):
        b._resolve()


def metrics_cluster(cpu="250m"):
    return (FakeSession()
            .add("GET", "/apis/metrics.k8s.io/v1beta1/pods", (200, {"items": [
                {"metadata": {"namespace": "langsmith", "name": "backend-1"},
                 "containers": [{"usage": {"cpu": cpu, "memory": "512Mi"}}]},
                {"metadata": {"namespace": "kube-system", "name": "coredns"},
                 "containers": [{"usage": {"cpu": "5m", "memory": "20Mi"}}]}]}))
            .add("GET", "/apis/metrics.k8s.io/v1beta1/nodes", (200, {"items": [
                {"metadata": {"name": "ip-10-0-1-2"}, "usage": {"cpu": "1", "memory": "4Gi"}}]}))
            .add("GET", "/api/v1/pods", (200, {"items": [{"spec": {"containers": [
                {"resources": {"requests": {"cpu": "1", "memory": "2Gi"},
                               "limits": {"cpu": "2", "memory": "4Gi"}}}]}}]}))
            .add("GET", "/api/v1/nodes", (200, {"items": [{"status": {"allocatable": {
                "cpu": "8", "memory": "32Gi"}}}]})))


def test_metrics_server_samples_build_up_the_charts(tmp_path):
    now = [1000.0]
    http = metrics_cluster()
    a = adapter(tmp_path, http=http, clock=lambda: now[0])
    usage = a.pod_usage(["langsmith"])
    assert list(usage) == [("langsmith", "backend-1")]
    assert usage[("langsmith", "backend-1")].cpu_cores == pytest.approx(0.25)
    reads = len(http.calls)
    a.cluster_resources()  # within the sampling interval: no new reads
    assert len(http.calls) == reads
    now[0] += 30
    res = a.cluster_resources(minutes=60)
    assert len(res.cpu.usage) == 2 and res.cpu.usage[-1][1] == pytest.approx(0.255)
    assert res.cpu.limits[-1][1] == 2 and res.memory.allocatable == 32 * 2**30
    assert len(a.node_history()["ip-10-0-1-2"][0]) == 2
    assert len(a.pod_history(["langsmith"]).cpu[("langsmith", "backend-1")]) == 2


def rds():
    return Client(
        describe_db_instances=[{"DBInstances": [
            {"DBInstanceIdentifier": "ls-pg", "DBInstanceStatus": "available",
             "AllocatedStorage": 100, "Engine": "postgres",
             "Endpoint": {"Address": "ls-pg.x.us-west-2.rds.amazonaws.com"},
             "DBSubnetGroup": {"VpcId": VPC}},
            {"DBInstanceIdentifier": "elsewhere", "Engine": "postgres",
             "Endpoint": {"Address": "elsewhere.x.us-west-2.rds.amazonaws.com"},
             "DBSubnetGroup": {"VpcId": "vpc-2"}}]}],
        describe_db_clusters=[{"DBClusters": []}])


def elasticache():
    return Client(
        describe_replication_groups=[{"ReplicationGroups": [
            {"ReplicationGroupId": "ls-redis", "Status": "available",
             "MemberClusters": ["ls-redis-001", "ls-redis-002"],
             "NodeGroups": [{"PrimaryEndpoint": {"Address": "master.ls-redis.x.cache.amazonaws.com"}}]}]}],
        describe_cache_clusters=[{"CacheClusters": [
            {"CacheClusterId": "ls-redis-001", "ReplicationGroupId": "ls-redis",
             "CacheSubnetGroupName": "sg", "Engine": "redis"}]}],
        describe_cache_subnet_groups=[{"CacheSubnetGroups": [
            {"CacheSubnetGroupName": "sg", "VpcId": VPC}]}])


def cloudwatch(values):
    def get(MetricDataQueries, **_):
        out = []
        for q in MetricDataQueries:
            name = q["MetricStat"]["Metric"]["MetricName"]
            out.append({"Id": q["Id"], "Values": [values[name]] if name in values else []})
        return {"MetricDataResults": out}
    return Client(get_metric_data=get)


def test_rds_and_elasticache_are_matched_by_host(tmp_path):
    cw = cloudwatch({"DatabaseConnections": 24, "CPUUtilization": 6.0,
                     "FreeableMemory": 2 * 2**30, "FreeStorageSpace": 75 * 2**30,
                     "CurrConnections": 10, "EngineCPUUtilization": 3.0,
                     "DatabaseMemoryUsagePercentage": 1.5})
    a = adapter(tmp_path, rds=rds(), elasticache=elasticache(), cloudwatch=cw)
    name, m = a.managed_datastore(DatastoreRef(
        "postgres", "LangSmith", "external", host="ls-pg.x.us-west-2.rds.amazonaws.com"))
    assert name == "RDS ls-pg"
    assert m == {"conns": "24", "cpu": "6.0%", "mem": "2.0GiB free", "disk": "25.0%",
                 "state": "ok"}
    name, m = a.managed_datastore(DatastoreRef(
        "redis", "LangSmith", "external", host="master.ls-redis.x.cache.amazonaws.com"))
    assert name == "ElastiCache ls-redis"
    assert (m["conns"], m["cpu"], m["mem"], m["state"]) == ("20", "3.0%", "1.5%", "ok")
    with pytest.raises(NotAvailable, match="not an RDS instance"):
        a.managed_datastore(DatastoreRef("postgres", "LangSmith", "external", host="db.example"))


def test_a_datastore_listing_refused_is_no_access(tmp_path):
    a = adapter(tmp_path, rds=Client(describe_db_instances=denied("rds:DescribeDBInstances")))
    with pytest.raises(NoAccess):
        a.managed_datastore(DatastoreRef("postgres", "LangSmith", "external", host="h"))


def test_bucket_size_and_objects_and_not_yet(tmp_path):
    cw = cloudwatch({"BucketSizeBytes": 3 * 2**30, "NumberOfObjects": 1200})
    a = adapter(tmp_path, cloudwatch=cw)
    got = a.bucket_metrics([BucketRef("S3", "traces", "LangSmith traces"),
                            BucketRef("GCS", "elsewhere", "x")])
    assert got == {"traces": {"size": "3.0GiB", "objects": "1.2k", "req": "-", "err": "-"}}
    empty = adapter(tmp_path, cloudwatch=cloudwatch({})).bucket_metrics([BucketRef("S3", "new", "x")])
    assert empty["new"]["size"] == "not yet"


def test_candidates_are_the_datastores_in_the_clusters_vpc(tmp_path):
    a = adapter(tmp_path, rds=rds(), elasticache=elasticache())
    assert a.datastore_candidates() == [
        ("postgres", "ls-pg.x.us-west-2.rds.amazonaws.com"),
        ("redis", "master.ls-redis.x.cache.amazonaws.com")]


def test_assumed_role_credentials_are_renewed_through_sts(tmp_path, monkeypatch):
    calls = []

    class Sts:
        def assume_role(self, **kw):
            calls.append(kw)
            # Expires inside botocore's refresh window, so the next read renews.
            return {"Credentials": {"AccessKeyId": f"AK{len(calls)}", "SecretAccessKey": "s",
                                    "SessionToken": "t",
                                    "Expiration": datetime.now(UTC) + timedelta(seconds=30)}}

    class Base:
        def client(self, name):
            return Sts()

    real = boto3.Session
    monkeypatch.setattr(boto3, "Session",
                        lambda *a, **kw: real(*a, **kw) if "botocore_session" in kw else Base())
    cfg = Config(cloud="aws",
                 service_account="arn:aws:iam::123456789012:role/reader")
    session = aws_session(cfg, "us-west-2")
    assert session.get_credentials().get_frozen_credentials().access_key == "AK2"
    assert len(calls) == 2


def test_volume_use_from_the_kubelet_is_off_until_turned_on_and_never_asks_for_it(tmp_path):
    http = FakeSession()  # any request would fail: nothing is registered
    with pytest.raises(NotAvailable, match="Prometheus.*smithtop config > Settings"):
        adapter(tmp_path, http=http).volume_usage(["ls"])
    assert not [url for _, url, _ in http.calls if "/proxy/stats" in url or "/nodes" in url]
    assert "exec" in AwsAdapter.needs["volume_usage"]


def test_volume_use_without_nodes_proxy_is_unavailable_not_failed(tmp_path):
    http = (FakeSession()
            .add("GET", "/api/v1/nodes", (200, {"items": [{"metadata": {"name": "n1"}},
                                                         {"metadata": {"name": "n2"}}]}))
            .add("GET", "/proxy/stats/summary", (403, {"message": "forbidden"})))
    with pytest.raises(NotAvailable, match="nodes/proxy"):
        adapter(tmp_path, http=http, kubelet_stats=True).volume_usage(["ls"])


def test_volume_use_reads_every_node(tmp_path):
    summary = {"pods": [{"podRef": {"namespace": "ls", "name": "pg-0"}, "volume": [
        {"pvcRef": {"name": "data"}, "capacityBytes": 100, "usedBytes": 40}]}]}
    http = (FakeSession()
            .add("GET", "/api/v1/nodes", (200, {"items": [{"metadata": {"name": "n1"}},
                                                         {"metadata": {"name": "n2"}}]}))
            .add("GET", "/nodes/n1/proxy/stats/summary", (200, summary))
            .add("GET", "/nodes/n2/proxy/stats/summary", (200, {"pods": []})))
    assert adapter(tmp_path, http=http, kubelet_stats=True).volume_usage(["ls"]) == {("ls", "pg-0"): 0.4}


def test_a_node_whose_kubelet_doesnt_answer_keeps_the_other_nodes_volumes(tmp_path):
    summary = {"pods": [{"podRef": {"namespace": "ls", "name": "pg-0"}, "volume": [
        {"pvcRef": {"name": "data"}, "capacityBytes": 100, "usedBytes": 40}]}]}
    http = (FakeSession()
            .add("GET", "/api/v1/nodes", (200, {"items": [{"metadata": {"name": "n1"}},
                                                         {"metadata": {"name": "n2"}}]}))
            .add("GET", "/nodes/n1/proxy/stats/summary", (200, summary))
            .add("GET", "/nodes/n2/proxy/stats/summary", (503, {"message": "node not ready"})))
    assert adapter(tmp_path, http=http, kubelet_stats=True).volume_usage(["ls"]) == {("ls", "pg-0"): 0.4}


def _log_adapter(logs, tmp_path):
    from .conftest import FakeResponse
    http = FakeSession().add("GET", "/namespaces/ls/pods", (200, {"items": [
        {"metadata": {"name": "p"}, "spec": {"containers": [{"name": "a"}, {"name": "b"}]}}]}))
    http.add("GET", "/pods/p/log", lambda m, u, kw: logs(kw["params"]["container"], FakeResponse))
    return adapter(tmp_path, http=http)


def _ok(cls):
    r = cls(200)
    r.text = "2026-12-18T14:59:02Z hello\n"
    return r


def test_one_container_refused_a_log_does_not_lose_the_rest(tmp_path):
    a = _log_adapter(lambda c, R: _ok(R) if c == "a" else R(400, {"message": "not started"}), tmp_path)
    batch = a.recent_logs(["ls"], "2026-12-18T14:00:00Z")
    assert [e.container for e in batch] == ["a"]
    assert batch.complete


def test_a_failed_log_read_is_incomplete_not_empty(tmp_path):
    a = _log_adapter(lambda c, R: _ok(R) if c == "a" else R(503, {"message": "busy"}), tmp_path)
    batch = a.recent_logs(["ls"], "2026-12-18T14:00:00Z")
    assert [e.container for e in batch] == ["a"] and not batch.complete


def test_a_transport_error_while_reading_a_log_is_incomplete(tmp_path):
    import requests

    def logs(c, R):
        if c == "b":
            raise requests.ConnectionError("reset")
        return _ok(R)
    batch = _log_adapter(logs, tmp_path).recent_logs(["ls"], "2026-12-18T14:00:00Z")
    assert [e.container for e in batch] == ["a"] and not batch.complete


def test_logs_forbidden_fails_the_panel(tmp_path):
    a = _log_adapter(lambda c, R: R(403, {"message": "no pods/log"}), tmp_path)
    with pytest.raises(NoAccess):
        a.recent_logs(["ls"], "2026-12-18T14:00:00Z")
