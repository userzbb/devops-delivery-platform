# 架构与状态归属

## 拓扑（真实 homelab）

```
192.168.159.0/24, gateway .2

.130 ops-01        控制节点：Ansible、镜像构建、GitHub 推送、kubectl
.131 k3s-master    K3s server、Argo CD、Flux、监控栈
.132 k3s-worker    业务 Pod
```

- 控制节点用 `ansible_connection=local` 管理自己；`.131/.132` 只保存控制节点公钥。
- 三台都是单网卡 `ens33` 静态 IP；K3s 的 `--node-ip` 与 inventory 的 `node_ip` 必须一致。
- 单 master 没有 HA：master 挂掉时 API 不可用，业务 Pod 仍可短期运行，但不具备生产 SLA。

## 交付链路

```mermaid
flowchart LR
  dev[git push] --> ci[GitHub Actions<br/>helm lint / trivy]
  ci -->|回写 imageTag| repo[Git 清单]
  repo --> argo[Argo CD<br/>selfHeal + prune]
  argo --> app[voting: vote / result / worker / redis / pg]
  ans[Ansible<br/>bootstrap + init-cluster] --> k3s[K3s]
  flux[Flux<br/>HelmRelease] --> mon[监控栈]
```

## 状态归属

| 状态 | 谁负责 | 说明 |
| --- | --- | --- |
| 主机名、swap、sysctl、Docker、K3s 安装 | Ansible `init-cluster.yml` | 幂等；重复执行 `changed=0` |
| SSH 用户与公钥 | Ansible `bootstrap.yml` | 唯一一次密码；之后仅公钥 |
| 业务应用 | Argo CD | 集群状态收敛到 Git；手工 `kubectl scale` 会被拉回 |
| 监控栈 | Flux `HelmRelease` | 与 Argo 分工，避免同时管理同一批资源 |
| Kubeconfig | 控制节点 `./kubeconfig` | `.gitignore` 忽略，不进仓库 |

## 关键取舍

- **不重写业务代码**：直接用上游镜像，代价是探针只能 `tcpSocket`，且没有 `/metrics`。
- **服务名是契约**：worker 的连接串写死 `db` 和 `redis`，K8s Service 不能改名。
- **CI 不构建镜像**：流水线只做 lint、Trivy、固定 `imageTag`，把发布权留给 Argo CD。
- **发布用不可变 tag**：生产禁止 `latest`；lab 为了演示先用 `latest`，CI 在打 tag 时把 `imageTag` 固定。

## 失败模式

| 现象 | 先看什么 | 处理 |
| --- | --- | --- |
| `ansible all -m ping` 失败 | `ssh -v`、`sshd -T`、`sshd_config.d/10-ansible-hardening.conf` | 控制节点密钥、`AuthenticationMethods` |
| K3s agent 加不进去 | master 的 `node-token`、`timedatectl` | 清理 `/var/lib/rancher/k3s` 重装 |
| Argo CD 一直 OutOfSync | `argocd app diff`、controller 日志 | 检查 `imageTag`、不可变字段 |
| 80/443 被占用 | `ss -lntp` | 停掉 nginx 或禁用 Traefik |
| 节点 NotReady | `kubectl describe node`、磁盘/内存 | 清理镜像、扩容或减少工作负载 |
| db Running 但永不 Ready | `kubectl logs db-0`、`ps` | 本 lab 的 gosu 卡住；改为 uid 70 + `initdb` + `exec postgres` |
| worker 报 `no pg_hba.conf entry` | db 日志 | initdb 只写 loopback；追加 Pod 网段 trust（仅 lab） |
| `ImagePullBackOff` 且 DNS 失败 | 节点 `getent hosts registry-1.docker.io` | 控制节点拉取后 `k3s ctr images import` |
| `/results` 404 | `curl -H Host` 到 result | result 镜像只处理 `/`；拆成 `result.local` |

## 扩展到 100 台

- inventory 交给 CMDB/动态源，不手写 100 行；
- Ansible `forks` 20–50，变更用 `serial: 20%` 滚动；
- SSH 从公钥切到 CA（`ansible/ssh-ca.yml`），人员流动靠短期证书与 KRL；
- 监控侧用 Prometheus 联邦/远端存储，单 Prometheus 不跨 100 台持久化。
