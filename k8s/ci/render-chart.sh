#!/usr/bin/env bash
# Render the reactive-systems chart from a checkout, normalized for diffing
# (see normalize-render.py). Used by .github/workflows/helm-guardrail.yml,
# and runnable locally to preview what that job will compare:
#
#   k8s/ci/render-chart.sh . > head.yaml                  # default values
#   k8s/ci/render-chart.sh . -f values-prod.yaml > p.yaml # extra helm args
#
# The first argument is the repository root to render from (the job also
# renders a worktree of the PR's base commit); anything after it is passed
# to `helm template`, so -f paths resolve relative to the chart directory.
# The release name and namespace match what Skaffold and CI deploy, since
# both appear in rendered names and FQDNs.
set -euo pipefail

repo_root=$1
shift
chart_dir="$repo_root/k8s/helm/reactive-systems"
normalize="$(dirname "$(realpath "$0")")/normalize-render.py"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Subchart tarballs are not committed (Chart.lock is), so each checkout
# needs its own build - the base commit may pin different versions.
helm dependency build "$chart_dir" >/dev/null

# Twice, so the normalizer can tell render-time random values from real
# content.
cd "$chart_dir"
for i in 1 2; do
  helm template reactive-systems . --namespace reactive-systems "$@" > "$tmp/$i.yaml"
done
python3 "$normalize" "$tmp/1.yaml" "$tmp/2.yaml"
