# GenOffice Kubernetes MCP 服务化部署方案

## 1. 方案概述

本方案将 GenOffice 封装为运行在 Kubernetes（K8s）中的长驻 Pod，通过内置的 **Streamable HTTP MCP Server**（`genoffice mcp --http`）对外提供 Office 文档（`.docx` / `.xlsx` / `.pptx` / `.pdf` / `.whiteboard`）的生成、编辑、读取、审计与渲染能力。

### 1.1 架构职责划分

```mermaid
flowchart LR
    A["业务 Agent<br/>(配置 LLM API + 自有生图/搜索工具)"] -->|"1. MCP Streamable HTTP (/mcp)<br/>2. 文件上传/下载 (/files)<br/>Header: Authorization + X-Task-Id"| B["K8s Ingress / Service<br/>(多副本时按 X-Task-Id 一致性哈希)"]
    B --> C["GenOffice Pod"]
    subgraph C["GenOffice Pod"]
        D["genoffice mcp --http 3000<br/>(常驻轻量 Node 进程)"]
        E["Xvfb :99<br/>(常驻虚拟显示)"]
        F["Electron --headless-export<br/>(按需拉起，渲染完即退出)"]
        G["本地引擎与工具<br/>docx/pptx/xlsx-sidecar/pdfium.wasm"]
        D --> G
        D -.->|"render / slides_render / 转 PDF"| F
        F -.-> E
    end
```

- **业务 Agent 侧**：持有 LLM API 与自有生图/搜索工具，负责内容规划、文案撰写、大纲与页面 spec 生成、查看渲染 PNG 进行视觉验收。
- **GenOffice Pod 侧**：**不需要配置任何 LLM API**，作为纯确定性执行引擎，负责构建 Office 文件、字体度量与自动排版、Excel 公式重算、PPT 几何审计，以及按需拉起 Electron 渲染 PDF/PNG。

### 1.2 为什么选 CLI 内置的 `genoffice mcp --http`？

- 仓库中存在两套 MCP 实现：
  - `apps/shell/src/main/mcp/mcp-server.ts`：强绑定本地 Electron GUI 窗口与 `127.0.0.1`，不适合服务端容器化。
  - `packages/cli/src/mcp/http.ts`（`genoffice mcp --http`）：专为跨机器/远程调用设计，**无需修改业务源码**即可直接使用，原生提供：
    - Streamable HTTP 协议（`POST/GET/DELETE /mcp`）
    - 健康检查接口（`GET /health`）
    - Bearer Token 鉴权（`--token` / `GENOFFICE_MCP_TOKEN`）
    - 反向代理头识别（`GENOFFICE_TRUST_PROXY_HEADERS=1`）
    - 远程文件上传下载闭环（`PUT /files/<name>`、`GET /files/<id>/<name>`，单文件上限 256MB，≤2MB 输出自动内联 base64，其余返回 `output_url`）
    - 按 MCP Session 隔离的临时目录与默认路径沙箱（`GENOFFICE_ALLOWED_ROOTS`）

---

## 2. Office / PPT 设计系统与 Agent 协作机制

### 2.1 内置设计系统（无需重复造轮子）

GenOffice 已将 Office（尤其是 PPT）的设计规范与质检引擎内置在服务端（核心代码在 `packages/pipelines/src/slides/`），并通过 MCP 自动暴露给调用方 Agent：

1. **握手指令（`instructions`）**：MCP `initialize` 阶段自动向 Agent 下发推荐工作流（短 PPT 用 `create_pptx`；正式长 PPT 走分阶段 `deck_*` 闭环）。
2. **设计指南（`guide` 工具与 `genoffice://guide/*` 资源）**：
   - `guide("slides", "design")` / `genoffice://guide/slides/design`：PPT 视觉与排版设计规范
   - `guide("slides", "spec")` / `genoffice://guide/slides/spec`：大纲与单页布局 JSON 规范
   - `guide("docs")` / `guide("sheets")` / `guide("whiteboard")`：Word（含受限 HTML 规范）、Excel DSL、白板规范
3. **PPT 分阶段设计 + 视觉验收闭环**：
   - `deck_start`：提交 `style.json`（配色/字体/字号/卡片样式）和 `outline.json`，自动按规划规则校验。
   - `deck_page`：逐页生成并立即在服务端试构建 + 几何/配色审计，返回具体 `fix` 建议；改坏的页面不会覆盖旧版本。
   - `deck_build`：装配完整 `.pptx`。
   - `slides_render` + `slides_audit`：渲染每页 PNG（支持 `grid=true` 生成整套拼图省多模态 Token）供 Agent 视觉检查，同时做程序化几何审查（越界、重叠、文字溢出、图片拉伸）。
   - `deck_replace`：针对有问题的单页返工。

> 可选增强：可将仓库自带的 `skills/genoffice/SKILL.md` 作为 Skill 或 System Prompt 片段注入你的 Agent，进一步提升稳定性。

### 2.2 与 Agent 自有生图/搜索工具防冲突（零改源码）

GenOffice MCP 默认会注册 4 个云端辅助工具：`image`、`media`、`search`、`deck_images`（它们在工具元数据中均标记了 `annotations.openWorldHint = true`）。

为避免 Agent 误调 GenOffice 未配置的生图工具：
1. **在 Agent 的 MCP Client 侧做工具过滤**：读取 `tools/list` 后，过滤掉 `image`、`media`、`search`、`deck_images`（或统一过滤 `annotations.openWorldHint === true` 的工具）。
2. **在 Agent System Prompt 中补充衔接规则**：
   - 需要配图/生图时，统一调用 Agent 自身的生图工具；
   - 将生成的图片通过公网/内网可达的 `http(s)` URL，或先调用 `PUT /files/<name>` 上传到 GenOffice Pod 拿到的 URL，直接填入 `deck_page` / `slides_apply` / `docs_apply` 的图片参数中。

---

## 3. Docker 镜像构建方案（全功能版，支持 PNG/PDF 渲染）

### 3.1 容器化关键卡点与零改代码解法

`slides_render`、`render`、`convert --to pdf` 会通过 `packages/cli/src/formats/app-export.ts` 拉起 Electron 的 `--headless-export` 模式。在非特权 K8s Pod 中直接运行会遇到两个问题：
1. 缺少 X11 显示环境（需要常驻 `Xvfb`）；
2. `app-export.ts` 未传 `--no-sandbox`、`--disable-gpu`、`--disable-dev-shm-usage`，Chromium setuid sandbox 在容器中会直接报错。

**解法（无需改源码）**：
- 通过环境变量 `GENOFFICE_APP_BIN` 指向一个 wrapper 脚本，自动注入容器必需的 Chromium 参数；
- 入口脚本后台常驻 `Xvfb :99`，前台启动 `genoffice mcp --http 3000 --host 0.0.0.0`。

> **资源特性**：平时只有轻量的 Node MCP 进程在运行；仅在调用 `slides_render` / `render` / 转 PDF 的几秒钟内按需拉起 Electron，导出完成后自动退出释放内存。

### 3.2 配套脚本与 Dockerfile

建议在仓库中新建目录（例如 `deploy/k8s-mcp/`），放入以下 3 个文件：

#### 文件 1：`genoffice-electron-wrap`
```bash
#!/usr/bin/env bash
set -euo pipefail
exec /opt/GenOffice/genoffice \
  --no-sandbox \
  --disable-gpu \
  --disable-dev-shm-usage \
  "$@"
```

#### 文件 2：`mcp-entrypoint.sh`
```bash
#!/usr/bin/env bash
set -euo pipefail

PORT="${GENOFFICE_MCP_PORT:-3000}"
HOST="${GENOFFICE_MCP_HOST:-0.0.0.0}"

# 启动常驻虚拟显示，供按需拉起的 Electron --headless-export 使用
if [ "${GENOFFICE_XVFB:-1}" = "1" ] && [ -z "${DISPLAY:-}" ]; then
  Xvfb :99 -screen 0 1920x1080x24 -nolisten tcp >/dev/null 2>&1 &
  XVFB_PID=$!
  export DISPLAY=:99
  for _ in $(seq 1 50); do
    [ -S /tmp/.X11-unix/X99 ] && break
    sleep 0.1
  done
  if [ ! -S /tmp/.X11-unix/X99 ]; then
    echo "mcp-entrypoint: Xvfb failed to start on :99" >&2
    exit 1
  fi
  trap 'kill "$XVFB_PID" 2>/dev/null || true' EXIT INT TERM
fi

EXTRA_ARGS=()
if [ "${GENOFFICE_MCP_COMPACT_SCHEMAS:-0}" = "1" ]; then
  EXTRA_ARGS+=(--compact-schemas)
fi

exec /opt/GenOffice/resources/cli/genoffice mcp \
  --http "$PORT" \
  --host "$HOST" \
  "${EXTRA_ARGS[@]}"
```

#### 文件 3：`Dockerfile`
```dockerfile
# 基于官方 Release .deb 构建全功能 MCP 服务镜像（含 Electron + Xvfb 渲染能力）
# 构建命令（Apple Silicon Mac 需加 --platform linux/amd64）：
#   docker build --platform linux/amd64 -t genoffice-mcp:0.11.0 deploy/k8s-mcp

FROM debian:bookworm-slim

ARG GENOFFICE_VERSION=0.11.0
ARG GENOFFICE_DEB_SHA256=a59241bd30dcee12314990f7d438ec2bc4a5e93c5c1c242b203361529dc44c29

# 1. 安装官方 Release deb（内置 Electron、CLI bundle、xlsx-sidecar、pdfium.wasm）
RUN apt-get update \
  && apt-get install -y --no-install-recommends curl ca-certificates \
  && curl -fsSL -o /tmp/genoffice.deb \
       "https://github.com/genspark-ai/genoffice/releases/download/v${GENOFFICE_VERSION}/genoffice_${GENOFFICE_VERSION}_amd64.deb" \
  && echo "${GENOFFICE_DEB_SHA256}  /tmp/genoffice.deb" | sha256sum -c - \
  && apt-get install -y --no-install-recommends /tmp/genoffice.deb \
  && rm -f /tmp/genoffice.deb \
  && apt-get purge -y curl \
  && apt-get autoremove -y \
  && rm -rf /var/lib/apt/lists/*

# 2. 安装 Xvfb、CJK/基础/Emoji 字体及 Chromium 缺失运行库
RUN apt-get update \
  && apt-get install -y --no-install-recommends \
       xvfb \
       fonts-noto-cjk \
       fonts-noto-core \
       fonts-noto-color-emoji \
       libgbm1 \
       libasound2 \
       libxkbcommon0 \
  && rm -rf /var/lib/apt/lists/*

# 3. 禁用应用内自动更新
RUN rm -f /opt/GenOffice/resources/app-update.yml

# 4. 非 root 用户运行
RUN useradd -u 1000 -m genoffice

COPY --chmod=755 genoffice-electron-wrap /usr/local/bin/genoffice-electron-wrap
COPY --chmod=755 mcp-entrypoint.sh /usr/local/bin/mcp-entrypoint.sh

USER genoffice

ENV GENOFFICE_APP_BIN=/usr/local/bin/genoffice-electron-wrap \
    GENOFFICE_MCP_PORT=3000 \
    GENOFFICE_MCP_HOST=0.0.0.0 \
    GENOFFICE_TRUST_PROXY_HEADERS=1 \
    GENOFFICE_AUDIT_LOG=off

EXPOSE 3000

ENTRYPOINT ["/usr/local/bin/mcp-entrypoint.sh"]
```

> **若需使用本地最新源码或部署到 ARM64 节点**：
> 在目标架构 Linux 环境中执行 `npm run dist:linux` 生成 `.deb` 后，将 Dockerfile 中 `curl` 下载 `.deb` 的步骤替换为 `COPY genoffice_*.deb /tmp/genoffice.deb` 即可，其余步骤完全一致。

### 3.3 本地构建与冒烟验证

```bash
# 构建镜像
docker build --platform linux/amd64 -t genoffice-mcp:0.11.0 deploy/k8s-mcp

# 本地启动测试
docker run --rm -p 3000:3000 \
  -e GENOFFICE_MCP_TOKEN=dev-secret \
  genoffice-mcp:0.11.0

# 1) 检查健康接口
curl -s http://127.0.0.1:3000/health

# 2) 检查 MCP initialize 握手
curl -i -X POST http://127.0.0.1:3000/mcp \
  -H "Authorization: Bearer dev-secret" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"smoke","version":"1.0"}}}'
```

---

## 4. Kubernetes 部署清单

### 4.1 Secret + Deployment + Service

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: genoffice-mcp-secret
  namespace: default
type: Opaque
stringData:
  mcp-token: "replace-with-strong-random-token"
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: genoffice-mcp
  namespace: default
spec:
  # 起步建议单副本；多副本需配合下方 Ingress 会话粘性
  replicas: 1
  selector:
    matchLabels:
      app: genoffice-mcp
  template:
    metadata:
      labels:
        app: genoffice-mcp
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        fsGroup: 1000
      containers:
        - name: genoffice-mcp
          image: your-registry/genoffice-mcp:0.11.0
          imagePullPolicy: IfNotPresent
          ports:
            - name: http
              containerPort: 3000
          env:
            - name: GENOFFICE_MCP_TOKEN
              valueFrom:
                secretKeyRef:
                  name: genoffice-mcp-secret
                  key: mcp-token
            - name: GENOFFICE_TRUST_PROXY_HEADERS
              value: "1"
            - name: GENOFFICE_AUDIT_LOG
              value: "off"
            - name: TMPDIR
              value: "/tmp"
          resources:
            requests:
              cpu: "500m"
              memory: "1Gi"
            limits:
              cpu: "2"
              memory: "4Gi"
          readinessProbe:
            httpGet:
              path: /health
              port: http
            initialDelaySeconds: 5
            periodSeconds: 10
          livenessProbe:
            httpGet:
              path: /health
              port: http
            initialDelaySeconds: 15
            periodSeconds: 20
          volumeMounts:
            - name: tmp-storage
              mountPath: /tmp
            # 可选：挂载企业自定义字体
            # - name: custom-fonts
            #   mountPath: /usr/local/share/fonts/custom
            #   readOnly: true
      volumes:
        - name: tmp-storage
          emptyDir:
            sizeLimit: 10Gi
---
apiVersion: v1
kind: Service
metadata:
  name: genoffice-mcp
  namespace: default
spec:
  type: ClusterIP
  selector:
    app: genoffice-mcp
  ports:
    - name: http
      port: 80
      targetPort: http
```

### 4.2 多副本场景：Ingress 会话粘性配置

**为什么多副本必须配粘性？**
即使两次业务任务完全无关，**单次任务内部**也会有多个连续请求：
1. MCP Streamable HTTP 的 `initialize` → `tools/call` 依赖单 Pod 内存中的 `Mcp-Session-Id`；
2. 上传文件（`PUT /files`）、PPT 分步构建（`deck_start` → `deck_page` → `deck_build` → `slides_render`）以及下载结果（`GET /files/<id>`）均依赖单 Pod `/tmp` 下的会话目录。

如果仅按 `Mcp-Session-Id` 路由，无法覆盖不带该 Header 的 `/files` 上传下载请求。**推荐做法**：由 Agent 在单次任务的所有请求（`/mcp` 和 `/files`）中统一携带自定义 Header（如 `X-Task-Id`），在 Nginx Ingress 中按该 Header 做一致性哈希：

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: genoffice-mcp
  namespace: default
  annotations:
    # 按单次任务的 X-Task-Id 做一致性哈希：同任务落同一 Pod，不同任务均匀分散
    nginx.ingress.kubernetes.io/upstream-hash-by: "$http_x_task_id"
    # 允许大文件上传（与 GenOffice 的 256MB 上限对齐）
    nginx.ingress.kubernetes.io/proxy-body-size: "256m"
    # Electron 渲染与长耗时导出需要放宽读取超时
    nginx.ingress.kubernetes.io/proxy-read-timeout: "300"
    nginx.ingress.kubernetes.io/proxy-send-timeout: "300"
spec:
  ingressClassName: nginx
  rules:
    - host: genoffice-mcp.internal.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: genoffice-mcp
                port:
                  number: 80
```

---

## 5. 生产运维注意事项与演进建议

| 维度 | 注意事项与建议 |
| :--- | :--- |
| **会话与临时盘容量** | `http.ts` 内存会话上限 `MAX_SESSIONS = 100`，`FileStore` 默认 1 小时 TTL 自动清理；务必给 `/tmp` 挂载独立 `emptyDir`（如 `10Gi`）防止打满节点根盘。 |
| **内存与并发控制** | 每次 `slides_render` / 转 PDF 会临时起一个 Electron 进程，建议单 Pod 内存 limit 不低于 `4Gi`；高并发渲染建议通过多副本 + `X-Task-Id` 哈希横向扩容。 |
| **字体一致性** | 默认镜像已含 Noto CJK / Core / Emoji；如企业模板依赖微软雅黑、思源黑体或定制字体，通过 PVC/ConfigMap 挂到 `/usr/local/share/fonts/` 并确保 `fc-cache` 可见。 |
| **网络安全** | 必须配置强 `GENOFFICE_MCP_TOKEN`；由于 Pod 无需调用外部 LLM API，可通过 K8s `NetworkPolicy` 限制 Pod 出站仅访问可信内网图片源（或完全禁止公网出站）。 |
| **未来完全无状态演进** | 若后续需要不依赖粘性会话的跨 Pod 共享文件，只需将 `packages/cli/src/mcp/files.ts` 中的本地 `FileStore` 替换为 S3/OSS 对象存储，并将 MCP Session 状态外置。 |
