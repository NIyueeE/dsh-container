# syntax=docker/dockerfile:1
#
# DeepSeek Harness (dsh) 容器镜像
#
# 基础镜像: debian:13-slim —— 只保留本项目需要的工具链: Node.js LTS、pnpm、
# uv、Rust/cargo、Caddy、podman、gh, 外加一组 agent 高频 CLI 工具
# (ripgrep/fd/python3/zip/openssh-client/tmux/sqlite3/编辑器/网络诊断等)。
# 后者全部进系统层: 卷上只放数据, agent 或用户在容器内 apt install 的东西会随
# 容器重建丢失(可写层), 常用的就应当在构建期烘干, 避免每次重建都重新下载。
# 在此之上按官方仓库 https://github.com/deepseek-ai/deepseek-harness 的源码
# 方式构建 dsh: git clone 后切换到指定 tag, 再用 pnpm install/build:official。
#
# 版本策略: 工具链**故意**不钉版本 —— 基础镜像跟 debian:13-slim 移动 tag, Node 24.x、
# rust stable、uv latest、apt 包(含 Caddy/podman)都随构建时的上游走; uv 与 yq 的安装
# 脚本也不做 checksum。理由: 用户消费的是不可变 manifest digest, 重门禁针对即将合并的
# 那个 digest 冒烟测试, provenance.json 记录实际版本, 所以浮动只影响"下一次构建"。
# 不要把这些当成漏钉去"修"(详见 docs/build.md "Toolchain versions float by design")。
# 刻意的固定项只有: DSH_TAG(发布身份)、构建期 esbuild 版本、GitHub Actions 的 commit
# SHA, 以及 actionlint/zizmor 的容器 digest。
# pnpm 版本从所构建 tag 的 packageManager 读取并安装到系统层; dsh 依赖树由官方
# pnpm-lock.yaml 锁定。镜像只保证"上游最新 tag": latest 默认值按 tests/semver.mjs
# 的排序解析, 能否发布由 tests/smoke.sh 的契约门决定, 构建期不设版本下限。
# 本地构建可用 --build-arg 固定 DSH_TAG/RUST_TOOLCHAIN/UV_VERSION(一次性取证重建):
#   podman build --format docker \
#                --build-arg DSH_TAG=dsh-v0.2.1-rc.2 \
#                --build-arg RUST_TOOLCHAIN=1.88.0 \
#                -t dsh-container .
# BUILD_VERSION 写入 OCI 版本 label: CI 打 dsh-v* tag 时传官方仓库 tag,
# 与镜像 tag 对齐; 未传时默认 latest。
#
# 运行时行为由 container/entrypoint.sh 控制:
#   - dsh 数据目录使用上游默认 ~/.dsh(即 /home/dsh/.dsh), 不设 DSH_HOME;
#     进程 cwd 直接使用 $HOME, 不预创建固定工作区子目录
#   - dsh/agent 的临时目录默认 TMPDIR=~/.dsh/tmp(数据卷), 容器重建后仍在;
#     /tmp 保持临时语义, launch token/Caddyfile/PID 不写进卷
#   - dsh web 由 dsh-web 守护脚本托管, 崩溃/退出后自动重启;
#     容器内可用 dsh-restart 手动重启 dsh web(无需重启整个容器)
#   - dsh-web 以 `dsh --patch /opt/dsh-container-plugin/overlay.yml --profile web ...`
#     启动 dsh(注意 web 别名会拒绝父级 --patch, 必须用 --profile web 形式),
#     挂载容器适配插件(container/plugin/, 镜像所有, 随镜像升级):
#     launch token: 插件把 dsh 进程的 launch token 写到
#     /tmp/dsh-caddy/launch-token; Caddy 对没有会话 cookie 的首次访问 302 到
#     /?token=..., dsh 自己 Set-Cookie, 浏览器持有 —— 代理不注入 cookie, 也不
#     改写 Host/Origin; 外部 authority 经 DSH_PUBLIC_URL/DSH_TRUSTED_HOST
#     授权, Caddy 的 Host 允许列表拒绝其它 Host;
#     设置 > 打开配置文件按钮隐藏: 无桌面容器里上游该操作没有 headless
#     兜底(会 spawn xdg-open 扑空), 插件让 settings/describe 返回
#     hasDocument:false, 按钮按上游自身逻辑不渲染;
#     客户端 half(lib/client.js)在插件页注册内置卡片(简介 + 项目地址, 无开关);
#     构建期后处理三件套(都在 plugin/scripts/, 顺序固定):
#       1. extract-inline-assets.js 把 >=100 KiB 的内联 data URL 图片抽成真实
#          文件(8 张引导插画占合并包 49%, 且每个用户只用得到 1 张), 由插件的
#          /container-assets 路由按内容哈希 + immutable 提供;
#       2. minify-client.mjs 用 esbuild(--minify-whitespace --minify-syntax) 逐包压缩
#          客户端产物(上游不压缩), 冷启动 JS 体积与解析量大幅下降。**必须保留标识符**:
#          同一 combo 里多个产物共享一个脚本作用域, 改名后模块 body 会调到别的文件
#          的同名 helper, 客户端直接起不来(无头浏览器实测 58/65 插件激活失败);
#       3. refresh-build-record.mjs 用上游自己的 writeClientBuildRecord() 重算
#          .dsh-build 摘要(前两步改了字节, 否则 readClientBuildRecord 会失败)。
#     三步都 fail-fast。不再注入 randomUUID polyfill: 上游自带
#     不依赖 secure context 的 randomUuid()(util-crypto)
#   - 分层(hermes-agent 模式): 工具链全部是镜像所有的系统层真二进制 —— uv/pnpm
#     与 rustup 代理在 /usr/local/bin、rust 工具链树在 /opt/rust、dsh 在
#     /opt/deepseek-harness、yq 的独立 venv 在 /opt/uv-tools, 随镜像更新整体
#     重置; /home/dsh 整体挂载为数据卷,
#     但卷上只有数据: ~/.dsh、可写缓存(~/.cargo 的 registry/cache、uv 的
#     ~/.local/share/uv、pnpm store)与用户自装工具(~/.local/bin、~/.cargo/bin、
#     pnpm 全局 bin, PATH 垫底)。旧镜像种进卷的工具副本被 PATH 遮蔽(惰性),
#     手动清理见 release notes
#   - agent 高频 CLI 工具(ripgrep、fd、python3、zip、openssh-client、tmux、
#     sqlite3、vim/nano、less、rsync、wget、tree、htop、tzdata、patch,
#     以及运维面更依赖的网络/进程诊断: dig、nc、socat、traceroute、iperf3、
#     nft、file、ncdu、strace、zstd/lz4 等)与 crun 同样进系统层: 容器内 sudo
#     apt install 落在可写层, 重建即丢, 常用工具必须构建期烘干
#     (见 docs/deployment.md "内置工具" 一节)
#   - 容器内 rootless podman 的运行期环境: /etc/subuid、/etc/subgid 各自只有
#     一行 dsh 区间(重复行使 newuidmap 写出重叠映射, 内核 EINVAL),
#     entrypoint provision XDG_RUNTIME_DIR(/run/user/$UID, 无 login session
#     时缺失会导致 rootless podman 直接失败), /etc/bash.bashrc 给 docker exec
#     的交互 shell 兜底导出; /etc/containers/containers.conf 预设 rootless
#     网络后端为 slirp4netns 并清空 default_sysctls(嵌套场景写 /proc/sys
#     必败)。绝不再导出 _CONTAINERS_USERNS_CONFIGURED: podman 5.x 下它使
#     rootless 侧跳过 userns 创建而 store/network 不初始化, 之后每条命令
#     nil panic(实测 5.4.2), 详见 docs/deployment.md "In-container podman"
#   - 随后以 `dsh web` 启动 Web UI, 监听 127.0.0.1:3080
#     (上游 tag 与 main 均拒绝 --host 0.0.0.0: 上游有意为之的安全设计)
#   - 遥测默认关闭: entrypoint 导出 DSH_TELEMETRY_MODE=DISABLED(可覆盖),
#     dsh 的 OTel 反馈上传(上游默认 FEEDBACK_ONLY)不把会话数据发往
#     dsh-otel-collector.deepseeksvc.com
#   - Caddy 反向代理监听 0.0.0.0:3081, 保留浏览器 Host/Origin 原样转发到 dsh 的
#     127.0.0.1:3080(UI 资源压缩由 dsh 自带 webserver 的 gzip 承担); 并补两条
#     缓存策略: / 与 /index.html 两个索引入口 no-store(动态启动清单),
#     内容哈希的 /assets/* immutable(dsh 自己不发缓存头, 否则每次导航重下
#     约 475 KiB);
#     运行期崩溃自动重启。
#     dsh 的 /api 信任围栏只检查 HTTP 头, 因此远程浏览器经代理
#     也能通过全部接口(含设置/凭据等原本仅回环的方法); 安全边界随之转移到代理。
#     DSH_PROXY_USER + DSH_PROXY_PASSWORD 必须成对设置以启用 basic auth,
#     只设置一个会直接拒绝启动, 见 docs/security.md

# ---- 构建参数(全部有默认值) ----------------------------------------------
# BASE_IMAGE 声明在 FROM 之前(全局作用域), 供 FROM 行使用; 其余 ARG 在 FROM
# 之后重新声明才对本阶段可见。
# 基础镜像跟 latest stable tag(不 pin digest): 构建每次拿当前 debian:13-slim,
# 与其余工具链一样有意浮动, 见上文"版本策略"。
ARG BASE_IMAGE=debian:13-slim

FROM ${BASE_IMAGE}

ARG DSH_TAG=latest
ARG BUILD_VERSION=latest
ARG RUST_TOOLCHAIN=stable
ARG UV_VERSION=latest
ARG BUILD_GIT_SHA=unknown
ARG BUILD_GIT_REF=unknown
ARG USERNAME=dsh
ARG USER_UID=1000
ARG USER_GID=1000

LABEL org.opencontainers.image.title="DeepSeek Harness (dsh) container image" \
      org.opencontainers.image.description="Debian slim based image for the DeepSeek Harness Web UI, built from source at a pinned upstream tag" \
      org.opencontainers.image.source="https://github.com/niyueee/dsh-container" \
      org.opencontainers.image.version="${BUILD_VERSION}" \
      org.opencontainers.image.revision="${BUILD_GIT_SHA}" \
      org.opencontainers.image.ref.name="${BUILD_GIT_REF}"

# 基础环境变量
# 工具链归镜像(系统层), 卷只放可写缓存/数据/自装工具:
# RUSTUP_HOME(/opt/rust/rustup)指向工具链树, 运行期需要写入 —— rustup 的
# settings/tmp/downloads/toolchains 都要写; 构建时属主已设为 dsh,
# entrypoint 启动时兜底自愈(见 container/entrypoint.sh)。
# CARGO_HOME/PNPM_HOME 留在用户卷。
# PATH 镜像优先, 用户目录(含 PNPM_HOME 的自装全局包)垫底。
ENV DEBIAN_FRONTEND=noninteractive \
    SHELL=/bin/bash \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    RUSTUP_HOME=/opt/rust/rustup \
    CARGO_HOME=/home/dsh/.cargo \
    PNPM_HOME=/home/dsh/.local/share/pnpm \
    NPM_CONFIG_PREFIX=/home/dsh/.local
# PATH 镜像优先: 系统层真二进制在前, 用户自装工具(~/.local/bin、~/.cargo/bin、
# pnpm 全局 bin)垫底。PNPM_HOME 自身只是 pnpm 的 store 与 home, 可执行文件落在
# 它的 bin/ 子目录 —— 只写 $PNPM_HOME 会让 `pnpm add -g` 装出来的命令不在 PATH
# 里(pnpm 自己就报 "The configured global bin directory ... is not in PATH",
# 见 container/entrypoint.sh 与 dsh-web.sh 中同一条链路的同步)。
ENV PATH=/usr/local/sbin:/usr/local/bin:/home/dsh/.local/bin:/home/dsh/.cargo/bin:${PNPM_HOME}/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ---------------------------------------------------------------------------
# 1. 安装基础工具链、C/C++ 编译依赖、Caddy、嵌套 Podman 及 GitHub CLI 源。
#    后半段是 agent 高频 CLI 工具(ripgrep/fd/python3/zip/ssh/tmux/sqlite3/
#    编辑器/rsync/wget/tree/htop/tzdata/patch/git-lfs)与 podman 的 crun
#    运行时 —— 全部烘干进系统层, 容器内运行期再 apt install 只会落在可写层、
#    容器重建即丢(见 docs/deployment.md "内置工具")。
#    本镜像的运维面高度集中在网络栈(Caddy → dsh, 以及容器内嵌套 podman 的
#    slirp4netns 网络): 因此另外烘干一组诊断工具 —— dig/nc/socat/traceroute/
#    iperf3/nft(连通性、带宽与防火墙规则)、file/ncdu(对象与空间)、strace(三进程
#    互相拉扯时追踪 dsh-web/Caddy/dsh)、zstd/lz4/bc/moreutils/pv/uuid-runtime(数据处理)。
#    刻意**不**装 tcpdump/iftop/mtr: 容器 CapEff 无 CAP_NET_RAW(实测
#    0x201000=cap_net_admin,cap_sys_admin), 抓包套接字打不开, 装了也只会让
#    使用者以为能用。just/shellcheck 是开发工具(见 docs/deployment.md 同节)。
# ---------------------------------------------------------------------------
RUN apt-get -o Acquire::Retries=3 update && apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
    ca-certificates \
    curl \
    gnupg \
    git \
    build-essential \
    musl-tools \
    pkg-config \
    libssl-dev \
    sudo \
    jq \
    unzip \
    procps \
    caddy \
    podman \
    crun \
    fuse-overlayfs \
    uidmap \
    slirp4netns \
    iptables \
    nftables \
    ripgrep \
    fd-find \
    patch \
    python3 \
    python3-venv \
    python3-pip \
    python3-dev \
    zip \
    less \
    vim-tiny \
    nano \
    openssh-client \
    rsync \
    wget \
    iputils-ping \
    iproute2 \
    lsof \
    tree \
    htop \
    sqlite3 \
    tmux \
    tzdata \
    git-lfs \
    file \
    bind9-dnsutils \
    netcat-openbsd \
    socat \
    traceroute \
    iperf3 \
    strace \
    ncdu \
    zstd \
    lz4 \
    bc \
    moreutils \
    pv \
    uuid-runtime \
    xdg-user-dirs \
    just \
    shellcheck \
    && mkdir -p -m 755 /etc/apt/keyrings \
    && curl -fsSL --retry 3 --retry-delay 2 --retry-connrefused https://cli.github.com/packages/githubcli-archive-keyring.gpg \
         -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
         > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/* \
    && git lfs install --system \
    # Debian 的 fd-find 二进制叫 fdfind(与既有 fd 包冲突改名), 在系统层补一个
    # fd 真名 —— 镜像所有, agent/脚本按上游名字直接调用即可。
    && FD_BIN="$(command -v fdfind || command -v fd-find || true)" \
    && if [ -z "$FD_BIN" ]; then echo "fd binary (fdfind) missing after fd-find install" >&2; exit 1; fi \
    && ln -sfn "$FD_BIN" /usr/local/bin/fd \
    && fd --version

# ---------------------------------------------------------------------------
# 2. 创建 dsh 用户、免密 sudo 组、rootless Podman 映射;
#    /etc/bash.bashrc 追加 XDG_RUNTIME_DIR 兜底导出 —— docker exec 的交互
#    shell 不经过 entrypoint(那里已为 pid1 进程树 provision /run/user/$UID),
#    交互式 bash 自动导出同样默认值, 保证 podman 在 exec 会话里同样可用。
#    subuid/subgid 必须幂等: Debian 的 useradd 建用户时会自动分配从属 ID 区间,
#    再无条件 echo 一行会得到重复项 —— newuidmap 据此构造出重叠映射, 内核以
#    Invalid argument 拒绝写入 uid_map, rootless podman 连用户命名空间都建不了。
# ---------------------------------------------------------------------------
RUN groupadd --gid $USER_GID $USERNAME \
    && useradd --uid $USER_UID --gid $USER_GID -m -s /bin/bash $USERNAME \
    && usermod -aG sudo $USERNAME \
    && echo '%sudo ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/$USERNAME \
    && chmod 0440 /etc/sudoers.d/$USERNAME \
    && grep -q "^$USERNAME:100000:65536$" /etc/subuid || echo "$USERNAME:100000:65536" >> /etc/subuid \
    && grep -q "^$USERNAME:100000:65536$" /etc/subgid || echo "$USERNAME:100000:65536" >> /etc/subgid \
    && mkdir -p /home/dsh/.dsh /home/dsh/.cargo /home/dsh/.local/bin /home/dsh/.local/share/pnpm \
    && chown -R $USER_UID:$USER_GID /home/dsh/.dsh /home/dsh/.cargo /home/dsh/.local \
    && cat >> /etc/bash.bashrc <<'EOF'

# dsh-container: rootless podman 的 XDG_RUNTIME_DIR 兜底。容器无 login session,
# 该变量默认不设置, 而 rootless podman 运行期必须能写它(libpod 运行时状态)。
# pid1 进程树由 entrypoint provision /run/user/$UID; exec 的交互 shell 在这里
# 补同样的默认值(目录已存在才导出)。
if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$(id -u)" ]; then
  export XDG_RUNTIME_DIR="/run/user/$(id -u)"
fi
EOF

# ---------------------------------------------------------------------------
# 3. 配置嵌套 Podman
#    storage.conf: driver/graphroot/runroot/mount_program 四项全部写全。只要该
#    文件存在, podman 就不再套用编译内置的默认值, 缺项会直接变成故障:
#      - 缺 driver → 每次 podman 调用都告警 "The storage 'driver' option
#        should be set ... A driver was picked automatically";
#      - 缺 graphroot/runroot → rootful podman 加载配置即失败
#        "runroot must be set" (podman 5.4.2 实测)。
#    这两件事都与"是否钉死 driver"无关 —— 旧注释把 rootful 失败归因于钉
#    driver, 实测未钉 driver 时 rootful 同样失败(缺的是 runroot)。写全之后:
#    rootless 静默, 且照旧走自己的 XDG 路径(系统 graphroot/runroot 对 rootless
#    被忽略), 嵌套容器与出网均正常; rootful 也能加载配置并拉取镜像。
#    代价: driver 写死后失去静默降级到 vfs 的能力(宿主 overlay 各种形态全不
#    可用时会直接报错而非悄悄变慢); mount_program 仍覆盖"内核无 userns
#    overlay"那一档。
#    注意 rootful **运行**容器在本镜像依然不可用, 且与 storage.conf 无关:
#    crun 用 mknod 建设备节点, 而 CAP_MKNOD 不在容器 CapBnd 内(容器内无法
#    获取), 另需绕过 cgroup 命名空间的 no-internal-process 规则。启用它属于
#    宿主部署决定(docker run --cap-add=MKNOD), 见 docs/deployment.md 同节。
#    containers.conf: 默认 rootless 网络后端固定为 slirp4netns(镜像不装
#    pasta, 而 podman 5 首选 pasta, 缺失即报错); default_sysctls 清空 ——
#    Debian 默认的 net.ipv4.ping_group_range 写入在嵌套 rootless 容器里必然
#    失败(内层 /proc/sys 只读, crun 写 sysctl 失败即容器创建失败)。
# ---------------------------------------------------------------------------
RUN mkdir -p /etc/containers \
    && printf '[storage]\ndriver = "overlay"\ngraphroot = "/var/lib/containers/storage"\nrunroot = "/run/containers/storage"\n\n[storage.options]\nmount_program = "/usr/bin/fuse-overlayfs"\n' \
         > /etc/containers/storage.conf \
    && printf '[containers]\ndefault_sysctls = []\n\n[network]\ndefault_rootless_network_cmd = "slirp4netns"\n' \
         > /etc/containers/containers.conf \
    && echo '{"default": [{"type": "insecureAcceptAnything"}]}' > /etc/containers/policy.json

# ---------------------------------------------------------------------------
# 4. 安装 Node.js 24.x LTS(系统层)
# ---------------------------------------------------------------------------
RUN curl -fsSL --retry 3 --retry-delay 2 --retry-connrefused https://deb.nodesource.com/setup_24.x -o /tmp/node-setup.sh \
    && bash /tmp/node-setup.sh \
    && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/* /tmp/node-setup.sh

# ---------------------------------------------------------------------------
# 5. 安装 uv(系统层真二进制: 直接落 /usr/local/bin, 随镜像升级; 官方独立
#    安装脚本, 与 rustup 同模式)。UV_UNMANAGED_INSTALL 让脚本只落二进制、
#    不改 PATH/env 文件; astral.sh/uv/latest/install.sh 不存在(404),
#    latest 用默认 URL
# ---------------------------------------------------------------------------
RUN set -eux; \
    export UV_UNMANAGED_INSTALL=/usr/local/bin; \
    if [ "${UV_VERSION}" = "latest" ]; then \
      UV_URL="https://astral.sh/uv/install.sh"; \
    else \
      UV_URL="https://astral.sh/uv/${UV_VERSION}/install.sh"; \
    fi; \
    # astral.sh 的安装 URL 会 302 跳转, 必须带 -L 跟随, 否则存下的是 HTML 跳转页
    curl -sSfL --retry 3 --retry-delay 2 --proto '=https' --tlsv1.2 "$UV_URL" -o /tmp/uv-install.sh; \
    sh /tmp/uv-install.sh; \
    rm -f /tmp/uv-install.sh; \
    uv --version

# ---------------------------------------------------------------------------
# 6. 安装 Rust/cargo(系统层: 工具链树在 /opt/rust, rustup 代理 symlink 到
#    /usr/local/bin, 随镜像升级)。运行期 RUSTUP_HOME 指回 /opt/rust/rustup,
#    CARGO_HOME 重定向到用户卷(~/.cargo)承接 registry/cache 与
#    cargo install 自装工具 —— 工具链归镜像, 缓存/自装归用户。
#    rustup 运行期要写 RUSTUP_HOME(settings/tmp/downloads/toolchains), 因此
#    这里把属主交给 dsh: 容器重建后不会因镜像层的 root 属主而拒绝写入
#    (entrypoint 启动时还会兜底自愈)。
# ---------------------------------------------------------------------------
RUN set -eux; \
    export RUSTUP_HOME=/opt/rust/rustup CARGO_HOME=/opt/rust/cargo; \
    mkdir -p "$RUSTUP_HOME" "$CARGO_HOME"; \
    curl --proto '=https' --tlsv1.2 -sSf --retry 3 --retry-delay 2 https://sh.rustup.rs -o /tmp/rustup-init.sh; \
    sh /tmp/rustup-init.sh -y --profile minimal --no-modify-path --default-toolchain "${RUST_TOOLCHAIN}"; \
    # minimal profile 只带 rustc/std/cargo; 编程 agent 高频使用的
    # rustfmt/clippy 在构建期补齐 —— 否则运行期 rustup component add 会写
    # /opt/rust(系统层), 容器重建即丢。此时 rustup 代理只在 $CARGO_HOME/bin
    # (尚未 symlink 到 /usr/local/bin, 也不在本层 PATH 里), 必须显式路径调用
    "$CARGO_HOME/bin/rustup" component add rustfmt clippy; \
    for b in "$CARGO_HOME/bin/"*; do ln -sfn "$b" /usr/local/bin/; done; \
    rm -f /tmp/rustup-init.sh; \
    chown -R $USER_UID:$USER_GID "$RUSTUP_HOME"; \
    rustc --version; \
    cargo --version; \
    rustup --version

# ---------------------------------------------------------------------------
# 7. 入口、dsh web 守护/重启与容器适配插件
#    (插件 = 全部进程内适配逻辑的唯一维护点, 见 container/plugin/)
# ---------------------------------------------------------------------------
COPY container/entrypoint.sh /usr/local/bin/entrypoint
COPY container/dsh-web.sh /usr/local/bin/dsh-web
COPY container/dsh-restart.sh /usr/local/bin/dsh-restart
COPY container/healthcheck.sh /usr/local/bin/healthcheck
COPY container/plugin /opt/dsh-container-plugin
RUN chmod 755 /usr/local/bin/entrypoint /usr/local/bin/dsh-web /usr/local/bin/dsh-restart /usr/local/bin/healthcheck

# ---------------------------------------------------------------------------
# 8. 拉取 dsh 官方源码并切换到指定 tag(默认 latest = 官方最新 tag)
#    "最新"只有一条规则, 也只有一份实现: tests/semver.mjs 的 semver 排序键 ——
#    watcher(upstream-tag.yml)与发布守卫(newest-tag.mjs)用的是同一个模块,
#    构建期不再写第二套比较逻辑(旧实现用 git version sort 选 tag, 再把同一核心
#    的稳定版挑回来, 那是在补 git 排序与 semver 的差异)。
#    构建期不设版本下限: 旧 tag 能否用由 tests/smoke.sh 的契约门决定 —— 上游
#    最新 tag 契约漂移时, 失败形态是带诊断的 smoke 红, 而不是一句"版本太老"
#    (见 docs/upstream-contract.md)。
# ---------------------------------------------------------------------------
COPY tests/semver.mjs tests/newest-upstream.mjs /tmp/dsh-tags/
RUN set -eux; \
    # 网络抖动不该让整次 15 分钟构建失败: clone 重试三次。
    clone_ok=0; \
    for attempt in 1 2 3; do \
      if git clone --filter=blob:none --no-checkout https://github.com/deepseek-ai/deepseek-harness.git /opt/deepseek-harness; then \
        clone_ok=1; break; \
      fi; \
      echo "dsh clone failed (attempt $attempt); retrying" >&2; \
      rm -rf /opt/deepseek-harness; \
      sleep 5; \
    done; \
    [ "$clone_ok" = 1 ]; \
    cd /opt/deepseek-harness; \
    if [ "${DSH_TAG}" = "latest" ]; then \
      DSH_TAG="$(git tag --list 'dsh-v*' | node /tmp/dsh-tags/newest-upstream.mjs)"; \
      echo "resolved latest upstream dsh tag: $DSH_TAG"; \
    fi; \
    test -n "$DSH_TAG"; \
    git checkout "$DSH_TAG"; \
    git rev-parse HEAD; \
    rm -rf /tmp/dsh-tags

# ---------------------------------------------------------------------------
# 9. 安装 pnpm(系统层真二进制: npm 默认 prefix /usr/local, 随镜像升级;
#    版本仍从所构建 tag 的 packageManager 读取, 与 dsh 锁文件的契约一致)。
#    显式 --prefix 压过 ENV 里的 NPM_CONFIG_PREFIX(那是给运行期用户的)。
#    PNPM_HOME 留在用户卷, 只承接 pnpm store 与用户自装全局包
# ---------------------------------------------------------------------------
RUN set -eux; \
    PNPM_VERSION="$(node -p "require('/opt/deepseek-harness/package.json').packageManager.split('@')[1]")"; \
    npm install --global --prefix /usr/local --no-fund --no-audit "pnpm@$PNPM_VERSION"; \
    pnpm --version

# ---------------------------------------------------------------------------
# 10. 安装 yq(经 uv, 系统层: 与 uv/pnpm/cargo 同属"镜像持有的工具")
#     Debian 13 的 apt 只提供 Python 版 yq(3.4.3, 与 jq 语法不同), 因此走
#     uv tool: 落成 /opt/uv-tools/yq 下的独立 venv + /usr/local/bin/{yq,tomlq,xq}
#     软链。这个 venv 的解释器指向系统 /usr/bin(PyYAML 与 stdlib 自带依赖),
#     不依赖 ~/.local/share/uv 里 uv 托管的 Python, 因此运行期不碰用户卷。
#     注意它是 kislyuk 的 Python yq(4.x): **调用 /usr/bin/jq 完成 JSON 处理**,
#     所以 jq 是运行期硬依赖(镜像已装, 见第 1 步), `yq --version` 也会顺带
#     打印 jq 的版本行。
#     UV_TOOL_DIR 只在本构建步骤内设置, **不**进全局 ENV —— 否则运行期用户
#     自己 `uv tool install` 会去写 /opt 而撞权限。用户自装走默认
#     ~/.local/share/uv/tools(在卷上, 持久), 见 docs/deployment.md。
# ---------------------------------------------------------------------------
RUN set -eux; \
    export UV_TOOL_DIR=/opt/uv-tools \
           UV_TOOL_BIN_DIR=/usr/local/bin \
           UV_LINK_MODE=copy; \
    mkdir -p "$UV_TOOL_DIR"; \
    uv tool install yq; \
    test -x /usr/local/bin/yq; \
    yq --version

# ---------------------------------------------------------------------------
# 11. 从源码构建 dsh(系统层 /opt/deepseek-harness; 构建产物与镜像绑定)
#     产物后处理顺序固定: 抽图 -> minify -> 重写构建记录(详见文件头说明)。
#     esbuild 是构建期专用工具: 装进一次性前缀, 用完在同一层删除, 不进最终镜像。
# ---------------------------------------------------------------------------
RUN --mount=type=cache,target=/root/.pnpm-store,id=pnpm-store \
    set -eux; \
    export CI=true; \
    cd /opt/deepseek-harness; \
    pnpm install --frozen-lockfile --store-dir /root/.pnpm-store; \
    # Node 版本必须满足上游 package.json 的 engines(0.2.2-alpha.2 起是 >=24.9.0);
    # 不满足时 fail fast, 而不是让 dsh 在不受支持的运行时上带警告跑。
    node -e 'const semver=require("semver");const e=require("./package.json").engines?.node;if(e&&!semver.satisfies(process.version,e,{includePrerelease:true})){console.error("upstream dsh requires node "+e+", image has "+process.version);process.exit(1)}'; \
    pnpm run build:official; \
    # build:official 里的 native 门只跑 build:native-system --host-addon-only, 只编
    # Node-API 的 flock, **不产出** Landlock 的 static-musl 启动器; 缺它时 dsh 的
    # workspace-write 沙箱在本镜像里 fail-closed(bwrap 也没装), 用户会话需要这个
    # 启动器才能执行命令。
    # musl-gcc 由第 1 步的 musl-tools 提供, 产物落在 native/system/packages/linux-*/bin/。
    pnpm exec tsx native/system/scripts/build.ts; \
    ls native/system/packages/linux-*/bin/landlock-run >/dev/null; \
    npm install --global --prefix /tmp/dsh-build-tools --no-fund --no-audit esbuild@0.25.12; \
    node /opt/dsh-container-plugin/scripts/extract-inline-assets.js --root /opt/deepseek-harness; \
    node /opt/dsh-container-plugin/scripts/minify-client.mjs --root /opt/deepseek-harness --esbuild /tmp/dsh-build-tools/bin/esbuild; \
    node --disable-warning=ExperimentalWarning --experimental-strip-types \
      /opt/dsh-container-plugin/scripts/refresh-build-record.mjs /opt/deepseek-harness; \
    rm -rf /tmp/dsh-build-tools; \
    ln -sfn /opt/deepseek-harness/apps/cli/lib/bin.js /usr/local/bin/dsh; \
    chown -R dsh:dsh /opt/deepseek-harness; \
    mkdir -p /etc/dsh-container; \
    # latest 构建时 provenance 记真正 checkout 的 tag, 而不是字面量 "latest" ——
    # provenance 是镜像身份的记录(smoke 按 --expect-dsh-tag 校验), 不能写解析前的值。
    dsh_tag="${DSH_TAG}"; \
    if [ "$dsh_tag" = "latest" ]; then \
      dsh_tag="$(git -C /opt/deepseek-harness describe --exact-match --tags)"; \
    fi; \
    # -c 紧凑输出: 冒烟测试按 '"image":"ghcr.io/niyueee/dsh-container"' 精确 grep
    jq -cn --arg version "${BUILD_VERSION}" --arg dsh_tag "$dsh_tag" \
          --arg revision "${BUILD_GIT_SHA}" \
          --arg node "$(node --version)" --arg pnpm "$(pnpm --version)" \
          --arg rust "$(rustc --version | awk '{print $2}')" \
          --arg uv "$(uv --version | awk '{print $2}')" \
      '{schema:1,image:"ghcr.io/niyueee/dsh-container",version:$version,dsh_tag:$dsh_tag,revision:$revision,tools:{node:$node,pnpm:$pnpm,rust:$rust,uv:$uv}}' \
      > /etc/dsh-container/provenance.json; \
    chmod 0444 /etc/dsh-container/provenance.json; \
    cat /etc/dsh-container/provenance.json; \
    dsh --version

# ---------------------------------------------------------------------------
# 12. 预热 apt 包索引: 最终镜像保留一份最新 /var/lib/apt/lists, 容器内开箱
#     即可 apt install, 无需先手动 apt-get update。前面各步骤用完即清是为了
#     压缩中间层; 这里的索引属于系统层, 随镜像升级重置(索引会随镜像变旧,
#     过期时容器内先 sudo apt-get update 再装, 见 docs/build.md)
# ---------------------------------------------------------------------------
RUN apt-get update

# ---------------------------------------------------------------------------
# 13. 运行配置
# ---------------------------------------------------------------------------
WORKDIR /home/dsh
EXPOSE 3081

# 容器内 podman(rootless): 走标准 rootless 流程(unshare + setuid newuidmap,
# 前提是 subuid/subgid 各自只有一行 dsh 区间, 见上文步骤 2), 因此绝不能
# 导出 _CONTAINERS_USERNS_CONFIGURED —— podman 5.x 下它让内层 podman 跳过
# userns 创建, 而 makeRuntime 仍按 euid!=0 走 needsUserns 分支: store 与
# network 后端从不初始化, 之后每条命令都是 nil 解引用 panic(实测 5.4.2;
# 该变量早年为绕开 newuidmap 失败而加, 而失败的真正原因是 subuid 重复行)。
# XDG_RUNTIME_DIR 由 entrypoint provision /run/user/$UID(以及 /etc/bash.bashrc
# 给 exec shell 兜底), 不进 ENV 是因为它依赖运行期 uid。宿主侧还需的
# /dev/fuse、/dev/net/tun、unmask /proc 等条件见 docs/deployment.md
# "In-container podman"。

# Caddy 在 0.0.0.0:3081 保留 Host/Origin 原样转发到 dsh 的 127.0.0.1:$DSH_WEB_PORT;
# healthcheck 同时要求 dsh 和代理返回预期的未登录状态(dsh 401; Caddy 302,
# 配置 basic auth 时 401), 而不是只看 TCP 可连接。内部端口由脚本从 pid1
# 环境的 DSH_WEB_PORT 读取(entrypoint 解析 --port 后写入), 兜底 3080。
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
    CMD /usr/local/bin/healthcheck

USER dsh
ENTRYPOINT ["entrypoint"]
