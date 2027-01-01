#!/bin/sh
# Installs the chart in the current cluster and checks what templates alone
# cannot prove. It needs kubectl, helm and a cluster made for tests.
#
# Usage: tests/cluster.sh [helm arguments, such as --set gateway.image.tag=test]
set -eu
cd "$(dirname "$0")/.."

namespace=soaig-test
project=soaig-test-project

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
        --set controlPlane.database.trial=true \
        --wait --timeout 3m "$@" > /dev/null
}

# Runs a command in a pod of the gateway, whose image has wget and soaigctl.
in_gateway() { kube exec deployment/soaig-gateway --container gateway -- "$@"; }

fetch() { in_gateway wget -qO - -T 5 "http://soaig-gateway/$1"; }

admin_token() { kube get secret soaig-admin -o 'jsonpath={.data.token}' | base64 -d; }

admin() {
    in_gateway wget -qO - -T 5 --header "Authorization: Bearer $(admin_token)" "http://soaig-admin:8001/v1/$1"
}

gateway_addresses() { kube get pods --selector app.kubernetes.io/component=gateway -o 'jsonpath={.items[*].status.podIP}'; }

field() { kube get "$1" -o "jsonpath=$2"; }

retry() {
    attempts=30
    until "$@" > /dev/null 2>&1; do
        attempts=$((attempts - 1))
        [ "$attempts" -gt 0 ] || die "$*"
        sleep 1
    done
}

create_namespace() {
    # A previous run may still be leaving.
    kubectl wait "namespace/$namespace" "namespace/$project" --for delete --timeout 2m 2> /dev/null || true
    kubectl create namespace "$namespace"
    trap on_exit EXIT
}

admin_apply() {
    # "kubectl exec --stdin" sometimes loses its input: the file goes as an argument.
    # shellcheck disable=SC2016
    in_gateway env SOAIG_ADMIN_URL=http://soaig-admin:8001 SOAIG_ADMIN_TOKEN="$(admin_token)" \
        sh -c 'echo "$1" | soaigctl apply -' sh "$(cat)"
}

# The Admin API of the control plane is a convenient upstream. The firewall comes
# from the marketplace, as for a user: its engine is in its package.
configure() {
    send PUT installed-plugins/waf '{}'
    admin_apply <<EOF
format: soaig/v1
services:
  - {name: api, host: soaig-admin, port: 8001}
routes:
  - {name: health, service: api, paths: [/healthz], strip_path: false}
  - {name: guarded, service: api, paths: [/guarded]}
plugins:
  - {name: firewall, plugin: waf, route: guarded, config: {mode: block}}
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
    # The notes of Helm give this command.
    kube exec deployment/soaig-control-plane -- soaig-control-plane admin-link | grep -q '/portal/#admin-link=' \
        || die "no link for the first administrator"
}

# Usage: ingress <host> <path>. The service is the Admin API, in the namespace of the test.
ingress() {
    kube apply -f - > /dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: api}
spec:
  ingressClassName: soaig
  tls: [{hosts: [$1], secretName: api-tls}]
  rules:
    - host: $1
      http:
        paths:
          - {path: $2, pathType: Exact, backend: {service: {name: soaig-admin, port: {name: admin}}}}
          - {path: /missing, pathType: Prefix, backend: {service: {name: missing, port: {number: 80}}}}
EOF
}

test_ingress() {
    say "The gateways serve an Ingress, with its certificate and its plugins"
    install "$@" --set gateway.ingress.enabled=true
    host=soaig-gateway.$namespace.svc
    folder=$(mktemp -d)
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -addext "subjectAltName=DNS:$host" \
        -keyout "$folder/tls.key" -out "$folder/tls.crt" 2> /dev/null
    kube create secret tls api-tls --cert "$folder/tls.crt" --key "$folder/tls.key"
    ingress "$host" /openapi.yaml
    # shellcheck disable=SC2016
    in_gateway sh -c 'echo "$1" > /tmp/ca.crt' sh "$(cat "$folder/tls.crt")"
    rm -r "$folder"
    served() { in_gateway wget -qO - -T 5 "http://$host/$1"; }
    secured() {
        # shellcheck disable=SC2016
        in_gateway sh -c 'echo | /usr/local/openresty/openssl3/bin/openssl s_client -connect "$1:443" -servername "$1" \
            -CAfile /tmp/ca.crt -verify_return_error' sh "$host"
    }
    status() { in_gateway wget -S -qO /dev/null -T 5 "http://$host/$1" 2>&1 | grep -q " $2 "; }
    # The DNS may still give the address of a control plane that is gone: the controller tries it for a minute.
    (retry status missing 503) 2> /dev/null || (retry status missing 503) 2> /dev/null || retry status missing 503
    retry served openapi.yaml
    retry secured
    explained() { kube get events --field-selector involvedObject.kind=Ingress | grep -q 'The service missing does not exist'; }
    retry explained
    [ "$(field ingress/api '{.status.loadBalancer.ingress[0].ip}')" = "$(field service/soaig-gateway '{.spec.clusterIP}')" ] \
        || die "the Ingress has no address"

    admin_apply <<EOF
format: soaig/v1
workspace: kubernetes
plugins:
  - {name: key, plugin: key-auth, service: $namespace.soaig-admin.admin, config: {}}
EOF
    # Each gateway: one that is still connecting serves its previous configuration.
    protected() {
        for address in $(gateway_addresses); do
            in_gateway wget -S -qO /dev/null -T 5 --header "Host: $host" "http://$address:8000/openapi.yaml" 2>&1 | grep -q ' 401 ' || return 1
        done
    }
    retry protected
    kube delete ingress/api
    disabled() { admin workspaces/kubernetes/services | grep -q '"enabled":false.*"name":"'"$namespace.soaig-admin.admin"; }
    retry disabled
    ingress "$host" /openapi.yaml
    # It never answers without the key, not even for a moment.
    attempts=10
    until status openapi.yaml 401; do
        ! served openapi.yaml > /dev/null 2>&1 || die "the API came back without its key"
        attempts=$((attempts - 1))
        [ "$attempts" -gt 0 ] || die "the Ingress did not come back"
        sleep 1
    done
    kube delete ingress/api

    # The next tests start without the controller, once the gateways that it needed are gone.
    install "$@"
    settled() { ! kube get pods | grep -q Terminating; }
    retry settled
}

test_gateway_api() {
    say "The gateways serve the Gateway API"
    kubectl apply --server-side \
        -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.1/standard-install.yaml > /dev/null
    install "$@" --set gateway.ingress.enabled=true,gateway.ingress.gatewayClassName="$namespace"
    kube apply -f - > /dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: public}
spec: {gatewayClassName: $namespace, listeners: [{name: http, port: 80, protocol: HTTP}]}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: api}
spec:
  parentRefs: [{name: public}]
  hostnames: [routes.example]
  rules:
    - matches: [{path: {type: Exact, value: /openapi.yaml}}]
      backendRefs: [{name: soaig-admin, port: 8001}]
    - matches: [{path: {type: PathPrefix, value: /secure}}]
      filters: [{type: RequestRedirect, requestRedirect: {scheme: https, statusCode: 301}}]
EOF
    # Usage: routed <path> <status>
    routed() { in_gateway wget -S -qO /dev/null -T 5 --header "Host: routes.example" "http://soaig-gateway/$1" 2>&1 | grep -q " $2 "; }
    retry routed openapi.yaml 200
    in_gateway sh -c 'wget -S -qO /dev/null -T 5 --header "Host: routes.example" http://soaig-gateway/secure/x 2>&1 || true' \
        | grep -q 'https://routes.example/secure/x' || die "no redirection"
    accepted() { [ "$(field httproute/api '{.status.parents[0].conditions[?(@.type=="Accepted")].status}')" = True ]; }
    retry accepted
    kube delete httproute/api gateway/public
    gone() { routed openapi.yaml 404; }
    retry gone
    install "$@"
}

# Its engine is a process of its own, that the limits of the pod must leave alive.
test_firewall() {
    say "The firewall stops an attack, and lets the rest through"
    retry fetch guarded/healthz
    answer=$(in_gateway wget -S -qO /dev/null -T 5 "http://soaig-gateway/guarded/healthz?id=1%27%20OR%20%271%27=%271" 2>&1 || true)
    echo "$answer" | grep -q ' 403 ' || die "the attack went through: $answer"
}

test_scaling() {
    say "New pods join alone, and are ready with the configuration"
    install "$@" --set gateway.replicas=4
    for address in $(gateway_addresses); do
        in_gateway wget -qO /dev/null -T 5 "http://$address:8000/healthz" || die "$address does not serve the route"
    done
}

test_status_port() {
    say "Another namespace reaches the APIs, and not the status port"
    address=$(gateway_addresses | cut -d ' ' -f 1)
    in_gateway wget -qO /dev/null -T 5 "http://$address:8100/metrics" || die "the namespace does not reach the status port"
    kubectl --namespace default run soaig-outside --rm --attach --quiet --restart Never \
        --image "$(field deployment/soaig-gateway '{.spec.template.spec.containers[0].image}')" --command -- \
        sh -c "wget -qO /dev/null -T 5 http://$address:8000/healthz && ! wget -qO /dev/null -T 5 http://$address:8100/metrics" \
        || die "the network policy of the gateways does not apply"
}

# The same pod as a gateway, with the account of someone else.
test_intruder() {
    say "A pod with another account gets no configuration"
    kube create serviceaccount intruder
    kube get deployment soaig-gateway -o json \
        | sed -e 's/"serviceAccountName": "soaig-gateway"/"serviceAccountName": "intruder"/' \
            -e 's/"serviceAccount": "soaig-gateway"/"serviceAccount": "intruder"/' \
            -e 's/"name": "soaig-gateway"/"name": "intruder"/' \
            -e 's/"replicas": [0-9]*/"replicas": 1/' \
            -e 's|"app.kubernetes.io/instance": "soaig"|"app.kubernetes.io/instance": "intruder"|' \
        | kube create -f - > /dev/null
    refused() { kube logs --selector app.kubernetes.io/component=control-plane --tail -1 | grep -q '"data plane refused".*intruder'; }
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

# Copies the authority of the cluster on this machine, in a new folder.
fetch_authority() {
    certs=$(mktemp -d)
    mkdir "$certs/authority"
    for file in ca.crt ca.key signing.key signing.pub; do
        kube get secret soaig-authority -o "go-template={{index .data \"$file\" | base64decode}}" > "$certs/authority/$file"
    done
}

# Usage: authority_command arguments of "soaigctl certs"
authority_command() {
    image=$(kube get deployment soaig-gateway -o 'jsonpath={.spec.template.spec.containers[0].image}')
    docker run --rm --user "$(id -u)" --volume "$certs:/certs" --entrypoint soaigctl "$image" certs --dir /certs "$@"
}

# Issues a certificate with the authority of the cluster, as the documentation says.
issue_identity() {
    fetch_authority
    authority_command --cluster "$1"
    kubectl --namespace "$project" create secret generic soaig-identity --from-file "$certs/$1"
    rm -r "$certs"
}

# Sends JSON to the Admin API, from this machine: the image of the gateway has no
# client for that. The port is a free one: another Soaig may run on this machine.
# Usage: send POST path body
send() {
    forwarding=$(mktemp)
    kubectl --namespace "$namespace" port-forward service/soaig-admin :8001 > "$forwarding" &
    forward=$!
    retry grep -q '^Forwarding from 127' "$forwarding"
    address=$(sed -n 's/^Forwarding from \(127[^ ]*\) .*/\1/p' "$forwarding")
    curl --silent --show-error --fail --request "$1" --header "Authorization: Bearer $(admin_token)" \
        --data "$3" "http://$address/v1/$2" > /dev/null
    kill "$forward"
    wait "$forward" || true
    rm "$forwarding"
}

# Not localhost, which can be an IPv6 address: the gateway listens on IPv4.
in_project() { kubectl --namespace "$project" exec "deployment/$1-gateway" --container gateway -- wget -qO - -T 5 "http://127.0.0.1:8000/$2"; }

# The gateways of a project serve its workspace, and know nothing of the others.
serves_only_its_workspace() {
    retry in_project "$1" project
    answer=$(in_project "$1" healthz 2>&1 || true)
    echo "$answer" | grep -q ' 404 ' || die "the project received another workspace: $answer"
}

create_project() {
    kubectl create namespace "$project"
    send POST workspaces '{"name": "project"}'
    admin_apply <<EOF
format: soaig/v1
workspace: project
services:
  - {name: project, host: project.invalid}
routes:
  - {name: project, service: project, paths: [/project]}
plugins:
  - {name: mock, plugin: mock, route: project, config: {body: project}}
EOF
}

test_other_namespace() {
    say "Gateways of another namespace join by their service account"
    create_project
    install "$@" --set-json "controlPlane.networkPolicy.gatewaysFrom=[{\"namespaceSelector\":{\"matchLabels\":{\"kubernetes.io/metadata.name\":\"$project\"}}}]"
    send PUT clusters/project-b "{\"workspaces\": [\"project\"], \"service_accounts\": [\"$project:near-soaig-gateway\"]}"
    trust=$(mktemp -d)
    for file in ca.crt signing.pub; do
        kube get configmap soaig-gateway-trust -o "go-template={{index .data \"$file\"}}" > "$trust/$file"
    done
    kubectl --namespace "$project" create configmap soaig-gateway-trust --from-file "$trust"
    rm -r "$trust"
    helm install near charts/soaig --namespace "$project" "$@" --wait --timeout 2m --set controlPlane.enabled=false \
        --set "gateway.cluster=project-b,gateway.remoteControlPlane.address=soaig-control-plane.$namespace.svc:8005" \
        --set gateway.remoteControlPlane.existingConfigMap=soaig-gateway-trust > /dev/null
    serves_only_its_workspace near-soaig
}

test_central_control_plane() {
    say "Gateways of another Kubernetes join with a certificate"
    host=soaig-external.$namespace.svc
    install "$@" --set "controlPlane.external.enabled=true,controlPlane.external.type=NodePort,controlPlane.external.hosts={$host}"
    issue_identity project-a
    helm install soaig charts/soaig --namespace "$project" "$@" --wait --timeout 2m \
        --set controlPlane.enabled=false,gateway.cluster=project-a \
        --set "gateway.remoteControlPlane.address=$host:8005,gateway.remoteControlPlane.existingSecret=soaig-identity" > /dev/null
    send PUT clusters/project-a '{"workspaces": ["project"]}'
    serves_only_its_workspace soaig
    named() { [ "$(admin data-planes?cluster=project-a | grep -o '"name":"project-a\.' | wc -l)" -eq 2 ]; }
    retry named
}

test_join_token() {
    say "Gateways of another Kubernetes join with a token, new pods too"
    send PUT clusters/project-c '{"workspaces": ["project"]}'
    token=$(in_gateway env SOAIG_ADMIN_URL=http://soaig-admin:8001 SOAIG_ADMIN_TOKEN="$(admin_token)" \
        soaigctl join-token --cluster project-c --days 1 project-c)
    kubectl --namespace "$project" create secret generic soaig-join-token --from-literal "token=$token"
    helm install token charts/soaig --namespace "$project" "$@" --wait --timeout 2m \
        --set controlPlane.enabled=false,gateway.replicas=1 \
        --set "gateway.remoteControlPlane.address=soaig-external.$namespace.svc:8005" \
        --set gateway.remoteControlPlane.joinToken.existingSecret=soaig-join-token > /dev/null
    serves_only_its_workspace token-soaig
    kubectl --namespace "$project" scale deployment/token-soaig-gateway --replicas 2
    kubectl --namespace "$project" rollout status deployment/token-soaig-gateway --timeout 1m
    helm uninstall token --namespace "$project" --wait > /dev/null
}

# As the documentation says too.
test_revocation() {
    say "A revoked certificate cuts the gateways off, and they keep serving"
    fetch_authority
    mkdir "$certs/project-a"
    kubectl --namespace "$project" get secret soaig-identity -o 'go-template={{index .data "tls.crt" | base64decode}}' > "$certs/project-a/tls.crt"
    authority_command --revoke project-a
    kube patch secret soaig-authority --patch "{\"data\": {\"crl.pem\": \"$(base64 < "$certs/authority/crl.pem" | tr -d '\n')\"}}"
    rm -r "$certs"
    kube create job revocation --from cronjob/soaig-certificates
    revoked() { kube logs --selector app.kubernetes.io/component=control-plane --tail -1 | grep -q 'project-a.*the certificate is revoked'; }
    # Kubernetes takes up to a minute or two to update the file in the pods.
    attempts=6
    until (retry revoked) 2> /dev/null; do
        attempts=$((attempts - 1))
        [ "$attempts" -gt 0 ] || die "the revoked certificate is still accepted"
    done
    in_project soaig project > /dev/null || die "the gateways of the project stopped"
}

test_standalone() {
    say "Gateways run without control plane, on a file"
    helm install alone charts/soaig --namespace "$namespace" "$@" --wait --timeout 1m \
        --values examples/standalone.yaml --set gateway.replicas=1 > /dev/null
    # The host of the example does not exist: 502 or 503 comes from a known route.
    answer=$(in_gateway wget -S -qO /dev/null -T 5 http://alone-soaig-gateway/orders 2>&1 || true)
    echo "$answer" | grep -q ' 50[234] ' || die "unexpected answer: $answer"
}

create_namespace
test_installation "$@"
test_firewall
test_ingress "$@"
test_gateway_api "$@"
test_scaling "$@"
test_status_port
test_intruder "$@"
test_renewal
test_without_control_plane
test_upgrade "$@"
test_other_namespace "$@"
test_central_control_plane "$@"
test_join_token "$@"
test_revocation
test_standalone "$@"
say "Every test passed"
