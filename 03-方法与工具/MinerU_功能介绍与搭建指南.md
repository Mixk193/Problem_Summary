# MinerU 功能介绍与搭建指南

> 适用版本：MinerU 4.x（截至 2026-12-01，PyPI 最新稳定版为 4.2.3）
> 官方文档：<https://opendatalab.github.io/MinerU/zh/> ｜ GitHub：<https://github.com/opendatalab/MinerU>

---

## 一、MinerU 是什么

MinerU 是由 OpenDataLab（上海人工智能实验室）开源的高质量文档解析工具，用于将 PDF、图片和各类办公文档转换为 **Markdown 与结构化数据**，广泛用于大模型训练语料清洗、RAG 知识库预处理、文档阅读与检索等场景。

需要注意：MinerU 是文档解析工具，**不是** RAG 框架、向量数据库或"与文档对话"应用；它负责把文档变成干净、可被下游程序使用的结构化内容。

相关资源：

- 在线体验：<https://www.modelscope.cn/studios/OpenDataLab/MinerU>
- 技术报告：MinerU（arXiv:2409.18839）、MinerU2.5（arXiv:2509.22186）、MinerU2.5 Pro（arXiv:2604.04771）
- 开源协议：见仓库 LICENSE.md

---

## 二、核心功能

### 2.1 多格式输入

| 类型 | 支持扩展名 | 说明 |
|---|---|---|
| PDF | `.pdf` | 含扫描版 PDF、学术论文 |
| 图片 | `.png` `.jpg` `.jpeg` `.webp` `.gif` `.bmp` `.tiff` `.jp2` | 自动 OCR |
| Word | `.doc` `.docx` | 本地 Flash 原生解析 |
| PowerPoint | `.ppt` `.pptx` | 本地 Flash 原生解析 |
| Excel | `.xls` `.xlsx` | 本地 Flash 原生解析 |
| 富文本 | `.rtf` | 本地 Flash 原生解析 |
| OpenDocument | `.odt` `.ods` `.odp` | 本地 Flash 原生解析 |
| EPUB | `.epub` | 按 OPF spine 顺序整体解析，保留内部链接 |
| OFD | `.ofd` | 本地 Flash 原生解析 |
| 网页 | `.html` `.htm` `.shtml` `.mhtml` `.mht` | MHTML 按整份文档解析 |
| 表格文本 | `.csv` `.tsv` | 本地 Flash 原生解析 |

> 纯文本（`.txt` `.md` `.rst` `.tex`）不进入解析流程，可直接读取。

PDF 与图片支持全部四档解析；Office、OpenDocument、RTF、EPUB、OFD、HTML/MHTML、CSV/TSV 固定走本地 Flash 原生解析，不依赖模型。

### 2.2 四档解析质量（Tier）

| 档位 | 主要用途 | 本地执行方式 |
|---|---|---|
| `flash` | 快速预览、索引、原生文档解析 | 原生 PDF 文本抽取 / 办公文档解析；扫描 PDF 与图片使用 Flash OCR |
| `basic` | 基础 OCR、公式与表格解析 | ONNX 或 Torch 小模型，不需要本地 VLM |
| `standard` | 复杂版面与高质量解析（PDF 默认档位） | 小模型 + VLM |
| `advanced` | 更高质量需求 | 与 Standard 共用模型，投入更多推理计算 |

选档建议：

- 只需要文本内容、追求速度 → `flash`
- 普通扫描件、公式表格要求一般、只有 CPU → `basic`
- 论文、报告、复杂多栏排版、追求质量 → `standard`（推荐默认）
- 对公式/表格/阅读顺序要求极高 → `advanced`

> Advanced 与 Standard 共用同一套模型，无需额外下载 Advanced 权重；它只是投入更多推理计算。

### 2.3 解析能力

- **版面分析**：识别标题、正文、列表、图片、表格、公式等版面元素，还原正确阅读顺序
- **OCR**：支持扫描 PDF 与图片文字识别，可显式选择 `--ocr-mode txt|ocr`
- **表格识别**：复杂表格结构还原，支持跨页表格合并（规则 + LLM 辅助单元格续接）
- **公式识别**：行内/独立公式转 LaTeX
- **图片抽取**：导出文档中的图片资源，结果 ZIP 中按页码命名
- **结构化语义**：Flash 原生解析利用 `Tagged PDF` / `PDF/UA` 结构语义提升阅读顺序与内容准确度（4.2 增强）
- **多页/整本文档处理**：支持整本 PDF 解析与按页续读

### 2.4 多种输出格式

一套文档模型可渲染为 9 种目标格式：

Markdown、HTML、LaTeX、DOCX、EPUB、PDF、Structured Content、Content List V1、Content List V2。

不同入口支持的输出子集不同：

| 入口 | 输出 |
|---|---|
| `mineru-kit parse` | Markdown、Middle JSON、ZIP |
| `mineru parse` | Markdown；`--json` 返回含状态、内容、定位符的命令响应 |
| V1 Tasks / file-parse API | `default`（Markdown + Middle JSON + Structured Content + 图片 的 ZIP）、`docx`、`html`、`latex`，可组合 |
| WebUI 下载 | Markdown ZIP、JSON ZIP、HTML、DOCX、LaTeX ZIP、EPUB、PDF |

### 2.5 多种使用方式

| 方式 | 入口 | 适用场景 |
|---|---|---|
| 命令行（无状态） | `mineru-kit` | 批量转换、脚本集成 |
| 命令行（文档库） | `mineru` | 缓存、搜索、按页续读、Agent 阅读 |
| WebUI | `mineru-kit webui` | 浏览器上传、对照原文核对结果 |
| HTTP API | `mineru-kit api-server` | 应用集成（V1 Tasks 异步接口、file-parse 同步接口） |
| Python SDK | `DoclibClient` | Python 程序中驱动文档库 |
| 多服务 Router | Router 部署 | 多 GPU / 多节点统一入口 |
| Docker / Compose | NVIDIA 镜像 | 服务器化部署 |

### 2.6 文档库与 Agent 阅读

4.x 新增本地文档库能力，适合让 AI Agent 阅读长文档：

- **惰性解析**：`mineru parse document.pdf --json` 默认只解析前 10 页，返回 `next_request` 继续指令
- **稳定定位符**：`doc:{short_id}/tier:{tier}/page:{page_no}/block:{block_no}`，用于精确引用与后续读取
- **内容检索**：`mineru search` 在已入库文档中全文搜索
- **目录监听**：`mineru watch` / `mineru scan` 自动发现并解析新文件
- **结果缓存与失效**：`mineru invalidate`、`mineru forget` 管理解析缓存

### 2.7 跨平台与硬件加速

- 支持 Windows / Linux / macOS，Python `>=3.11,<3.15`
- 基础包默认支持 CPU；4.1 起 Windows/Linux 自动启用 ONNX 加速，兼容 Intel / AMD / NVIDIA GPU（含部分核显，按需校准，不达标自动回退 CPU），典型推理负载约为 CPU 的 2–3 倍
- Apple Silicon 使用 MPS/Metal 加速；NVIDIA 可切换 Torch + vLLM/LMDeploy 高吞吐后端
- `mineru-kit hardware detect` / `hardware info` 可检测硬件并给出档位推荐

### 2.8 LLM 辅助后处理（可选）

通过 OpenAI 兼容接口配置 LLM，可在本地规则基础上进一步提升：

- **标题分级**（`title_leveling`）：优化 2～6 级标题层级
- **跨页表格单元格续接**（`cross_page_table_cell_merge`）：判断跨页续表边界行是否续接

两个功能默认关闭，配置位于 `$MINERU_HOME/config.yaml` 的 `llm_aided` 段。

### 2.9 隐私与遥测

- 文档**不会**自动上传到官方服务，远程解析需显式配置
- 文档库遥测默认开启，但不包含文档内容、文件名和路径
- 关闭方式：`mineru telemetry disable`，或启动前设置 `MINERU_TELEMETRY_DISABLED=1`

---

## 三、环境要求

| 项目 | 要求 |
|---|---|
| Python | `>=3.11,<3.15`，推荐 3.12 |
| 操作系统 | Windows 10/11（x64）、Linux（x86_64）、macOS（Apple Silicon） |
| 内存 | 高吞吐本地部署建议 ≥ 16 GB |
| NVIDIA 显存 | 8 GB 作为规划起点（非所有任务保证） |
| Apple Silicon | 建议 ≥ 16 GB 统一内存，直接在 macOS 原生安装 |
| Docker | 面向 Linux NVIDIA 环境（Windows 用 WSL2），不支持 MPS |

> 基础安装包已包含 WebUI、ONNX 小模型运行时和 llama.cpp VLM；Apple Silicon 会自动安装 Torch 依赖。

---

## 四、搭建说明

### 4.1 方式一：pip / uv 本地安装（推荐）

**第 1 步：创建 Python 3.12 虚拟环境**

```powershell
pip install uv
uv venv .venv --python 3.12
```

Windows PowerShell 激活：

```powershell
.\.venv\Scripts\Activate.ps1
```

Linux / macOS 激活：

```bash
source .venv/bin/activate
```

**第 2 步：安装 MinerU**

```powershell
uv pip install -U "mineru>=4.0,<5"
```

中国大陆网络可追加镜像源加速：

```powershell
uv pip install -U "mineru>=4.0,<5" -i https://mirrors.aliyun.com/pypi/simple
```

> 也可以在已激活的环境中使用 `python -m pip install -U "mineru>=4.0,<5"`。

**第 3 步：按需安装扩展模块**

| 需求 | 安装命令 |
|---|---|
| 默认（ONNX 小模型 + llama.cpp VLM，CPU/自动 GPU） | `uv pip install -U "mineru>=4.0,<5"` |
| 需要 Torch 小模型后端 | `uv pip install -U "mineru[torch]>=4.0,<5"` |
| NVIDIA 高吞吐生产部署（vLLM/LMDeploy） | `uv pip install -U "mineru[full]>=4.0,<5"` |

> 注意：Windows 上使用 `mineru[full]` 的 NVIDIA 部署，需要另行安装支持 GPU 的 torch 版本。
> 不要使用 3.x 时期的其他 extras 名称，4.x 使用 `torch` / `full`。

**第 4 步：验证安装**

```powershell
mineru version --json
```

输出为 4.x 即安装成功。

### 4.2 方式二：源码安装

```powershell
git clone https://github.com/opendatalab/MinerU.git
cd MinerU
uv pip install -e .
mineru version --json
```

> 源码开发环境可能显示预发布版本号，属正常现象。

### 4.3 方式三：Docker 部署（NVIDIA GPU）

适用于 Linux NVIDIA 服务器（Windows 使用 WSL2）。

**构建镜像**（在仓库根目录执行）：

```bash
docker build -t mineru:4 -f docker/china/Dockerfile .
```

- 国内 Dockerfile 使用 ModelScope 下载模型；国际版使用 Hugging Face
- 默认 CUDA 13.0；需要 CUDA 12.9 时，启用 Dockerfile 中注释的 `v0.21.0-cu129` 基础镜像

**启动交互式容器：**

```bash
docker run --gpus all --shm-size 32g --ipc=host \
  -p 7860:7860 -p 8000:8000 -p 8002:8002 -p 30000:30000 \
  -it mineru:4 /bin/bash
```

容器内启动 WebUI：

```bash
mineru-kit webui --server-name 0.0.0.0 --server-port 7860
```

**Docker Compose（按需选择 profile）：**

```bash
docker compose -f docker/compose.yaml --profile webui up -d
docker compose -f docker/compose.yaml --profile api up -d
docker compose -f docker/compose.yaml --profile router up -d
docker compose -f docker/compose.yaml --profile openai-server up -d
```

| Profile | 地址 / 健康检查 | 用途 |
|---|---|---|
| `webui` | <http://127.0.0.1:7860> | 文档解析界面（服务名 `mineru-webui`） |
| `api` | <http://127.0.0.1:8000/v1/health> | V1 文档解析 API |
| `router` | <http://127.0.0.1:8002/v1/health> | 多服务 / 多 GPU 统一入口 |
| `openai-server` | <http://127.0.0.1:30000/health> | OpenAI 兼容 VLM 推理服务 |

> 非 NVIDIA 设备的 Docker 方案尚未更新到 4.x，可暂用官方旧平台指南（对应镜像为 `mineru<4`）。

### 4.4 模型下载与配置

**配置文件位置：**

- 默认：`$MINERU_HOME/config.yaml`（`MINERU_HOME` 默认 `~/.mineru`）
- 可通过环境变量 `MINERU_CONFIG` 指定其他配置文件

典型配置结构：

```yaml
model:
  source: auto          # auto / huggingface / modelscope / local
  base_dir: ~/.mineru/models
  small_backend: auto   # auto / onnx / torch
  vlm:
    engine: auto        # auto / llama-cpp / vllm / lmdeploy / mlx
```

**模型源选择：**

- `auto`：优先探测 Hugging Face，不可访问时自动切换 ModelScope
- 国内环境建议直接指定 ModelScope：

```powershell
$env:MINERU_MODEL_SOURCE = "modelscope"
```

**预下载与校验（推荐生产部署）：**

```powershell
mineru-kit models download --tier standard --source modelscope
mineru-kit models verify --tier standard
mineru-kit models show
```

- 只需 Basic 档时将 `--tier` 改为 `basic`
- Advanced 不需要单独下载档位
- 下载前设置好 `model.base_dir`，避免装到错误磁盘

**离线部署：**

```powershell
$env:MINERU_MODEL_SOURCE = "local"
```

`local` 模式只使用已就绪的本地模型，缺失时直接报错，不会自动联网下载。

**接入远程 VLM 推理服务（可选）：**

在 `config.yaml` 中配置：

```yaml
model:
  vlm:
    server_url: https://your-vlm-endpoint/
    api_key: ${MINERU_MODEL_VLM_API_KEY}
    model: your-model-name
    http_timeout: 600
    max_concurrency: 100
```

| 字段 | 默认值 | 用途 |
|---|---|---|
| `model.vlm.server_url` | 未设置 | 远程 VLM 推理地址（HTTP/HTTPS，不可携带凭据或 query） |
| `model.vlm.api_key` | 未设置 | Bearer Key，可用环境变量 `MINERU_MODEL_VLM_API_KEY` |
| `model.vlm.model` | 未设置 | 远程服务模型名，可用环境变量 `MINERU_MODEL_VLM_MODEL` |
| `model.vlm.http_timeout` | `600` | 单请求超时（秒） |
| `model.vlm.max_concurrency` | `100` | VLM 最大并发请求数 |

> 注意区分三类远程服务：V1 文档解析服务、远程 VLM 推理服务、LLM 辅助后处理，它们的地址/密钥互不通用。

---

## 五、快速使用

### 5.1 命令行解析（无状态，最简单的起点）

```powershell
# 原生 HTML 解析，无需下载模型
mineru-kit parse report.html -o report.md --tier flash

# 解析 PDF（默认 Standard 档，首次会下载模型）
mineru-kit parse document.pdf -o document.md --tier standard

# 不追加 OCR，仅使用 PDF 文本层（无模型）
mineru-kit parse document.pdf -o document.md --tier flash --ocr-mode txt

# 扫描版 PDF 强制 OCR
mineru-kit parse scanned.pdf -o scanned.md --tier basic --ocr-mode ocr

# 解析 Word 文档
mineru-kit parse report.docx -o report.md --tier flash

# 批量解析整个目录并打包
mineru-kit parse ./documents -o ./output --format zip
```

> `mineru-kit parse` 默认处理 PDF 全部页面；目录/多文件输入的 `-o` 必须是目录。

### 5.2 启动 WebUI

```powershell
mineru-kit webui --server-name 127.0.0.1 --server-port 7860
```

浏览器打开 <http://127.0.0.1:7860>，可上传文件、对照原文核对版面、选择档位并下载多种格式结果。

### 5.3 启动 HTTP API 服务

```powershell
mineru-kit api-server --host 127.0.0.1 --port 8000 --tier standard
```

- OpenAPI 文档：<http://127.0.0.1:8000/docs>
- `--tier` 表示开放上限（含自身及更低档位），`standard` 不开放 Advanced
- 4.1 起异步批次统一使用 `/v1/tasks`；单文件同步解析需单独启动 file-parse 服务（`/v1/file_parse`）

### 5.4 Python SDK（文档库）

先启动本地服务：

```powershell
mineru server start
```

然后在 Python 中使用：

```python
import time
from mineru import DoclibClient
from mineru.doclib import ParseRequest

client = DoclibClient()
submit = client.ensure_parse(ParseRequest(path="paper.pdf", tier="standard"))

for parse_id in submit.wait_parse_ids:
    parse = client.get_parse(parse_id)
    while parse.status in ("pending", "parsing"):
        time.sleep(1)
        parse = client.get_parse(parse_id)
    if parse.status != "done":
        raise RuntimeError(f"parse {parse_id} ended as {parse.status}: {parse.error_code} {parse.error_msg}")

content = client.read_content(f"doc:{submit.short_id}/tier:standard/page:1")
print(content.content)
```

`DoclibClient` 还覆盖搜索、目录监听、定位符续读、结果失效等能力，详见 `help(DoclibClient)`。

### 5.5 文档库 CLI（面向 Agent 阅读）

```powershell
# 惰性解析：默认只取 PDF 前 10 页，返回 next_request 继续指令
mineru parse document.pdf --json

# 按定位符继续读取
mineru read "doc:ab12cd3/tier:standard/page:11" --limit 12000 --json

# 读取指定块并导出图片
mineru read "doc:ab12cd3/tier:standard/page:12/block:5" --format image --output ./page12-block5.png

# 在已入库文档中搜索
mineru search "liquidated damages" --min-tier basic --json

# 监听目录自动入库
mineru watch ./papers
mineru scan
```

---

## 六、常见问题

**Q1：首次解析卡在下载模型？**

国内网络建议设置 `MINERU_MODEL_SOURCE=modelscope`，手动执行 `mineru-kit models download --tier standard --source modelscope` 并检查进度。Hugging Face 下载若因 Xet 网络失败，可设置 `HF_HUB_DISABLE_XET=1` 改用普通 HTTP。

**Q2：提示 `quality_tier_unavailable` / `no_engine`？**

说明当前硬件或依赖不满足所请求档位。运行 `mineru-kit hardware detect --json` 查看推荐档位；CPU 可用逻辑核 ≥12 才能开放 Standard，4–11 核开放至 Basic，少于 4 核仅 Flash。

**Q3：Windows 上 NVIDIA 显卡没有走 GPU？**

基础包走 ONNX/DirectML 路径，需独显总显存（按 1024³ 折算）≥ 6 GB 才会自动选择 GPU；如使用 `mineru[full]`，还需确认已安装 GPU 版 torch。

**Q4：如何彻底避免文档上传？**

MinerU 默认不上传文档；确认未配置远程 VLM 与远程解析服务，配合 `MINERU_MODEL_SOURCE=local` 即可完全离线运行。

**Q5：如何关闭遥测？**

`mineru telemetry disable`，或启动服务前设置环境变量 `MINERU_TELEMETRY_DISABLED=1`。遥测不包含文档内容、文件名和路径。

**Q6：从 3.x 升级到 4.x 要注意什么？**

4.1 是破坏性 API 变更（`/v1/tasks` 取代旧 uploads/jobs 流程），服务端、Router、SDK 与客户端需一起升级；Python 要求提升为 3.11–3.14。详见官方迁移指南（3.x → 4.0、4.0.x → 4.1）。

**Q7：CPU 能跑 Standard 吗？**

可以，Standard 的小模型可跑在 CPU，VLM 可走 llama.cpp CPU 推理，但速度较慢、内存占用较高；大文件建议使用 `basic` 或 NVIDIA GPU 环境。

---

## 七、参考链接

- 官方文档（中文）：<https://opendatalab.github.io/MinerU/zh/>
- 快速入门：<https://opendatalab.github.io/MinerU/zh/quick_start/>
- 档位与运行环境：<https://opendatalab.github.io/MinerU/zh/usage/tiers/>
- 模型下载与配置：<https://opendatalab.github.io/MinerU/zh/usage/model_source/>
- Docker 部署：<https://opendatalab.github.io/MinerU/zh/quick_start/docker_deployment/>
- SDK 与 API：<https://opendatalab.github.io/MinerU/zh/usage/sdk_api/>
- 输出格式说明：<https://opendatalab.github.io/MinerU/zh/reference/output_files/>
- 更新日志：<https://opendatalab.github.io/MinerU/zh/reference/changelog/>
- GitHub 仓库：<https://github.com/opendatalab/MinerU>
- PyPI：<https://pypi.org/project/mineru/>
