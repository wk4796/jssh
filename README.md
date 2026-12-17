# hkp.sh — 国内 VPS ⇄ 香港 VPS 下载代理（交互式菜单）

```
国内 VPS（客户端）                                          香港 VPS（服务端）
Docker / Shell ─> 127.0.0.1:7890 ──SSH 隧道(加密)──> 127.0.0.1:8888 (tinyproxy) ──> Docker Hub / 任意 HTTPS 站点
```

一个脚本两台机器通用：首次运行选择本机角色（香港 = 服务端，国内 = 客户端），之后全菜单操作，风格参照 `bf.sh`（彩色分隔线、状态总览、数字选项、0 退出、99 卸载）。

- 香港端 tinyproxy **只监听 127.0.0.1**，公网扫不到、不用域名、不用开防火墙端口。
- 国内端隧道是 systemd 常驻服务 `hk-proxy-tunnel`，开机自启、断线 5 秒自动重连；即使国内机器在家庭宽带 NAT 后面也能用（由国内主动连香港）。

## 文件

| 文件 | 说明 |
|---|---|
| `hkp.sh` | 全部功能都在里面（菜单 + 服务端 + 客户端） |

## 安装到两台 VPS

```bash
# 本机上传（或在 VPS 上直接放好 hkp.sh 也行）
scp docker-vps-proxy/hkp.sh root@香港IP:/root/hkp.sh
scp docker-vps-proxy/hkp.sh root@国内IP:/root/hkp.sh

# 各自装成全局命令 hkp（之后直接敲 hkp 就行）
ssh root@香港IP 'install -m 755 /root/hkp.sh /usr/local/bin/hkp'
ssh root@国内IP 'install -m 755 /root/hkp.sh /usr/local/bin/hkp'
```

> 通过 SSH 远程操作菜单时加 `-t`：`ssh -t root@国内IP hkp`，否则 `read` 无法交互。

## 使用流程

### 1. 香港 VPS：`hkp` → 选 `1` 香港 VPS（服务端） → 选 `1` 安装代理

```
━━━━━━━━━━━━━━━━━ 国内 VPS ⇄ 香港 VPS 代理工具 ━━━━━━━━━━━━━━━━━
━━━━━━━━━━━━━━━━━━ 服务状态 ━━━━━━━━━━━━━━━━━━
  tinyproxy : 已安装 (tinyproxy 1.11.1)
  服务状态  : ● 运行中
  监听端口  : 127.0.0.1:8888 监听中
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
━━━━━━━━━━━━━━━━━━ 功能选项 ━━━━━━━━━━━━━━━━━━
  1. 安装 / 重装代理 (tinyproxy，仅监听 127.0.0.1:8888)
  2. 测试代理 (经本机代理访问 Docker Hub / GitHub)
  3. 修改监听端口 (当前: 8888)
  4. 查看日志 (最近 50 行)
  8. 切换本机角色 (当前: 香港 VPS / 服务端)
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  0. 退出脚本
  99. 卸载代理配置
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
```

### 2. 国内 VPS：`hkp` → 选 `2` 国内 VPS（客户端） → 选 `1` 一键部署 / 重配隧道

按提示依次输入（回车即用方括号里的默认值）：

| 提示 | 默认 | 说明 |
|---|---|---|
| 香港 VPS 地址 | 上次的值 | 香港的 IP 或域名 |
| SSH 用户 | `root` | |
| SSH 端口 | `22` | 香港 sshd 改了端口就填那个 |
| 香港 tinyproxy 端口 | `8888` | 与香港端选项 3 保持一致 |
| 本机隧道监听端口 | `7890` | 国内本机上的 `127.0.0.1:7890` |

- 还没有免密登录时，脚本会问「是否现在推送公钥」，选 `y` 输入一次香港 VPS 密码即可（走 `ssh-copy-id`）；也可以自己把打印出来的公钥加到香港 `~/.ssh/authorized_keys` 后回车重试。
- 成功后自动创建 `hk-proxy-tunnel.service`、验证 Docker Hub 连通性，并询问「是否同时为 Docker 守护进程启用代理」→ 选 `y`（会有一次重启 docker 的确认，中断运行中的容器）。

### 3. 验证

```
国内 VPS 的 hkp 主菜单
━━━━━━━━━━━━━━━━━━ 状态总览 ━━━━━━━━━━━━━━━━━━
  香港 VPS : root@1.2.3.4:22   tinyproxy 端口: 8888
  隧道     : ● 运行中   (本机 127.0.0.1:7890  →  香港 127.0.0.1:8888)
  Docker   : ● 已启用        Shell 代理: ○ 未启用
  本地监听 : 7890 已监听
```

- 选 `4` 连通性测试：① 本地端口监听 → ② 经隧道访问 Docker Hub（期望 401/200）→ ③ Docker 进程里的代理环境变量，三步全绿即可。
- 选 `7` 测试拉取镜像（默认 `hello-world`）。
- 同时可在香港 VPS 上用 `ss -tnp | grep tinyproxy` 看到来自国内的连接。

## 国内 VPS 菜单说明

| 选项 | 作用 |
|---|---|
| 1. 一键部署 / 重配隧道 | 交互式填参数，建密钥、免密、写 systemd 隧道、验证、配 Docker 代理 |
| 2. 隧道控制 | 子菜单：重启 / 停止 / 启动隧道 |
| 3. Docker 代理开关 | 子菜单：启用 / 关闭 / 重启 Docker（写 `/etc/systemd/system/docker.service.d/http-proxy.conf`） |
| 4. 连通性测试 | 端口 → 代理 → Docker 三步检查 |
| 5. Shell 代理开关 | 写/删 `/etc/profile.d/hk-proxy.sh`（`http_proxy`/`https_proxy`，新登录 shell 生效） |
| 6. 查看隧道日志 | `journalctl -u hk-proxy-tunnel` 最近 50 行 + 工具日志 |
| 7. 测试拉取镜像 | 输入镜像名后 `docker pull` |
| 8. 切换本机角色 | 改 `/etc/hk-proxy/config` 里的 `ROLE`（只改菜单，不动已有配置） |
| 99. 卸载代理配置 | 停删隧道服务、移除 Docker 代理与 Shell 代理、删配置（保留 SSH 密钥） |

## 香港 VPS 菜单说明

| 选项 | 作用 |
|---|---|
| 1. 安装 / 重装代理 | 按提示端口安装 tinyproxy，自动备份原配置，强制 `Listen 127.0.0.1` + `Allow 127.0.0.1` |
| 2. 测试代理 | 经本机代理请求 Docker Hub / GitHub 看返回码 |
| 3. 修改监听端口 | 改端口后提示去国内端把「香港代理端口」同步改掉 |
| 4. 查看日志 | `journalctl -u tinyproxy` + `/var/log/tinyproxy/tinyproxy.log` |
| 8. 切换本机角色 | 服务端 ⇄ 客户端 |
| 99. 卸载代理配置 | 停用 tinyproxy 并恢复最近一次备份的配置 |

## 其他下载走代理

国内 VPS 上除了 Docker，想让 apt / pip / npm / curl 等也走香港：

- 菜单 `5` 打开 Shell 代理开关，重新登录 SSH 后自动带 `http_proxy`/`https_proxy`；
- 或临时在当前终端：`export http_proxy=http://127.0.0.1:7890 https_proxy=http://127.0.0.1:7890`。

> 容器**内部**进程不会自动走代理（容器里的 `127.0.0.1` 是容器自己）。`docker build` 的 `RUN` 若也要走：`docker build --network host ...` 并在 Dockerfile 里 `ENV https_proxy=http://127.0.0.1:7890`；或 `docker run -e http_proxy=... -e https_proxy=...`（此时隧道需额外监听 docker0 网关地址，属于进阶用法，未在菜单中提供）。

## 配置文件与日志

| 路径 | 内容 |
|---|---|
| `/etc/hk-proxy/config` | `ROLE`、`HK_HOST`、`HK_USER`、`HK_SSH_PORT`、`LOCAL_PORT`、`HK_PROXY_PORT`（权限 600） |
| `/var/log/hk-proxy.log` | 工具自身操作日志 |
| `/etc/systemd/system/hk-proxy-tunnel.service` | 国内端的 SSH 隧道单元 |
| `/etc/systemd/system/docker.service.d/http-proxy.conf` | Docker 守护进程代理环境变量 |
| `/etc/profile.d/hk-proxy.sh` | Shell 全局代理（可选开关） |

## 常见问题

| 现象 | 处理 |
|---|---|
| 问「香港 VPS 地址」时卡住 / 菜单显示不全 | 远程 SSH 没加 `-t`；改用 `ssh -t root@IP hkp` |
| 免密失败 | 菜单 1 重试推送公钥；或手动把 `/root/.ssh/id_ed25519.pub` 追加到香港 `~/.ssh/authorized_keys`（`chmod 600`） |
| 香港端 22 端口被墙 / 不稳 | 香港 sshd 换端口（如 2222），国内端在「一键部署 / 重配隧道」里把 SSH 端口改成 2222，并在防火墙放行 |
| 连通性测试第 2 步失败 | 香港上 `hkp` 看服务状态；确认两端端口一致（默认 8888） |
| Docker 没生效 | 菜单 3 → 重启 Docker（写配置时选了不重启的话）；`docker info | grep -i proxy` 复查 |
| 跨境拉取慢 | 瓶颈是线路本身；可再叠加「香港本地 DNS / 缓存」或换线路更好的香港节点 |
| `hkp: command not found` | 还没装到 `/usr/local/bin/hkp`，或直接 `bash /root/hkp.sh` 运行 |

## 已知边界

- 只支持 systemd 的 Linux（Ubuntu / Debian / CentOS / Rocky / Alma 等）；不支持 Alpine/OpenWrt。
- 需要 root 运行（要写 systemd 单元、改 `/etc`）。
- 卸载脚本不会自动卸掉 `tinyproxy` 软件包本身（香港端 99 只停用并恢复配置）。
- 之前版本的两个非交互脚本 `hk-setup.sh`、`cn-setup.sh` 已被本菜单脚本取代。
