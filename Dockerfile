# 阶段一：构建前端（React + Vite + Monaco）
FROM node:20-alpine AS front
WORKDIR /app
COPY web/package.json ./
RUN npm install
COPY web/ .
RUN npm run build

# 阶段二：编译后端（需要阶段一产出的 web/dist 供 go:embed）
FROM golang:1.25-alpine AS build
WORKDIR /src
COPY go.mod ./
COPY --from=front /app/dist web/dist
COPY embed.go ./
COPY content content
COPY examples examples
COPY cmd cmd
COPY internal internal
RUN CGO_ENABLED=0 go build -o /out/bkcc-server ./cmd/server

# 阶段三：只提取 Go toolchain（供进程内沙箱编译 Go 示例），不把它用作运行基础镜像。
FROM golang:1.25-bookworm AS gotool

# 阶段四：运行镜像
# 基础镜像换成同样 glibc 的 python slim，省掉 golang:bookworm（~1GB）里用不上的
# gcc/git/开发栈等发行版内容，只保留必需的 /usr/local/go + /opt/venv（Python/qiskit）。
# 注意仍须用 glibc 而非 alpine(musl)：qiskit-aer 含 C++ 扩展，alpine 无可用 wheel。
FROM python:3.12-slim-bookworm
WORKDIR /app
COPY requirements.txt ./

COPY --from=gotool /usr/local/go /usr/local/go
COPY --from=build /out/bkcc-server /usr/local/bin/bkcc-server

# qiskit-aer 的 manylinux wheel 在运行期链接 libgomp（OpenMP），slim 镜像需显式安装；
# git 供 Go 沙箱拉取外部模块，与原 golang 基础镜像行为保持一致。
# Python 装进 /opt/venv，exec 沙箱用 PATH 中的 python3 解析到它。
RUN apt-get update \
 && apt-get install -y --no-install-recommends libgomp1 git \
 && python3 -m venv /opt/venv \
 && /opt/venv/bin/pip install --no-cache-dir -r requirements.txt \
 && rm -rf /var/lib/apt/lists/*

# CGO_ENABLED=0：运行镜像不带 gcc，Go 沙箱一律纯静态编译（与后端二进制一致）。
# GOTOOLCHAIN=local：禁止 go 工具链在运行时自动联网下载换版。
ENV GOROOT=/usr/local/go \
    CGO_ENABLED=0 \
    GOTOOLCHAIN=local \
    PATH="/opt/venv/bin:/usr/local/go/bin:${PATH}"

# 以非 root 身份运行。
# 沙箱(exec)需要可写且可"执行"的工作区（注意：tmpfs/noexec 挂载点无法运行二进制），
# 因此统一放到 overlay 文件系统的 /workspace 下。
RUN groupadd -g 10001 appuser \
 && useradd -u 10001 -g appuser -m -s /usr/sbin/nologin appuser \
 && mkdir -p /workspace/tmp /workspace/gocache /workspace/gomodcache \
 && chown -R appuser:appuser /workspace
ENV HOME=/workspace \
    TMPDIR=/workspace/tmp \
    GOCACHE=/workspace/gocache \
    GOMODCACHE=/workspace/gomodcache \
    PIP_NO_CACHE_DIR=1

USER appuser
EXPOSE 8080
ENTRYPOINT ["bkcc-server"]
CMD ["-addr", ":8080"]