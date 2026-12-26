# Soaig charts, instructions for coding agents

Soaig is the minimalist, open source API Gateway + APP Gateway + AI Gateway + WAF. This repository holds the Helm chart that installs it on Kubernetes. The gateway and the control plane are in [soaig-core](https://github.com/soaig-org/soaig-core).

## Structure

| Path | Content |
| --- | --- |
| `charts/soaig/values.yaml` | Values, with their documentation (`# --`) and their schema (`# @schema`) |
| `charts/soaig/templates/gateway/` | Gateways: deployment, service, autoscaler, monitor |
| `charts/soaig/templates/control-plane/` | Control plane: deployment, services, rights, network policy, administrator token |
| `charts/soaig/templates/certificates/` | Jobs that create the authority and renew the certificate |
| `charts/soaig/templates/ingress/` | Controller of the Ingress objects: deployment, class, rights |
| `charts/soaig/tests/` | Unit tests of the templates |
| `examples/` | Values and manifests checked by `tools/check.sh` |
| `tests/cluster.sh` | Tests on a real cluster |

## Commands

```bash
tools/install.sh     # build the tools in bin/
tools/generate.sh    # after a change to values.yaml or README.md.gotmpl
tools/check.sh       # every check that needs no cluster
tests/cluster.sh     # in the current cluster, made for tests
```

## Rules of this repository

- `values.schema.json` and `charts/soaig/README.md` are generated. Do not edit them.
- A value exists when someone needs it. Settings of Soaig go through `settings`, not through a value each.
- A combination of values that cannot work fails at installation, with a message that says what to do.
- Pods run as a normal user, on a read-only file system, without any capability. The rights of each service account are the smallest ones.
- No secret in the values: they name an existing secret.
- The database of the chart is only for a trial, and off by default. It stays simple: no backup, no replica, no value of its own.
- Nothing may change the authority of an installation: gateways would refuse their configuration.
- `appVersion` is a version of soaig-core, and `version` changes with each publication.

## Rules of every Soaig repository

- **Commits** follow [Conventional Commits](https://www.conventionalcommits.org/): `type: subject` or `type(scope): subject`, 72 characters at most. Types: feat, fix, docs, test, refactor, perf, build, ci, chore. One subject for each commit.
- **Branches**: `main` only changes through a pull request whose checks pass. Never force push to it.
- **One issue for each branch**: open an issue in the repository first, or take an open one, then name the branch `type/issue-description`, with the types of the commits, in lowercase: `feat/123-short-description`. A name given by a tool, such as `claude/…`, is not one: create the right branch before the first push. The pull request says `Closes #123`. A change in several repositories has an issue and a branch in each.
- **Hooks**: run `lefthook install` once. Do not bypass them with `--no-verify`.
- **Clean code**: small functions with one purpose, names that explain, no dead code. A comment says why, not what.
- **Tests** come with the code, and a bug fix comes with a test that fails without it.
- **Minimalism**: prefer less code, and add a dependency only when there is no reasonable way without it.
- **Security**: never commit a secret, not even for tests. Certificates and development tokens are generated on the machine, and [gitleaks](https://github.com/gitleaks/gitleaks) checks every commit. GitHub Actions are pinned by commit SHA, with the smallest permissions.
- **Documentation** is in simple English, changes with the code, and never announces what does not exist or a number that was not measured.
- **License**: Apache 2.0. Do not add code under an incompatible one.
