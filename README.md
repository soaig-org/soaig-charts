<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/soaig-org/.github/main/assets/soaig-logo-dark.svg">
    <img src="https://raw.githubusercontent.com/soaig-org/.github/main/assets/soaig-logo.svg" width="120" alt="Soaig">
  </picture>
</p>

<h1 align="center">soaig-charts</h1>

<p align="center">The Helm chart that installs <a href="https://soaig.org">Soaig</a>, the minimalist API Gateway + APP Gateway + AI Gateway + WAF, on Kubernetes.<br>Questions and ideas are welcome on <a href="https://discord.gg/WNWESv4jex">Discord</a>.</p>

> [!WARNING]
> Soaig is not ready for production before version 1.0. The chart needs soaig-core 0.8.0 or later.

How to install it, and every value: [`charts/soaig`](charts/soaig/README.md).

## Try it from the sources

With a cluster, `kubectl` and Helm:

```bash
password=$(openssl rand -hex 16)
kubectl create namespace soaig
kubectl --namespace soaig create secret generic soaig-database \
  --from-literal=password="$password" \
  --from-literal=uri="postgres://soaig:$password@soaig-postgresql:5432/soaig"
kubectl --namespace soaig apply --filename examples/postgresql.yaml
helm install soaig charts/soaig --namespace soaig --wait \
  --set controlPlane.database.existingSecret=soaig-database
```

## Work on the chart

Go is needed to build the tools, at the versions that CI uses:

```bash
tools/install.sh
bin/lefthook install
```

| Command | What it checks |
| --- | --- |
| `tools/check.sh` | Values, templates, unit tests and generated files, in a few seconds |
| `tests/cluster.sh` | The chart in the current cluster: installation, scaling, renewal, failures, upgrade, gateways of another project |

| Folder | Content |
| --- | --- |
| `charts/soaig/` | Chart, and its unit tests in `tests/` |
| `examples/` | Values for a gateway open to the Internet, for the control plane of a company and its projects, and for gateways alone; database for a trial |
| `tests/` | Tests on a real cluster |
| `tools/` | Checks run by the Git hooks and by CI |

After a change to `values.yaml` or `README.md.gotmpl`, run `tools/generate.sh`: it writes the schema of the values and the README of the chart.

To contribute, read the [guide](https://github.com/soaig-org/.github/blob/main/CONTRIBUTING.md) shared by every repository of Soaig.

## Publish

Set `version` in `Chart.yaml`, and `appVersion` to a published version of soaig-core. Then a tag such as `v0.1.0` publishes the chart on Docker Hub, signed.

## License

[Apache 2.0](LICENSE)
