#!/usr/bin/env python3
import argparse
import json
import shutil
import subprocess
import tempfile
from itertools import pairwise
from pathlib import Path

PROD = Path(__file__).resolve().parents[1] / "argocd/snutt-prod"
FILES = ("snutt-valkey.yaml", "snutt-data-service-account.yaml")
RESOURCES = {("StatefulSet", "snutt-valkey"), ("Service", "snutt-valkey"), ("ServiceAccount", "snutt-data")}
OPTIONS = "argocd.argoproj.io/sync-options"
PROTECTION = "Prune=false,Delete=false"
WAVE = "argocd.argoproj.io/sync-wave"
STEPS = ("protect", "release", "adopt", "finish", "verify")


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def run(*args, data=None):
    return subprocess.run(args, input=data, text=True, check=True, stdout=subprocess.PIPE).stdout


def key(obj):
    return obj["kind"], obj["metadata"]["name"]


def specs(objects):
    selected = {key(obj): obj.get("spec") for obj in objects if key(obj) in RESOURCES}
    require(selected.keys() == RESOURCES, "Missing Valkey StatefulSet, Service or shared ServiceAccount")
    return selected


def manifest_specs(root, step):
    require(
        (root / "snutt-data/snutt-mongo.yaml").is_file(), "Keep MongoDB in snutt-data during the transfer"
    )
    if step not in ("protect", "release"):
        require(
            not any((root / "snutt-data" / name).exists() for name in FILES),
            "Source still includes transfer files",
        )
    directory = root / "snutt-data" if step in ("protect", "release") else root
    files = [directory / name for name in FILES]
    raw = run("yq", "-o=json", "-I=0", ".", *files)
    objects = [json.loads(line) for line in raw.splitlines()]
    require(len(objects) == 3, "Unexpected resources in transfer files")
    for obj in objects:
        check_annotations(obj, step)
    expected = specs(objects)
    rendered = run("yq", "-o=json", "-I=0", ".", data=run("kubectl", "kustomize", root))
    targets = [json.loads(line) for line in rendered.splitlines()]
    if step in ("finish", "verify"):
        for obj in targets:
            if key(obj) in RESOURCES:
                check_annotations(obj, step)
                require(
                    obj["metadata"].get("namespace", "snutt-prod") == "snutt-prod",
                    "Unexpected resource namespace",
                )
        require(specs(targets) == expected, "Kustomize changed a transferred resource spec")
    else:
        require(
            not any(key(obj) in RESOURCES for obj in targets),
            "Destination already includes a transferred resource",
        )
    return expected


def check_annotations(obj, step):
    annotations = obj["metadata"].get("annotations", {})
    expected = PROTECTION if step in ("release", "adopt", "finish") else None
    require(annotations.get(OPTIONS) == expected, f"Unexpected sync options on {key(obj)} before {step}")
    require(
        annotations.get(WAVE) == ("-1" if step == "finish" else None),
        f"Unexpected sync wave on {key(obj)} before {step}",
    )


def change(root, step):
    source = root / "snutt-data"
    if step == "protect":
        for name in FILES:
            run("yq", "-i", f'.metadata.annotations."{OPTIONS}" = "{PROTECTION}"', source / name)
    elif step == "release":
        require(all(not (root / name).exists() for name in FILES), "Destination files already exist")
        for name in FILES:
            (source / name).rename(root / name)
    elif step == "adopt":
        # Give Argo CD a metadata diff to sync while the old tracking ID is still present.
        for name in FILES:
            run("yq", "-i", f'.metadata.annotations."{WAVE}" = "-1"', root / name)
        run("yq", "-i", f".resources += {json.dumps(FILES)}", root / "kustomization.yaml")
    elif step == "finish":
        for name in FILES:
            run(
                "yq",
                "-i",
                f'del(.metadata.annotations."{OPTIONS}", .metadata.annotations."{WAVE}") | del(.metadata.annotations | select(length == 0))',
                root / name,
            )


def get(namespace, *resources):
    return json.loads(
        run(
            "kubectl",
            "--context",
            "oci-waffle",
            "--request-timeout=10s",
            "-n",
            namespace,
            "get",
            *resources,
            "-o",
            "json",
        )
    )


def live_state(step, expected=None):
    objects = get(
        "snutt-prod", "sts/snutt-valkey", "svc/snutt-valkey", "sa/snutt-data", "pod/snutt-valkey-0"
    )["items"]
    require(
        all(not obj["metadata"].get("deletionTimestamp") for obj in objects), "Resource deletion in progress"
    )
    owner = "snutt-prod" if step in ("finish", "verify") else "snutt-data"
    applied = []
    tracking_ids = {}
    for obj in objects:
        if key(obj) not in RESOURCES:
            continue
        kind, name = key(obj)
        group = "apps" if kind == "StatefulSet" else ""
        annotations = obj["metadata"]["annotations"]
        tracking_ids[kind] = annotations.get("argocd.argoproj.io/tracking-id")
        if step == "status":
            continue
        tracking = f"{owner}:{group}/{kind}:snutt-prod/{name}"
        require(tracking_ids[kind] == tracking, f"Expected {tracking}")
        check_annotations(obj, step)
        applied.append(json.loads(annotations["kubectl.kubernetes.io/last-applied-configuration"]))
    if step != "status":
        require(
            specs(applied) == expected,
            "Local specs differ from the last applied configuration",
        )
    by_kind = {obj["kind"]: obj for obj in objects}
    sts = by_kind["StatefulSet"]
    status = sts["status"]
    pod = by_kind["Pod"]
    container = next(c for c in pod["status"]["containerStatuses"] if c["name"] == "valkey")
    require(
        container["ready"] and status.get("readyReplicas") == sts["spec"]["replicas"] == 1,
        "Valkey is not ready",
    )
    require(
        status["currentRevision"]
        == status["updateRevision"]
        == pod["metadata"]["labels"]["controller-revision-hash"],
        "Valkey rollout in progress",
    )
    slices = get("snutt-prod", "endpointslices", "-l", "kubernetes.io/service-name=snutt-valkey")
    require(
        any(
            endpoint["conditions"].get("ready")
            and endpoint.get("targetRef", {}).get("uid") == pod["metadata"]["uid"]
            for item in slices["items"]
            for endpoint in item.get("endpoints", [])
        ),
        "Service has no ready Valkey endpoint",
    )
    state = {
        "uids": {kind: obj["metadata"]["uid"] for kind, obj in by_kind.items()},
        "clusterIP": by_kind["Service"]["spec"]["clusterIP"],
        "revision": status["currentRevision"],
        "containerID": container["containerID"],
        "restartCount": container["restartCount"],
    }
    if step == "status":
        state["trackingIDs"] = tracking_ids
    return state


def check_apps(step):
    for name in ("snutt-data", "snutt-prod"):
        app = get("argocd", f"applications.argoproj.io/{name}")
        require(
            not app["metadata"].get("deletionTimestamp") and not app.get("operation"), f"{name} is changing"
        )
        require(app["spec"]["destination"]["namespace"] == "snutt-prod", f"Wrong destination for {name}")
        expected_path = "argocd/snutt-prod/snutt-data" if name == "snutt-data" else "argocd/snutt-prod"
        require(app["spec"]["source"]["path"] == expected_path, f"Unexpected source path for {name}")
        options = set(app["spec"]["syncPolicy"].get("syncOptions", []))
        require(
            not options.intersection({"FailOnSharedResource=true", "Replace=true", "Force=true"}),
            f"Unsafe sync options on {name}",
        )
        status = app["status"]
        resources = {
            (r["kind"], r["name"]): r
            for r in status.get("resources", [])
            if (r["kind"], r["name"]) in RESOURCES
        }
        if name == "snutt-data" and step == "adopt":
            require(
                resources.keys() == RESOURCES and all(r.get("requiresPruning") for r in resources.values()),
                "Wait for snutt-data to release the protected resources",
            )
            continue
        require(
            status["sync"]["status"] == "Synced" and status["health"]["status"] == "Healthy",
            f"{name} is not Synced and Healthy",
        )
        owns = (name == "snutt-prod") == (step in ("finish", "verify"))
        require(
            resources.keys() == (RESOURCES if owns else set()), f"Unexpected resource inventory in {name}"
        )


def preview():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory) / "snutt-prod"
        shutil.copytree(PROD, root)
        initial = manifest_specs(root, "protect")
        for step, following in pairwise(STEPS):
            change(root, step)
            require(manifest_specs(root, following) == initial, f"Spec changed during {step}")
            print(f"{step}: StatefulSet, Service and ServiceAccount specs unchanged")
        for name in FILES:
            require(
                (PROD / "snutt-data" / name).read_bytes() == (root / name).read_bytes(),
                f"Final file changed: {name}",
            )


def main():
    parser = argparse.ArgumentParser(
        description="Prepare one local GitOps change for the snutt-prod Valkey transfer"
    )
    parser.add_argument("step", choices=("preview", "status", *STEPS))
    parser.add_argument("baseline", nargs="?", type=Path)
    args = parser.parse_args()
    if args.step == "preview":
        preview()
        return
    if args.step == "status":
        print(json.dumps(live_state("status"), indent=2))
        return
    require(args.baseline, "Supply the path to a local baseline JSON file")
    require((PROD / "app.yaml").is_file(), "Prepare snutt-prod before transferring Valkey")
    check_apps(args.step)
    original = manifest_specs(PROD, args.step)
    state = live_state(args.step, original)
    if args.step == "protect":
        with args.baseline.open("x") as output:
            json.dump(state, output, indent=2)
    else:
        require(
            state == json.loads(args.baseline.read_text()),
            "Valkey identity, revision or restart count changed",
        )
    if args.step == "verify":
        print("snutt-prod owns all three resources. Valkey identity and restart count are unchanged.")
        return
    change(PROD, args.step)
    require(manifest_specs(PROD, STEPS[STEPS.index(args.step) + 1]) == original, "Transferred specs changed")
    print(f"{args.step}: local files updated. Review and sync this change before the next step.")


if __name__ == "__main__":
    main()
