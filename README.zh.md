<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="container/plugin/lib/assets/container-adapt-icon-dark.svg">
  <img src="container/plugin/lib/assets/container-adapt-icon-light.svg" alt="dsh-container 产品标识" width="72" height="72">
</picture>

# dsh Container Image

**[DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)(`dsh`)的容器镜像:把 agent、完整工具链和反向代理装进一个镜像,基于官方源码 tag 构建。**

[![Release](https://img.shields.io/github/v/tag/NIyueeE/dsh-container?filter=dsh-v*&label=release&sort=semver)](https://github.com/NIyueeE/dsh-container/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/NIyueeE/dsh-container/publish.yml?label=CI)](https://github.com/NIyueeE/dsh-container/actions/workflows/publish.yml)
[![GHCR](https://img.shields.io/badge/ghcr.io-niyueee%2Fdsh--container-2088FF?logo=docker&logoColor=white)](https://github.com/NIyueeE/dsh-container/pkgs/container/dsh-container)
[![Docker Hub](https://img.shields.io/badge/docker.io-niyueee%2Fdsh--container-2496ED?logo=docker&logoColor=white)](https://hub.docker.com/r/niyueee/dsh-container)
[![Upstream dsh](https://img.shields.io/github/v/tag/deepseek-ai/deepseek-harness?filter=dsh-v*&label=upstream%20dsh&sort=semver)](https://github.com/deepseek-ai/deepseek-harness)
[![License](https://img.shields.io/github/license/NIyueeE/dsh-container)](LICENSE)

[English](README.md) | 中文

</div>

## 预览

### 登录页

可选的账号密码登录页,分别展示浅色与深色模式:

| 浅色 | 深色 |
|---|---|
| <img src="docs/images/proxy-login-light.png" alt="浅色模式下的可选登录页" width="400"> | <img src="docs/images/proxy-login-dark.png" alt="深色模式下的可选登录页" width="400"> |

### 容器适配插件

插件页上的内置"容器适配"卡片:

<img src="docs/images/container-adapt-plugin.png" alt="插件页上的容器适配卡片" width="900">

## 快速开始

镜像发布到 GHCR(`ghcr.io/niyueee/dsh-container`),并镜像到 Docker Hub(`docker.io/niyueee/dsh-container`)。两个示例都拉取 GHCR 的 `:latest` tag。

### Docker Compose(Linux)

```bash
docker compose -f examples/compose.yaml up -d
docker compose logs dsh | grep 'dsh web:'
# open http://127.0.0.1:3081/ in your local browser
```

### Podman Quadlet(Linux,推荐)

```bash
sudo mkdir -p /etc/containers/systemd
sudo cp examples/dsh.container /etc/containers/systemd/
sudo systemctl daemon-reload
sudo systemctl enable --now dsh.service
```

两个示例都把代理发布在 `127.0.0.1:3081`,并把状态放在一个 `/home/dsh` 卷里。首次访问会重定向到 dsh 的 launch token,浏览器随后持有会话 cookie。

## 安全

示例只在宿主回环地址上发布代理。把 `3081` 暴露到局域网或公网前,请启用访问控制(`DSH_PROXY_USER` 与 `DSH_PROXY_PASSWORD`),并先读 [docs/security.md](docs/security.md) 与 [docs/remote-access.md](docs/remote-access.md)。

## 镜像内容

| 组件 | 说明 |
|---|---|
| dsh | 在镜像构建时从上游最新的 `dsh-v*` tag 构建。运行期没有自动更新。[docs/build.md](docs/build.md) |
| 工具链 | Node.js 24、pnpm、uv、Rust、Python、Caddy、podman + crun、gh、yq,以及 agent 日常会用到的 CLI 工具。[docs/tools.md](docs/tools.md) |
| 代理 | Caddy 监听 `0.0.0.0:3081`,转发到 `127.0.0.1:3080` 上的 dsh。设置 `DSH_PROXY_USER` 和 `DSH_PROXY_PASSWORD` 后,登录页和签名会话会保护界面;`/api/remote.mux` 使用 dsh 自己的会话 cookie。[docs/security.md](docs/security.md) |
| 容器适配插件 | 写出 dsh 的 launch token 供代理重定向使用,隐藏无桌面环境下无法工作的设置文档按钮,并在插件页添加一张卡片。[docs/upstream-contract.md](docs/upstream-contract.md) |
| 嵌套容器 | 容器内的 rootless podman 已预配置。宿主需要允许用户命名空间、`/dev/fuse` 和 `/dev/net/tun`。[docs/in-container-podman.md](docs/in-container-podman.md) |
| 持久化 | 以 uid 1000(`dsh`)运行,带免密 sudo。`/home/dsh` 是唯一的卷,存放 `~/.dsh`、缓存和用户自装的工具。[docs/deployment.md](docs/deployment.md) |

## 文档

### 使用镜像

| 文档 | 内容 |
|---|---|
| [docs/deployment.md](docs/deployment.md) | Compose 与 Quadlet 部署、配置、更新、离线使用 |
| [docs/security.md](docs/security.md) | 信任模型、登录页、会话、遥测、凭据 |
| [docs/remote-access.md](docs/remote-access.md) | 局域网与公网暴露、TLS 反向代理、SSH 隧道、账号登录 |
| [docs/troubleshooting.md](docs/troubleshooting.md) | 按现象排查常见故障 |

### 镜像内部

| 文档 | 内容 |
|---|---|
| [docs/tools.md](docs/tools.md) | 内置工具、持久安装、全局 agent 指令 |
| [docs/build.md](docs/build.md) | 构建参数、源码版本钉定、工具链策略 |
| [docs/in-container-podman.md](docs/in-container-podman.md) | 容器内嵌套 rootless podman 及宿主要求 |
| [docs/upstream-contract.md](docs/upstream-contract.md) | 镜像依赖的上游行为,以及对应的强制检查 |

### 开发与发布

| 文档 | 内容 |
|---|---|
| [docs/development.md](docs/development.md) | 仓库结构、本地校验、浏览器检查、性能测量 |
| [docs/releasing.md](docs/releasing.md) | 发布流程、门禁、上游 tag 监视、修复与补发 |

## 许可证

[MIT](LICENSE)
