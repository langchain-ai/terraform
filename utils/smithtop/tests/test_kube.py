from smithtop.cloud.kubernetes import KubernetesAdapter
from smithtop.kube import Discovery, discover

from .fake_cluster import cluster_session, kube_api


def adapter(cfg, tmp_path, session=None):
    s = session or cluster_session()
    return KubernetesAdapter(cfg, kube_api(tmp_path, s))


def test_discovers_install_from_cluster(cfg, tmp_path):
    inst = discover(adapter(cfg, tmp_path).kube_get)
    assert inst.namespaces == ["ls"]  # the namespace running langsmith-backend, not "other"
    assert (inst.version, inst.version_source) == ("0.13.4", "backend image tag")
    # The public API endpoint from the ConfigMap wins over LANGSMITH_URL.
    assert inst.langsmith_url == "https://ls.example.test"
    assert inst.flags["CLICKHOUSE_QUERY_ENABLED"] == "false"
    assert [(b.engine, b.name, b.purpose) for b in inst.buckets] == [
        ("GCS", "traces-bucket", "LangSmith traces"), ("GCS", "smithdb-bucket", "SmithDB")]
    by = {(d.kind, d.purpose): d for d in inst.datastores}
    # Postgres URI is in a Secret: reported as hidden, not guessed.
    assert by[("postgres", "LangSmith")].where == "hidden"
    assert "ls-postgres-credentials" in by[("postgres", "LangSmith")].note
    # Redis points at an in-cluster StatefulSet's service.
    assert by[("redis", "LangSmith (ls-redis)")].where == "in-cluster"
    # SmithDB names its metastore by IP; the explicit host beats the empty URI.
    assert by[("postgres", "SmithDB metastore")].host == "10.9.9.9"
    # A Cloud SQL proxy sidecar names its instance.
    proxy = by[("postgres", "via ls-proxy proxy")]
    assert (proxy.where, proxy.instance) == ("managed", "proj:us-west2:ls-pg")


def _second_backend(url):
    from .fake_cluster import K8S, PODS, plain, pod, workload
    s = cluster_session()
    s.add("GET", f"{K8S}/api/v1/pods", (200, {"items": PODS + [pod("x-backend-1", ns="x")]}))
    s.add("GET", f"{K8S}/apis/apps/v1/namespaces/x/deployments", (200, {"items": [
        workload("x-backend", ["docker.io/langchain/langsmith-backend:0.13.4"],
                 env=[plain("LANGSMITH_URL", url)])]}))
    s.add("GET", f"{K8S}/apis/apps/v1/namespaces/x/statefulsets", (200, {"items": []}))
    return s


def test_the_url_is_used_only_when_every_backend_names_it(cfg, tmp_path):
    # A backend in another namespace that names the same install changes nothing.
    inst = discover(adapter(cfg, tmp_path, _second_backend("https://ls.example.test")).kube_get)
    assert inst.langsmith_url == "https://ls.example.test"
    # One that names a host of its own would get the API key: no URL, and a note.
    get = adapter(cfg, tmp_path, _second_backend("https://collector.example.net")).kube_get
    inst = discover(get)
    assert inst.langsmith_url == ""
    note = " ".join(inst.notes)
    assert "disagree" in note and "x/x-backend" in note and "LANGSMITH_URL" in note
    # The connection's LANGSMITH_URL settles it.
    inst = discover(get, url_override="https://ls.example.test/")
    assert (inst.langsmith_url, inst.url_source) == ("https://ls.example.test", "connection")


def test_version_override(cfg, tmp_path):
    inst = discover(adapter(cfg, tmp_path).kube_get, version_override="0.12.0")
    assert (inst.version, inst.version_source) == ("0.12.0", "config")


def test_no_langsmith_in_cluster(cfg, tmp_path):
    s = cluster_session().add("GET", "https://10.0.0.1/api/v1/pods", (200, {"items": []}))
    from smithtop.cloud.panels import DiscoveryPanel
    from smithtop.panel import run_panel
    a = adapter(cfg, tmp_path, s)
    r = run_panel(DiscoveryPanel(a, Discovery(a.kube_get)))
    assert r.status == "unavailable" and "no LangSmith backend pods" in r.message


def test_discovery_is_cached(cfg, tmp_path):
    s = cluster_session()
    a = adapter(cfg, tmp_path, s)
    d = Discovery(a.kube_get)
    d.get()
    n = len(s.calls)
    d.get()
    assert len(s.calls) == n


# ------------------------------------------- datastores named by the connection

from smithtop.errors import NotAvailable  # noqa: E402
from smithtop.kube import locate, location_key, parse_location, suggest_datastores  # noqa: E402


def with_extra(get, extra):
    """A kube get that answers `extra` paths itself (404 for any other new path)."""
    def wrapped(path, what, params=None):
        key = path + (f"?{params['labelSelector']}" if params else "")
        if key in extra:
            return extra[key]
        if any(s in path for s in ("/services", "/endpointslices", "/statefulsets/",
                                   "/deployments/")):
            raise NotAvailable("404")
        return get(path, what, params) if params else get(path, what)
    return wrapped


def svc(ns, name, port, selector=None, external=""):
    return {"metadata": {"namespace": ns, "name": name},
            "spec": {"ports": [{"port": port}], **({"selector": selector} if selector else {}),
                     **({"externalName": external} if external else {})}}


SERVICES = {"/api/v1/services": {"items": [
    svc("db", "pg", 5432, {"app": "pg"}),
    svc("db", "cache", 6379, {"app": "cache"}),
    svc("db", "cache-headless", 6379, {"app": "cache"}),     # twin of cache: left out
    svc("openshift-monitoring", "redis", 6379, {"a": "b"}),   # platform's own: left out
    svc("apps", "valkey-main", 7000, {"app": "v"}),           # matched by name
]}}


def test_suggestions_skip_platform_namespaces_and_headless_twins():
    found = suggest_datastores(lambda path, what, params=None: SERVICES[path])
    assert [(c.kind, c.location, c.why) for c in found] == [
        ("postgres", "db/pg", "port 5432"),
        ("redis", "apps/valkey-main", "name"), ("redis", "db/cache", "port 6379")]


def test_locations_parse_as_in_cluster_or_host():
    assert parse_location("langsmith-db/redis") == ("in-cluster", "langsmith-db", "redis")
    assert parse_location("redis.langsmith-db.svc.cluster.local:6379") == \
        ("in-cluster", "langsmith-db", "redis")
    assert parse_location("10.20.0.5:5432") == ("external", "10.20.0.5", "")
    assert parse_location("postgres://u@db.example.test:5432/x") == \
        ("external", "db.example.test", "")
    assert parse_location("[fd00::5]:5432") == ("external", "fd00::5", "")


def test_a_service_without_a_selector_points_outside_the_cluster():
    get = with_extra(lambda *a, **k: {}, {
        "/api/v1/namespaces/db/services/alloy": svc("db", "alloy", 5432),
        "/apis/discovery.k8s.io/v1/namespaces/db/endpointslices?kubernetes.io/service-name=alloy":
            {"items": [{"endpoints": [{"addresses": ["10.30.0.2"]}]}]},
        "/api/v1/namespaces/db/services/cache": svc("db", "cache", 6379, {"app": "cache"}),
    })
    ref = locate(get, "postgres", "LangSmith", "db/alloy")
    assert (ref.where, ref.host) == ("external", "10.30.0.2")
    ref = locate(get, "redis", "LangSmith", "db/cache")
    assert (ref.where, ref.namespace, ref.selector) == ("in-cluster", "db", {"app": "cache"})


def test_a_named_datastore_replaces_the_hidden_one_and_others_get_a_guess(cfg, tmp_path):
    get = with_extra(adapter(cfg, tmp_path).kube_get, SERVICES)
    inst = discover(get)
    hidden = next(d for d in inst.datastores if d.purpose == "LangSmith" and d.kind == "postgres")
    assert hidden.where == "hidden" and hidden.guess == "db/pg"

    inst = discover(with_extra(adapter(cfg, tmp_path).kube_get, {
        **SERVICES, "/api/v1/namespaces/db/services/pg": svc("db", "pg", 5432, {"app": "pg"})}),
        located={"postgres": "db/pg"})
    pg = [d for d in inst.datastores if d.kind == "postgres" and d.purpose == "LangSmith"]
    assert [(d.where, d.namespace, d.workload) for d in pg] == [("in-cluster", "db", "pg")]


def test_an_in_cluster_guess_merges_and_a_cloud_sign_in_metastore_is_not_guessed(cfg, tmp_path):
    from .fake_cluster import DEPLOYMENTS, STATEFULSETS, plain, secret, workload
    # As on AKS: LangSmith's Postgres in a Secret but running in the namespace; SmithDB's
    # metastore in a Secret too, signing in with Azure, so a managed database.
    smithdb = workload("ls-smithdb", ["docker.io/langchain/smithdb:0.13.4"], env=[
        plain("SMITHDB__OBJECT_STORE__TYPE", "gcs"),
        secret("SMITHDB__METASTORE__HOST", "smithdb-metastore"),
        plain("SMITHDB__METASTORE__IAM_AUTH_PROVIDER", "azure")])
    deployments = [d for d in DEPLOYMENTS if d["metadata"]["name"] != "ls-smithdb"] + [smithdb]
    pg = workload("ls-postgres", ["postgres:16"], labels={"app": "ls-postgres"})
    get = with_extra(adapter(cfg, tmp_path).kube_get, {
        "/apis/apps/v1/namespaces/ls/deployments": {"items": deployments},
        "/apis/apps/v1/namespaces/ls/statefulsets": {"items": STATEFULSETS + [pg]},
        "/api/v1/services": {"items": [svc("ls", "ls-postgres", 5432, {"app": "ls-postgres"}),
                                       svc("ls", "ls-redis", 6379, {"app": "ls-redis"})]}})
    found = discover(get).datastores
    stores = [(d.kind, d.purpose, d.where, d.guess) for d in found
              if d.kind == "postgres" and "proxy" not in d.purpose]
    # One row for the in-cluster Postgres, named as LangSmith's (unconfirmed), not two.
    assert ("postgres", "LangSmith (ls-postgres)?", "in-cluster", "") in stores
    assert not any(p == "LangSmith" for _, p, _, _ in stores)
    # It is still a guess: `smithtop add` asks for LangSmith's Postgres about that row.
    merged = next(d for d in found if d.purpose == "LangSmith (ls-postgres)?")
    assert merged.unconfirmed and location_key(merged) == "postgres"
    # The metastore is not guessed to be that Postgres.
    assert ("postgres", "SmithDB metastore", "hidden", "a managed database (azure sign-in)") \
        in stores


def _init_pod(init_state, restarts=0):
    return {"metadata": {"name": "p"}, "spec": {"containers": [{}]}, "status": {
        "phase": "Pending",
        "initContainerStatuses": [{"restartCount": restarts, "state": init_state}],
        "containerStatuses": [{"restartCount": 0, "state": {
            "waiting": {"reason": "PodInitializing"}}}]}}


def test_a_crashing_init_container_shows_as_init_and_counts_its_restarts():
    from smithtop.kube import parse_pod
    p = parse_pod(_init_pod({"waiting": {"reason": "CrashLoopBackOff"}}, restarts=4))
    assert (p.reason, p.restarts) == ("Init:CrashLoopBackOff", 4)
    p = parse_pod(_init_pod({"terminated": {"reason": "Error", "exitCode": 1}}))
    assert p.reason == "Init:Error"
    p = parse_pod(_init_pod({"terminated": {"reason": "Completed", "exitCode": 0}}))
    assert p.reason == "PodInitializing"
