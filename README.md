# Study Panel

将电子书阅读器（Kindle + KOReader，或任意未越狱墨水屏/平板浏览器）打造为「**阅读 + 课程表 + 每日待办打卡 + 家长鼓励语 + 定时提醒**」一体化学习看板。

- **学生桌面 / 网页**：提供 KOReader 原生插件（含休眠锁屏生成、SimpleUI 桌面小组件）以及免越狱、适配墨水屏高对比度的 Web 学生主页（`/`）。
- **家长管理后台**：适配手机与电脑浏览器的 Web 后台（`/admin`），支持**拍照/选图 AI 识别导入整周课表**、每日任务模板、鼓励语库与即时/定时提醒。

---

## 目录结构

- `server/`：后端服务（FastAPI + SQLite + Pillow `1072×1448` 锁屏渲染 + 课表识图/文本解析 + 学生端 `/` 与家长端 `/admin`）
- `studypanel.koplugin/`：KOReader 插件（任务打卡面板、课表与鼓励语、SimpleUI 独立小组件、弹窗/护眼提醒、休眠锁屏自动更新）
- `.github/workflows/docker-publish.yml`：GitHub Actions 工作流（自动运行 `pytest` 并构建推送 `linux/amd64` + `linux/arm64` 多架构镜像）

---

## 一、快速部署服务端

### 方式 1：Docker Compose（推荐）

使用预构建镜像（将 [`server/docker-compose.hub.yml`](server/docker-compose.hub.yml) 中的镜像仓库替换为你的镜像地址）或直接使用源码构建：

```bash
cd server
docker compose up -d --build
```

常用环境变量（均可选）：

| 变量 | 说明 | 默认值 |
| :--- | :--- | :--- |
| `TZ` | 时区（影响每日任务生成与晚间课表切换） | `Asia/Shanghai` |
| `PLANNER_DB` | SQLite 数据库路径 | `/data/planner.db` |
| `ADMIN_PIN` | 家长后台 `/admin` 登录口令（留空则免密） | 空 |
| `DEVICE_TOKEN` | 阅读端与学生页接口校验令牌（留空则免校验） | 空 |
| `VISION_API_BASE` | 课表拍照识图 OpenAI 兼容接口地址 | 空 |
| `VISION_API_KEY` | 课表拍照识图 API Key | 空 |
| `VISION_MODEL` | 视觉模型名称（如 `qwen-vl-max`、`gpt-4o-mini`） | 空 |

*(注：`VISION_*` 也可直接在网页后台 `/admin` →「课程表」→「AI 识图接口设置」里在线填写并保存，无需重启容器。)*

### 方式 2：本地 Python 直接运行

```bash
cd server
./run_local.sh
```

首次运行会自动创建 `.venv` 并安装 [`requirements.txt`](server/requirements.txt) 依赖，默认监听 `0.0.0.0:8686`。

---

## 二、Web 端访问说明

服务启动在 `8686` 端口后：

- **学生端主页（免越狱适用）**：`http://<服务器IP>:8686/`
  - 专为未越狱 Kindle 体验版浏览器及平板/电子书墨水屏优化的高对比度黑白页面（`/student` 同样保留为兼容入口）。
  - 支持直接查看鼓励语、置顶确认家长提醒、手动切换今/明日课表、点击待办直接打卡。
  - 若启用了 `DEVICE_TOKEN`，可用 `http://<服务器IP>:8686/?token=你的令牌` 直接加为设备书签，无需知晓家长口令。
- **家长管理后台**：`http://<服务器IP>:8686/admin`
  - 管理今日任务、按星期重复的固定任务模板、每周课程表、常用鼓励语、弹窗与护眼间隔设置，并支持实时预览 `1072×1448` 锁屏看板。
  - **课程表批量导入**：在「课程表」页支持**拍照/选图 AI 识别**与**表格/文本粘贴解析**（如 `周一：语文、数学、体育(穿运动鞋)`），先预览逐节微调再一键写入整周。

---

## 三、KOReader 插件安装与使用（可选）

如果你使用的是支持 KOReader 的电子书阅读器：

1. 将 [`studypanel.koplugin`](studypanel.koplugin) 复制到设备的 `/koreader/plugins/studypanel.koplugin`（如升级自旧版 `nasplanner.koplugin`，请先删除旧目录，配置会自动迁移）。
2. 重启 KOReader 后，打开顶部菜单 → **工具 → Study Panel**：
   - **设置 → 服务器地址**：填入 `http://<服务器IP>:8686` 并点「保存并同步」；
   - **设为 KOReader 休眠锁屏壁纸**：绑定自动同步生成的 `lockscreen.png`。
3. **与 SimpleUI 桌面插件联动**（如已安装 SimpleUI）：
   - **首页独立小组件**：在 SimpleUI **编辑主页布局 → 添加模块 → 扩展 (Extras)** 中可按需添加 **`每日鼓励语`**、**`今日课程表`**、**`今日待办打卡`**（支持直接在首页点击打卡）；长按各模块可通过 **Width and Position** 调整宽度（含 Free widths）并在模块设置中调节**整体缩放**与**最小高度**。
   - **独立标签页**：可在 SimpleUI 中新建一个 **Custom Screen（自定义页面）** 放入上述 3 个小组件，再将该自定义页面绑定到 **导航栏 (Navigation Bar)**，即可拥有独立的底部导航 Tab；也可直接将 **`今日任务`** / **`同步计划`** 快捷动作添加到导航栏。
4. **省电原则**：插件不会在后台主动唤醒 Wi-Fi；联网打开面板、唤醒或休眠前会自动静默同步，断网时也支持离线打卡并在下次联网自动补传。

---

## 四、测试与镜像构建

运行后端单元测试：

```bash
cd server
.venv/bin/python -m pytest -v
```

如果 Fork 本仓库并启用 [`.github/workflows/docker-publish.yml`](.github/workflows/docker-publish.yml)，在 GitHub Repository Secrets 中配置 `DOCKERHUB_USERNAME` 与 `DOCKERHUB_TOKEN`（可选 Variables 配置 `DOCKERHUB_REPO`，默认 `study-panel`）即可在推送时自动测试并发布多架构 Docker 镜像。
