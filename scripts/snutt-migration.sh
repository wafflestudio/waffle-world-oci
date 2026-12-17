#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo 'Usage: snutt-migration.sh render|run dev|prod <12-character image tag>' >&2
  exit 1
}

[[ $# == 3 ]] || usage
mode=$1
stage=$2
export TAG=$3
[[ $mode == render || $mode == run ]] || usage
[[ $stage == dev || $stage == prod ]] || usage
[[ $TAG =~ ^[0-9a-f]{12}$ ]] || usage

cd "$(dirname "$0")/snutt-migration"
cluster=(kubectl --context oci-waffle -n "snutt-$stage")
manifest=$(kubectl kustomize "$stage" | yq '
  (select(.kind == "Job").spec.template.spec.containers[] | select(.name == "migration").image) += ":" + strenv(TAG) |
  (select(.kind == "Job").spec.suspend) = false')

if [[ $mode == render ]]; then
  printf '%s\n' "$manifest"
  exit 0
fi

if [[ $stage == prod ]]; then
  "${cluster[@]}" get deployment/snutt-api -o json | jq -e --arg tag "$TAG" '
    .spec.replicas == 0 and (.status.replicas // 0) == 0 and
    any(.spec.template.spec.containers[]; .name == "snutt-api" and (.image | endswith(":" + $tag)))' >/dev/null || {
    echo 'Expected the matching production API image with zero replicas' >&2
    exit 1
  }
  "${cluster[@]}" get virtualservice.networking.istio.io/snutt-timetable -o json | jq -e '
    .spec.http[0].route[0].destination.host == "snutt-timetable" and
    .spec.http[-1].name == "snutt-maintenance" and .spec.http[-1].directResponse.status == 503' >/dev/null || {
    echo 'Apply the v1 write freeze before running the production migration' >&2
    exit 1
  }
fi

yq 'select(.kind == "ExternalSecret")' <<<"$manifest" | "${cluster[@]}" create -f -
"${cluster[@]}" wait --for=condition=Ready externalsecret/snutt-migration --timeout=120s
yq 'select(.kind == "Job")' <<<"$manifest" | "${cluster[@]}" create -f -
