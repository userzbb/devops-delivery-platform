SHELL := /bin/bash
NAMESPACE ?= voting
CHART     ?= helm/voting-app

.DEFAULT_GOAL := help

.PHONY: help up down logs lint scan deploy argocd status port-forward clean

help: ## 显示可用命令
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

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

deploy: ## 三节点初始化 + 安装 K3s
	ansible-playbook -i ansible/inventory.ini ansible/init-cluster.yml
	KUBECONFIG=./kubeconfig kubectl get nodes -o wide

argocd: ## 注册 Argo CD Application
	kubectl apply -f argocd/app-of-apps.yaml
	kubectl -n argocd get applications

status: ## 查看集群状态
	kubectl -n $(NAMESPACE) get deploy,po,svc,ingress -o wide

port-forward: ## 转发 vote(8080)/result(8081)
	kubectl -n $(NAMESPACE) port-forward svc/vote 8080:80 &
	kubectl -n $(NAMESPACE) port-forward svc/result 8081:80

clean: ## 清理本地容器与卷
	docker compose down -v
