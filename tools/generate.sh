#!/bin/sh
# Writes the files that come from values.yaml: the schema that checks the values
# at installation, and the README of the chart.
set -eu
cd "$(dirname "$0")/.."
export PATH="$PWD/bin:$PATH"

(cd charts/soaig && helm-values-schema-json --no-additional-properties --use-helm-docs \
    --indent 2 --schema-root.title "Values of the Soaig chart" > /dev/null)
helm-docs --chart-search-root charts --log-level warning
