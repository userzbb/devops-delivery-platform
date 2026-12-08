# 部署指南

从三台空 Ubuntu Server 到投票应用可访问，全部命令可复制执行。

## 前置条件

| 项 | 要求 |
| --- | --- |
| 节点 | 3 台 Ubuntu Server 22.04/24.04，可 SSH 互通 |
| 控制机 | 能 SSH 到三台节点，已装 Ansible、Helm、kubectl |
| 网络 | 节点之间 6443/8472/10250 互通；控制机能访问节点 22 端口 |
| 镜像 | 节点可拉取 `dockersamples/*`、`postgres:16-alpine`、`redis:7-alpine` |

## 1. 配置 inventory

编辑 `ansible/inventory.ini`，把地址和私钥换成你的：

```ini
[builders]
ops-01 ansible_host=192.168.56.10 node_ip=192.168.56.10

[k3s_master]
k3s-master ansible_host=192.168.56.11 node_ip=192.168.56.11

[k3s_workers]
k3s-worker ansible_host=192.168.56.12 node_ip=192.168.56.12

[all:vars]
ansible_user=ubuntu
ansible_ssh_private_key_file=~/.ssh/devops_lab
```

## 2. 初始化节点并安装 K3s

```bash
ansible -i ansible/inventory.ini all -m ping
ansible-playbook -i ansible/inventory.ini ansible/init-cluster.yml --syntax-check
ansible-playbook -i ansible/inventory.ini ansible/init-cluster.yml
```

验收：

```bash
kubectl get nodes -o wide        # 两个节点 Ready
kubectl get pods -A             # kube-system 全 Running
```

重复执行 playbook 应为 `changed=0`。

## 3. 本地验证应用

```bash
docker compose up -d
curl -s localhost:8080 | head
curl -s localhost:8081/results
docker compose down
```

## 4. 用 Helm 部署到集群

```bash
helm lint helm/voting-app
helm template voting helm/voting-app --set imageTag=latest | grep -c '^kind:'
helm upgrade --install voting helm/voting-app \
  --namespace voting --create-namespace \
  --set imageTag=latest
```

验收：

```bash
kubectl -n voting get deploy,po,svc,ingress
kubectl -n voting rollout status deploy/vote
kubectl -n voting rollout status deploy/result
```

访问：把 `vote.local` 指向 `k3s-master` 的 IP 后打开 `http://vote.local`，投票后看 `http://vote.local/results`。

## 5. 接入 Argo CD

```bash
kubectl create namespace argocd
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl -n argocd port-forward svc/argocd-server 8080:443
```

把 `argocd/voting-app.yaml` 与 `argocd/app-of-apps.yaml` 里的 `repoURL` 换成你的仓库地址，然后：

```bash
kubectl apply -f argocd/app-of-apps.yaml
kubectl -n argocd get applications
```

验收：Argo CD 显示 `Synced / Healthy`；`kubectl -n voting scale deploy/vote --replicas=5` 后约 3 分钟被拉回 2。

## 6. 流水线

在 GitLab 项目里配置：

| 变量 | 说明 |
| --- | --- |
| `CI_REGISTRY_*` | GitLab 自带，用于镜像登录 |
| `GITLAB_TOKEN` | 回写 `values.yaml` 用的 Project Access Token（`write_repository`） |

打 tag 触发：

```bash
git tag v1.0.0 && git push origin v1.0.0
```

流水线阶段：`helmlint` → `trivy` → `manifest`（回写 `imageTag`）。

## 7. 卸载

```bash
helm -n voting uninstall voting
kubectl delete namespace voting
ansible-playbook -i ansible/inventory.ini ansible/init-cluster.yml --tags never 2>/dev/null || true
```

## 常见问题

| 现象 | 排查 |
| --- | --- |
| `kubectl` 连不上 | `cat /etc/rancher/k3s/k3s.yaml`，确认 server 地址与证书 |
| Pod `ImagePullBackOff` | `kubectl -n voting describe pod` 看事件；确认节点能拉镜像 |
| vote 502 | `kubectl -n voting logs deploy/vote`；确认 Service 端口与 targetPort |
| worker 不写库 | 检查 Service 名是否为 `db`、账号是否为 `postgres`（上游默认写死） |
| Ingress 404 | `kubectl -n voting get ingress -o yaml`；确认 Traefik 已运行 |
