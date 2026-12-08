# AGENTS.md

Instructions for AI coding agents working in **Study Panel** (`Yasin27878/study-panel`).  
Keep changes minimal, verified, and free of personal IPs, tokens, or local machine paths (local maintainer notes belong in gitignored `.gemini/GEMINI.md`).

---

## 1. Project Overview & Architecture

Study Panel turns E-Ink readers (jailbroken Kindle + KOReader / SimpleUI, or any un-jailbroken E-Ink / tablet browser) into a daily study dashboard (timetable, checkable todos, parent encouragement, reminders, and `1072×1448` grayscale lockscreen).

```text
server/                                 # FastAPI + SQLite + Pillow backend
  app/
    main.py                             # Routes (/, /student, /admin, /api/*), auth, lockscreen cache
    db.py                               # SQLite schema, weekday template materialization, state_fingerprint
    renderer.py                         # 1072x1448 8-bit grayscale E-Ink lockscreen PNG renderer
    vision.py                           # OpenAI-compatible Vision client (stdlib urllib) + text timetable parser
    static/student.html                 # Monochrome ES5 student web dashboard (/, /student)
    static/admin.html                   # Parent admin console (/admin)
  tests/test_app.py                     # Unit & API tests (pytest)
studypanel.koplugin/                    # KOReader Lua plugin (display name: StudyPanel)
  _meta.lua                             # Plugin metadata & version
  main.lua                              # Sync, LuaSettings persistence, tasks UI, reminders, lockscreen binding
  simpleui_bridge.lua                   # Optional SimpleUI integration (3 resizable widgets + 2 quick actions)
.github/workflows/docker-publish.yml    # CI: pytest -> multi-arch Docker -> Docker Hub Overview -> GitHub Release
docs/AGENT_HANDOFF.md                   # Extended project history & optional backlog
```

---

## 2. Build, Run & Verification Commands

Run from repository root:

```bash
# Backend unit & API tests (run before every commit)
cd server && .venv/bin/python -m pytest -v

# Local dev server with auto-reload (http://0.0.0.0:8686)
cd server && ./run_local.sh --reload

# Static guard for KOReader Lua plugin (forbids gettext `_()` loop shadowing)
python3 -c '
import glob, re
for p in sorted(glob.glob("studypanel.koplugin/*.lua")):
    assert not re.search(r"\bfor\s+_\s*,", open(p, encoding="utf-8").read()), f"gettext shadow in {p}"
print("lua checks ok")
'
```

---

## 3. Coding Conventions & Critical Invariants

### Backend (`server/`)
- **Minimal dependencies**: Keep `server/requirements.txt` slim (`fastapi`, `uvicorn[standard]`, `pillow`, `pydantic`). Keep `vision.py` on Python stdlib (`urllib.request`)—do not add heavy SDKs.
- **Lockscreen & state consistency**: `/api/state` and `/api/lockscreen.png` share `state_fingerprint` (`X-StudyPanel-Fingerprint` / `ETag` + `no-store` on state). If a new field affects rendered content, include it in `state_fingerprint`.
- **Auth**: `ADMIN_PIN` protects admin endpoints; `DEVICE_TOKEN` protects device/student endpoints. Both are optional (open on LAN when unset).

### Student Web UI (`server/app/static/student.html`)
- **Strict ES5**: Use `var`, `function ()`, and `XMLHttpRequest` only—no ES6+ syntax, no CSS animations. Must work on legacy un-jailbroken Kindle Experimental Browsers.
- **No admin link**: Never expose links or buttons to `/admin` on `/` or `/student`.

### KOReader Plugin (`studypanel.koplugin/`)
- **Never shadow `_`**: Top-level `local _ = require("gettext")` must never be shadowed by `for _, v in ipairs(...)` inside any function calling `_("...")`. Always use `for _i, v`.
- **Sanitize before `LuaSettings:flush()`**: KOReader's `json.decode` maps JSON `null` to `json.util.null` (a Lua `function`), which corrupts `settings/studypanel.lua` on `dump()`. Always pass decoded tables and saved settings through `sanitizeForDump()` and keep the `G_reader_settings` mirror for `server_url` / `device_token`.
- **`LuaSocket` return arity**: `socket.skip(1, http.request{...})` returns **3** values `(code, resp_headers, status)`, not 4.
- **SimpleUI isolation & gestures**: Keep every SimpleUI `require(...)` `pcall`-guarded so the plugin works without SimpleUI. Never bind a parent `tap` handler on `_finalizeModuleWidget` when inner rows use per-row `direct_toggle` tap containers (parent swallows child gestures).
- **Power & plugin naming**: Never wake Wi-Fi in the background; auto-refresh only runs while SimpleUI is foregrounded and Wi-Fi is already connected. User-facing plugin name is `StudyPanel` (no space).

---

## 4. Release, Git & Documentation Rules

- **Version sync**: When cutting a release, bump the version consistently in:
  1. `server/app/main.py` (`FastAPI(..., version="X.Y.Z")`)
  2. `studypanel.koplugin/_meta.lua` (`version = "X.Y.Z"`)
  3. `CHANGELOG.md` (add `## [X.Y.Z] - YYYY-MM-DD`)
- **Tagging & CI**:
  - Push bare semver Git tags **without `v`** (e.g. `0.1.8`).
  - `.github/workflows/docker-publish.yml` runs `pytest`, publishes Docker Hub tags `<version>` and `latest` only (no `major.minor` or `sha-*`), syncs `README.md` to Docker Hub Overview, and publishes a GitHub Release with `studypanel.koplugin-<tag>.zip` + `SHA256SUMS.txt`.
- **Public repo hygiene**:
  - Keep `README.md` user-focused (no CI internals or private IPs); keep `src="docs/images/..."` paths intact so CI rewrites them to raw GitHub URLs for Docker Hub.
  - Never commit untracked local folders such as `Share/`, `kindle-packages/`, `server/data/`, or `.gemini/`.
