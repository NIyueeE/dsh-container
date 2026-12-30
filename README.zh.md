<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="container/plugin/lib/assets/container-adapt-icon-dark.svg">
  <img src="container/plugin/lib/assets/container-adapt-icon-light.svg" alt="dsh-container 产品标识" width="72" height="72">
</picture>

# dsh Container Image

**[DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)(`dsh`)的开箱即用容器:agent、完整工具链与反向代理集成于一个镜像,基于官方源码 tag 构建。**

[![Release](https://img.shields.io/github/v/tag/NIyueeE/dsh-container?filter=dsh-v*&label=release&sort=semver)](https://github.com/NIyueeE/dsh-container/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/NIyueeE/dsh-container/publish.yml?label=CI)](https://github.com/NIyueeE/dsh-container/actions/workflows/publish.yml)
[![GHCR](https://img.shields.io/badge/ghcr.io-niyueee%2Fdsh--container-2088FF?logo=docker&logoColor=white)](https://github.com/NIyueeE/dsh-container/pkgs/container/dsh-container)
[![Docker Hub](https://img.shields.io/badge/docker.io-niyueee%2Fdsh--container-2496ED?logo=docker&logoColor=white)](https://hub.docker.com/r/niyueee/dsh-container)
[![Upstream dsh](https://img.shields.io/github/v/tag/deepseek-ai/deepseek-harness?filter=dsh-v*&label=upstream%20dsh&sort=semver)](https://github.com/deepseek-ai/deepseek-harness)
[![License](https://img.shields.io/github/license/NIyueeE/dsh-container)](LICENSE)

[English](README.md) | 中文

</div>

## 快速开始

### Docker Compose(Linux)

```bash
docker compose -f examples/compose.yaml up -d
docker compose logs dsh | grep 'dsh web:'
# open http://127.0.0.1:3081/ in your local browser (the proxy redirects to dsh's launch token)
```

### Podman Quadlet(Linux,推荐)

```bash
sudo mkdir -p /etc/containers/systemd
sudo cp examples/dsh.container /etc/containers/systemd/
sudo systemctl daemon-reload
sudo systemctl enable --now dsh.service
```

两个示例都发布 `127.0.0.1:3081`,并把一个卷挂载到 `/home/dsh`。用户层(`~/.dsh`、缓存、自装工具)在镜像升级后保持不变,系统层随镜像更新。首次访问会重定向到 dsh 的 launch token,浏览器随后持有会话 cookie;启用访问控制时,前面会多一个账号密码页。

## 镜像内容

| 组件 | 说明 |
|---|---|
| 基础镜像 | `debian:13-slim`(移动 tag;可用 `BASE_IMAGE` 固定 digest) |
| 工具链 | Node.js 24 LTS、pnpm、uv、Rust/cargo(含 rustfmt/clippy)、git + git-lfs、build-essential + musl-tools、Caddy、podman + crun、gh、yq,均为镜像持有的真实二进制,随镜像升级 |
| agent 常用工具 | ripgrep、fd、python3、zip/unzip、tmux、sqlite3、ssh、编辑器、`jq`,外加一组诊断工具(dig/nc/socat/strace/nft),全部烘干进系统层,全新容器开箱即用;完整清单与持久化规则见 [docs/tools.md](docs/tools.md) |
| 嵌套容器 | 容器内(rootless)podman 已预配置 `XDG_RUNTIME_DIR`、subuid/subgid 与网络/sysctl 默认值;宿主运行时需允许非特权用户命名空间 + `/dev/fuse` + `/dev/net/tun`,且不得对容器的 `/proc` 加 masked/只读子挂载(`--security-opt unmask=ALL`、Quadlet `Unmask=ALL`、Docker `systempaths=unconfined`);嵌套容器内的资源限制(`--memory`/`--cpus`)不生效(cgroup v2 约束);见 [docs/in-container-podman.md](docs/in-container-podman.md) |
| dsh | 从官方源码 tag 构建至 `/opt/deepseek-harness`(`DSH_TAG` 可钉版本;`latest` 构建上游最新 tag,所有发布的 tag(包括显式补发的旧版本)都经过 smoke 门);运行期无自动更新 |
| 暴露方式 | Caddy 反向代理(`0.0.0.0:3081` → dsh 的 `127.0.0.1:3080`);保留浏览器 `Host`/`Origin`,首次访问重定向到 dsh 的登录 token,并保留可选的账号密码登录页 |
| 守护 | `dsh web` 退出自动重启;`docker exec dsh dsh-restart` 手动重启 |
| 远程兼容 | 一个容器适配插件(`container/plugin/`,经 `dsh --patch` 挂载):把 dsh 的 launch token 写给代理登录重定向(浏览器自己持有会话 cookie)、无桌面环境下隐藏"打开配置文件"按钮(`describe` 报告无本地文档),并在插件页注册内置卡片 |
| 可观测性 | OCI labels、`HEALTHCHECK`(校验 3080 + 3081 的预期未登录状态码) |
| 运行用户 | uid 1000(`dsh`),免密 sudo;`/home/dsh` 为持久化用户层 |

## 容器适配插件

对上游 dsh(0.2.3 及更新版本)的容器侧适配集中在一个 Cordis 插件里,随镜像装在 `/opt/dsh-container-plugin`,经 `dsh --patch` 挂载进 web profile:

- launch token 登录重定向:插件把 dsh 的 launch token 写到 `/tmp/dsh-caddy/launch-token`;对没有会话 cookie 的浏览器,Caddy 302 到 `/?token=...`,dsh 随后 Set-Cookie(`HttpOnly; SameSite=Strict`),会话由浏览器自己持有。
- 隐藏"打开配置文件"按钮:`settings/describe` 报告 `hasDocument: false`,按钮按上游自身 UI 逻辑不再渲染;设置项仍持久化在挂载卷的 `~/.dsh` 下。
- 插件页内置卡片:一个很小的客户端 half 注册 `plugins.item` 卡片(没有启用/关闭开关),详情页链接项目仓库。
- 客户端产物:镜像原样使用上游构建产物,上游自己压缩 bundle 并把客户端图片 emit 成文件,因此没有构建期后处理。

上游一旦让某部分冗余,该部分就在上游 tag 之后的那次 commit 里删掉;契约与简化触发器见 [docs/upstream-contract.md](docs/upstream-contract.md)。

## 网络与安全

- 端口模型:`dsh web` 监听 `127.0.0.1:3080`(上游拒绝 `--host 0.0.0.0`);对外端口是 `3081`,两个示例都发布在宿主回环地址。
- Host/Origin 围栏:Caddy 原样转发浏览器的 `Host`/`Origin`,dsh 的 `/api` 围栏因此真实生效。外部 authority 必须列在
  `DSH_TRUSTED_HOST`(或从 `DSH_PUBLIC_URL` 派生),其余 Host 由 Caddy 直接 403,这正是挡住 DNS rebinding 的一环。
- 访问控制:任何能访问 `3081` 的人都能登录,所以要成对设置 `DSH_PROXY_USER`/`DSH_PROXY_PASSWORD`,并把端口挡在防火墙后面。
  浏览器随后会看到 `/login` 账号密码页并拿到签名会话 cookie(勾选"在本机保持登录"= 30 天,否则是 12 小时的浏览器会话 cookie);脚本仍可发送 `Authorization: Basic`。
  `/api/remote.mux` 例外,靠 dsh 的 `SameSite=Strict` 会话 cookie 认证。
- 会话由浏览器持有:首次无 cookie 访问被 302 到 dsh 的 launch token;dsh Set-Cookie 之后由浏览器自己携带,服务端不做注入。
  DeepSeek 账号登录仍要求浏览器 origin 是 loopback(SSH 隧道),见 [docs/remote-access.md](docs/remote-access.md)。
- 流与体积:SSE/WebSocket 无缓冲直通(已对 Caddy 2.6 验证),dsh 的 2 秒心跳保持完整。压缩由代理自己协商 zstd/gzip
  (先删掉上游请求的 `Accept-Encoding`,让 dsh 返回原始 identity 字节):0.3.0-rc.4 冷启动整页 **≈2.9 MiB(线上字节)**,
  其中两个合并 client-plugin bundle 分别约 1.7 MiB 与 0.84 MiB zstd(原始约 6.9 与 4.0 MiB);镜像原样使用上游客户端构建产物。
  索引 `no-store`,`/assets/*` 与 `/plugins/??…` 标 `immutable`。
- 遥测:entrypoint 设置 `DSH_TELEMETRY_MODE=DISABLED`,在你显式打开前不发送任何遥测上报;上游的 DeepSeek
  会话日志贡献者默认开启,会把会话日志后缀附加到 DeepSeek API 请求上,见 [docs/security.md](docs/security.md)。
- 附加参数:通过容器 command 传 `["--port", "8080"]` 只改内部端口;`3081` 仍是对外端口。

广域网访问请在前置代理上终结 TLS;[docs/remote-access.md](docs/remote-access.md) 里有可用的 nginx 配置(带 WebSocket 头与调大的超时),[docs/security.md](docs/security.md) 覆盖其余内容。

## 环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `DSH_PROXY_USER` / `DSH_PROXY_PASSWORD` | *(空)* | 对外代理的账号密码登录页(任何非回环部署都建议启用);成对设置或都不设;`/api/remote.mux` 例外,由 dsh 会话 cookie 认证 |
| `DSH_PUBLIC_URL` | `http://127.0.0.1:3081/` | 浏览器实际访问的根 URL,用于 dsh/agent 上下文公告和登录 token URL;LAN/公网应设成真实外部地址。它不授予信任 |
| `DSH_TRUSTED_HOST` | *(空;从 `DSH_PUBLIC_URL` 派生)* | 逗号分隔的额外 authority(host 或 host:port),同时进入 dsh 围栏与 Caddy Host 允许列表 |
| `DSH_TELEMETRY_MODE` | `DISABLED` | 遥测策略:`DISABLED` 关闭反馈与产品分析上传,所有受支持版本都接受;更新的 dsh 版本还接受 `FEEDBACK_ONLY` 或逗号分隔的通道列表,例如 `FEEDBACK,PRODUCT`([security.md](docs/security.md))。它**不**控制 DeepSeek 会话日志贡献者 |

其余全部使用内置默认值:dsh 数据在 `~/.dsh`,工作目录 `$HOME`,可写缓存在 `~/.cargo` / `~/.local/share`,镜像持有的工具在 `/usr/local/bin` 与 `/opt/rust`。dsh/agent 的临时文件默认在 `~/.dsh/tmp`(`TMPDIR`);`/tmp` 仍保持临时语义,只承载 launch token、Caddyfile 与 `dsh-web` PID。整个 `/home/dsh` 是持久化边界:把它作为单一卷挂载;镜像升级替换工具链,从不动数据。细节见 [docs/build.md](docs/build.md) 与 [docs/deployment.md](docs/deployment.md)。

## 文档

| 文档 | 内容 |
|---|---|
| [docs/deployment.md](docs/deployment.md) | 部署与维护:Compose、Quadlet、更新、离线使用 |
| [docs/remote-access.md](docs/remote-access.md) | 暴露到本机之外:TLS 反向代理、nginx、账号登录 |
| [docs/tools.md](docs/tools.md) | 内置工具、持久安装、全局 agent 指令 |
| [docs/in-container-podman.md](docs/in-container-podman.md) | 容器内嵌套 rootless podman 及宿主要求 |
| [docs/troubleshooting.md](docs/troubleshooting.md) | 按现象排查问题 |
| [docs/security.md](docs/security.md) | 安全说明:网络暴露取舍、凭据、可信工作负载 |
| [docs/build.md](docs/build.md) | 构建配置:构建参数、源码版本钉定,以及工具链为何浮动 |
| [docs/releasing.md](docs/releasing.md) | 发布:tag 触发的发布流水线、轻/重门、上游 tag 监视、失败诊断 |
| [docs/upstream-contract.md](docs/upstream-contract.md) | 本镜像依赖的上游行为,以及每条行为的强制方式 |
| [docs/development.md](docs/development.md) | 目录结构与本地开发 |

## 许可证

[MIT](LICENSE)
