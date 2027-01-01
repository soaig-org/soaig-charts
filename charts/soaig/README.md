# soaig

Soaig, the minimalist and open source gateway for your APIs. This chart installs the control plane and its gateways, or one of the two:

| Deployment | When | Section |
| --- | --- | --- |
| Control plane in the cluster of the project | A project manages its own gateways | [Install](#install) |
| Control plane of the company | One place configures the gateways of several projects, in other clusters | [Control plane of the company](#control-plane-of-the-company) |
| Gateways alone | The configuration is a file, without database | [Without control plane](#without-control-plane) |

## Try it

One command installs everything, with a PostgreSQL that has a disk but no backup and no replica:

```bash
helm install soaig oci://ghcr.io/soaig-org/charts/soaig --namespace soaig --create-namespace \
  --set controlPlane.database.trial=true
```

The notes that Helm prints give the two commands that open the portal and create the first administrator. To delete the trial with its data:

```bash
helm uninstall soaig --namespace soaig
kubectl delete namespace soaig
```

## Install

The control plane needs a PostgreSQL database, and reads its address in a secret:

```bash
kubectl create namespace soaig
kubectl --namespace soaig create secret generic soaig-database \
  --from-literal=uri='postgres://user:password@host:5432/soaig'

helm install soaig oci://ghcr.io/soaig-org/charts/soaig --namespace soaig \
  --set controlPlane.database.existingSecret=soaig-database
```

The secret that CloudNativePG writes, `<cluster>-app`, works as it is.

The notes that Helm prints explain how to open the portal, create the first administrator and use the Admin API. [`examples/production.yaml`](https://github.com/soaig-org/soaig-charts/blob/main/examples/production.yaml) has HTTPS, shared quotas, autoscaling and monitoring.

To serve the `Ingress` objects of the cluster, see [below](#serve-the-ingress-objects).

## Control plane of the company

The control plane runs in one cluster, and opens its synchronization port, 8005, to the others. In that cluster, install it with [`examples/central.yaml`](https://github.com/soaig-org/soaig-charts/blob/main/examples/central.yaml), where `controlPlane.external.hosts` has the name that gateways use:

```bash
helm install soaig oci://ghcr.io/soaig-org/charts/soaig --namespace soaig \
  --values examples/central.yaml
```

Point this name to the address of the service `soaig-external`. The traffic is encrypted from end to end, so a load balancer in front must work at the TCP level. A client without a certificate can open a connection to this port, only to ask to join with a token: keep it on the private network of the company.

Each project names its cluster of gateways, and an administrator chooses the workspaces that it serves. The gateways of a project never receive the content of the others. Create its workspace and declare its cluster in the portal, or with the Admin API that the notes of Helm open:

```bash
curl -X POST http://localhost:8001/v1/workspaces \
  -H "Authorization: Bearer $SOAIG_ADMIN_TOKEN" -d '{"name": "project-a"}'
curl -X PUT http://localhost:8001/v1/clusters/project-a \
  -H "Authorization: Bearer $SOAIG_ADMIN_TOKEN" \
  -d '{"workspaces": ["project-a"]}'
```

### A project in another Kubernetes

Kubernetes cannot vouch for the pods of another cluster: the project needs a token. Create it in the portal, with **Add a gateway**, or with `soaigctl`:

```bash
umask 077
soaigctl join-token --cluster project-a --days 365 project-a-2027 > token
```

In the Kubernetes of the project, put it in a secret and install the gateways with [`examples/project.yaml`](https://github.com/soaig-org/soaig-charts/blob/main/examples/project.yaml), where `gateway.remoteControlPlane.address` has the same name and the port:

```bash
kubectl create namespace project-a
kubectl --namespace project-a create secret generic soaig-join-token --from-file token
rm token
helm install soaig oci://ghcr.io/soaig-org/charts/soaig --namespace project-a \
  --values examples/project.yaml
```

Each pod draws its own key, obtains a certificate with the token, and the control plane renews it. A new pod needs the token too, after an update or with autoscaling: create another one before the end, a year at most, replace the secret and restart the gateways.

### With a certificate instead of a token

All the gateways of the project can also share a certificate. Issue it with the authority of the control plane, on a safe machine:

```bash
umask 077
mkdir -p certs/authority
for file in ca.crt ca.key signing.key signing.pub; do
  kubectl --namespace soaig get secret soaig-authority \
    -o "go-template={{index .data \"$file\" | base64decode}}" > "certs/authority/$file"
done
docker run --rm --user "$(id -u)" --volume "$PWD/certs:/certs" --entrypoint soaigctl \
  ghcr.io/soaig-org/soaig-gateway:0.12.0 certs --dir /certs --cluster project-a
rm -r certs/authority
```

Put it in a secret of the project, in the place of the token:

```bash
kubectl --namespace project-a create secret generic soaig-identity --from-file certs/project-a
rm -r certs
```

```yaml
gateway:
  cluster: project-a
  remoteControlPlane:
    address: soaig.example.com:8005
    existingSecret: soaig-identity
```

The certificate lasts one year. Issue it again before it ends, replace the secret and restart the gateways.

### Refuse a project

Revoke its token, then remove the gateways that `GET /v1/data-planes?cluster=project-a` lists. They are cut off within 20 seconds:

```bash
curl -X DELETE http://localhost:8001/v1/join-tokens/project-a-2027 \
  -H "Authorization: Bearer $SOAIG_ADMIN_TOKEN"
soaigctl remove-gateway <name>
```

They keep the configuration that they have: change the keys of the consumers that they served.

With a certificate, there is no token to revoke. Keep `project-a/tls.crt`, which is not a secret, to be able to refuse this certificate before it ends. Fetch the authority again as above, put the certificate in `certs/project-a`, and revoke its name:

```bash
docker run --rm --user "$(id -u)" --volume "$PWD/certs:/certs" --entrypoint soaigctl \
  ghcr.io/soaig-org/soaig-gateway:0.12.0 certs --dir /certs --revoke project-a
kubectl --namespace soaig patch secret soaig-authority \
  --patch "{\"data\": {\"crl.pem\": \"$(base64 < certs/authority/crl.pem | tr -d '\n')\"}}"
kubectl --namespace soaig create job --from=cronjob/soaig-certificates soaig-revocation
rm -r certs/authority
```

The next time, fetch `crl.pem` with the authority: it holds the names that you already refused. The gateways are cut off once Kubernetes has updated the file in the pods, about a minute later. They keep the configuration that they have: change the keys of the consumers that they served.

### A project in the same Kubernetes

In another namespace, gateways need no certificate. The cluster accepts their service account, `<namespace>:<release>-gateway` when the release is named `soaig`:

```bash
curl -X PUT http://localhost:8001/v1/clusters/project-b \
  -H "Authorization: Bearer $SOAIG_ADMIN_TOKEN" \
  -d '{"workspaces": ["project-b"], "service_accounts": ["project-b:soaig-gateway"]}'
```

Let the namespace through the network policy of the control plane:

```yaml
controlPlane:
  networkPolicy:
    gatewaysFrom:
      - namespaceSelector:
          matchLabels: {kubernetes.io/metadata.name: project-b}
```

Then copy what the gateways need to trust the control plane, which holds no secret, and install them with [`examples/namespace.yaml`](https://github.com/soaig-org/soaig-charts/blob/main/examples/namespace.yaml):

```bash
kubectl create namespace project-b
for file in ca.crt signing.pub; do
  kubectl --namespace soaig get configmap soaig-gateway-trust \
    -o "go-template={{index .data \"$file\"}}" > "$file"
done
kubectl --namespace project-b create configmap soaig-gateway-trust \
  --from-file ca.crt --from-file signing.pub
helm install soaig oci://ghcr.io/soaig-org/charts/soaig --namespace project-b \
  --values examples/namespace.yaml
```

## Serve the Ingress objects

Soaig can be the ingress controller of the cluster. A team then publishes its API with a standard `Ingress`, without an access to the portal:

```yaml
gateway:
  ingress:
    enabled: true
  service:
    type: LoadBalancer
```

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: orders
  namespace: shop
spec:
  ingressClassName: soaig
  tls:
    - {hosts: [shop.example.com], secretName: shop-tls}
  rules:
    - host: shop.example.com
      http:
        paths:
          - path: /orders
            pathType: Prefix
            backend: {service: {name: orders, port: {name: http}}}
```

The chart starts one more pod, the controller. It fills the workspace `kubernetes`, which it creates, with these objects and their certificates. Its services are named after the namespace, the service and the port, here `shop.orders.http`.

- **Protect an API**: add a plugin, such as `key-auth`, to this service in the portal, or to the whole workspace. It stays when the `Ingress` goes away and comes back. The services and the routes only change in Kubernetes.
- **Find a mistake**: `kubectl --namespace shop describe ingress orders` shows what Soaig could not serve, and why.
- **Certificates**: the secret of `tls` is used within a minute, and so is a new one. With [cert-manager](https://cert-manager.io), the solver of the issuer needs the class too: `http01: {ingress: {ingressClassName: soaig}}`. A plugin that asks for a key on the whole workspace would refuse the check of the authority: put it on the services instead.
- **Limit the hosts**: who can write an `Ingress` can ask for any host. Give a list of hosts to the workspace `kubernetes` to refuse the others.
- **Come from ingress-nginx**: Soaig ignores its annotations, and lists them in the events of the object. Its plugins replace them. Both controllers can run side by side: change the class of one `Ingress` at a time.
- **Rights**: the controller reads the `Ingress` objects and the services of the whole cluster. It can also read a secret whose name it knows, and only asks for the ones that an `Ingress` names.
- **`SOAIG_ADMIN_ALLOWED_IPS`**: add the addresses of the pods to it, if you use it.

An `Ingress` without `ingressClassName`, or with the old annotation `kubernetes.io/ingress.class`, is not served, unless the class of Soaig is the default one of the cluster.

### Use the Gateway API

The same controller serves the [Gateway API](https://gateway-api.sigs.k8s.io), the successor of `Ingress`. Install the definitions of its standard channel in the cluster first, then give a name to the class:

```yaml
gateway:
  ingress:
    enabled: true
    gatewayClassName: soaig
```

The operator of the cluster declares a `Gateway`, and each team its routes:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: public
  namespace: soaig
spec:
  gatewayClassName: soaig
  listeners:
    - name: https
      port: 443
      protocol: HTTPS
      tls: {certificateRefs: [{name: public-tls}]}
      allowedRoutes: {namespaces: {from: All}}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: orders
  namespace: shop
spec:
  parentRefs: [{name: public, namespace: soaig}]
  hostnames: [shop.example.com]
  rules:
    - matches: [{path: {type: PathPrefix, value: /orders}}]
      backendRefs: [{name: orders, port: 80}]
```

- **What works**: hosts, paths, headers and methods, weights between services, headers added to the requests, redirections to another scheme, host or port, and `ReferenceGrant`. Anything else, such as timeouts or rewritten paths, refuses the whole `HTTPRoute`: its status says why.
- **One address**: a `Gateway` does not create gateways. All of them share the ones of the chart, on the ports 80 and 443 of their service, and are not isolated from each other.
- **Protect an API**: add a plugin to the route in the portal, or to the whole workspace. A rule with several backends has a service of its own.

## Without control plane

Gateways can also run alone, without database, on a configuration written in the values: see [`examples/standalone.yaml`](https://github.com/soaig-org/soaig-charts/blob/main/examples/standalone.yaml).

## Sign in with the provider of the company

People can sign in to the portal with an OpenID Connect provider. Declare `<SOAIG_PUBLIC_URL>/v1/session/oidc/callback` there, and put what it gives in a secret:

```bash
kubectl --namespace soaig create secret generic soaig-oidc \
  --from-literal=client-id=soaig --from-file=client-secret=client-secret.txt
```

```yaml
controlPlane:
  oidc:
    existingSecret: soaig-oidc
  settings:
    SOAIG_OIDC_ISSUER: https://login.example.com
    SOAIG_PUBLIC_URL: https://soaig.example.com
```

Then give rights to the groups of the provider, as the [README of soaig-core](https://github.com/soaig-org/soaig-core#change-the-configuration) explains.

## Install plugins

An administrator installs the plugins of the [marketplace](https://soaig.org/marketplace/#install-the-plugins-that-an-update-takes-away) from the portal, for all the gateways at once. The pods do not change: the new ones get the plugins with their configuration.

Only the control plane needs the Internet, to reach `raw.githubusercontent.com`, `github.com` and `release-assets.githubusercontent.com`. If it has no access, give it a volume with the catalog and its packages:

```yaml
controlPlane:
  settings:
    SOAIG_MARKETPLACE: /marketplace
  extraVolumes:
    - name: marketplace
      persistentVolumeClaim: {claimName: soaig-marketplace}
  extraVolumeMounts:
    - {name: marketplace, mountPath: /marketplace, readOnly: true}
```

Gateways [without control plane](#without-control-plane) need an image of your own, made from the one of the gateway, with `soaigctl plugin install`. Name the plugins in the setting `SOAIG_PLUGINS`, such as `bundled,waf`.

## Call LLM providers

The plugin `llm-proxy` reads the key of a provider in a secret of its workspace, never in the configuration. A secret `llm-keys` with the key `openai` gives `secret: openai` to the plugins of the workspace `default`:

```yaml
gateway:
  secrets:
    default: llm-keys
```

A new value is used without restart, once Kubernetes has updated the file in the pods.

## Update

Save the database first: going back to an older version, with `helm rollback` too, is not supported once its schema has changed.

`helm upgrade` replaces the control plane and its gateways together, without cutting the traffic. When projects install their own gateways, update the control plane first. Use what a version adds, such as a new plugin, once every gateway runs it: an older one keeps its previous configuration. The [notes of soaig-core](https://github.com/soaig-org/soaig-core/releases) say what else changes.

### From a chart older than 0.10.0

Soaig 0.12.0 moves 23 plugins, such as `waf` and `oidc`, from the image of the gateway to the marketplace. Install those that you use **before** `helm upgrade`. This command finds them, and needs a control plane in 0.11.0:

```bash
kubectl --namespace soaig run soaig-plugins --rm --attach --restart Never \
  --image ghcr.io/soaig-org/soaig-gateway:0.12.0 --overrides '{"spec": {"containers": [{
    "name": "soaig-plugins", "image": "ghcr.io/soaig-org/soaig-gateway:0.12.0",
    "command": ["soaigctl", "plugin", "missing", "--install"],
    "env": [{"name": "SOAIG_ADMIN_URL", "value": "http://soaig-admin:8001"},
      {"name": "SOAIG_ADMIN_TOKEN", "valueFrom": {"secretKeyRef": {"name": "soaig-admin", "key": "token"}}}]}]}}'
```

If you forgot it, the new gateways are not ready, and the former ones keep serving: do not delete them. Run the command then, and the update ends on its own.

The chart and the images are now on the registry of GitHub. Take the chart from `oci://ghcr.io/soaig-org/charts/soaig`: Docker Hub gets no new version. If your values name an image, change its name too.

### Follow the versions

Since Soaig 0.12.0, most plugins come from the [marketplace](https://soaig.org/marketplace/#install-the-plugins-that-an-update-takes-away) and not from the image. Before the update from an older version, install the ones that your configuration uses, with the `soaigctl` of the new version and the token of an administrator. Otherwise, the new gateways have no configuration to serve until you do:

```sh
export SOAIG_ADMIN_URL=http://localhost:8001 SOAIG_ADMIN_TOKEN=...
soaigctl plugin missing --install
```

The portal shows the gateways that are late. For an alert, let Prometheus read the metric `soaig_gateways_to_upgrade`, with the token of a user:

```yaml
controlPlane:
  podMonitor:
    enabled: true
    existingSecret: soaig-prometheus # with the key token
  networkPolicy:
    adminFrom:
      - namespaceSelector:
          matchLabels: {kubernetes.io/metadata.name: monitoring}
```

This user needs the role `viewer` in one workspace of each cluster. The token lasts a year at most: replace it before.

## How it works

- **Discovery**: gateways find the control plane by the DNS of the cluster. Each one chooses an instance, and another if it disappears.
- **Identity**: in the cluster of the control plane, a gateway presents the token that Kubernetes gives to its pod. The control plane has it checked by Kubernetes, and only accepts the service account of this installation, or those of the clusters. There is nothing to register, even when the autoscaler adds pods.
- **Readiness**: a pod receives traffic once it has applied its configuration.
- **Certificates**: a job creates the authority at installation, and a scheduled one renews the certificate of the control plane every month.
- **Failure**: when the control plane or the database is down, gateways keep serving, and their containers can restart. A new pod waits for the control plane.

## Know before you use it

- `helm uninstall` leaves the secrets `<release>-authority` and `<release>-control-plane-tls`, and the ConfigMap `<release>-gateway-trust`. A later installation on the same database needs the authority: it signs the configuration. Back it up with the database, and delete it only with it. After the update to the chart 0.6.0, back it up again: it gains `encryption.key`, which protects the private keys that the workspaces keep in the database.
- With Argo CD, or any tool that uses `helm template`, set `controlPlane.adminToken.existingSecret` and `controlPlane.database.existingSecret`. The generated token and the password of the trial database would change each time.
- The trial database keeps its secret and its disk after `helm uninstall`: a later installation finds them again.
- The Admin API and the portal speak plain HTTP and the service is only for the cluster. Put a proxy with TLS in front to open it.
- The status port of the gateways, 8100, is not in the service. It has no password: in a new installation, only the pods of the namespace reach it, and those of `gateway.networkPolicy.statusFrom`, such as Prometheus. An older one that is updated stays as it is: set `gateway.networkPolicy.enabled` to `true` once your Prometheus is in the list. With Argo CD, or any tool that uses `helm template`, every installation counts as a new one. The network of the cluster must apply the policies.

## Requirements

Kubernetes: `>=1.30.0-0`

Kubernetes >=1.30.0-0. The tests run on 1.37.

## Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| certificates.renewalSchedule | string | `"17 3 1 * *"` | When the certificate of the control plane, valid for a year, is renewed |
| clusterDomain | string | `"cluster.local"` | DNS domain of the cluster |
| controlPlane.adminToken.existingSecret | string | `""` | Secret that holds the administrator token, 32 characters or more. Generated by default. Set it with Argo CD, which would generate a new one each time |
| controlPlane.adminToken.key | string | `"token"` |  |
| controlPlane.affinity | object | `{}` |  |
| controlPlane.database.existingSecret | string | `""` | Secret that holds the address of PostgreSQL, such as `postgres://user:password@host:5432/soaig`. Required without `trial` |
| controlPlane.database.key | string | `"uri"` | Key of the address in the secret. `uri` is the one of CloudNativePG |
| controlPlane.database.trial | bool | `false` | Installs a PostgreSQL to try Soaig, with a disk of 1 GiB, but without backup nor replica. Not with Argo CD, which would generate a new password each time |
| controlPlane.enabled | bool | `true` | Without it, gateways join another one (`gateway.remoteControlPlane`), or run alone on a file (`gateway.config`) |
| controlPlane.external.annotations | object | `{}` |  |
| controlPlane.external.enabled | bool | `false` | Opens the synchronization port to gateways outside the cluster. They need a join token or a certificate |
| controlPlane.external.from | list | `[]` | Who can reach the port, as the `from` of a NetworkPolicy. Everyone by default: the token or the certificate is always checked |
| controlPlane.external.hosts | list | `[]` | Names that these gateways use to reach the control plane, such as `soaig.example.com` |
| controlPlane.external.type | string | `"LoadBalancer"` |  |
| controlPlane.extraVolumeMounts | list | `[]` |  |
| controlPlane.extraVolumes | list | `[]` | More volumes, for the schemas of your plugins for example |
| controlPlane.image.pullPolicy | string | `"IfNotPresent"` |  |
| controlPlane.image.repository | string | `"ghcr.io/soaig-org/soaig-control-plane"` |  |
| controlPlane.image.tag | string | `""` | The version of the chart by default (`appVersion`) |
| controlPlane.networkPolicy.adminFrom | list | `[]` | Who else can reach the Admin API, as the `from` of a [NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/) |
| controlPlane.networkPolicy.enabled | bool | `true` | Only gateways reach the synchronization port, and only the pods of the namespace the Admin API |
| controlPlane.networkPolicy.gatewaysFrom | list | `[]` | Gateways of other namespaces that can reach the synchronization port, as the `from` of a NetworkPolicy |
| controlPlane.nodeSelector | object | `{}` |  |
| controlPlane.oidc.existingSecret | string | `""` | Secret with the `client-id` and the `client-secret` that your OpenID Connect provider gave for Soaig. Needs `SOAIG_OIDC_ISSUER` and `SOAIG_PUBLIC_URL` in `settings` |
| controlPlane.podAnnotations | object | `{}` |  |
| controlPlane.podMonitor.enabled | bool | `false` | Tells Prometheus which gateways are older than the control plane. Needs the Prometheus operator |
| controlPlane.podMonitor.existingSecret | string | `""` | Secret with the `token` of a user, `viewer` in one workspace of each cluster |
| controlPlane.podMonitor.interval | string | `"30s"` |  |
| controlPlane.podMonitor.labels | object | `{}` |  |
| controlPlane.priorityClassName | string | `""` |  |
| controlPlane.replicas | int | `2` |  |
| controlPlane.resources.limits.memory | string | `"256Mi"` |  |
| controlPlane.resources.requests.cpu | string | `"50m"` |  |
| controlPlane.resources.requests.memory | string | `"64Mi"` |  |
| controlPlane.settings | object | `{}` | Other [settings](https://github.com/soaig-org/soaig-core#settings), by name |
| controlPlane.tolerations | list | `[]` |  |
| fullnameOverride | string | `""` | Replaces the whole prefix of the name of the objects |
| gateway.affinity | object | `{}` |  |
| gateway.autoscaling.enabled | bool | `false` |  |
| gateway.autoscaling.maxReplicas | int | `10` |  |
| gateway.autoscaling.minReplicas | int | `2` |  |
| gateway.autoscaling.targetCPUUtilization | int | `70` | Percentage of the CPU request |
| gateway.cluster | string | `""` | Cluster of these gateways, which then only receive its workspaces. Their certificate, or the `service_accounts` of the cluster, must prove it. Not needed with a join token, which gives it |
| gateway.config | object | `{}` | Declarative configuration, only without control plane |
| gateway.enabled | bool | `true` | Without it, the chart only installs a control plane for the gateways of other clusters |
| gateway.extraVolumeMounts | list | `[]` |  |
| gateway.extraVolumes | list | `[]` | More volumes, for the code of your plugins for example |
| gateway.image.pullPolicy | string | `"IfNotPresent"` |  |
| gateway.image.repository | string | `"ghcr.io/soaig-org/soaig-gateway"` |  |
| gateway.image.tag | string | `""` | The version of the chart by default (`appVersion`) |
| gateway.ingress.className | string | `"soaig"` | `ingressClassName` of these objects. The chart creates this class |
| gateway.ingress.enabled | bool | `false` | Serves the Ingress objects of the whole cluster that have this class, with their certificates |
| gateway.ingress.gatewayClassName | string | `""` | Name of a `GatewayClass` that the chart creates, to serve the Gateway API too. The cluster must have its definitions |
| gateway.ingress.resources.limits.memory | string | `"256Mi"` |  |
| gateway.ingress.resources.requests.cpu | string | `"10m"` |  |
| gateway.ingress.resources.requests.memory | string | `"32Mi"` |  |
| gateway.ingress.workspace | string | `"kubernetes"` | Workspace that receives them, made for that: its services and its routes come from Kubernetes only |
| gateway.networkPolicy.enabled | string | `nil` | Only the pods of the namespace reach the status port, which has the metrics and no password. Everyone reaches HTTP and HTTPS. By default, a new installation has it, and an older one that is updated does not |
| gateway.networkPolicy.statusFrom | list | `[]` | Who else can reach the status port, such as Prometheus in another namespace, as the `from` of a NetworkPolicy |
| gateway.nodeSelector | object | `{}` |  |
| gateway.podAnnotations | object | `{}` |  |
| gateway.podMonitor.enabled | bool | `false` | Needs the Prometheus operator, and its Prometheus in `networkPolicy.statusFrom` |
| gateway.podMonitor.interval | string | `"30s"` |  |
| gateway.podMonitor.labels | object | `{}` |  |
| gateway.priorityClassName | string | `""` |  |
| gateway.redis.existingSecret | string | `""` | Secret that holds the address of Redis or Valkey, for quotas shared by all gateways |
| gateway.redis.key | string | `"url"` |  |
| gateway.remoteControlPlane.address | string | `""` | Address of a control plane outside this installation, such as `soaig.example.com:8005` |
| gateway.remoteControlPlane.existingConfigMap | string | `""` | In the same Kubernetes as the control plane, instead of a token: a copy of its ConfigMap `<release>-gateway-trust` |
| gateway.remoteControlPlane.existingSecret | string | `""` | Instead of a token, secret with the files that `soaigctl certs --cluster` writes: `ca.crt`, `tls.crt`, `tls.key` and `signing.pub` |
| gateway.remoteControlPlane.joinToken.existingSecret | string | `""` | Secret with the token of a cluster, that `soaigctl join-token --cluster` gives. Each pod obtains its own certificate with it, new ones too: replace the token before its end |
| gateway.remoteControlPlane.joinToken.key | string | `"token"` |  |
| gateway.replicas | int | `2` | Ignored when `autoscaling` is enabled |
| gateway.resources | object | `{"limits":{"memory":"1Gi"},"requests":{"cpu":"250m","memory":"256Mi"}}` | A CPU limit also sets the number of nginx workers |
| gateway.secrets | object | `{}` | Secrets with the keys that plugins such as `llm-proxy` present to other services, by workspace: `{default: llm-keys}` |
| gateway.service.annotations | object | `{}` |  |
| gateway.service.externalTrafficPolicy | string | `""` | `Local` keeps the address of clients, with `LoadBalancer` or `NodePort` |
| gateway.service.httpPort | int | `80` |  |
| gateway.service.httpsPort | int | `443` | Open when `tls.existingSecret` is set, or with `ingress` |
| gateway.service.type | string | `"ClusterIP"` | `LoadBalancer` opens the gateway to the outside of the cluster |
| gateway.settings | object | `{}` | Other [settings](https://github.com/soaig-org/soaig-core#settings), by name, such as `SOAIG_ACCESS_LOG: "off"` |
| gateway.temporaryStorage | string | `"2Gi"` | Disk of each pod for the large bodies of requests in progress. Kubernetes replaces a pod that uses more: allow several times `SOAIG_BODY_SIZE_CEILING` |
| gateway.terminationGracePeriodSeconds | int | `60` | Time given to open requests when a pod stops, in seconds |
| gateway.tls.additionalSecrets | list | `[]` | TLS secrets of other certificates. The gateway chooses by host name |
| gateway.tls.existingSecret | string | `""` | TLS secret of the default public certificate |
| gateway.tolerations | list | `[]` |  |
| imagePullSecrets | list | `[]` | Secrets to pull the images from a private registry |
| nameOverride | string | `""` | Replaces the name of the chart in the name of the objects |
