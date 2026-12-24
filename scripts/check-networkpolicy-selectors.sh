#!/usr/bin/env bash
set -euo pipefail

root_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
helm_bin=${HELM_BIN:-"$root_dir/bin/helm"}
chart_dir="$root_dir/charts/kasm-helm"
values_file="$root_dir/tests/values/networkpolicy.yaml"

for command in "$helm_bin" yq jq comm sort; do
  command -v "$command" >/dev/null 2>&1 || {
    printf 'networkpolicy-selector-check: required command not found: %s\n' "$command" >&2
    exit 2
  }
done

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT
: >"$tmp_dir/workload-components"
: >"$tmp_dir/policy-components"

for scenario in default optional-workloads; do
  rendered="$tmp_dir/$scenario.yaml"
  render_args=(-f "$values_file")
  if [[ "$scenario" == optional-workloads ]]; then
    # Exercise selectors for optional worker and upgrade workloads without relying on later
    # OpenShift integration values files.
    render_args+=(
      --set dbManagement.initialize=false
      --set dbManagement.upgrade.enable=true
      --set dbManagement.backupCron.enabled=true
      --set 'components.api.workerPool[0].name=networkpolicy-check'
    )
  fi
  "$helm_bin" template kasm-selector-check "$chart_dir" -n kasm-selector-check \
    "${render_args[@]}" >"$rendered"

  yq eval-all -o=json '.' "$rendered" | jq -rsr '
    .[]
    | select(.kind == "Deployment" or .kind == "StatefulSet" or .kind == "Job" or .kind == "CronJob")
    | if .kind == "CronJob"
      then .spec.jobTemplate.spec.template.metadata.labels["app.kubernetes.io/component"]
      else .spec.template.metadata.labels["app.kubernetes.io/component"]
      end
    | select(type == "string" and length > 0)
  ' >>"$tmp_dir/workload-components"

  yq eval-all -o=json '.' "$rendered" | jq -rsr '
    .[]
    | select(.kind == "NetworkPolicy")
    | .. | objects | .podSelector? | objects
    | (
        .matchLabels["app.kubernetes.io/component"]? // empty,
        (.matchExpressions[]?
          | select(.key == "app.kubernetes.io/component" and .operator == "In")
          | .values[]?)
      )
    | select(type == "string" and length > 0)
  ' >>"$tmp_dir/policy-components"
done

sort -u -o "$tmp_dir/workload-components" "$tmp_dir/workload-components"
sort -u -o "$tmp_dir/policy-components" "$tmp_dir/policy-components"
comm -23 "$tmp_dir/policy-components" "$tmp_dir/workload-components" >"$tmp_dir/unmatched"

if [[ -s "$tmp_dir/unmatched" ]]; then
  printf 'networkpolicy-selector-check: selectors reference no rendered workload component:\n' >&2
  sed 's/^/  - /' "$tmp_dir/unmatched" >&2
  exit 1
fi

printf 'networkpolicy-selector-check: PASS (%d selector components, %d workload components)\n' \
  "$(wc -l <"$tmp_dir/policy-components")" "$(wc -l <"$tmp_dir/workload-components")"
