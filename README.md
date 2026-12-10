# devops-delivery-platform

把上游三层投票应用（Flask vote / Node result / .NET worker / Redis / PostgreSQL）交付到本地 **K3s**：Ansible 初始化主机、Helm 编排、GitHub Actions 做 CI、Argo CD 做 CD。

业务代码不重写，直接用上游镜像；这个仓库负责**部署与交付链路**。

## 当前实际状态（2026-12-10 实测）

| 能力 | 结果 | 证据 |
| --- | --- | --- |
| SSH | 只用控制节点密钥，密码认证关闭 | `sshd -T` 显示 `passwordauthentication no` |
| Ansible | 幂等，重复执行 `changed=0` | `make deploy` 第二次全 0 |
| K3s | 2 节点 Ready，v1.37.3+k3s1 | `kubectl get nodes` |
| 投票应用 | 7 个 Pod 全部 Running | `kubectl -n voting get pods` |
| 页面 | vote / result 都返回 200，投票写入数据库 | `vote=200 result=200`，`a=4 b=2` |
| Argo CD | `root` 与 `voting-app` 都是 `Synced / Healthy` | `kubectl -n argocd get applications` |
| 漂移收敛 | 手工 `scale --replicas=0` → **10 秒**恢复 2/2 | 见下文验证 |
| GitHub Actions | **lint 通过，Trivy 门禁失败** | 上游镜像有 CRITICAL CVE，见 [Actions](https://github.com/userzbb/devops-delivery-platform/actions) |
| GitLab CI | 未使用（配置保留） | 当前 CI 是 GitHub Actions |

> Trivy 失败不是流水线写错，而是它真的扫到了 CRITICAL 漏洞并有修复版本。项目原意就是“拦住不放行”；要发布需要等上游新 tag，或在 MR 里写豁免理由。

## 访问应用

把域名指到任一 K3s 节点（Traefik 监听 80）：

```bash
echo "192.168.159.131 vote.local result.local" | sudo tee -a /etc/hosts
curl -H 'Host: vote.local'   http://192.168.159.131/
curl -H 'Host: result.local' http://192.168.159.131/
```

浏览器打开 `http://vote.local` 投票，`http://result.local` 看结果。

> 为什么拆两个域名：result 镜像只处理 `/`，原先把 `/results` 直接转给它返回 404；拆成 `result.local` 不需要改写路径。

## 快速开始（从零）

```bash
make ssh-key        # 生成 ~/.ssh/devops_lab
make bootstrap      # 输入 root 密码一次：建 ubuntu、发公钥、关密码登录
make ping           # 三台 pong

make deploy         # Ansible 初始化 + 安装 K3s（幂等）
make argocd-install # 安装 Argo CD（大 CRD 用 server-side apply）
make argocd         # 注册 root Application，Argo 再创建 voting-app
```

前提：仓库已推到 GitHub，`argocd/*.yaml` 里的 `repoURL` 指向它；Argo CD 需要能访问该仓库（公开仓库即可）。

## 这些词到底是什么意思（配官方文档）

| 词 | 一句话 | 官方文档 |
| --- | --- | --- |
| Helm | 把 Kubernetes YAML 做成带参数的模板，改版本只改一处 | <https://helm.sh/docs/> |
| Ansible | 描述“机器应该是什么状态”，重复执行结果一致 | <https://docs.ansible.com/ansible/latest/> |
| Argo CD | 盯着 Git 仓库，发现集群和 Git 不一致就拉回来 | <https://argo-cd.readthedocs.io/en/stable/> |
| GitHub Actions | 在 GitHub 上跑 lint/扫描，不碰集群 | <https://docs.github.com/en/actions> |
| Trivy | 扫镜像里的 CVE，按 severity 决定是否阻断 | <https://trivy.dev/latest/docs/> |
| Probe | kubelet 用 HTTP/TCP/命令判断容器是否活着/可接流量 | <https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/> |
| Service | 给一组 Pod 一个稳定名字和虚拟 IP；`db`/`redis` 是上游写死的名字 | <https://kubernetes.io/docs/concepts/services-networking/service/> |
| Ingress | 把域名/路径路由到 Service，本 lab 用 Traefik | <https://kubernetes.io/docs/concepts/services-networking/ingress/> |
| SSH CA | 服务器只信任一张 CA 公钥，用户凭短期证书登录 | <https://man.openbsd.org/sshd_config#TrustedUserCAKeys> |

## 实际踩到的坑（都已修）

| 现象 | 原因 | 修复 |
| --- | --- | --- |
| Argo 安装报 CRD 注解超过 256KB | client-side apply 把 last-applied 写进注解 | `kubectl apply --server-side` |
| 节点拉镜像偶发 DNS 失败 | VMware NAT 的 DNS 瞬时失败；`.132` nameserver 还误写成 `233.5.5.5` | 当时用控制节点 `docker pull` + `k3s ctr images import`；已修正为 `223.5.5.5`，现节点可直连（HTTP 401 是正常的未认证响应） |
| Postgres 容器 Running 但永远不 Ready | 官方镜像的 `gosu` 在 Ubuntu 26.04 上卡在 PID 1 | 直接用 uid 70 运行，`initdb` + `exec postgres` |
| worker 连库报 `no pg_hba.conf entry` | `initdb` 只给 loopback 建规则 | 启动时追加 `host all all 0.0.0.0/0 trust`（仅 lab） |
| `/results` 404 | result 镜像只处理 `/` | 拆成 `vote.local` 与 `result.local` |

## 验证命令

```bash
export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes
kubectl -n voting get pods
kubectl -n argocd get applications
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: vote.local' http://192.168.159.131/
helm lint helm/voting-app
```

漂移演示：

```bash
kubectl -n voting scale deploy vote --replicas=0
# 等 10–60 秒
kubectl -n voting get deploy vote   # 期望回到 2/2
```

## 目录

```
ansible/            SSH 破冰、SSH CA、三节点初始化 + K3s
  inventory/        homelab.ini / prod.example.ini
    group_vars/     共用变量与版本
helm/voting-app/    vote / result / worker / redis / db / ingress
argocd/             app-of-apps 与 voting-app Application
.github/workflows/  GitHub Actions：helm lint → trivy → tag 回写
docs/               architecture.md、setup-guide.md、production-ssh.md
docker-compose.yml  本地验证用（不依赖集群）
```

## 设计取舍

- **不重写业务代码**：上游镜像没有 `/healthz`，只能用 TCP 探针；worker 没有端口，靠数据库行数/消费日志判断。
- **服务名是契约**：worker 的连接串写死 `db` 与 `redis`，账号写死 `postgres/postgres`；改名就静默失败。
- **CI 不构建镜像**：只做渲染校验、Trivy 扫描、打 tag 时回写 `imageTag`；发布权在 Argo CD。
- **权限边界**：CI 不拿 kubeconfig；集群变更只从 Git 经 Argo CD 进入。
- **SSH 只信控制节点**：homelab 分发公钥后立刻关密码；生产用 CA 短期证书（见 `docs/production-ssh.md`）。

## 参考

- 上游项目：<https://github.com/dockersamples/example-voting-app>
- K3s：<https://docs.k3s.io/>
- Helm chart 指南：<https://helm.sh/docs/chart_template_guide/>
- Argo CD auto-sync：<https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/>
- GitHub Actions 权限：<https://docs.github.com/en/actions/security-guides/automatic-token-authentication>
