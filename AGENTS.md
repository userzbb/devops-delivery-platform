# Repository Guidelines

## Project Overview

This repo is **delivery glue, not application code**. It takes the upstream three-tier voting app (`vote` Flask, `result` Node, `worker` .NET, Redis, PostgreSQL) and ships it to a local K3s cluster:

- **Ansible** bootstraps Ubuntu hosts, hardens SSH, installs K3s.
- **Helm** parameterizes the five components.
- **GitHub Actions** runs `helm lint`, Trivy scans, and pins `imageTag` on tags.
- **Argo CD** is the only path that mutates the cluster (GitOps, prune + selfHeal).

Business images are pulled from Docker Hub; nothing is built here.

## Architecture & Data Flow

```
git push main
   └─ GitHub Actions: lint → trivy (gate) → pin-tag (only v* tags)
        └─ Git manifest (helm/voting-app/values.yaml imageTag)
             └─ Argo CD root (app-of-apps) → voting-app → K3s namespace voting

Ansible (out-of-band): bootstrap.yml → init-cluster.yml → K3s (2 nodes)
```

App traffic:

```
browser → Traefik → vote.local  → vote Service  → Redis (LPUSH)
                  → result.local → result Service → PostgreSQL (read)
worker (no port) → BLPOP Redis → INSERT PostgreSQL
```

Critical contracts (do not rename without changing upstream images):

- Services **must** be named `db` and `redis`.
- PostgreSQL credentials **must** stay `postgres/postgres` (worker hardcodes them).
- `vote` and `result` images have no `/healthz`; probes are TCP.
- `worker` has no port, probe, or liveness signal.

## Key Directories

| Path | Purpose |
| --- | --- |
| `ansible/` | `bootstrap.yml` (SSH break-in), `init-cluster.yml` (K3s), `ssh-ca.yml` (optional CA) |
| `ansible/inventory/` | `homelab.ini` (active), `prod.example.ini` (template), `group_vars/all.yml` |
| `helm/voting-app/` | Chart: `values.yaml` + `templates/{vote,result,worker,redis,db,ingress}.yaml` |
| `argocd/` | `app-of-apps.yaml` (root) and `voting-app.yaml` (child) |
| `.github/workflows/ci.yml` | Active CI |
| `.gitlab-ci.yml` | Dormant equivalent; no GitLab instance |
| `docs/` | Project docs (`architecture`, `setup-guide`, `production-ssh`) |
| `docker-compose.yml` | Local-only app stack for quick checks |

`ansible/inventory.ini` is **legacy/stale** (192.168.56.x, K3s 1.30); do not use or extend it.

## Development Commands

| Command | Use | Mutates |
| --- | --- | --- |
| `make ssh-key` | Generate `~/.ssh/devops_lab` if absent | local key |
| `make bootstrap` | First run only; creates `ubuntu`, installs keys, disables password SSH | **hosts, irreversible without console** |
| `make ping` | Ansible reachability | no |
| `make deploy` | `bootstrap` prerequisites assumed; installs K3s and writes `./kubeconfig` | hosts + cluster |
| `make argocd-install` | Install Argo CD with server-side apply | cluster |
| `make argocd` | Apply `argocd/app-of-apps.yaml` | cluster |
| `make status` | `kubectl -n voting get deploy,po,svc,ingress` | no |
| `make lint` | `helm lint` + render | no |
| `make scan` | Trivy scan locally (no exit-code) | pulls images |
| `make up` / `down` / `clean` | Local compose; `clean` deletes PG volume | local data |

Core direct commands:

```bash
helm lint helm/voting-app
helm template voting helm/voting-app --set imageTag=test >/dev/null
ansible-playbook -i ansible/inventory/homelab.ini ansible/init-cluster.yml --syntax-check
KUBECONFIG=$PWD/kubeconfig kubectl get nodes
KUBECONFIG=$PWD/kubeconfig kubectl -n argocd get applications
```

`ENV=prod` selects `ansible/inventory/prod.ini` via `INV`. Do **not** run `make bootstrap` against production; the prod template expects `svc-ansible` + CA certs.

## Code Conventions & Common Patterns

**General**

- YAML/INI, 2-space indent, Chinese comments/prose, English identifiers.
- No plaintext secrets. `kubeconfig`, `.env*`, retry files are gitignored.
- Commit style: `feat:`, `fix:`, `ci:`, `docs:`; one logical change per commit.

**Ansible**

- Fully-qualified modules (`ansible.builtin.*`, `ansible.posix.authorized_key`).
- Idempotency is mandatory: `creates:`, `stat`, `when`, `changed_when: false` for read-only checks.
- Task names start with a capital letter (ansible-lint `name[casing]`).
- Use `become: true`; handlers for `sysctl`/`ssh` restarts.
- `bootstrap.yml` uses `exclusive: true` on `authorized_keys` — never run it on shared hosts.
- `ops-01` uses `ansible_connection=local`; the other two nodes are reached over SSH.
- `k3s_token` crosses plays via `hostvars`; running the worker play alone fails.

**Helm**

- One release knob: `imageTag`; templates use `include "voting.image"`.
- Static resource names, no `fullname` prefixing; selectors use `app.kubernetes.io/name`.
- DB/Redis resources and replicas are hardcoded in templates; only storage/image are values.
- Ingress is split by host (`vote.local`, `result.local`) because `result` only serves `/`.
- `db.yaml` intentionally bypasses the upstream entrypoint (uid 70, `initdb`, `pg_hba` trust). **Do not “simplify” it back**; `gosu` hangs on Ubuntu 26.04.

**GitOps**

- `argocd/app-of-apps.yaml` syncs the `argocd/` directory, excluding itself (`recurse: false`).
- Add a new app by dropping one `Application` file in `argocd/`.
- `syncPolicy.automated` uses `prune: true` + `selfHeal: true`; manual `kubectl scale` is reverted in ~10s.
- Argo `repoURL` is the public GitHub HTTPS repo. `make argocd-repo` is a stale SSH/bare-repo helper; do not rely on it unless you also change `repoURL`.

**CI**

- Never grant CI a kubeconfig; CI only validates and writes `values.yaml` on tags.
- Trivy keeps `exit-code: 1` with a checked-in `.trivyignore` baseline. Current upstream CVEs are listed; **new CVE IDs still fail**. Regenerate with the manual `trivy-baseline` workflow, review monthly.

## Important Files

| File | Why it matters |
| --- | --- |
| `Makefile` | All operator entry points; `ENV`/`INV` select environment |
| `ansible.cfg` | Defaults: `inventory=ansible/inventory/homelab.ini`, `forks=25`, pipelining |
| `ansible/inventory/group_vars/all.yml` | Single source for `k3s_version`, SSH user/key |
| `ansible/bootstrap.yml` | Creates `ubuntu`, exclusive keys, sshd hardening drop-in |
| `ansible/init-cluster.yml` | Host prep + K3s server/agent + kubeconfig fetch |
| `helm/voting-app/values.yaml` | All app configuration; `imageTag` is the release version |
| `helm/voting-app/templates/db.yaml` | Lab-specific Postgres workaround; service name `db` |
| `helm/voting-app/templates/ingress.yaml` | Two-host routing (Traefik) |
| `argocd/app-of-apps.yaml` | Root Application; controls prune/selfHeal |
| `.github/workflows/ci.yml` | lint/scan/pin-tag; scan consumes `.trivyignore` |
| `.trivyignore` | Baseline of known upstream CRITICAL CVEs; review monthly |
| `.github/workflows/trivy-baseline.yml` | Manual generator for `.trivyignore` |
| `docker-compose.yml` | Same service names as K8s; useful for local chain checks |

Generated but ignored: `./kubeconfig`, `ansible/*.retry`, `.env*`.

## Runtime/Tooling Preferences

- **OS**: Ubuntu 26.04 LTS, K3s **v1.37.3+k3s1** (pinned in `group_vars/all.yml`).
- **Ansible**: ansible-core 2.22 on control node; Python interpreter `/usr/bin/python3`; requires `ansible.posix` (not declared in a requirements file).
- **Helm**: CI pins `v3.16.2`; local may be newer (4.x). Prefer 3.16-compatible syntax.
- **kubectl**: v1.37.x; set `KUBECONFIG=$PWD/kubeconfig`.
- **Docker**: used only for local compose / image pull; nodes use K3s containerd.
- **Package manager**: `apt` on Ubuntu; no Node/Bun/Go toolchain required in this repo.
- **Registry**: lab has no private registry; images are pulled from Docker Hub (or imported with `k3s ctr images import` when DNS flakes).
- **Single master**: no HA; do not assume etcd/multi-master operations.

## Testing & QA

There are **no unit tests or test framework** in this repo. Automated checks:

| Check | Command | Expected |
| --- | --- | --- |
| Chart lint | `helm lint helm/voting-app` | pass |
| Render | `helm template voting helm/voting-app --set imageTag=test` | 12 objects with ingress enabled |
| Playbook syntax | `ansible-playbook ... --syntax-check` | pass |
| CI lint job | GitHub Actions | pass |
| CI scan job | Trivy on `dockersamples/*:latest` | pass against `.trivyignore`; new CVEs fail |
| Tag pin | push `v*` tag after green scan | updates `imageTag`, commits `[skip ci]` |

Manual acceptance for behavior changes:

```bash
make ping                                   # all 3 hosts pong
make deploy                                 # repeat should be changed=0
KUBECONFIG=$PWD/kubeconfig kubectl get nodes
KUBECONFIG=$PWD/kubeconfig kubectl -n voting get pods     # 7 Running
KUBECONFIG=$PWD/kubeconfig kubectl -n argocd get applications  # Synced/Healthy
curl -H 'Host: vote.local'   http://192.168.159.131/       # 200
curl -H 'Host: result.local' http://192.168.159.131/       # 200
```

Drift/self-heal: `kubectl -n voting scale deploy vote --replicas=0` should return to `2/2` within ~10–60s.

When changing a template or playbook, run the narrowest check above plus the manual acceptance for the affected component. Do not weaken the Trivy gate or bypass Argo to “make it work”.
