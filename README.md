# Kindle Paperwhite 3 × NAS 每日计划看板

把家里的 Kindle Paperwhite 3 改造成「**看书 + 课程表 + Todo 任务打卡 + 家长鼓励语 + 提醒**」学习阅读伴侣，由 NAS Docker 驱动后端与家长网页端，Kindle 端通过 KOReader 插件无缝联动。

---

## 目录结构

- `.github/workflows/docker-publish.yml`：GitHub Actions 工作流（自动运行测试并打包推送 `amd64 + arm64` 多架构镜像到 Docker Hub）
- `nas-server/`：NAS Docker 服务端（FastAPI + SQLite + Pillow `1072×1448` 锁屏生成 + 手机适配家长网页）
- `nasplanner.koplugin/`：Kindle KOReader 插件（任务打卡面板、课表与鼓励语查看、弹窗提醒、休眠锁屏自动更新）

---

## 一、 推送到 GitHub 并自动打包上传 Docker Hub

仓库已内置 [`.github/workflows/docker-publish.yml`](.github/workflows/docker-publish.yml)。每次推送到 `main` / `master` 分支、推送 `v*` 版本标签（如 `v1.0.0`），或在 GitHub Actions 页面手动触发时，会自动执行：
1. 运行 Python 单元测试与 API 校验；
2. 构建 **`linux/amd64`**（群晖/威联通/飞牛等 x86 NAS）和 **`linux/arm64`**（ARM NAS/树莓派）双架构镜像并推送至 Docker Hub。

### 1. 在 Docker Hub 获取 Access Token
1. 登录 [hub.docker.com](https://hub.docker.com/) → 右上角头像 → **Account Settings** → **Personal access tokens**。
2. 点击 **Generate new token**，权限选 **Read & Write**（或 Read, Write, Delete），生成后复制保存。

### 2. 在 GitHub 仓库配置 Secrets
1. 在 GitHub 上新建一个仓库（公开或私有均可）。
2. 进入仓库页面 → **Settings** → **Secrets and variables** → **Actions** → **Repository secrets**，新增两条 Secret：
   - **`DOCKERHUB_USERNAME`**：你的 Docker Hub 用户名（注意全小写，不要填邮箱）。
   - **`DOCKERHUB_TOKEN`**：刚才在 Docker Hub 生成的 Access Token。
3. *(可选)* 如想自定义镜像仓库名（默认是 `kindle-planner`），可在同一页面的 **Variables** 标签页新增 `DOCKERHUB_REPO`。

### 3. 本地提交并推送到 GitHub
在项目根目录 `/Users/yasin/WorkSpace/Kindle` 执行：
```bash
git add .
git commit -m "feat: initial Kindle planner NAS Docker & KOReader plugin"
git remote add origin https://github.com/<你的GitHub用户名>/<仓库名>.git
git push -u origin main
```
*(说明：本地测试下载的 `kindle-packages/` 已通过 `.gitignore` 自动忽略，不会被上传到 GitHub。)*

推送成功后，打开 GitHub 仓库的 **Actions** 标签页即可看到自动打包与上传进度；完成后镜像地址为：
```text
<你的DOCKERHUB_USERNAME>/kindle-planner:latest
```

---

## 二、 NAS Docker 部署（二选一）

### 方式 A：直接从 Docker Hub 拉取预构建镜像（最省事，推荐）
不需要把源码传到 NAS，只需将 [`nas-server/docker-compose.hub.yml`](nas-server/docker-compose.hub.yml) 中的 `your_dockerhub_username` 改成你的 Docker Hub 用户名，放到 NAS 任意目录下执行：
```bash
docker compose -f docker-compose.hub.yml up -d
```
*(也可直接在群晖 Container Manager / 飞牛 / 绿联 Docker 界面新建 Compose 项目粘贴该文件内容启动。)*

### 方式 B：本地源码直接构建
将整个 `nas-server/` 目录上传到 NAS，在目录内执行：
```bash
docker compose up -d --build
```

启动后，手机或电脑浏览器访问 `http://<你的NAS局域网IP>:8686` 即可开始配置本周课程表、每日固定任务模板、今日任务、鼓励的话与提醒，并在「提醒与锁屏」页实时预览锁屏效果。

---

## 三、 Kindle KOReader 插件安装与配置

1. 用数据线将 Kindle 连接到电脑。
2. 将整个 **`nasplanner.koplugin`** 文件夹复制到 Kindle 的：
   ```text
   /koreader/plugins/nasplanner.koplugin
   ```
3. 安全推出并重启 KOReader（或进 `工具 -> 更多工具 -> 插件管理` 确认勾选了「今日任务与课表」并重启 KOReader）。
4. 连上家里 Wi-Fi 后，打开 KOReader 顶部菜单 → **工具（扳手图标）** → **今日任务与课表**：
   1. 点 **设置 → NAS 地址**，填入 `http://<你的NAS局域网IP>:8686` 并点「保存并同步」；
   2. 点 **设为 KOReader 休眠锁屏壁纸**（只需设一次）。
5. *(推荐体验升级)* 在顶部菜单 → **设置 → 点击与手势 → 手势管理** 里，给常用手势绑定 **`今日任务与课表：打开面板`**，闺女随时随地一键就能打开今日清单打卡。

---

## 四、 日常使用与省电说明

* **如何实现“看书不费电 + 又能更新规划”？**
  * 插件默认**绝不强行后台唤醒 Wi-Fi**。
  * 平时家里如果开着 Wi-Fi，孩子唤醒阅读、打开任务面板打卡、或休眠前都会毫秒级静默同步并刷新锁屏壁纸；
  * 如果习惯平时关掉 Wi-Fi 极致省电看书，只需要每天晚上睡前或放学回家后开一下 Wi-Fi 点一次「立即同步」，最新课程表和明天任务就会更新到锁屏上，离线也能查看和勾选打卡（下次连网自动补传）。
* **建议在 KUAL 启动时选择 `Start KOReader (no framework)`**，可以避免亚马逊原生桌面进程在休眠瞬间抢占或覆盖你的自定义锁屏画面。
