# 从 homelab 到生产：SSH 与 Ansible 的扩展路径

homelab 用**方案 C**（Ansible 分发公钥）跑通机制；生产（100 人规模的金融/交易公司）切到**方案 D**（SSH CA + 短期证书）。本仓库的结构就是为了这次切换不需要重写 playbook。

## 1. 两个环境只差 inventory

| | homelab | 生产 |
| --- | --- | --- |
| inventory | `ansible/inventory/homelab.ini` | `ansible/inventory/prod.ini`（从 `prod.example.ini` 复制） |
| 登录主体 | `ubuntu` + 控制节点公钥 | `svc-ansible` + CA 签发的短期证书 |
| 密钥分发 | `ansible/bootstrap.yml`（一次密码破冰） | 不跑 bootstrap；`ansible/ssh-ca.yml` 下发 CA 信任 |
| 主机指纹 | `StrictHostKeyChecking=accept-new` | `StrictHostKeyChecking=yes` + 预置 known_hosts |
| 密码路径 | 仅首次，之后关闭 | 不存在 |
| 权限回收 | 从 `authorized_keys` 删除 | 证书过期 / KRL |

playbook（`init-cluster.yml`、`ssh-ca.yml`）与 group_vars 全部复用，切换只改 `-i` 和 `[all:vars]`。

## 2. 生产信任模型

```
CA 私钥（离线 / HSM，仅 2 人持有）
  └─ 签发 4–8h 证书（principal = svc-ansible / dba / sre-<name>）
        └─ 节点只存 user_ca.pub + revoked_keys(KRL)
```

服务器上**没有任何人的公钥**。离职时不再逐台删 key：证书到期自动失效，需要立即生效就加 KRL 并推送。

## 3. 迁移步骤

### 3.1 一次性准备 CA（离线机器）

```bash
sudo mkdir -p /etc/ssh/ca && sudo chmod 700 /etc/ssh/ca
sudo ssh-keygen -t ed25519 -f /etc/ssh/ca/user_ca -C "SSH User CA" -N ''
sudo chmod 600 /etc/ssh/ca/user_ca
```

私钥不放在 Ansible 控制节点上；只把 `user_ca.pub` 拷过去。

### 3.2 让节点信任 CA

```bash
# 控制节点上已有 /etc/ssh/ca/user_ca.pub
cp ansible/inventory/prod.example.ini ansible/inventory/prod.ini   # 改成真实地址
make ssh-ca ENV=prod
```

`ssh-ca.yml` 是幂等的：写 `/etc/ssh/ca/user_ca.pub`、按需写 KRL、追加 `20-ssh-ca.conf`，`sshd -t` 通过后重启。原有的公钥登录继续有效，所以可以灰度切。

### 3.3 签发与使用

```bash
# 为自动化账号签 4 小时证书（principal 必须与目标用户名一致）
sudo ssh-keygen -s /etc/ssh/ca/user_ca \
  -I "ci-$(date +%Y%m%d%H%M)" -n svc-ansible -V +4h svc-ansible.pub

# 为工程师签 8 小时证书；证书与私钥同目录时 OpenSSH 自动加载
sudo ssh-keygen -s /etc/ssh/ca/user_ca \
  -I "alice-$(date +%Y%m%d)" -n sre -V +8h ~/.ssh/id_ed25519.pub
ssh -i ~/.ssh/id_ed25519 sre@10.0.10.11
```

Ansible 侧只需要证书文件（见 `prod.example.ini`）：

```ini
ansible_ssh_private_key_file=/etc/ansible/ssh/svc-ansible
ansible_ssh_common_args='-o StrictHostKeyChecking=yes -o CertificateFile=/etc/ansible/ssh/svc-ansible-cert.pub'
```

### 3.4 吊销

```bash
sudo ssh-keygen -k -f /etc/ssh/ca/revoked_keys -u alice-cert.pub
make ssh-ca ENV=prod     # 把 KRL 推到所有节点
```

KRL 推送失败时节点仍会接受未过期证书，所以这条链路要进监控：`make ssh-ca` 失败必须告警。

### 3.5 关闭公钥/密码兜底

确认所有自动化都走证书后，把 `bootstrap.yml` 里的 `AuthenticationMethods publickey` 保留，并删除节点上的 `authorized_keys`。生产 inventory 不提供密码，`bootstrap` 也无法连接，等于天然禁用。

## 4. 100 台时的工程约束

- **inventory 不要手写 100 行**：用 `ansible-inventory` 的动态源（CMDB/云 API）或至少 `host_vars/` + 生成脚本；`homelab.ini`/`prod.ini` 只是入口。
- **并发**：`forks` 保持 20–50，配合 `serial: 20%` 做滚动变更，避免同时重启 100 台 sshd。
- **幂等是底线**：`bootstrap.yml`、`ssh-ca.yml`、`init-cluster.yml` 重复执行都应是 `changed=0`；CI 里跑 `--check` 做漂移检测。
- **证书轮换**：`TrustedUserCAKeys` 支持多行，新旧 CA 并存一个轮换周期后再删旧公钥。
- **时钟**：证书有效期依赖 NTP。`init-cluster.yml` 已启用 `timedatectl set-ntp true`；交易环境建议内网 NTP 源 + 监控偏移。
- **审计**：`sshd` 的 `Accepted publickey ... ID`、sudo 日志统一送 SIEM；Ansible 只从 CI 跑，不给人手工登录控制节点的权限。

## 5. 本仓库没有、生产必须补的

这些是组织与合规问题，不是 playbook 能解决的，别在答辩/方案里假装已有：

- MFA / SSO：SSH 证书本身只是第二因素；入口应经堡垒机或 Teleport/Boundary/公司 IdP。
- 会话录制与命令审计：`auditd` + `tlog`/商业方案。
- CA 私钥离线保管与双人授权（HSM、密封信封、签字流程）。
- 网络层：管理网与交易网分离，SSH 只监听管理网，安全组只放行堡垒机/控制节点。
- 等保/金融监管要求的日志留存周期、变更审批、双人复核。

先把机制跑对（本仓库），再把这些控制项映射到公司现有平台。
