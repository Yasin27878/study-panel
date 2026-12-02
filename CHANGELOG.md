# 更新日志 (Changelog)

本文件记录 Study Panel 每个发布版本的功能变更与重要修复。

---

## [v0.1.4] - 2026-12-02

### 新增与修复
- **SimpleUI 小组件自动刷新**：停留在 SimpleUI 桌面时按设定间隔（默认每 2 分钟，可在 **设置 → 小组件自动刷新** 选 1/5/10 分钟或关闭）静默拉取最新数据；跨天、到晚 18:00 切换明日课表、存在离线打卡/提醒待补传时立即触发。
- **数据未变化不重绘**：新增状态指纹比对，后台轮询返回相同内容时不刷新墨水屏；仅数据真正变化时才重绘页面。
- **手动同步入口**：待办卡片底部新增 `↻ 同步` 行（点击打卡模式下），点击即可手动同步；卡片数据过期时显示 `⚠ 数据为 X，点此同步`，点击对应卡片即拉取最新数据。
- **省电与失败退避**：自动刷新仅在 SimpleUI 桌面处于前台且 Wi-Fi 已连接时进行（不主动唤醒 Wi-Fi），同步失败按 2/4/8 分钟逐步退避，最长 10 分钟重试一次。

---

## [v0.1.3] - 2026-11-28

### 构建与发布优化
- 统一 Docker Hub 镜像标签规范：Git 标签使用 `v*`（如 `v0.1.3`），Docker Hub 仅发布标准无 `v` 语义化标签（`0.1.3`、`0.1` 与 `latest`）。
- 修复根 [`README.md`](README.md) 同步至 Docker Hub Repository Overview 时的图片路径转换（自动替换为完整 GitHub Raw URL）。

---

## [v0.1.2] - 2026-11-28

### 调整与优化
- 移除学生端主页（`/`）底部直达家长管理后台（`/admin`）的跳转链接，保持学生界面纯净，防止误点进入后台。
- 精简 [`.github/workflows/docker-publish.yml`](.github/workflows/docker-publish.yml) 标签策略（仅保留 `v*` 语义化版本与 `latest`，不再生成 `sha-*` 与分支标签），并修复根 [`README.md`](README.md) 自动同步至 Docker Hub Repository Overview。

---

## [v0.1.1] - 2026-11-28

### 文档与工程完善
- 新增根目录 [`CHANGELOG.md`](CHANGELOG.md) 版本变更记录与 [`server/README.md`](server/README.md) 服务端独立说明文档。
- 新增本地学生主页、家长管理后台与 `1072×1448` 锁屏看板预览截图并嵌入 [`README.md`](README.md)。
- 精简 [`README.md`](README.md) 使用指引（移除 CI/镜像构建运维细节）。
- 在 [`.github/workflows/docker-publish.yml`](.github/workflows/docker-publish.yml) 中增加自动同步 `server/README.md` 至 Docker Hub 仓库介绍步骤。

---

## [v0.1.0] - 2026-11-28

### 亮点功能
- **Study Panel 后端服务（`server/`）**：基于 FastAPI + SQLite + Pillow，提供任务持久化、按星期自动实例化模板、即时/每日定时提醒与 `1072×1448` 墨水屏灰度锁屏 PNG 渲染。
- **双端 Web 页面**：
  - **学生主页（`/`，兼容 `/student`）**：专为未越狱电子书浏览器及墨水屏优化的高对比度黑白页面，支持查看鼓励语、确认顶部提醒、手动切换今/明日课表与直接点击打卡。
  - **家长管理后台（`/admin`）**：适配手机与电脑浏览器的管理界面，支持管理今日待办、每日模板、每周课表、鼓励语库、定时提醒与锁屏实时预览。
- **课程表拍照与批量导入**：支持手机拍照/选图调用 OpenAI 兼容视觉模型识别整周课表，并内置免 Key 文本/表格/JSON 解析及预览微调后一键整周写入。
- **KOReader 插件（`studypanel.koplugin/`）**：
  - 交互式今日任务打卡面板、完整今/明日课表与鼓励语查看器、父母提醒弹窗与本地护眼休息定时提醒；
  - 一键绑定 KOReader 休眠锁屏壁纸，按需联网同步不后台唤醒 Wi-Fi；
  - 原生兼容 SimpleUI 桌面插件：提供「每日鼓励语」「今日课程表」「今日待办打卡」3 个可自由调节宽度与高度缩放的独立小组件（支持首页直接点击打卡）及导航栏快捷动作。

### 修复与可靠性优化
- 修复 KOReader 端 `JSON.null` 写入 `LuaSettings` 导致重启后服务器地址丢失的问题，并增加全局设置双写兜底。
- 修复 `socket.skip(1, http.request{...})` 解包多出一个占位变量导致的 `HTTP table:0x...` 同步失败。
- 修复 `processPendingReminders` 等循环中局部变量 `_` 遮蔽 `gettext` 翻译函数 `_()` 引发的启动崩溃，并清理全插件同类循环变量。
- 将项目由早期原型命名正式统一为 **Study Panel**（目录重构为 `server/` 与 `studypanel.koplugin/`），保留旧配置文件自动迁移兼容。
