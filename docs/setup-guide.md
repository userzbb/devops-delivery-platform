# 8 天落地手册（40G 宿主机 / 3 台 Ubuntu Server）

目标：第 8 天结束时，`git push` 能触发 GitLab CI 构建镜像，Argo CD 自动把新版本同步到 K3s，Prometheus 能看到指标，删掉 Pod 能自愈，告警能推到群里。

---

## 1. 资源分配（宿主机 40G 内存）

| 节点 | 内存 | vCPU | 磁盘 | 角色 | 常驻占用（实测口径） |
| --- | --- | --- | --- | --- | --- |
| VM1 `ops-01` | 11G | 8 | 58G | Ansible、GitHub 推送、kubectl、镜像构建 | 未装 GitLab |
| VM2 `k3s-master` | 7G | 4 | 28G | K3s server、Argo CD、Flux、监控栈 | K3s + 监控约 2G |
| VM3 `k3s-worker` | 7G | 4 | 28G | 业务 Pod | 约 1.3G |
| 合计 | 25G | 16 | 114G | 实测值，非最初规划 | — |

规则：
- **不要给 VM 开 2G 以上 swap**：K3s 要求节点 swap 关闭，宿主机 swap 留着即可。
- GitLab 装在 VM1 而不是 K8s 里：GitLab 的 Redis/PG/Gitaly 在 8G 节点上会和监控抢内存。
- 监控栈放 VM3，避免 Prometheus 抓取抖动拖慢 API Server；单 master 下 K3s 的 SQLite 写放大很敏感。
- 如果内存只有 32G：VM1 降到 10G，监控栈改用 `kube-prometheus-stack` 的 minimal values（关掉 kube-proxy/etcd 指标）。

---

## 2. 网络：单网卡 NAT + 静态 IP（本次真实环境）

网段 `192.168.159.0/24`，网关 `.2`。三台都是单网卡 `ens33`，已改为静态 IP：

| 主机 | 地址 |
| --- | --- |
| `ops-01`（控制节点） | 192.168.159.130 |
| `k3s-master` | 192.168.159.131 |
| `k3s-worker` | 192.168.159.132 |

Netplan（以 .130 为例，.131/.132 只改地址）：

```yaml
network:
  version: 2
  ethernets:
    ens33:
      dhcp4: false
      dhcp6: false
      addresses: [192.168.159.130/24]
      routes:
        - to: default
          via: 192.168.159.2
      nameservers:
        addresses: [192.168.159.2, 223.5.5.5]
```

```bash
sudo chmod 600 /etc/netplan/*.yaml
sudo netplan generate
sudo netplan try       # 超时自动回滚
sudo netplan apply
ip -br a
ping -c1 192.168.159.2
```

> 克隆机注意：原配置里的 `match.macaddress` / `set-name` 在 MAC 变化后会失配，删掉，按接口名 `ens33` 配置。
> 双网卡（NAT + 仅主机）只在宿主机需要直连内网时才有必要；本环境单网卡足够。

---

## 3. SSH 免密与 Ansible 控制端

用**方案 C**：控制节点生成专属密钥，Ansible 用一次 root 密码破冰，之后只走公钥；被管理节点不保留任何人的个人公钥。

在控制节点（.130）执行：

```bash
cd devops-delivery-platform
make ssh-key      # ~/.ssh/devops_lab，已存在则跳过
make bootstrap    # 提示输入 root 密码
make ping         # 期望三台都是 pong
```

`ansible/bootstrap.yml` 三段，全部幂等：

1. 三台建 `ubuntu` 用户，`NOPASSWD:ALL`；
2. .131/.132 的 root 与 ubuntu 的 `authorized_keys` **只保留控制节点公钥**（`exclusive: true`）；
3. 强制用公钥重连成功后才写 `sshd_config.d/10-ansible-hardening.conf` 并重启 sshd：`PasswordAuthentication no`、`PermitRootLogin prohibit-password`、`AuthenticationMethods publickey`。

> `.130` 用 `ansible_connection=local`，不 SSH 自己。
> 密码认证关闭后，带外入口只有 VMware 控制台；root 仍可用控制节点密钥登录。
> 非交互：`ansible-playbook -i ansible/inventory/homelab.ini ansible/bootstrap.yml -e ansible_password='<root 密码>'`。

生产环境不跑 `bootstrap`：inventory 换成 `prod.ini`（`ansible_user=svc-ansible` + CA 短期证书），节点信任由 `ansible/ssh-ca.yml` 下发，见 `docs/production-ssh.md`。

---

## 4. 一键初始化与 K3s

```bash
make deploy        # 等价于 ansible-playbook -i ansible/inventory/homelab.ini ansible/init-cluster.yml
```

Playbook 做四件事：主机名与 hosts、swap 与 sysctl、构建机 Docker、K3s server + agent。
首次执行在 VM1 装 docker，约 2–3 分钟；K3s 安装受网络影响，失败直接重跑即可（`creates` 已保证幂等）。
实测：K3s **v1.37.3+k3s1**，两节点 Ready；第二次执行三台 `changed=0`。

> 旧版用匿名请求 `https://127.0.0.1:6443/readyz`，会返回 401；现改为 `k3s kubectl get --raw=/readyz`。

验证：

```bash
KUBECONFIG=./kubeconfig kubectl get nodes -o wide
# 期望：k3s-master Ready control-plane,master，k3s-worker Ready
KUBECONFIG=./kubeconfig kubectl get pods -A
```

> `kubeconfig` 已被 `.gitignore` 忽略，不要提交。

---

## 5. GitLab 与 Runner（VM1）— 当前未执行

> 本 lab 没有 GitLab 实例，CI 已改为 **GitHub Actions**（`.github/workflows/ci.yml`）。
> 下面保留 GitLab 方案作为对照；两者阶段划分一致：lint → scan → manifest。

GitLab（内存 12G 够用，但要把并发调小）：

```bash
sudo apt update && sudo apt install -y curl openssh-server ca-certificates tzdata
curl -fsSL https://packages.gitlab.com/install/repositories/gitlab/gitlab-ce/script.deb.sh | sudo bash
sudo EXTERNAL_URL="http://192.168.159.130" apt install -y gitlab-ce

sudo gitlab-ctl reconfigure
sudo grep -m1 'Password:' /etc/gitlab/initial_root_password
```

限制内存（`/etc/gitlab/gitlab.rb`）：

```ruby
puma['worker_processes'] = 2
sidekiq['concurrency'] = 10
prometheus_monitoring['enable'] = false
```

改完 `sudo gitlab-ctl reconfigure`。

Runner：

```bash
curl -L "https://packages.gitlab.com/install/repositories/runner/gitlab-runner/script.deb.sh" | sudo bash
sudo apt install -y gitlab-runner

# 在 GitLab 项目 → Settings → CI/CD → Runners 复制 token
sudo gitlab-runner register \
  --non-interactive \
  --url "http://192.168.159.130/" \
  --token "<RUNNER_TOKEN>" \
  --executor docker \
  --docker-image "docker:27" \
  --docker-privileged \
  --docker-volumes "/certs/client"
```

> `--docker-privileged` 不是可选项：dind 需要它。等价于在 `config.toml` 里写 `privileged = true`。

配置 CI 变量：`CI_REGISTRY_USER`、`CI_REGISTRY_PASSWORD` 由 GitLab 自动提供；只需确认项目开启了 Container Registry。

---

## 6. Argo CD（VM2）— 已执行

```bash
make argocd-install   # namespace + server-side apply 安装官方 install.yaml
make argocd           # 注册 root Application（repoURL 指向 GitHub 公开仓库）
kubectl -n argocd get applications
```

实测：`root` 与 `voting-app` 均 `Synced / Healthy`；vote/result 各 2 副本，db/redis/worker 各 1。
入口是 `vote.local` 与 `result.local`（Traefik 80），不是 `/results` 路径——result 镜像只处理 `/`。

> 为什么必须 `--server-side`：Argo 的 CRD 注解超过 256KB，client-side apply 会报 `metadata.annotations: Too long`。
> 如果改用 GitLab 私有仓库，再按旧方式建 `repo-devops` Secret 并设置 `secretRef`。

---

## 7. Flux（VM2，管理监控栈）— 已执行

本 lab 用官方 Dev install（不把 Flux 清单写回 Git；生产用 `flux bootstrap`）：

```bash
kubectl apply -f https://github.com/fluxcd/flux2/releases/latest/download/install.yaml
kubectl -n flux-system wait --for=condition=available deploy --all --timeout=300s
```

监控栈交给 Flux 的 `HelmRelease`（`observability-platform/clusters/lab/`），chart 版本 **94.7.1**；
`GitRepository` 直接指向 GitHub 公开仓库，生产换成私有仓库时加 `secretRef`。实测 19/19 targets UP。

Argo CD 管应用、Flux 管基础设施，两者都监听 Git，但**不要**让它们管理同一批资源，否则会出现互相覆盖。

---

## 8. 8 天排期

| 天 | 上午 | 下午 | 当天验收 |
| --- | --- | --- | --- |
| D1 | 装 3 台 Ubuntu、单网卡静态 IP、SSH 免密 | Ansible 跑通 `ping` 与 init playbook | `kubectl get nodes` 两节点 Ready |
| D2 | VM1 装 GitLab 并调小并发 | 装 Runner、建项目、推第一版代码 | 流水线 test 阶段变绿 |
| D3 | 本地 `docker compose up` 跑通投票链路 | 压测 100 次投票、观察 Redis/PG | 页面 A/B 票数正确增长 |
| D4 | 装 Argo CD、建 Deploy Token、app-of-apps | Helm 部署到 K3s，改副本数验证 selfHeal | Argo CD 显示 Synced/Healthy |
| D5 | 打开 Trivy 门禁，制造一个 HIGH 漏洞看阻断 | 流水线回写 `imageTag`，观察自动发布 | 提交一次代码 → Pod 镜像 tag 变化 |
| D6 | Flux 安装、HelmRelease 拉起 kube-prometheus-stack | 配 Grafana 面板与 PromQL | 面板有数据 |
| D7 | 写 Alert Rules + Alertmanager 路由 + 告警网关 | 配 `auto-heal.sh` 白名单与前后检查 | 杀 Pod 后自动恢复，群里有卡片 |
| D8 | 补 README/截图/录屏，跑一遍完整回归 | 背 `docs/qa-defense.md` 与八股 | 能在 3 分钟内讲清整条链路 |

时间不够时的取舍顺序：**Trivy 门禁 > Flux > 自愈脚本**。前两个是 JD 关键词，自愈是加分项。

---

## 9. 五个必踩坑

### 坑 1：K3s agent 加不进去，报 `Failed to validate server token`

原因：重装 agent 时旧的 node password 还在，或 master 重建后 token 变了。

```bash
# master 上确认当前 token
sudo cat /var/lib/rancher/k3s/server/node-token

# worker 上清理后重装
sudo systemctl stop k3s-agent
sudo rm -rf /var/lib/rancher/k3s /etc/rancher/node
sudo curl -sfL https://get.k3s.io | K3S_URL=https://192.168.159.131:6443 K3S_TOKEN=<token> sh -
```

时间不同步也会导致 TLS 校验失败：`timedatectl set-ntp true`。

### 坑 2：Runner 报 `Cannot connect to the Docker daemon`

原因：executor 没开 `privileged`，或 dind 的 `DOCKER_TLS_CERTDIR` 没配。

```toml
# /etc/gitlab-runner/config.toml
[runners.docker]
  image = "docker:27"
  privileged = true
  volumes = ["/certs/client", "/cache"]
```

```yaml
# .gitlab-ci.yml
variables:
  DOCKER_TLS_CERTDIR: "/certs"
```

改完 `sudo gitlab-runner restart`。

### 坑 3：K3s server 起不来，`failed to listen on :80`

原因：VM2 上装了 nginx/apache，Traefik 抢不到 80/443。

```bash
sudo ss -lntp | grep -E ':(80|443)\b'
sudo systemctl disable --now nginx
sudo systemctl restart k3s
```

不想用 Traefik 就在安装参数里加 `--disable=traefik`，改用自己的 Ingress Controller。

### 坑 4：Pod 里连不上 PostgreSQL / Redis

原因：把 compose 的服务名或 `127.0.0.1` 写进了 K8s 环境变量。

```bash
# 在集群里验证 DNS 与端口
kubectl -n voting run tmp --rm -it --image=busybox:1.36 --restart=Never -- \
  sh -c 'nslookup postgres.voting.svc.cluster.local; nc -zv postgres 5432'
```

正确地址：`postgres.voting.svc.cluster.local:5432`、`redis:6379`（同 namespace 可省略后缀）。

### 坑 5：Argo CD 一直 OutOfSync 但集群没变化

按顺序看：

```bash
argocd app diff voting-app        # 差异在哪个字段
kubectl -n argocd logs deploy/argocd-application-controller --tail=100
kubectl -n voting get events --sort-by=.lastTimestamp | tail -20
```

常见原因：`imageTag: latest` 导致拉不到新镜像（必须用 commit sha）；改了 `StatefulSet` 的 `volumeClaimTemplates`（不可变，只能删了重建）；`prune` 关闭后 Git 删除的资源仍留在集群。

### 坑 6（附加）：监控栈把 VM3 打满

`kube-prometheus-stack` 默认保留 10 天、抓取全量 kube-proxy/etcd 指标。8G 节点上改成：

```yaml
prometheus:
  prometheusSpec:
    retention: 3d
    resources: {requests: {memory: 512Mi}, limits: {memory: 1500Mi}}
kubeEtcd: {enabled: false}
kubeProxy: {enabled: false}
```

---

## 10. 交付验收清单

- [x] `kubectl get nodes` 两节点 Ready，`kubectl top nodes` 有数据
- [x] K8s 方式能投票并看到结果（`vote.local` / `result.local`，DB `a=4 b=2`）
- [ ] `docker compose up` 未在控制节点跑过（本 lab 直接跑集群）
- [x] `git push` 触发 CI；lint 通过；**Trivy 基线通过**（12 个上游 CRITICAL 已登记，新增 CVE 仍失败）
- [ ] tag 回写 `imageTag` 未触发（需要打 `v*` tag，且 scan 先通过）
- [x] Argo CD 自动同步，`scale --replicas=0` 后 **10 秒**恢复 2/2
- [~] Grafana 已有节点/告警数据；投票 QPS 面板未做
- [x] 手动删 Pod 后 Deployment 自愈；`auto-heal.sh` 的成功/回滚路径已在观测项目验证
- [ ] 截图：GitHub Actions、Argo CD 树、Grafana 面板、告警卡片

---

## 11. 实测记录（2026-12-10，真实 homelab）

| 检查 | 命令 | 结果 |
| --- | --- | --- |
| 密码认证已关闭 | `ssh -o PubkeyAuthentication=no root@192.168.159.131` | `Permission denied (publickey)` |
| 公钥 + 免密 sudo | `ssh -i ~/.ssh/devops_lab ubuntu@192.168.159.131 'sudo -n id -un'` | `root` |
| sshd 生效配置 | `sshd -T` | `passwordauthentication no`、`authenticationmethods publickey`、`permitrootlogin prohibit-password` |
| Ansible 幂等 | 连续两次 `make deploy` | 第二次三台 `changed=0` |
| 集群 | `kubectl get nodes` | `k3s-master` / `k3s-worker` 均 Ready，v1.37.3+k3s1 |
| 系统 Pod | `kubectl get pods -A` | 9 个（观测栈安装前） |
| SSH CA 迁移 | `ansible/ssh-ca.yml` + 临时 CA | 证书登录成功；KRL 后同一证书被拒；测试后已回滚 |
| Argo CD | `kubectl -n argocd get applications` | `root` / `voting-app` 均 `Synced, Healthy` |
| 投票应用 | `kubectl -n voting get pods` | 7 个 Pod 全 Running（vote/result 各 2） |
| 页面与数据 | `curl -H Host:...` + psql | vote/result 均 200；`votes` 表 `a=4, b=2` |
| 漂移收敛 | `scale deploy vote --replicas=0` | 10 秒恢复 2/2 |
| GitHub Actions | Actions 页面 | lint 成功；scan 对 `.trivyignore` 基线通过；新 CVE 会失败 |
| 实测修复 | — | Argo CRD 用 server-side apply；节点镜像用 `ctr import`；Postgres 绕过 gosu；Ingress 拆两个域名 |

> 控制节点 `.130` 用 `ansible_connection=local`；`.131/.132` 只保留控制节点公钥。
