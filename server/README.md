# Study Panel Server（服务端）

Study Panel 后端 Docker 与本地服务工程（FastAPI + SQLite + Pillow `1072×1448` 墨水屏锁屏渲染）。

---

## 快速启动

### 方式 A：使用 Docker Compose（推荐）

使用源码构建并后台启动：

```bash
docker compose up -d --build
```

或使用预构建镜像配置 [`docker-compose.hub.yml`](docker-compose.hub.yml)：

```bash
docker compose -f docker-compose.hub.yml up -d
```

### 方式 B：本地 Python 直接启动

```bash
./run_local.sh
```

服务默认监听 `8686` 端口，数据库文件持久化在 `data/planner.db`。

---

## 访问入口

- **学生看板主页**：`http://<服务器IP>:8686/`（兼容 `/student`，适配未越狱 Kindle 与墨水屏高对比度显示；启用 `DEVICE_TOKEN` 时可带 `?token=你的令牌`）
- **家长管理后台**：`http://<服务器IP>:8686/admin`（今日任务、固定模板、拍照/文本批量导入课表、鼓励语、弹窗提醒与锁屏实时预览）
- **健康检查**：`GET /api/health`
- **锁屏图片**：`GET /api/lockscreen.png`（`1072×1448` 灰度 PNG；响应头 `X-StudyPanel-Fingerprint` / `ETag` 为该图对应的状态指纹，可与 `/api/state` 返回的 `fingerprint` 对照，用于判断锁屏是否已更新到最新数据）

---

## 环境变量说明（均可选）

| 变量 | 说明 | 默认值 |
| :--- | :--- | :--- |
| `TZ` | 时区（影响每日任务刷新与晚间切换课表时间） | `Asia/Shanghai` |
| `PLANNER_DB` | SQLite 数据库文件路径 | `/data/planner.db` |
| `ADMIN_PIN` | 家长后台 `/admin` 登录口令（留空则免密） | 空 |
| `DEVICE_TOKEN` | 阅读端与学生页校验令牌（留空则免校验） | 空 |
| `VISION_API_BASE` | 课表拍照识图 OpenAI 兼容接口地址 | 空 |
| `VISION_API_KEY` | 课表拍照识图 API Key | 空 |
| `VISION_MODEL` | 视觉模型名称（如 `qwen-vl-max`、`gpt-4o-mini`） | 空 |

*(注：`VISION_*` 也可直接在网页端 `/admin` →「课程表」→「AI 识图接口设置」填写保存，无需重启服务。)*
