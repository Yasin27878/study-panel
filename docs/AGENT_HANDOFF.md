# Study Panel — 项目现状与 Agent 交接文档

> 本文档面向后续接手开发的 AI Agent 与协作者，用于快速了解 **Study Panel** 的当前架构、已完成功能、版本状态、技术约束与待办事项。  
> **注**：本地私有调试信息（如局域网 IP、真机路径、个人开发机目录）统一保存在 gitignore 的 `.gemini/GEMINI.md` 中，不在本公开文档中记录。

---

## 1. 项目概览与当前状态

- **项目名称**：Study Panel
- **当前版本**：`v0.1.5`（代码已升版，Git tag / Docker Hub 标签待本次发布推送；发布后对应 `0.1.5`、`0.1`、`latest`）
- **核心目标**：将电子书阅读器（越狱后的 Kindle + KOReader / SimpleUI，或任意未越狱墨水屏 / 平板浏览器）打造为「阅读 + 课程表 + 每日待办打卡 + 家长鼓励语 + 定时提醒」一体化学习看板。
- **核心组成**：
  1. **服务端与双端 Web（`server/`）**：FastAPI + SQLite + Pillow，提供 REST API、学生墨水屏主页、家长管理后台、AI/文本批量课表导入，以及 `1072×1448` 墨水屏灰度锁屏 PNG 渲染。
  2. **KOReader 客户端插件（`studypanel.koplugin/`）**：Lua 插件，支持按需联网同步、待办打卡、课表与鼓励语查看、家长提醒弹窗、本地护眼定时提醒、休眠锁屏绑定，以及 SimpleUI 首页独立小组件与快捷动作。
  3. **CI/CD 发布流（`.github/workflows/docker-publish.yml`）**：自动运行 `pytest`，构建多架构镜像（`linux/amd64`, `linux/arm64`）并推送至 Docker Hub，同时将根目录 `README.md` 同步至 Docker Hub Repository Overview。

---

## 2. 目录与核心文件速查

```text
.
├── .github/workflows/docker-publish.yml  # CI：pytest -> 多架构 Docker 构建推送 -> Docker Hub Overview 同步
├── .gemini/GEMINI.md                     # (gitignore) 本地开发机 IP、Kindle 真机调试路径与私有备忘
├── CHANGELOG.md                          # 版本变更记录（v0.1.0 ~ v0.1.5）
├── README.md                             # 面向用户的公开项目说明（含预览截图，不含运维/私有配置）
├── docs/
│   ├── AGENT_HANDOFF.md                  # 本文件：项目现状与 Agent 交接指南
│   └── images/                           # README 使用的预览截图（student-web / admin-web / lockscreen-preview）
├── server/
│   ├── Dockerfile                        # Python 3.12-slim 多架构镜像构建
│   ├── README.md                         # 服务端独立说明文档
│   ├── requirements.txt                  # fastapi, uvicorn[standard], pillow, pydantic
│   ├── run_local.sh                      # 本地开发启动脚本（默认绑定 0.0.0.0:8686）
│   ├── docker-compose.yml                # 本地源码构建 Compose
│   ├── docker-compose.hub.yml            # Docker Hub 预构建镜像 Compose
│   ├── fonts/NotoSansCJKsc-Regular.otf   # 锁屏渲染中文字体
│   ├── app/
│   │   ├── main.py                       # FastAPI 入口（version="0.1.5"）、路由与鉴权、锁屏渲染缓存
│   │   ├── db.py                         # SQLite 数据模型、模板按星期实例化、课表批量替换、Vision 配置
│   │   ├── renderer.py                   # 1072x1448 8-bit 灰度墨水屏锁屏 PNG 渲染
│   │   ├── vision.py                     # OpenAI 兼容视觉 API 客户端（stdlib urllib）+ 文本/表格课表解析
│   │   └── static/
│   │       ├── student.html              # 学生端墨水屏 Web 主页（ES5 + XHR，极简黑白高对比）
│   │       └── admin.html                # 家长端管理后台（含 AI 拍照/文本导入课表、锁屏预览）
│   └── tests/
│       └── test_app.py                   # 核心单测、API 集成测试与锁屏指纹一致性测试
└── studypanel.koplugin/
    ├── _meta.lua                         # 插件元信息（version = "0.1.5"）
    ├── main.lua                          # 插件主逻辑、设置持久化、按需/定时同步（含退避）、弹窗/课表/护眼提醒、锁屏绑定
    └── simpleui_bridge.lua               # SimpleUI 集成：3 个可缩放首页组件（含过期提示/手动同步）+ 状态指纹 + 2 个快捷动作
```

---

## 3. 已实现功能与架构细节

### 3.1 后端服务与 Web（`server/`）
- **路由入口（`server/app/main.py`）**：
  - `GET /` 与 `GET /student`：提供 `student.html`（学生端）。
  - `GET /admin`：提供 `admin.html`（家长端）。
  - **重要设计约定**：`student.html` 已刻意移除所有跳转 `/admin` 的入口链接，防止学生误入管理后台；仅 `admin.html` 顶部保留「查看前台主页」跳转 `/`。
- **鉴权机制**：
  - 可选 `ADMIN_PIN`（`X-Admin-Pin` / `?pin=`）保护管理接口，未配置时免鉴权。
  - 可选 `DEVICE_TOKEN`（`X-Device-Token` / `?token=`）保护设备与学生端读取/打卡接口。
- **核心功能（`db.py`, `vision.py`, `renderer.py`）**：
  - **每日任务实例化**：按星期自动将 `daily_templates` 实例化为当日 `todos`。
  - **课表拍照与批量导入**：
    - `GET/PUT /api/vision/config`：持久化视觉模型配置（Base URL / API Key / Model）。
    - `POST /api/timetable/parse-image`：调用 OpenAI 兼容 `/chat/completions` 接口（纯标准库 `urllib.request`，不引入额外 SDK，保持 Docker 镜像精简）。
    - `POST /api/timetable/parse-text`：免 API Key 解析 Markdown 表格、CSV/TSV 或纯文本课表。
    - `POST /api/timetable/bulk/import`：前端预览微调后整周替换写入（复用 `_replace_weekday_rows()`）。
  - **锁屏渲染（`renderer.py`）**：生成 `1072×1448` 8-bit 灰度 PNG，展示日期、鼓励语、今/明日课表与待办进度。
  - **锁屏与页面一致性（v0.1.5 新增）**：`db.state_fingerprint()` 对「日期 / 课表 / 待办 / 进度 / 鼓励语」等渲染字段做 sha1 短指纹，`/api/state` 返回 `fingerprint` 字段，`/api/lockscreen.png` 在响应头返回同一指纹（`X-StudyPanel-Fingerprint`、`ETag`），并按「指纹 + HH:MM」缓存渲染结果；两接口均带 `no-store` 头，防止代理/浏览器缓存导致锁屏图落后于页面。

### 3.2 KOReader 插件与 SimpleUI（`studypanel.koplugin/`）
- **核心体验**：
  - 交互式今日任务打卡、完整今/明日课表与鼓励语查看器。
  - 家长即时/定时提醒弹窗确认，以及本地护眼休息定时提醒。
  - 一键绑定 KOReader 休眠锁屏壁纸；严格**按需联网**：不后台唤醒 Wi-Fi，仅在联网、唤醒、休眠与停留 SimpleUI 桌面时静默同步（见 §3.2「小组件数据新鲜度」）。
  - 兼容旧版配置文件 `nasplanner.lua` 自动迁移至 `studypanel.lua`。
- **SimpleUI 集成（`simpleui_bridge.lua`）**：
  - 所有 SimpleUI `require(...)` 均带 `pcall` 保护，未安装 SimpleUI 时插件可独立正常运行。
  - 注册 3 个独立首页模块（`modules/moduleregistry`）：`studypanel_quote`、`studypanel_timetable`、`studypanel_todos`（支持宽度/高度缩放 `60%–200%`、最小高度 `0–520px`、对齐方式，且待办支持首页每行直接点击打卡）。
  - 注册 2 个快捷动作（`features/sui_quickactions`）：`studypanel_tasks`、`studypanel_sync`。
  - **小组件数据新鲜度（v0.1.4 新增）**：
    - `main.lua` 新增 `scheduleAutoRefresh()` / `autoRefreshTick()`：每 60 秒调度一次本地检查，仅当 **SimpleUI 处于前台**（`SimpleUIBridge.isScreenVisible()`，基于 `ScreenEngine.visibleScreenIds`）、**Wi-Fi 已连接**、`auto_sync` 开启、未处于失败退避期时才真正请求 `/api/state`；`ReaderUI` 内完全不轮询，也绝不主动唤醒 Wi-Fi。
    - 轮询间隔由 `settings.refresh_minutes` 控制（默认 `2`，插件菜单「设置 → 小组件自动刷新」可选 1/2/5/10 分钟或关闭）；轮询使用 `syncAll(false, false, 1.5, 3)`，**不下载锁屏 PNG**。
    - 立即触发条件：跨天（`state.date ~= 今天`）、到晚 `evening_switch_hour` 应切换明日课表但缓存未切换、存在 `pending_toggles` / `pending_acks` 待补传。
    - **数据指纹**：`SimpleUIBridge.stateSignature(state)` 覆盖 date、课表、鼓励语、stats、待办 id/done/title，**刻意排除 `server_time`**；后台轮询返回相同数据时不调用 `SimpleUIBridge.refresh()`，避免墨水屏无意义重绘。
    - **失败退避**：`StudyPanel.auto_sync_fail_until` / `auto_sync_fail_count` 按 2/4/8 分钟递增，最长 10 分钟重试一次；联网事件（`onNetworkConnected`）会清零退避。
    - **手动兜底**：卡片数据过期时显示 `⚠ 数据为 X，点此同步`，点击该卡片直接同步（否则仍打开查看器）；`studypanel_todos` 在 `direct_toggle = true` 时底部追加 `↻ 同步 · 更新于 HH:MM` 行（见 §5 坑点 4，该行只在父卡片无 `tap` 时添加）。入口统一走 `StudyPanel:syncFromWidget()`，另有既有 QuickAction `studypanel_sync` → `manualSync()`。
    - **模块内联刷新**：三个模块均注册 `M.onResume`（`_makeOnResume`），仅在指纹变化时返回 `"rebuild"`，使 SimpleUI 停靠屏幕恢复到前台时按需重建而不是每次全量重绘。
  - **锁屏更新链路（v0.1.5 新增）**：
    - `syncAll(interactive, refresh_lockscreen, ...)` 返回 `(ok, lockscreen_ok, lockscreen_err)`；`downloadLockscreen(block, total, expected_fp)` → `downloadLockscreenOnce()`：带 `?v=` cache buster 与 `Cache-Control: no-cache`，校验 PNG magic + `X-StudyPanel-Fingerprint`，指纹不符或网络失败自动重试一次，换图走 `atomicReplaceFile()`（旧图先转 `.bak`，失败回滚）。
    - 失败时写入 `settings.lockscreen_stale = true`：菜单同步项显示 `⚠ 锁屏图片未更新，点此重新同步`，`manualSync()` 成功提示中附带失败原因，`autoRefreshTick()` 在数据本身不需要同步时调用 `healLockscreen()` 只补下 PNG。
    - **绑定自检**：`screensaverMisbound()` 检查 `screensaver_type`/`screensaver_document_cover` 是否指向本插件生成的 PNG；指向别处时任务面板追加「⚠ 休眠锁屏未绑定本插件，点此修复」（调用 `applyAsScreensaver()`）。这同时覆盖「用其它工具把面板图静态拷进原生锁屏目录」导致永不更新的情况。
  - **自定义底部选项卡说明**：SimpleUI 支持通过其原生设置路径创建独立「学习面板」页面并挂载至底部导航栏（`主页 -> 额外自定义屏幕`，然后在 `功能栏 -> 导航栏 -> 选项卡` 绑定）。

---

## 4. 开发、测试与发布规范

### 4.1 测试与本地运行
```bash
# 运行后端测试（当前 5 个测试用例应全部通过）
cd server && .venv/bin/python -m pytest -v

# 启动本地开发服务（默认 http://0.0.0.0:8686）
cd server && ./run_local.sh --reload
```
- 修改 `studypanel.koplugin/*.lua` 时，需检查 Lua 语法/括号匹配，并核对所有 KOReader `require(...)` 模块路径（本地如有解压的 KOReader 源码，应先对照验证）。
- macOS 默认无 `lua`/`luac`，可用 Python 侧工具做语法校验（例如 `pip install luaparser` 后 `ast.parse(open(f).read())`），或用 `lupa` 起一个 Lua 运行时对纯函数（如 `stateSignature()` / `isStateStale()`）跑断言；校验脚本属临时产物，不要提交。

### 4.2 版本号与 CI/CD 规范
- **版本统一**：发布新版本时需同步更新：
  - `server/app/main.py` 中的 `FastAPI(..., version="x.y.z")`
  - `studypanel.koplugin/_meta.lua` 中的 `version = "x.y.z"`
  - `CHANGELOG.md` 新增对应版本变更说明
- **Git & Docker Hub 标签规范**：
  - Git Tag 使用 `v` 前缀（如 `v0.1.5`）；
  - `.github/workflows/docker-publish.yml` 已配置 `docker/metadata-action@v5`，Docker Hub 仅发布无 `v` 前缀的语义化标签（`0.1.5`、`0.1`、`latest`），**不生成 `sha-*` 或分支标签**。
- **Docker Hub Overview 自动同步**：
  - Workflow 会在推送前将 `README.md` 中的相对图片路径 `src="docs/images/..."` 自动转换为 `https://raw.githubusercontent.com/<repo>/main/docs/images/...`，再通过 `peter-evans/dockerhub-description@v4` 同步。
  - GitHub Secret `DOCKERHUB_TOKEN` 需具备 `Read, Write, Delete` 权限，`short-description` 长度须 `<= 100` 字符。

---

## 5. 关键历史坑点（严禁回退）

1. **Lua `gettext` `_()` 被局部变量遮蔽**：
   - `main.lua` 与 `simpleui_bridge.lua` 顶部定义了 `local _ = require("gettext")`。任何 `ipairs`/`pairs` 循环**严禁**使用 `for _, ...`（否则会把 `_` 覆盖成数字索引导致运行时崩溃），统一使用 `for _i, ...`。
2. **`json.util.null` 破坏 `LuaSettings` 持久化**：
   - KOReader 的 `json.decode` 会将 JSON `null` 解码为 `json.util.null`（Lua function），`dump.lua` 会将其写出为非法 Lua 语法 `function: 0x...`，导致下次重启配置文件整份损坏、配置丢失。
   - **约束**：所有待写入 `LuaSettings` 的解码数据与配置必须经过 `sanitizeForDump()` 清洗，并保留 `G_reader_settings` 双写兜底。
3. **`LuaSocket` `http.request` 返回值数量**：
   - `socket.skip(1, http.request{...})` 只返回 **3 个值** `(code, resp_headers, status)`，不可多写占位变量，否则会误把 header table 当状态码处理。
4. **KOReader 嵌套 `InputContainer` 点击事件穿透**：
   - `InputContainer:onGesture` 会先由父容器拦截手势再传给子容器。`studypanel_todos` 开启每行直接点击打卡（`direct_toggle = true`）时，`_finalizeModuleWidget` **不得**再给外层卡片绑定 `tap` 事件，否则会吞掉子行点击。
5. **学生端 `student.html` 浏览器兼容性**：
   - 面向老旧/未越狱 Kindle 墨水屏浏览器，必须保持纯 **ES5** 语法（`var`、`function ()`、`XMLHttpRequest`），无 CSS 动画，高对比度黑白样式。
6. **SimpleUI 小组件重绘成本**：
   - `SimpleUIBridge.refresh()` 会走 `ScreenEngine.refreshAllLiveImmediate(false)`，属于**整页重建 + 墨水屏刷新**，不可在每次后台轮询后无条件调用。
   - 后台轮询必须先比对 `SimpleUIBridge.stateSignature(state)`（已刻意排除每分钟变化的 `server_time`），数据无变化时直接跳过刷新。
   - 给任一卡片新增渲染字段时，**必须同步把它加入 `stateSignature()`**，否则数据变化后该卡片不会自动刷新。
7. **`syncAll` 重入保护**：
   - `syncAll()` 使用 `self._sync_in_flight` 防止定时轮询与手动同步并发；`autoRefreshTick()` 在调用前也应检查该标志，避免把"正在同步"误判为失败并触发退避。
8. **锁屏图必须可校验、可重试、不可假成功（v0.1.5）**：
   - 页面数据来自 `/api/state`，锁屏图来自 `/api/lockscreen.png`，两者是**两次独立请求**：图片一旦被代理/网关缓存、下载超时或渲染竞态，就会出现「页面是新的、锁屏是旧的」。因此下载必须带 `?v=<fingerprint|timestamp>` 与 `Cache-Control: no-cache`，并比对响应头 `X-StudyPanel-Fingerprint` 与本地 `cached_state.fingerprint`。
   - 下载失败**不得**静默吞掉：`syncAll()` 返回 `(ok, lockscreen_ok, lockscreen_err)`，失败时置 `settings.lockscreen_stale = true`，菜单显示「⚠ 锁屏图片未更新」并在后台自动重试；`manualSync()` 必须在成功提示里附带警告。
   - 换图必须**先备份再原子替换**（`atomicReplaceFile`），禁止先 `os.remove` 旧图再 `rename`，否则替换失败会同时失去旧图与新图，KOReader 会退回随机图片模式。
   - `toggleTodoItem()` 在本地改动缓存后必须清空 `cached_state.fingerprint`（本地快照已与服务端不一致），否则会拿旧指纹去校验新渲染的锁屏图而误报不一致。
   - KOReader 的休眠流程是 `Screensaver:show()` → `PowerD:beforeSuspend()` → 广播 `Suspend`，即 `onSuspend` 里的下载**只对下一次休眠生效**，不能当作当次锁屏的补救手段。

---

## 6. 已知现状与后续可选方向

### 6.1 v0.1.4 已完成
- **SimpleUI 小组件自动刷新 + 手动兜底**：见 §3.2「小组件数据新鲜度」。默认每 2 分钟按需轮询，数据无变化不重绘，失败指数退避；卡片过期提示 + 手动同步入口。真机（Kindle Paperwhite 3 + SimpleUI）仍需实测功耗与刷新观感。

### 6.2 v0.1.5 已完成
- **锁屏与面板一致性**：见 §3.1「锁屏与页面一致性」与 §5 坑点 8。服务端指纹 + 渲染缓存，插件端防缓存、指纹校验、失败重试、休眠兜底补下载。
- 待真机验证：确认 `X-StudyPanel-Fingerprint` 在 Kindle 上能取到（LuaSocket header 为小写键），以及失败提示文案的显示长度。

### 6.2 尚未实现（可按用户需求推进）
1. **家长端 `/admin` 状态自动同步**：目前学生端打卡后，后端数据库已实时更新，但 `/admin` 页面需手动点击「刷新」才会拉取最新状态；后续可增加轻量级 `visibilitychange` + 定时轮询自动刷新，且不干扰正在编辑中的表单。
2. **SimpleUI「学习面板」Tab 一键配置**：目前需用户在 SimpleUI 设置中手动创建自定义屏幕并绑定选项卡；后续可在插件菜单内评估是否提供一键写入配置选项。
3. **版本发布检查**：每次修改插件后，提醒用户将最新 `studypanel.koplugin/` 同步覆盖至 Kindle 设备目录。
