# Study Panel

将电子书阅读器（Kindle + KOReader，或任意未越狱墨水屏/平板浏览器）打造为「**阅读 + 课程表 + 每日待办打卡 + 家长鼓励语 + 定时提醒**」一体化学习看板。

- **学生桌面 / 网页**：提供 KOReader 原生插件（含休眠锁屏看板、SimpleUI 桌面独立小组件）以及免越狱、适配墨水屏高对比度的 Web 学生主页（`/`）。
- **家长管理后台**：适配手机与电脑浏览器的 Web 后台（`/admin`），支持**拍照/选图 AI 识别导入整周课表**、每日任务模板、鼓励语库与即时/定时提醒。

---

## 界面预览

| 学生端主页（`/` · 适配未越狱墨水屏） | 休眠锁屏看板（`1072×1448` 灰度 PNG） |
| :---: | :---: |
| <img src="docs/images/student-web.png" width="320" alt="学生端主页" /> | <img src="docs/images/lockscreen-preview.png" width="320" alt="锁屏看板预览" /> |

**家长管理后台（`/admin`）**

<img src="docs/images/admin-web.png" width="680" alt="家长管理后台" />

---

## 目录结构

- [`server/`](server/)：后端服务（详见 [`server/README.md`](server/README.md)）
- [`studypanel.koplugin/`](studypanel.koplugin/)：KOReader 插件（任务打卡面板、课表与鼓励语、SimpleUI 小组件、护眼与弹窗提醒、锁屏自动同步）
- [`CHANGELOG.md`](CHANGELOG.md)：各版本更新记录

---

## 一、部署与启动服务端

完整环境变量与接口说明见 [`server/README.md`](server/README.md)。

### 方式 1：Docker Compose（推荐）

```bash
cd server
docker compose up -d --build
```

*(也可直接拉取预构建镜像使用 [`server/docker-compose.hub.yml`](server/docker-compose.hub.yml)。)*

### 方式 2：本地 Python 直接运行

```bash
cd server
./run_local.sh
```

---

## 二、Web 端使用说明

服务运行在 `8686` 端口后：

- **学生端主页（免越狱适用）**：`http://<服务器IP>:8686/`
  - 专为未越狱 Kindle 体验版浏览器及墨水屏优化的高对比度黑白页面（`/student` 同步兼容）。
  - 支持查看鼓励语、置顶确认家长提醒、手动切换今/明日课表、点击待办直接打卡。
  - 若启用了 `DEVICE_TOKEN`，可用 `http://<服务器IP>:8686/?token=你的令牌` 直接收藏为设备书签，无需家长口令。
- **家长管理后台**：`http://<服务器IP>:8686/admin`
  - 管理今日任务、按星期重复的固定任务模板、每周课程表、常用鼓励语、弹窗与护眼间隔设置，并支持实时预览 `1072×1448` 锁屏看板。
  - **课程表批量导入**：在「课程表」页支持**拍照/选图 AI 识别**与**表格/文本粘贴解析**（如 `周一：语文、数学、体育(穿运动鞋)`），先预览逐节微调再一键写入整周。

---

## 三、KOReader 插件安装与使用（可选）

如果你使用已安装 KOReader 的电子书阅读器：

1. 将 [`studypanel.koplugin`](studypanel.koplugin) 复制到设备的 `/koreader/plugins/studypanel.koplugin`（如从旧版 `nasplanner.koplugin` 升级，请先删除旧目录，历史配置会自动迁移）。
2. 重启 KOReader 后，打开顶部菜单 → **工具 → Study Panel**：
   - **设置 → 服务器地址**：填入 `http://<服务器IP>:8686` 并点「保存并同步」；
   - **设为 KOReader 休眠锁屏壁纸**：绑定自动同步生成的锁屏图。
3. **与 SimpleUI 桌面插件联动**（如已安装 SimpleUI）：
   - **首页独立小组件**：在 SimpleUI 底部齿轮设置 → **主页 → 编辑主页布局 → 添加模块 → 扩展 (Extras)** 中按需添加 **`每日鼓励语`**、**`今日课程表`**、**`今日待办打卡`**（支持首页直接点击打卡）；长按各模块可在 **Width and Position** 调整宽度，并在模块设置中调节**整体缩放**与**最小高度**。
   - **数据刷新**：停留在 SimpleUI 桌面时，插件会按设定间隔（默认每 2 分钟，可在 **设置 → 小组件自动刷新** 改为 1/5/10 分钟或关闭）静默拉取最新数据，跨天或到晚 18:00 切换明日课表后也会自动刷新；数据无变化时不会重绘墨水屏。待办卡片底部在「点击打卡」模式下常驻 **`↻ 同步`** 一行可随时手动同步，卡片提示 **`⚠ 数据为 X`** 时点击卡片即会拉取最新数据。
   - **独立学习面板 Tab**：在 SimpleUI 齿轮设置 → **主页 → 额外自定义屏幕** 新建一个页面并放入上述 3 个小组件，再去 **功能栏 → 导航栏 → 选项卡** 把该页面绑定到底部 Tab，即可拥有专属「学习面板」选项卡。
4. **省电原则**：插件不会在后台主动唤醒 Wi-Fi；自动刷新只在 SimpleUI 桌面处于前台且 Wi-Fi 已连接时进行（离开桌面或断网即停止），同步失败会按 2/4/8 分钟逐步退避。联网打开面板、唤醒或休眠前会自动静默同步，断网时也支持离线打卡并在下次联网自动补传。
