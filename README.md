# v2rayserver

面向 **AWS Lightsail + Cloudflare CDN** 的轻量级一键部署服务端项目，基于原生 **Caddy 2 + Xray-core + systemd**（无需 Docker，常驻内存约 35–50MB，极适合 Lightsail 512MB/1GB 实例）。

## 核心特性

- **一行命令部署与运维**：自动下载官方 `Xray-core` 与 `Caddy 2` 单文件二进制、注册 systemd 服务并默认开启 TCP BBR 与低延迟内核调优（含 `tcp_slow_start_after_idle=0`、`tcp_mtu_probing=1`、`tcp_fastopen=3`），无需手写配置。
- **全面兼容 Cloudflare CDN**：
  - 支持 5 种 CDN 兼容协议：`vless-xhttp`（推荐，Xray 新一代 HTTP/2 多路复用，不触发 CF gRPC 拦截）、`vless-ws`（默认，老客户端最通用）、`vmess-ws`、`vless-grpc`、`trojan-ws`。
  - 支持 3 种 TLS 证书模式：`auto`（自动 ACME）、`origin`（Cloudflare 15 年源站证书）、`cf-dns`（Cloudflare DNS-01 全自动签发）。
  - 支持 **Cloudflare 优选 IP / 优选域名**（`--cdn-host`），连接地址走优选节点、Host/SNI 自动保持原域名。
- **一键换域名**：执行 `sudo v2rayserver domain new.example.com`，自动更新配置、热重载 Caddy 签发新证书并刷新客户端链接与二维码。
- **开箱即用的客户端接入**：自动输出标准导入 URL（`vless://` / `vmess://` / `trojan://`）、终端 ASCII 二维码，以及 Clash Meta (Mihomo) 节点配置片段。
- **端侧实时连接状态静态页**：访问 `https://<你的域名>/` 会展示简洁的连接状态检测页面，**由浏览器端主动向当前访问域名 + `/healthz` 发起防缓存超时探测**，实时显示「正常」或「超时」。
- **安全加固**：Xray 仅监听本机 `127.0.0.1` 不暴露公网端口，内置私网与 AWS 元数据地址（`169.254.169.254`）拦截规则。

---

## 第一步：推送到你自己的 GitHub 仓库

> 本仓库不包含任何域名、UUID、密钥或证书（`.env`、`certs/*.pem`、`generated/`、`output/` 均已加入 `.gitignore`），可放心设为 **Public（公开仓库）**，以便在 Lightsail 上免密一行拉取。

1. 在 GitHub 新建一个公开仓库（例如 `v2rayserver`）。
2. 如需切换为其他仓库，可修改 [install.sh](install.sh) 中的 `DEFAULT_REPO`（当前默认 `gminibird/v2rayserver`）。
3. 在本地项目目录推送：
   ```bash
   git init
   git add .
   git commit -m "init v2rayserver"
   git branch -M main
   git remote add origin git@github.com:gminibird/v2rayserver.git
   git push -u origin main
   ```

### 可选：用 Cloudflare 做一个自己的超短链（替代已停用的 `git.io`）

1. 在 Cloudflare DNS 新增一条任意代理记录（例如 `i.example.com` → `AAAA` `100::`，开启小黄云）。
2. 进入 **Rules → Redirect Rules → Create rule**：
   - 匹配条件：`Hostname equals i.example.com`
   - 跳转目标：Static `302` → `https://raw.githubusercontent.com/gminibird/v2rayserver/main/install.sh`
3. 之后在任何 Lightsail 机器上只需要一行：
   ```bash
   curl -fsSL https://i.example.com | sudo bash -s -- --domain proxy.example.com
   ```

---

## 第二步：AWS Lightsail 与 Cloudflare 部署前准备

### 1. AWS Lightsail 控制台
1. **绑定静态 IP**：实例详情 → **Networking** → **Attach static IP**（免费，避免重启后 IP 变更）。
2. **放行 443 端口**：实例详情 → **Networking → IPv4 Firewall**，确保放行：
   - `HTTP` — TCP `80`
   - `HTTPS` — TCP `443`（Lightsail 默认未开放 443，务必点击 **Add rule** 添加）

### 2. Cloudflare 控制台
1. **DNS**：添加一条 `A` 记录，将 `proxy.example.com` 指向你的 Lightsail 静态 IP（开启小黄云 Proxied）。
2. **SSL/TLS → Overview**：加密模式选择 **Full**（使用 `origin` 或 `cf-dns` 模式时选 **Full (strict)**）。**切勿选择 Flexible**。
3. **Network**：确认 **WebSockets** 已开启（如使用 `vless-grpc`，同时开启 **gRPC**）。

---

## 第三步：在 Lightsail 一行命令跑起来

打开 AWS Lightsail 控制台，点击实例的 **Connect using SSH**，粘贴执行：

```bash
# 最简部署（默认 vless-ws + Caddy 自动证书）
curl -fsSL https://raw.githubusercontent.com/gminibird/v2rayserver/main/install.sh \
  | sudo bash -s -- --domain proxy.example.com
```

### 更多部署组合示例

```bash
# 1. 指定协议（vless-ws / vmess-ws / vless-grpc / trojan-ws）
curl -fsSL https://raw.githubusercontent.com/gminibird/v2rayserver/main/install.sh \
  | sudo bash -s -- --domain proxy.example.com --protocol vless-grpc

# 2. 部署同时指定 Cloudflare 优选域名/IP 生成客户端链接和二维码
curl -fsSL https://raw.githubusercontent.com/gminibird/v2rayserver/main/install.sh \
  | sudo bash -s -- --domain proxy.example.com --cdn-host cf.example.com

# 3. 使用 Cloudflare DNS-01 全自动签发（小黄云 + Full strict 零干预）
curl -fsSL https://raw.githubusercontent.com/gminibird/v2rayserver/main/install.sh \
  | sudo bash -s -- --domain proxy.example.com --tls-mode cf-dns --cf-token <你的CF_API_TOKEN>

# 4. Lightsail 512MB 低内存实例可附加 --setup-swap 自动创建 1GB Swap
curl -fsSL https://raw.githubusercontent.com/gminibird/v2rayserver/main/install.sh \
  | sudo bash -s -- --domain proxy.example.com --setup-swap
```

### 使用 Cloudflare 15 年源站证书（`--tls-mode origin`，最稳零续签风险）

1. 在 Cloudflare 控制台 → **SSL/TLS → Origin Server → Create Certificate** 生成证书与私钥；
2. 将证书和私钥分别保存到服务器上的：
   - `/opt/v2rayserver/certs/origin.pem`
   - `/opt/v2rayserver/certs/origin.key`
3. Cloudflare **SSL/TLS** 设为 **Full (strict)**，然后执行：
   ```bash
   sudo v2rayserver tls origin
   ```

---

## 日常管理命令

首次安装完成后，系统会自动注册全局命令 `v2rayserver`，在任意目录均可直接执行：

```bash
sudo v2rayserver info                    # 重新打印导入链接、终端二维码和状态页地址
sudo v2rayserver domain new.example.com  # 一键换域名（保留 UUID，自动热重载签发新证书）
sudo v2rayserver protocol vless-xhttp    # 一键切换协议 (vless-xhttp|vless-ws|vmess-ws|vless-grpc|trojan-ws)
sudo v2rayserver cdn cf.example.com      # 设置 Cloudflare 优选 IP/域名并刷新二维码
sudo v2rayserver cdn reset               # 恢复直连默认域名
sudo v2rayserver tls cf-dns --cf-token x # 切换 TLS 证书模式 (auto|origin|cf-dns)
sudo v2rayserver bbr                     # 一键开启 Linux TCP BBR 拥塞控制加速
sudo v2rayserver status                  # 查看 Xray / Caddy 状态与端口监听
sudo v2rayserver logs                    # 实时查看日志（支持 logs caddy / logs xray）
sudo v2rayserver update                  # 更新 Xray-core 与 Caddy 至最新官方版本
sudo v2rayserver uninstall --purge       # 停止服务并彻底清理二进制与运行数据
```

---

## 连接状态静态页说明

部署完成后，在浏览器打开 `https://<你的域名>/`：

- 页面由浏览器端（端侧）使用 `window.location.origin + HEALTH_PATH`（默认 `/healthz`）主动发起带防缓存参数与 5 秒超时控制的 `fetch` 请求。
- 链路正常时显示 **正常** 与端到端往返耗时；断连或超过 5 秒无响应时显示 **超时**。
- 换用任何新域名时，前端自动请求当前访问的域名，无需修改静态页代码。

---

## 目录结构

```text
v2rayserver/
├── install.sh                       # 远程一行安装引导脚本
├── v2ray.sh                         # 主管理脚本（安装/换域名/换协议/二维码/运维）
├── .env.example                     # 环境变量配置模板
├── site/
│   └── index.html                   # 端侧连接状态检测静态页（正常 / 超时）
├── templates/
│   ├── Caddyfile.tmpl               # Caddy 2 反向代理与证书配置模板
│   ├── systemd/
│   │   ├── v2rayserver-xray.service.tmpl
│   │   └── v2rayserver-caddy.service.tmpl
│   └── xray/
│       ├── vless-ws.json.tmpl
│       ├── vmess-ws.json.tmpl
│       ├── vless-grpc.json.tmpl
│       └── trojan-ws.json.tmpl
├── certs/                           # 存放 Cloudflare 源站证书（origin 模式）
└── tests/
    └── test_local.sh                # 本地配置渲染与校验测试脚本
```
