#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../argocd/snutt-prod"
route=snutt-timetable/kustomization.yaml

fail() {
  echo "$*" >&2
  exit 1
}

require_phase() {
  local routes host frozen running
  routes=$(kubectl kustomize snutt-timetable | yq -o=json 'select(.kind == "VirtualService" and .metadata.name == "snutt-timetable").spec.http')
  host=$(jq -er '.[0].route[0].destination.host' <<<"$routes")
  frozen=$(jq '[.[] | select(.directResponse.status == 503)] | length' <<<"$routes")
  running=$(yq 'select(.kind == "Deployment").spec.replicas' snutt-api.yaml)
  [[ "$host:$frozen:$running" == "$1" ]] || fail "Unexpected host:freeze:replicas ($host:$frozen:$running), expected $1"
}

add_freeze() {
  yq -i '.patches += [{"path":"freeze.yaml", "target":{"kind":"VirtualService", "name":"snutt-timetable"}}]' "$route"
}

set_background_jobs() {
  export ENABLED=$1
  yq -i '(select(.kind == "Deployment") | .spec.template.spec.containers[].env[] | select(.name == "SNUTT_SCHEDULING_ENABLED")).value = strenv(ENABLED)' snutt-api.yaml
  yq -i '(select(.kind == "CronJob").spec.suspend) = (env(ENABLED) | not)' snutt-batch.yaml
}

case ${1:-} in
prepare)
  [[ ! -e app.yaml ]] || fail 'snutt-prod Application already exists'
  require_phase snutt-timetable:0:0
  tag=${2:?Provide the 12-character prod image tag}
  [[ $tag =~ ^[0-9a-f]{12}$ ]] || fail 'Invalid prod image tag'
  for module in api batch; do
    image="yny.ocir.io/ax1dvc8vmenm/snutt-prod/snutt-$module"
    IMAGE=$image TAG=$tag yq -e '.images[] | select(.name == strenv(IMAGE) and .newTag == strenv(TAG))' kustomization.yaml >/dev/null || fail "Expected $image:$tag from prod CI"
  done
  cp ../../scripts/snutt-prod-app.yaml app.yaml
  ;;
freeze)
  [[ -e app.yaml ]] || fail 'Run prepare first'
  require_phase snutt-timetable:0:0
  for batch in snutt-timetable-batch snutt-ev-batch; do
    yq -i '.patches += [{"target":{"kind":"CronJob"}, "patch":"- op: add\n  path: /spec/suspend\n  value: true"}]' "$batch/kustomization.yaml"
  done
  yq -i '.resources += ["freeze-internal.yaml"] | .patches += [{"path":"pause-schedulers.yaml"}]' "$route"
  add_freeze
  yq -i '.resources += ["freeze-ev.yaml"]' snutt-ev/kustomization.yaml
  ;;
verify)
  require_phase snutt-timetable:1:0
  yq -i '(select(.kind == "Deployment").spec.replicas) = 2' snutt-api.yaml
  ;;
switch)
  require_phase snutt-timetable:1:2
  yq -i '.patches += [{"path":"route-v2.yaml", "target":{"kind":"VirtualService", "name":"snutt-timetable"}}]' "$route"
  ;;
open)
  require_phase snutt-api:1:2
  yq -i 'del(.patches[] | select(.path == "freeze.yaml"))' "$route"
  ;;
resume)
  require_phase snutt-api:0:2
  set_background_jobs true
  ;;
refreeze)
  require_phase snutt-api:0:2
  add_freeze
  set_background_jobs false
  ;;
retire)
  require_phase snutt-api:0:2
  yq -o=json 'select(.kind == "CronJob")' snutt-batch.yaml | jq -se 'length == 2 and all(.[]; .spec.suspend == false)' >/dev/null || fail 'Resume v2 jobs before retiring v1'
  for legacy in snutt-ev snutt-timetable; do
    LEGACY=$legacy yq -i '.replicas = [{"name":strenv(LEGACY), "count":0}]' "$legacy/kustomization.yaml"
  done
  ;;
*) fail 'Usage: snutt-prod.sh prepare TAG | freeze | verify | switch | open | resume | refreeze | retire' ;;
esac

for overlay in . snutt-timetable snutt-ev snutt-timetable-batch snutt-ev-batch; do
  kubectl kustomize "$overlay" >/dev/null
done
