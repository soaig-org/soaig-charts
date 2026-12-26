#!/bin/sh
# Every check that needs no cluster. The hooks and CI run it.
set -eu
cd "$(dirname "$0")/.."
export PATH="$PWD/bin:$PATH"

chart=charts/soaig
# The oldest version that the chart accepts, and the one of the cluster tests.
kubernetes_versions="1.30.0 1.37.0"
schemas='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

say() { printf '\n== %s\n' "$*"; }

generated() { cat "$chart/values.schema.json" "$chart/README.md"; }

say "Generated files are up to date"
before=$(generated)
tools/generate.sh
[ "$(generated)" = "$before" ] || { echo "values.schema.json or README.md changed: commit them" >&2; exit 1; }

say "Unit tests"
helm-unittest "$chart"

for values in production standalone central project namespace ingress; do
    values=examples/$values.yaml
    say "$values"
    helm lint --strict --quiet "$chart" --values "$values"
    for version in $kubernetes_versions; do
        helm template soaig "$chart" --values "$values" --kube-version "$version" \
            | kubeconform -strict -summary -kubernetes-version "$version" \
                -schema-location default -schema-location "$schemas"
    done
done

say "examples/postgresql.yaml"
kubeconform -strict -summary examples/postgresql.yaml
