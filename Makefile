SHELL := /bin/bash
NAMESPACE ?= voting
CHART     ?= helm/voting-app
ENV       ?= homelab
INV       ?= ansible/inventory/$(ENV).ini
KEY       ?= ~/.ssh/devops_lab

.DEFAULT_GOAL := help

.PHONY: help ssh-key bootstrap ping ssh-ca up down logs lint scan deploy argocd status port-forward clean

help: ## 显示可用命令
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

ssh-key: ## 生成控制节点专用密钥（已存在则跳过）
	@test -f $(KEY) || ssh-keygen -t ed25519 -f $(KEY) -N '' -C "ansible@$$(hostname)"
	@echo "pubkey: $$(cat $(KEY).pub)"

bootstrap: ssh-key ## 首次破冰：root 密码 → ubuntu 用户 + 公钥 + 关密码认证（只跑一次）
	ansible-playbook -i $(INV) ansible/bootstrap.yml --ask-pass

ping: ## 验证密钥连接与远端 Python
	ansible -i $(INV) all -m ping

ssh-ca: ## 部署 SSH CA 信任（生产迁移用；需先有 /etc/ssh/ca/user_ca.pub）
	ansible-playbook -i $(INV) ansible/ssh-ca.yml

up: ## 本地起全链路（上游镜像）
	docker compose up -d
	docker compose ps
	@echo "vote:   http://localhost:8080"
	@echo "result: http://localhost:8081"

down: ## 停止本地环境（保留数据卷）
	docker compose down

logs: ## 查看日志
	docker compose logs -f --tail=100

lint: ## Helm 渲染校验
	helm lint $(CHART)
	helm template voting $(CHART) --set imageTag=dev >/dev/null
	@echo "chart ok"

scan: ## 扫描上游镜像的 CRITICAL 漏洞
	trivy image --severity CRITICAL --ignore-unfixed dockersamples/examplevotingapp_vote:latest
	trivy image --severity CRITICAL --ignore-unfixed dockersamples/examplevotingapp_result:latest
	trivy image --severity CRITICAL --ignore-unfixed dockersamples/examplevotingapp_worker:latest

deploy: ## 三节点初始化 + 安装 K3s（ENV=homelab|prod）
	ansible-playbook -i $(INV) ansible/init-cluster.yml
	KUBECONFIG=./kubeconfig kubectl get nodes -o wide

argocd-install: ## 安装 Argo CD（一次性）
	kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
	kubectl apply --server-side --force-conflicts -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
	kubectl -n argocd rollout status deploy/argocd-server --timeout=300s

argocd-repo: ## 注册 lab 裸仓库的 SSH 凭证
	kubectl -n argocd create secret generic repo-devops \
	  --from-literal=type=git \
	  --from-literal=url=ssh://git@192.168.159.130/srv/git/devops-delivery-platform.git \
	  --from-literal=sshPrivateKey="$$(cat /etc/flux/obs-git-key)" \
	  --dry-run=client -o yaml | kubectl apply -f -
	kubectl -n argocd label secret repo-devops argocd.argoproj.io/secret-type=repository --overwrite

argocd: ## 注册 Argo CD Application
	kubectl apply -f argocd/app-of-apps.yaml
	kubectl -n argocd get applications

status: ## 查看集群状态
	kubectl -n $(NAMESPACE) get deploy,po,svc,ingress -o wide

port-forward: ## 转发 vote(8080)/result(8081)
	kubectl -n $(NAMESPACE) port-forward svc/vote 8080:80 &
	kubectl -n $(NAMESPACE) port-forward svc/result 8081:80 &

clean: ## 清理本地容器与卷
	docker compose down -v
