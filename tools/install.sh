#!/bin/sh
# Builds the tools of this repository in bin/, at the versions that CI uses. Go
# is the only requirement, and it verifies each download.
set -eu
cd "$(dirname "$0")/.."

export GOBIN="$PWD/bin"

install() { [ -x "bin/$1" ] || { echo "$2" && go install "$2"; }; }

install helm helm.sh/helm/v4/cmd/helm@v4.3.3
install kind sigs.k8s.io/kind@v0.33.0
install kubeconform github.com/yannh/kubeconform/cmd/kubeconform@v0.8.0
install helm-docs github.com/norwoodj/helm-docs/cmd/helm-docs@v1.16.1
install helm-values-schema-json github.com/losisin/helm-values-schema-json/v2@v2.6.1
install gitleaks github.com/zricethezav/gitleaks/v8@v8.30.1
install lefthook github.com/evilmartians/lefthook/v2@v2.3.3

# "go install" refuses this one, because its go.mod has replacements.
if [ ! -x bin/helm-unittest ]; then
    module=github.com/helm-unittest/helm-unittest@v1.3.0
    echo "$module"
    source=$(cd / && go mod download -json "$module" | sed -n 's/^.*"Dir": "\(.*\)".*$/\1/p')
    go build -C "$source" -o "$GOBIN/helm-unittest" ./cmd/helm-unittest
fi
