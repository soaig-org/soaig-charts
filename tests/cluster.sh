#!/bin/sh
# Installs the chart in the current cluster and checks what templates alone
# cannot prove. It needs kubectl, helm and a cluster made for tests.
#
# Usage: tests/cluster.sh [helm arguments, such as --set gateway.image.tag=test]
#   POSTGRES_IMAGE  image of the test database
set -eu
cd "$(dirname "$0")/.."

namespace=soaig-test
project=soaig-test-project
postgres_image=${POSTGRES_IMAGE:-postgres:17-alpine}

say() { printf '\n== %s\n' "$*"; }
die() { printf 'FAILED: %s\n' "$*" >&2; exit 1; }
kube() { kubectl --namespace "$namespace" "$@"; }

on_exit() {
    status=$?
    if [ "$status" -ne 0 ]; then
        kube get pods -o wide || true
        kube get events --sort-by=.lastTimestamp | tail -n 15 || true
        kube logs --selector app.kubernetes.io/name=soaig --all-containers --prefix --tail 15 || true
        kubectl --namespace "$project" logs --selector app.kubernetes.io/name=soaig --tail 15 || true
    fi
    kubectl delete namespace "$namespace" "$project" --wait=false > /dev/null 2>&1 || true
    exit "$status"
}

install() {
    helm upgrade --install soaig charts/soaig --namespace "$namespace" \
        --set controlPlane.database.existingSecret=soaig-database \
        --wait --timeout 3m "$@" > /dev/null
}

# Runs a command in a pod of the gateway, whose image has wget and soaigctl.
in_gateway() { kube exec --stdin deployment/soaig-gateway --container gateway -- "$@"; }

fetch() { in_gateway wget -qO - -T 5 "http://soaig-gateway/$1"; }

admin_token() { kube get secret soaig-admin -o 'jsonpath={.data.token}' | base64 -d; }

admin() {
    in_gateway wget -qO - -T 5 --header "Authorization: Bearer $(admin_token)" "http://soaig-admin:8001/v1/$1"
}

field() { kube get "$1" -o "jsonpath=$2"; }

retry() {
    attempts=30
    until "$@" > /dev/null 2>&1; do
        attempts=$((attempts - 1))
        [ "$attempts" -gt 0 ] || die "$*"
        sleep 1
    done
}

create_database() {
    # A previous run may still be leaving.
    kubectl wait "namespace/$namespace" "namespace/$project" --for delete --timeout 2m 2> /dev/null || true
    kubectl create namespace "$namespace"
    trap on_exit EXIT
    password=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
    kube create secret generic soaig-database --from-literal=password="$password" \
        --from-literal=uri="postgres://soaig:$password@soaig-postgresql:5432/soaig"
    sed "s|image: postgres:.*|image: $postgres_image|" examples/postgresql.yaml | kube apply -f -
    kube rollout status deployment/soaig-postgresql --timeout 2m
}

# The Admin API of the control plane is a convenient upstream.
configure() {
    in_gateway env SOAIG_ADMIN_URL=http://soaig-admin:8001 SOAIG_ADMIN_TOKEN="$(admin_token)" soaigctl apply - <<EOF
format: soaig/v1
services:
  - {name: api, host: soaig-admin, port: 8001}
routes:
  - {name: health, service: api, paths: [/healthz], strip_path: false}
EOF
}

registered() { admin data-planes | grep -q "\"$1\""; }

test_installation() {
    say "The gateways serve what the Admin API receives"
    install "$@"
    configure
    retry fetch healthz
    for pod in $(kube get pods --selector app.kubernetes.io/component=gateway -o 'jsonpath={.items[*].metadata.name}'); do
        retry registered "$namespace.$pod"
    done
}

test_scaling() {
    say "New pods join alone, and are ready with the configuration"
    install "$@" --set gateway.replicas=4
    for address in $(kube get pods --selector app.kubernetes.io/component=gateway -o 'jsonpath={.items[*].status.podIP}'); do
        in_gateway wget -qO /dev/null -T 5 "http://$address:8000/healthz" || die "$address does not serve the route"
    done
}

# The same pod as a gateway, with the account of someone else.
test_intruder() {
    say "A pod with another account gets no configuration"
    kube create serviceaccount intruder
    kube get deployment soaig-gateway -o json \
        | sed -e 's/"serviceAccountName": "soaig-gateway"/"serviceAccountName": "intruder"/' \
            -e 's/"serviceAccount": "soaig-gateway"/"serviceAccount": "intruder"/' \
            -e '0,/"name": "soaig-gateway"/s//"name": "intruder"/' \
            -e 's/"replicas": [0-9]*/"replicas": 1/' \
            -e 's|"app.kubernetes.io/instance": "soaig"|"app.kubernetes.io/instance": "intruder"|' \
        | kube create -f - > /dev/null
    refused() { kube logs --selector app.kubernetes.io/component=control-plane --tail -1 | grep -q 'soaig-test:intruder.*may not be a data plane'; }
    # The network policy only lets gateways through, by their labels.
    install "$@" --set controlPlane.networkPolicy.enabled=false
    retry refused
    [ "$(field deployment/intruder '{.status.readyReplicas}')" = "" ] || die "the intruder is ready"
    kube delete deployment/intruder --wait=false
}

test_renewal() {
    say "A renewed certificate cuts nothing"
    before=$(field secret/soaig-control-plane-tls '{.data.tls\.crt}')
    trust=$(field configmap/soaig-gateway-trust '{.data}')
    kube create job renewal --from cronjob/soaig-certificates
    kube wait job/renewal --for condition=complete --timeout 1m
    [ "$(field secret/soaig-control-plane-tls '{.data.tls\.crt}')" != "$before" ] || die "nothing was renewed"
    [ "$(field configmap/soaig-gateway-trust '{.data}')" = "$trust" ] || die "the authority was replaced"
    # The route leads to the control plane: no request may be lost while it restarts.
    in_gateway sh -c 'seq 200 | while read -r _; do wget -qO /dev/null -T 2 http://soaig-gateway/healthz || exit 1; sleep 0.1; done' &
    traffic=$!
    kube rollout restart deployment/soaig-control-plane
    kube rollout status deployment/soaig-control-plane --timeout 1m
    wait "$traffic" || die "the restart of the control plane lost a request"
}

test_without_control_plane() {
    say "Without control plane, traffic goes on and a container can restart"
    pod=$(kube get pods --selector app.kubernetes.io/component=gateway -o 'jsonpath={.items[0].metadata.name}')
    kube scale deployment/soaig-control-plane --replicas 0
    kube wait pods --selector app.kubernetes.io/component=control-plane --for delete --timeout 1m
    kube exec "$pod" -- sh -c 'kill -QUIT 1'
    restarted() { [ "$(field "pod/$pod" '{.status.containerStatuses[0].restartCount}')" = 1 ]; }
    retry restarted
    kube wait "pod/$pod" --for condition=ready --timeout 1m
    kube scale deployment/soaig-control-plane --replicas 2
}

test_upgrade() {
    say "An upgrade keeps the token, and a second installation the configuration"
    token=$(admin_token)
    install "$@" --set gateway.settings.SOAIG_ACCESS_LOG=off
    [ "$(admin_token)" = "$token" ] || die "the administrator token changed"
    helm uninstall soaig --namespace "$namespace" --wait > /dev/null
    install "$@"
    retry fetch healthz
}

# Issues a certificate with the authority of the cluster, as the documentation says.
issue_identity() {
    certs=$(mktemp -d)
    mkdir "$certs/authority"
    for file in ca.crt ca.key signing.key signing.pub; do
        kube get secret soaig-authority -o "go-template={{index .data \"$file\" | base64decode}}" > "$certs/authority/$file"
    done
    image=$(kube get deployment soaig-gateway -o 'jsonpath={.spec.template.spec.containers[0].image}')
    docker run --rm --user "$(id -u)" --volume "$certs:/certs" --entrypoint soaigctl "$image" \
        certs --dir /certs --data-plane "$1"
    kubectl --namespace "$project" create secret generic soaig-identity --from-file "$certs/$1"
    rm -r "$certs"
}

test_central_control_plane() {
    say "Gateways of another project join the same control plane"
    host=soaig-external.$namespace.svc
    install "$@" --set "controlPlane.external.enabled=true,controlPlane.external.type=NodePort,controlPlane.external.hosts={$host}"
    kubectl create namespace "$project"
    issue_identity project-a
    helm install soaig charts/soaig --namespace "$project" "$@" --wait --timeout 2m \
        --set controlPlane.enabled=false,gateway.replicas=1 \
        --set "gateway.remoteControlPlane.address=$host:8005,gateway.remoteControlPlane.existingSecret=soaig-identity" > /dev/null
    retry registered project-a
    [ "$(kubectl --namespace "$project" get deployment soaig-gateway -o 'jsonpath={.status.readyReplicas}')" = 1 ] || die "the project has no gateway"
}

test_standalone() {
    say "Gateways run without control plane, on a file"
    helm install alone charts/soaig --namespace "$namespace" "$@" --wait --timeout 1m \
        --values examples/standalone.yaml --set gateway.replicas=1 > /dev/null
    # The host of the example does not exist: 502 or 503 comes from a known route.
    answer=$(in_gateway wget -S -qO /dev/null -T 5 http://alone-soaig-gateway/orders 2>&1 || true)
    echo "$answer" | grep -q ' 50[234] ' || die "unexpected answer: $answer"
}

create_database
test_installation "$@"
test_scaling "$@"
test_intruder "$@"
test_renewal
test_without_control_plane
test_upgrade "$@"
test_central_control_plane "$@"
test_standalone "$@"
say "Every test passed"
