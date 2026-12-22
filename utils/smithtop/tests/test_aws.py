import base64
from urllib.parse import parse_qs, urlsplit

import pytest
from botocore.exceptions import ClientError, SSOTokenLoadError

from smithtop.cloud.aws import AwsAdapter, eks_token
from smithtop.config import Config
from smithtop.errors import NoAccess, NotAvailable, NotConfigured
from smithtop.kube import BucketRef, DatastoreRef

from .conftest import FakeSession

HOST = "abc123.gr7.us-west-2.eks.amazonaws.com"
TOKEN = "k8s-aws-v1.test-token-do-not-print"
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


def adapter(endpoint=HOST, http=None, clock=None, **clients):
    session = Session(eks=eks(), sts=sts(), **clients)
    return AwsAdapter(Config(cloud="aws", cluster_endpoint=endpoint), session=session,
                      http=http or FakeSession(), clock=clock or (lambda: 1000.0),
                      token_factory=lambda s, name, region: TOKEN)


def denied(op):
    return ClientError({"Error": {"Code": "AccessDenied",
                                  "Message": "User is not authorized to perform " + op}}, op)


def test_finds_the_cluster_by_its_endpoint_and_reads_with_an_iam_token():
    http = FakeSession().add("GET", "/api/v1/nodes", (200, {"items": [{"metadata": {}}]}))
    a = adapter(http=http)
    assert a.kube_get("/api/v1/nodes", "nodes")["items"]
    method, url, kw = http.calls[0]
    assert url == f"https://{HOST}/api/v1/nodes"
    assert kw["headers"] == {"Authorization": f"Bearer {TOKEN}"}
    assert open(kw["verify"]).read().startswith("-----BEGIN CERTIFICATE")
    assert a.describe() == "EKS us-west-2/dev, as ReadOnly (sso) someone@example.com"


def test_an_endpoint_no_cluster_has_is_unavailable():
    with pytest.raises(NotAvailable, match="no EKS cluster in us-west-2"):
        adapter(endpoint="nope.gr7.us-west-2.eks.amazonaws.com")._resolve()


def test_a_refused_read_says_so_without_the_token():
    http = FakeSession().add("GET", "/api/v1/pods", (403, {"message": f"bad token {TOKEN}"}))
    with pytest.raises(NoAccess) as e:
        adapter(http=http).kube_get("/api/v1/pods", "pods")
    assert TOKEN not in str(e.value)


def test_aws_errors_map_to_panel_states():
    a = adapter()
    a._aws.clients["eks"].calls["list_clusters"] = denied("eks:ListClusters")
    with pytest.raises(NoAccess, match="AccessDenied"):
        a._resolve()
    b = adapter()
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


def test_metrics_server_samples_build_up_the_charts():
    now = [1000.0]
    http = metrics_cluster()
    a = adapter(http=http, clock=lambda: now[0])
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


def test_rds_and_elasticache_are_matched_by_host():
    cw = cloudwatch({"DatabaseConnections": 24, "CPUUtilization": 6.0,
                     "FreeableMemory": 2 * 2**30, "FreeStorageSpace": 75 * 2**30,
                     "CurrConnections": 10, "EngineCPUUtilization": 3.0,
                     "DatabaseMemoryUsagePercentage": 1.5})
    a = adapter(rds=rds(), elasticache=elasticache(), cloudwatch=cw)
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


def test_a_datastore_listing_refused_is_no_access():
    a = adapter(rds=Client(describe_db_instances=denied("rds:DescribeDBInstances")))
    with pytest.raises(NoAccess):
        a.managed_datastore(DatastoreRef("postgres", "LangSmith", "external", host="h"))


def test_bucket_size_and_objects_and_not_yet():
    cw = cloudwatch({"BucketSizeBytes": 3 * 2**30, "NumberOfObjects": 1200})
    a = adapter(cloudwatch=cw)
    got = a.bucket_metrics([BucketRef("S3", "traces", "LangSmith traces"),
                            BucketRef("GCS", "elsewhere", "x")])
    assert got == {"traces": {"size": "3.0GiB", "objects": "1.2k", "req": "-", "err": "-"}}
    empty = adapter(cloudwatch=cloudwatch({})).bucket_metrics([BucketRef("S3", "new", "x")])
    assert empty["new"]["size"] == "not yet"


def test_candidates_are_the_datastores_in_the_clusters_vpc():
    a = adapter(rds=rds(), elasticache=elasticache())
    assert a.datastore_candidates() == [
        ("postgres", "ls-pg.x.us-west-2.rds.amazonaws.com"),
        ("redis", "master.ls-redis.x.cache.amazonaws.com")]


def test_token_is_a_presigned_sts_call_naming_the_cluster():
    import boto3

    session = boto3.Session(aws_access_key_id="AKIDEXAMPLE", aws_secret_access_key="secret",
                            region_name="us-west-2")
    token = eks_token(session, "dev", "us-west-2")
    assert token.startswith("k8s-aws-v1.")
    url = base64.urlsafe_b64decode(token[11:] + "=" * (-len(token[11:]) % 4)).decode()
    parts = urlsplit(url)
    query = parse_qs(parts.query)
    assert parts.netloc == "sts.us-west-2.amazonaws.com"
    assert query["Action"] == ["GetCallerIdentity"]
    assert "x-k8s-aws-id" in query["X-Amz-SignedHeaders"][0]
    assert query["X-Amz-Expires"] == ["60"]
