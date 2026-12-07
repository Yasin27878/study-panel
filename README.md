# Study Panel

将电子书阅读器（Kindle + KOReader，或任意未越狱墨水屏 / 平板浏览器）打造为「**阅读 + 课程表 + 每日待办打卡 + 家长鼓励语 + 定时提醒**」一体化学习看板。

- **学生桌面 / 网页**：提供 KOReader 原生插件 **`StudyPanel`**（含休眠锁屏看板、SimpleUI 桌面独立小组件、护眼与远程弹窗提醒），以及免越狱、适配墨水屏高对比度的 Web 学生主页（`/`）。
- **家长管理后台**：适配手机与电脑浏览器的 Web 后台（`/admin`），支持**拍照 / 选图 AI 识别导入整周课表**、免 Key 文本导入、每日任务模板、鼓励语库与即时 / 定时提醒。

---

## 界面预览

| 学生端主页（`/` · 适配未越狱墨水屏） | 休眠锁屏看板（`1072×1448` 灰度 PNG） |
| :---: | :---: |
| <img src="docs/images/student-web.png" width="320" alt="学生端主页" /> | <img src="docs/images/lockscreen-preview.png" width="320" alt="锁屏看板预览" /> |

**家长管理后台（`/admin`）**

<img src="docs/images/admin-web.png" width="680" alt="家长管理后台" />

---

## 接入模式选择

按你的设备情况选择一种接入方式（两者共用同一套后端，可同时使用）：

| 接入方式 | 适用设备 | 支持能力 | 上手难度 |
| :--- | :--- | :--- | :--- |
| **模式 A：纯网页版（免越狱）** | 未越狱 Kindle、任意墨水屏、旧 iPad / 安卓平板 | 学生端极简黑白主页：看鼓励语、切今/明日课表、点击打卡、确认家长提醒 | ⭐ 零折腾，打开浏览器即可用 |
| **模式 B：KOReader 插件版（推荐）** | 已安装 KOReader 的 Kindle / Kobo / 墨水屏（可选搭配 SimpleUI） | 全部功能 + **休眠锁屏自动更新** + **SimpleUI 首页可缩放小组件 & 独立学习面板 Tab** + **远程弹窗 & 本地护眼定时提醒** + **离线打卡** | ⭐⭐ 需先装好 KOReader |

---

## 目录结构

- [`server/`](server/)：FastAPI + SQLite + Pillow 后端服务（接口与环境变量详述见 [`server/README.md`](server/README.md)）
- [`studypanel.koplugin/`](studypanel.koplugin/)：KOReader 客户端插件 **`StudyPanel`**
- [`CHANGELOG.md`](CHANGELOG.md)：各版本更新记录

---

## 一、部署服务端（NAS / Docker / 本地电脑）

> 建议部署在 24 小时开机的家用 NAS（群晖 / 飞牛 fnOS / 绿联 / 极空间 / 威联通）或软路由 / 树莓派上，也支持直接在电脑本地运行。

### 方式 1：Docker Compose 部署（推荐）

#### 1.1 直接使用源码构建

```bash
git clone https://github.com/Yasin27878/study-planner.git
cd study-planner/server
docker compose up -d --build
```

#### 1.2 使用预构建镜像（NAS 图形面板直接粘贴 Compose）

新建一个空目录（如 `study-panel`），创建 `docker-compose.yml`（可参考 [`server/docker-compose.hub.yml`](server/docker-compose.hub.yml)）：

```yaml
services:
  study-panel:
    image: <你的DockerHub镜像地址>/study-panel:latest
    container_name: study-panel
    restart: unless-stopped
    ports:
      - "8686:8686"
    environment:
      - TZ=Asia/Shanghai
      - PLANNER_DB=/data/planner.db
      # 可选：家长管理后台访问口令（留空则局域网免密访问）
      - ADMIN_PIN=
      # 可选：学生端网页与 KOReader 插件访问令牌（留空则局域网免校验）
      - DEVICE_TOKEN=
      # 可选：课程表拍照 AI 识图配置（OpenAI 兼容接口，也可在网页后台再填写）
      - VISION_API_BASE=
      - VISION_API_KEY=
      - VISION_MODEL=
    volumes:
      - ./data:/data
```

启动服务：

```bash
docker compose up -d
```

### 方式 2：本地 Python 直接运行

需要 Python 3.10+：

```bash
cd server
./run_local.sh
```

### 验证服务端是否就绪

服务默认监听 `8686` 端口（请确认宿主机或 NAS 防火墙已放行 `8686/TCP`）：

- 家长管理后台：`http://<服务器IP>:8686/admin`
- 学生端主页：`http://<服务器IP>:8686/`

---

## 二、家长端初始化配置（`/admin`）

用手机或电脑浏览器打开 `http://<服务器IP>:8686/admin`（如设置了 `ADMIN_PIN`，先输入口令登录）：

1. **基础显示设置（「课程表」页底部）**：
   - 设置**孩子昵称**、**家长称呼**、以及**晚间切换明日课表时间**（默认 `18`，即每天 18:00 后自动展示次日课表，方便晚上提前收拾书包）。
2. **快速导入整周课程表（「课程表」页）**：
   - **方法 1（拍照 AI 识别）**：展开「识图设置」填入任意 OpenAI 兼容视觉模型（Base URL / API Key / Model），直接拍照或选择纸质课表照片即可自动识别整周课程。
   - **方法 2（免 API Key 文本导入）**：点击「复制手机识图提示词」，发给豆包 / Kimi / ChatGPT 等手机 AI 识别课表后，将结果粘贴回文本框解析（也支持直接粘贴 Markdown 表格或 `周一：语文、数学、体育(穿运动鞋)` 格式文本）。
   - 解析完成后可在预览表逐节微调（含需携带物品备注），确认无误后一键覆盖写入整周。
3. **配置每日重复任务模板（「每日模板」页）**：
   - 添加按周一至周日自动生效的固定任务（如「完成当天作业」「课外阅读 30 分钟」「整理书包与明日课本」），每天零点后自动实例化到当日待办，无需天天手建。
4. **配置鼓励语、提醒与锁屏预览（「今日计划」&「提醒与锁屏」页）**：
   - 维护常用鼓励语库，随时一键切换并更新到锁屏；
   - 设置**本地护眼休息提醒间隔**（默认 30 分钟，设 `0` 关闭）、**每日定时弹窗**（如 21:30 提醒洗漱睡觉），或随时发送**即时远程弹窗**（孩子在设备上点击「我知道了」后，后台状态会实时更新为已确认）；
   - 右侧可实时预览生成的 `1072×1448` 灰度锁屏看板效果。

---

## 三、终端接入指南

### 模式 A：未越狱 Kindle / 墨水屏 / 平板（纯网页版）

无需安装任何软件，直接用设备自带浏览器访问：

- 未设置 `DEVICE_TOKEN`：`http://<服务器IP>:8686/`（兼容 `/student`）
- 已设置 `DEVICE_TOKEN`：`http://<服务器IP>:8686/?token=你的令牌`

建议将该地址**添加为浏览器书签**方便孩子一键打开。页面采用纯 ES5 + 极简黑白高对比样式，兼容老款 Kindle 体验版浏览器，支持查看鼓励语、置顶确认家长提醒、手动切换今/明日课表及直接点击任务打卡（学生页不提供后台入口，防止误入管理端）。

---

### 模式 B：Kindle / 墨水屏接入 KOReader 插件（`StudyPanel`）

#### 1. 前置准备
- 设备已安装 **KOReader**（Kindle 用户通过越狱 + KUAL 安装）。
- *（强烈推荐）* 在 KUAL 启动 KOReader 时优先选择 **`Start KOReader (no framework)`** 无框架模式，避免 Kindle 原生系统在休眠时抢占屏幕，自定义锁屏最稳定。
- *（可选）* 如希望在首页直接摆放独立小组件或创建专属「学习面板」底部选项卡，可先安装第三方桌面插件 [SimpleUI (`simpleui.koplugin`)](https://github.com/doctorhetfield-cmd/simpleui.koplugin)。

#### 2. 安装 `studypanel.koplugin`
1. 若设备正运行 KOReader，请先退出 KOReader（`≡ → 退出`），否则 USB 挂载会被暂停导致电脑识别不到磁盘。
2. 用数据线将设备连接至电脑，从本仓库右侧 **Releases** 下载最新的 `studypanel.koplugin-*.zip` 并解压（或直接复制源码中的 [`studypanel.koplugin`](studypanel.koplugin/) 目录），将整个文件夹放入设备的：
   ```text
   /koreader/plugins/studypanel.koplugin
   ```
   *(若从早期 `nasplanner.koplugin` 升级，请先删除旧的 `nasplanner.koplugin` 目录，历史配置会自动迁移。)*
3. 安全弹出设备并拔线，重新进入 KOReader。

#### 3. 绑定服务端与休眠锁屏
打开 KOReader 顶部菜单 → **工具（扳手图标）→ StudyPanel**：

1. **配置服务器**：进入 **设置 → 服务器地址**，填入 `http://<服务器IP>:8686`（**不要加末尾斜杠 `/`**）；如果服务端配置了 `DEVICE_TOKEN`，再到 **设置 → 设备令牌** 中填入相同令牌。
2. **首次同步**：点击 **立即同步并更新锁屏**，看到成功提示后，点击 **打开今日任务** 即可查看课表、鼓励语并直接点击打卡。
3. **绑定休眠锁屏**：点击 **设为 KOReader 休眠锁屏壁纸**。之后每次按电源键休眠，屏幕就会自动展示最新的每日计划看板；若锁屏指向被其他设置覆盖，任务面板顶部会提示「⚠ 休眠锁屏未绑定本插件，点此修复」。

#### 4. 进阶：与 SimpleUI 桌面联动（可选）
若已安装 SimpleUI，可将学习看板直接融入主桌面：

1. **添加 3 个独立小组件**：
   - 点击 SimpleUI 底部齿轮设置 → **主页 → 编辑主页布局 → 添加模块 → 扩展 (Extras)**；
   - 按需勾选 **`每日鼓励语`**、**`今日课程表`**、**`今日待办打卡`**（支持直接在首页点击每行任务打卡）；
   - 长按各小组件可在 **Width and Position** 中调整卡片宽度与位置，并在模块设置中微调**整体缩放（60%–200%）**、**最小高度**与对齐方式。
2. **创建专属「学习面板」底部 Tab**（不影响原有书库主页）：
   - 进入 SimpleUI 齿轮设置 → **主页 → 额外自定义屏幕**，新建一个页面并摆入上述 3 个小组件；
   - 再进入 **功能栏 → 导航栏 → 选项卡**，将新建页面绑定到底部导航栏，即可一键切换「书库 / 学习面板」。
3. **自动刷新与省电机制**：
   - 停留在 SimpleUI 桌面且 Wi-Fi 已连接时，插件会按设定间隔（默认每 2 分钟，可在 **工具 → StudyPanel → 设置 → 小组件自动刷新** 中调整为 1 / 5 / 10 分钟或关闭）静默同步；跨天、晚 18:00 切换明日课表或有离线打卡待补传时也会触发同步。
   - **数据无变化绝不重绘墨水屏**，且**不会在后台主动唤醒 Wi-Fi**（离开桌面或断网即停止轮询，失败自动退避）；待办卡片底部常驻 **`↻ 同步`** 可随时手动刷新，断网时也支持离线打卡并在下次联网自动补传。

---

## 四、常见问题排查（FAQ）

1. **插上数据线后电脑不显示 Kindle 磁盘？**
   - KOReader 运行期间会自动暂停 Kindle 的 `volumd` 挂载服务。请先在 KOReader 中点击 **`≡ → 退出`** 回到原生书架再插线。
2. **同步提示连接失败 / 超时？**
   - 确认设备与服务端处于同一局域网且 Wi-Fi 已开启；
   - 检查 **服务器地址** 是否为 `http://IP:8686`（无末尾 `/`、无多余空格）；
   - 检查宿主机 / NAS 防火墙是否放行 `8686` 端口；若启用了 `DEVICE_TOKEN`，请确认两端填写完全一致。
3. **点完同步但休眠锁屏画面还是旧的？**
   - 确认已在菜单中点击过 **设为 KOReader 休眠锁屏壁纸**；
   - 确认启动 KOReader 时使用的是 **`Start KOReader (no framework)`**；
   - 若服务端前面经过了反向代理（如 Nginx / 群晖反代），请勿对 `/api/lockscreen.png` 与 `/api/state` 开启缓存（插件自身已内置状态指纹校验与自动防缓存重试）。
4. **想在外面用手机随时给孩子改计划 / 发提醒怎么办？**
   - 推荐配合 Tailscale / ZeroTier / WireGuard 异地组网，或通过 HTTPS 反向代理暴露服务；**公网暴露时请务必同时配置强口令 `ADMIN_PIN` 与 `DEVICE_TOKEN`**。
