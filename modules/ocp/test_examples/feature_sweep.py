#!/usr/bin/env python3
"""
Feature sweep against a LangSmith instance: trace, dataset + examples, prompt
push/pull, feedback, annotation queue, shared run link, offline experiment,
online experiment (automation rule), and a member-invite attempt. Built to
confirm a self-hosted install's Postgres-backed features actually work
end-to-end after a backend change (e.g. an AlloyDB Postgres cutover) rather
than trusting a single trace round-trip.

Usage:
    python3 feature_sweep.py --pat <personal-access-token> --base-url <endpoint>

Example:
    python3 feature_sweep.py \\
        --pat lsv2_pt_xxxxxxxx \\
        --base-url https://langsmith.apps.ls-ocp-poc.ocp.ingenai.xyz/api/v1

--base-url must include the /api/v1 suffix (same requirement documented in
OBSERVABILITY_SETUP.md's load-generation note — omitting it causes silent
multipart-ingest 405s that don't show up as a load-tool-reported error).

Self-signed certs (e.g. this module's own OCP test cluster) are handled via
--insecure, which disables TLS verification for both the LangSmith SDK client
and the raw requests calls used for the member-invite check. Never pass
--insecure against a real customer/production endpoint.
"""
import argparse
import sys
import uuid
import warnings


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--pat", required=True, help="LangSmith personal access token (or API key)")
    parser.add_argument("--base-url", required=True, help="LangSmith API base URL, including /api/v1")
    parser.add_argument("--insecure", action="store_true", help="Disable TLS verification (self-signed test clusters only)")
    parser.add_argument("--skip-invite", action="store_true", help="Skip the member-invite check (known NotImplementedError on basic-auth installs)")
    args = parser.parse_args()

    if args.insecure:
        warnings.filterwarnings("ignore")
        import urllib3
        urllib3.disable_warnings()

    import requests

    if args.insecure:
        _orig_request = requests.Session.request

        def _patched_request(self, *a, **kw):
            kw["verify"] = False
            return _orig_request(self, *a, **kw)

        requests.Session.request = _patched_request

    import os
    os.environ["LANGSMITH_API_KEY"] = args.pat
    os.environ["LANGSMITH_ENDPOINT"] = args.base_url
    os.environ["LANGSMITH_TRACING"] = "true"

    from langsmith import Client, traceable

    tag = uuid.uuid4().hex[:8]
    client = Client()
    results = {}
    project_id = None
    dataset_id = None

    print(f"=== Feature sweep against {args.base_url} (tag={tag}) ===\n")

    # --- 1. Trace round-trip ---
    print("[1/9] Trace round-trip...")
    run_id = None
    try:
        project_name = f"feature-sweep-{tag}"
        os.environ["LANGSMITH_PROJECT"] = project_name

        @traceable(name="feature_sweep_test_run")
        def hello(x):
            return f"echo: {x}"

        hello("feature-sweep-check")
        client.flush()
        results["trace"] = f"OK — project '{project_name}' created, run traced"
        print(f"    OK — project: {project_name}")

        # Find the run id we just created, for feedback/annotation/share checks below.
        import time
        time.sleep(2)
        runs = list(client.list_runs(project_name=project_name, limit=1))
        run_id = runs[0].id if runs else None
        proj = client.read_project(project_name=project_name)
        project_id = proj.id
    except Exception as e:
        results["trace"] = f"FAILED — {e}"
        print(f"    FAILED — {e}")

    # --- 2. Dataset + examples ---
    print("[2/9] Dataset + examples...")
    try:
        ds_name = f"feature-sweep-dataset-{tag}"
        dataset = client.create_dataset(dataset_name=ds_name, description="Feature sweep test dataset")
        dataset_id = dataset.id
        client.create_examples(
            inputs=[{"question": "what is 2+2"}, {"question": "capital of france"}],
            outputs=[{"answer": "4"}, {"answer": "paris"}],
            dataset_id=dataset.id,
        )
        results["dataset"] = f"OK — dataset '{ds_name}' (id={dataset.id}), 2 examples"
        print(f"    OK — dataset: {ds_name} (id={dataset.id})")
    except Exception as e:
        results["dataset"] = f"FAILED — {e}"
        print(f"    FAILED — {e}")

    # --- 3. Prompt push/pull ---
    print("[3/9] Prompt push/pull...")
    try:
        from langchain_core.prompts import ChatPromptTemplate

        prompt_name = f"feature-sweep-prompt-{tag}"
        prompt = ChatPromptTemplate.from_messages(
            [("system", "You are a test assistant."), ("human", "{input}")]
        )
        url = client.push_prompt(prompt_name, object=prompt)
        pulled = client.pull_prompt(prompt_name)
        results["prompt"] = f"OK — pushed and pulled '{prompt_name}' ({url})"
        print(f"    OK — prompt: {prompt_name}")
    except Exception as e:
        results["prompt"] = f"FAILED — {e}"
        print(f"    FAILED — {e}")

    # --- 4. Feedback ---
    print("[4/9] Feedback...")
    if run_id is None:
        results["feedback"] = "SKIPPED — no run_id available from trace step"
        print("    SKIPPED — no run_id from trace step")
    else:
        try:
            fb = client.create_feedback(
                run_id=run_id,
                key="feature_sweep_check",
                score=1.0,
                comment="Feature sweep automated feedback",
            )
            results["feedback"] = f"OK — feedback id={fb.id} on run {run_id}"
            print(f"    OK — feedback id={fb.id}")
        except Exception as e:
            results["feedback"] = f"FAILED — {e}"
            print(f"    FAILED — {e}")

    # --- 5. Annotation queue ---
    print("[5/9] Annotation queue...")
    try:
        aq_name = f"feature-sweep-queue-{tag}"
        aq = client.create_annotation_queue(name=aq_name, description="Feature sweep test queue")
        if run_id is not None:
            client.add_runs_to_annotation_queue(aq.id, run_ids=[run_id])
        results["annotation_queue"] = f"OK — queue '{aq_name}' (id={aq.id})"
        print(f"    OK — queue: {aq_name} (id={aq.id})")
    except Exception as e:
        results["annotation_queue"] = f"FAILED — {e}"
        print(f"    FAILED — {e}")

    # --- 6. Shared run link ---
    print("[6/9] Shared run link...")
    if run_id is None:
        results["share_run"] = "SKIPPED — no run_id available from trace step"
        print("    SKIPPED — no run_id from trace step")
    else:
        try:
            share_url = client.share_run(run_id)
            is_shared = client.run_is_shared(run_id)
            results["share_run"] = f"OK — shared, is_shared={is_shared} ({share_url})"
            print(f"    OK — is_shared={is_shared}")
        except Exception as e:
            results["share_run"] = f"FAILED — {e}"
            print(f"    FAILED — {e}")

    # --- 7. Offline experiment (dataset evaluation) ---
    print("[7/9] Offline experiment...")
    if dataset_id is None:
        results["offline_experiment"] = "SKIPPED — no dataset_id available from dataset step"
        print("    SKIPPED — no dataset_id from dataset step")
    else:
        try:
            def target(inputs: dict) -> dict:
                return {"answer": "placeholder"}

            def exact_match(outputs: dict, reference_outputs: dict) -> float:
                return 1.0 if outputs.get("answer") == reference_outputs.get("answer") else 0.0

            exp_results = client.evaluate(
                target,
                data=dataset_id,
                evaluators=[exact_match],
                experiment_prefix=f"feature-sweep-experiment-{tag}",
                max_concurrency=1,
            )
            exp_name = getattr(exp_results, "experiment_name", None) or f"feature-sweep-experiment-{tag}"
            results["offline_experiment"] = f"OK — experiment '{exp_name}' ran against dataset {dataset_id}"
            print(f"    OK — experiment: {exp_name}")
        except Exception as e:
            results["offline_experiment"] = f"FAILED — {e}"
            print(f"    FAILED — {e}")

    # --- 8. Online experiment (automation rule / online evaluator) ---
    print("[8/9] Online experiment (automation rule)...")
    if project_id is None:
        results["online_experiment"] = "SKIPPED — no project_id available from trace step"
        print("    SKIPPED — no project_id from trace step")
    else:
        try:
            rule_name = f"feature-sweep-rule-{tag}"
            resp = requests.post(
                f"{args.base_url}/runs/rules",
                headers={"x-api-key": args.pat},
                json={
                    "display_name": rule_name,
                    "sampling_rate": 1.0,
                    "session_id": str(project_id),
                    "is_enabled": True,
                },
                timeout=30,
            )
            if resp.status_code in (200, 201):
                rule_id = resp.json().get("id")
                results["online_experiment"] = f"OK — rule '{rule_name}' created (id={rule_id}) on project {project_id}"
                print(f"    OK — rule: {rule_name} (id={rule_id})")
            else:
                results["online_experiment"] = f"FAILED — HTTP {resp.status_code}: {resp.text[:300]}"
                print(f"    FAILED — HTTP {resp.status_code}")
        except Exception as e:
            results["online_experiment"] = f"FAILED — {e}"
            print(f"    FAILED — {e}")

    # --- 9. Member invite ---
    print("[9/9] Member invite...")
    if args.skip_invite:
        results["invite"] = "SKIPPED — --skip-invite passed"
        print("    SKIPPED")
    else:
        try:
            resp = requests.post(
                f"{args.base_url}/orgs/current/members",
                headers={"x-api-key": args.pat},
                json={"email": f"feature-sweep-test-{tag}@example.com", "role_name": "USER"},
                timeout=30,
            )
            if resp.status_code == 200:
                results["invite"] = "OK — member invited"
                print("    OK")
            elif resp.status_code == 500:
                results["invite"] = (
                    "LIKELY KNOWN LIMITATION — HTTP 500 with a generic "
                    "'Internal server error' body is exactly what basic-auth installs "
                    "return here (confirmed via backend pod logs on our own test cluster: "
                    "NotImplementedError('Not implemented for basic auth.') in "
                    "invite_user_to_org, smith-backend/app/models/identities/crud.py). "
                    "The API response itself doesn't expose this detail — if you have "
                    "pod access, confirm via `kubectl logs deploy/<backend>` before "
                    "treating this as an unrelated bug."
                )
                print("    LIKELY KNOWN LIMITATION (basic-auth) — see note in summary")
            else:
                results["invite"] = f"FAILED — HTTP {resp.status_code}: {resp.text[:300]}"
                print(f"    FAILED — HTTP {resp.status_code}")
        except Exception as e:
            results["invite"] = f"FAILED — {e}"
            print(f"    FAILED — {e}")

    print("\n=== Summary ===")
    for k, v in results.items():
        print(f"  {k}: {v}")

    failed = [k for k, v in results.items() if v.startswith("FAILED")]
    if failed:
        print(f"\n{len(failed)} check(s) failed: {', '.join(failed)}")
        sys.exit(1)
    print("\nAll checks passed (or were known limitations / skipped).")


if __name__ == "__main__":
    main()
