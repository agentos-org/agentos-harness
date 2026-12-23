# Harness 云端打包与部署

本文以 ARM64 为例。构建镜像仅基于 `node:24.22.3-trixie-slim`，由 Docker 按目标架构选择对应版本。

## 1. 准备源码和引擎

在干净的 Harness 检出目录执行。正式打包会检查未提交修改和未跟踪文件。

```bash
git submodule update --init --recursive
```

云端打包按目标架构将 Codex app-server、Codex Relay 和 DeepSeek 缓存在 `build/engine-cache/<目标平台>/`。每次按组件检查子模块提交、平台和文件 SHA256，命中就复用，缺失或校验失败时在容器内从源码重建并更新缓存。首次构建需要联网下载依赖，不需要手动拉取 Git LFS 引擎包。三个引擎必须全部打入发布包。

## 2. 构建发布包

`tool/build_cloud_bundle.sh` 会启动 Linux 构建容器、调用 `build_agentos_bundle.sh` 并输出 `build/agentos-harness-linux-arm64.tar.gz`。Mac 和 Linux 构建机使用同一个入口。

```bash
bash tool/build_cloud_bundle.sh linux-arm64
```

x86-64 服务器使用 `bash tool/build_cloud_bundle.sh linux-x64`。

## 3. 用 Docker Compose 部署

将 `deploy/cloud/` 目录复制到服务器，再将与服务器架构匹配的发布包放到同一目录。启动脚本、发布包和数据通过目录挂载，容器每次启动时从挂载的 `config/harness.env` 读取环境变量。 [Compose 配置](deploy/cloud/compose.yaml) · [启动脚本](deploy/cloud/config/start-harness.sh)

### 首次启动

```bash
mkdir -p release data/{agentos,codex,deepseek}
tar -xzf agentos-harness-linux-arm64.tar.gz -C release
```

> **网络说明**：Harness 服务无需对公网开放。与 AgentOS Server 部署在同一局域网时，确保 AgentOS Server 能通过内网访问 Harness 的 `9540` 端口，并将 `HARNESS_CLOUD_AGENTOS_SERVER_URL` 配置为 Harness 容器可访问的 AgentOS Server 局域网地址，例如 `http://192.168.1.10:8888/agentos-server`。

首次部署时生成 `config/harness.env`。每行使用 `KEY=value`，值按原样读取。将 `HARNESS_CLOUD_AGENTOS_SERVER_URL` 改为容器可访问的 AgentOS Server 基础地址，保留服务前缀（如 `/agentos-server`）。Harness 会自动拼接 ModelKit 和 ToolKit 路径。容器里的 `127.0.0.1` 指向容器自身。

```bash
(
  umask 077
  printf 'HARNESS_UID=%s\n' "$(id -u)"
  printf 'HARNESS_GID=%s\n' "$(id -g)"
  printf 'HARNESS_BEARER_TOKEN=%s\n' "$(openssl rand -hex 32)"
  printf 'HARNESS_CLOUD_SERVICE_TOKEN=%s\n' "$(openssl rand -hex 32)"
  printf '%s\n' 'HARNESS_CLOUD_AGENTOS_SERVER_URL=http://agentos-server:8888/agentos-server'
) > config/harness.env
```

一个容器运行三个 Harness 进程。Docker 使用默认网络，只向宿主机发布 AgentOS 的 `9540` 端口。Codex 和 DeepSeek 分别监听容器内的 `127.0.0.1:9541` 和 `127.0.0.1:9542`。三个进程共用 `data/shared/` 保存会话历史和任务状态，各自保留独立的运行目录。更新到共享存储配置后会从空的 `data/shared/` 开始。任一进程退出时，容器会停止其余进程并由 Docker 重启。

```bash
docker compose up -d
```

### 可选的 OSS 文件存储

默认使用原来的本地文件目录。配置下面五项后，Web Host 会使用阿里云 OSS 保存会话和检查点、会话索引、引擎绑定、运行租约以及 Harness 设置。图片仍保存在会话 JSONL 中。SQLite、模型和工具回执以及进程锁仍使用挂载的本地数据目录。

在云端部署的 `config/harness.env` 中填写，Desktop 则在启动 Harness 的进程环境中填写：

~~~dotenv
HARNESS_OSS_ENDPOINT=https://oss-cn-hangzhou.aliyuncs.com
HARNESS_OSS_REGION=cn-hangzhou
HARNESS_OSS_BUCKET=your-private-bucket
HARNESS_OSS_ACCESS_KEY_ID=your-access-key-id
HARNESS_OSS_ACCESS_KEY_SECRET=your-access-key-secret
HARNESS_OSS_PREFIX=harness/your-deployment
~~~

`HARNESS_OSS_PREFIX` 默认是 `harness`。不同部署使用不同前缀。同一部署的三个进程必须共享本地数据目录并使用同一前缀。使用临时凭据时同时填写 `HARNESS_OSS_SECURITY_TOKEN`。OSS 凭据需要对该前缀列举、读取、写入和删除对象的权限。

首次启动前确定使用本地文件还是 OSS，后续启动沿用同一配置。Harness 只读写选定的介质。OSS 配置不完整或访问失败时会报错。

### 更新发布包

解压新包，用其中的 `agentos-bundle/` 整体替换部署目录下的 `release/agentos-bundle/`，然后重启容器。

```bash
docker compose restart harness
```

修改 `config/harness.env` 或 `config/start-harness.sh` 后执行 `docker compose restart harness`。若使用旧版部署文件，先把原来的 `harness.env` 移到 `config/harness.env`，再执行一次 `docker compose up -d` 更新容器配置。容器重建时会重新安装依赖。

## 4. 检查 Harness 容器

```bash
docker compose ps -a
docker compose logs --tail=100 harness
docker compose top harness
```
