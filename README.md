# devops-delivery-platform

把**上游三层投票应用**（Flask vote + Node result + .NET worker + Redis + PostgreSQL）交付到本地 **K3s 三节点集群**：Ansible 初始化、Helm 编排、GitLab CI 做供应链扫描、Argo CD 做 GitOps 同步。

业务代码不重写，直接使用上游镜像；仓库只负责**部署与交付**。

架构与流程参考 [NotHarshhaa/DevOps-Projects · DevOps-Project-29](https://github.com/NotHarshhaa/DevOps-Projects/tree/master/DevOps-Project-29)（三层投票应用 + Argo CD）与 [DevOps-Project-40](https://github.com/NotHarshhaa/DevOps-Projects/tree/master/DevOps-Project-40)（DevSecOps 门禁）。上游用 AKS + Azure Pipeline，这里换成 K3s + GitLab CI + Trivy。

## 架构

```mermaid
flowchart LR
  user([浏览器]) --> ing[Traefik Ingress]
  ing --> vote[vote · Flask]
  ing --> result[result · Node]
  vote -->|LPUSH| redis[(Redis)]
  worker[worker · .NET] -->|BLPOP| redis
  worker -->|INSERT| db[(PostgreSQL)]

  git[Git 仓库] --> ci[GitLab CI<br/>lint → trivy → pin tag]
  ci -->|提交 values.yaml| git
  argo[Argo CD<br/>selfHeal + prune] -->|同步| k3s[K3s]
  k3s --- vote
  k3s --- result
  k3s --- worker
```

| 节点 | 地址 | 角色 | 实测规格 |
| --- | --- | --- | --- |
| VM1 `ops-01` | 192.168.159.130 | Ansible 控制端、GitLab、Runner | 8 vCPU / 11G |
| VM2 `k3s-master` | 192.168.159.131 | K3s server、Argo CD、Flux | 4 vCPU / 7G |
| VM3 `k3s-worker` | 192.168.159.132 | 业务 Pod | 4 vCPU / 7G |

## 快速开始

```bash
# 集群：在控制节点 .130 上执行，只有第一次需要密码
make ssh-key     # 生成 ~/.ssh/devops_lab
make bootstrap   # 输入 root 密码：建 ubuntu 用户、分发公钥、关闭密码认证
make ping        # 三台都 pong 再继续

make deploy      # Ansible 初始化三节点 + 安装 K3s
make argocd      # 注册 Argo CD Application
make status      # 看 Pod / Service / Ingress

# 本地不依赖集群也能验证调用链
make up
open http://localhost:8080      # 投票
open http://localhost:8081      # 结果
```

## 目录

```
ansible/            破冰、SSH CA、三节点初始化 + K3s（幂等）
  inventory/        homelab.ini / prod.example.ini，换环境只换 inventory
    group_vars/     共用的用户、密钥、K3s 版本
helm/voting-app/    vote / result / worker / redis / db / ingress
argocd/             app-of-apps 与 Application
docs/               搭建手册、生产 SSH 迁移
.gitlab-ci.yml      helm lint → trivy → 回写 imageTag
docker-compose.yml  本地验证用（同名服务：redis / db）
```

## 关键设计

- **不重写业务代码**：上游镜像直接用。代价是探针只能做 TCP（镜像没有 `/healthz`），worker 没有端口，只能靠消费速率和数据库行数间接监控。
- **服务名是契约**：worker 的默认连接串写死了 `db` 和 `redis`，所以 K8s Service 必须叫这两个名字，PostgreSQL 账号必须是 `postgres/postgres`。改名字就要同步改镜像环境变量，否则 worker 静默失败。
- **CI 不构建镜像**：业务代码不归本仓库维护，流水线做三件事——`helm lint` + `helm template` 验证渲染、Trivy 扫上游镜像的 CRITICAL 漏洞、打 tag 时把 `imageTag` 固定到 Git 清单。
- **发布权在 Argo CD**：`selfHeal + prune` 让集群等于 Git；手工 `kubectl scale` 会在几分钟内被拉回，适合现场演示漂移。
- **探针分两类**：有 HTTP 端点的自己做 `/healthz`；第三方镜像用 `tcpSocket`，避免误杀。
- **SSH 只信控制节点**：homelab 用 `authorized_key` 幂等分发后立即关闭密码认证；生产改用 SSH CA（`ansible/ssh-ca.yml`），服务器只存 CA 公钥，人员离职靠短期证书过期或 KRL，不再逐台删 key。

## 验证

```bash
helm lint helm/voting-app
helm template voting helm/voting-app --set imageTag=test | grep -c '^kind:'
ansible-playbook -i ansible/inventory/homelab.ini ansible/init-cluster.yml --syntax-check
python3 -c "import yaml;list(yaml.safe_load_all(open('docker-compose.yml')))"
```

## 与上游的差异

| 上游 | 这里 | 原因 |
| --- | --- | --- |
| AKS + Azure Pipeline | K3s + GitLab CI | 无云账号，本地可复现 |
| 手写 YAML 部署 | Helm chart | 5 个组件、版本一处改 |
| 只构建镜像 | 增加 Trivy 门禁与 tag 固定 | 供应链风险与版本漂移 |
| Argo CD 手动 sync | app-of-apps + selfHeal | 演示 GitOps 收敛 |
