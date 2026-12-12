--[[--
StudyPanel plugin for KOReader (Kindle Paperwhite 3).
Syncs timetable, daily todos, parent encouragement, reminders, and lockscreen PNG
with the self-hosted StudyPanel backend service.
--]]--

local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local JSON = require("json")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local http = require("socket.http")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local socket = require("socket")
local socketutil = require("socketutil")
local util = require("util")
local SimpleUIBridge = require("simpleui_bridge")
local StudyPanelDashboard = require("dashboard_ui")
local _ = require("gettext")

local StudyPanel = WidgetContainer:extend{
    name = "studypanel",
    is_doc_only = false,
    settings_file = DataStorage:getSettingsDir() .. "/studypanel.lua",
    legacy_settings_file = DataStorage:getSettingsDir() .. "/nasplanner.lua",
    data_subdir = DataStorage:getDataDir() .. "/studypanel",
    lockscreen_filename = "lockscreen.png",

    -- Shared across FileManager <-> ReaderUI transitions
    last_global_sync_ts = 0,
    shown_reminder_ids = {},
    active_instance = nil,
    auto_sync_fail_until = 0,
    auto_sync_fail_count = 0,
}

local DEFAULT_SETTINGS = {
    server_url = "",
    device_token = "",
    server_profiles = {},
    auto_sync = true,
    refresh_minutes = 2,
    rest_minutes = nil, -- nil = follow server setting; 0 = off; >0 = custom minutes
    cached_state = nil,
    pending_toggles = {},
    pending_acks = {},
    pending_pomodoros = {},
    pomodoro = {
        mode = "idle",
        paused = false,
        focus_minutes = nil, -- nil = follow server setting
        break_minutes = nil, -- nil = follow server setting
        end_ts = 0,
        remaining_sec = 0,
        task_title = "",
    },
    lockscreen_stale = false,
    lockscreen_synced_fp = "",
}

local function normalizeUrl(raw)
    if not raw then return "" end
    local trimmed = raw:gsub("^%s+", ""):gsub("%s+$", ""):gsub("/+$", "")
    if trimmed ~= "" and not trimmed:match("^https?://") then
        trimmed = "http://" .. trimmed
    end
    return trimmed
end

-- KOReader's dump() emits invalid Lua syntax (e.g. `function: 0x...` for
-- json.util.null) if non-primitive values survive JSON decoding, breaking
-- LuaSettings:open() on the next restart. Strip everything except
-- string/number/boolean/table before storing or flushing.
local function sanitizeForDump(val, seen)
    local t = type(val)
    if t == "string" or t == "number" or t == "boolean" then
        return val
    end
    if t ~= "table" then
        return nil
    end
    seen = seen or {}
    if seen[val] then
        return nil
    end
    seen[val] = true
    local out = {}
    for k, v in pairs(val) do
        local kt = type(k)
        if kt == "string" or kt == "number" then
            local cv = sanitizeForDump(v, seen)
            if cv ~= nil then
                out[k] = cv
            end
        end
    end
    return out
end

function StudyPanel:getLockscreenPath()
    return self.data_subdir .. "/" .. self.lockscreen_filename
end

function StudyPanel:ensureDataDir()
    if lfs.attributes(self.data_subdir, "mode") ~= "directory" then
        util.makePath(self.data_subdir)
    end
end

function StudyPanel:loadSettings()
    if not StudyPanel.settings_obj then
        StudyPanel.settings_obj = LuaSettings:open(self.settings_file)
    end
    local saved = StudyPanel.settings_obj:readSetting("studypanel")
    if type(saved) ~= "table" then
        saved = nil
    end

    -- Smooth migration from legacy nasplanner.lua if upgrading
    local migrated = false
    if not saved and lfs.attributes(self.legacy_settings_file, "mode") == "file" then
        local legacy_obj = LuaSettings:open(self.legacy_settings_file)
        local legacy_saved = legacy_obj and legacy_obj:readSetting("nasplanner")
        if type(legacy_saved) == "table" then
            saved = legacy_saved
            migrated = true
        end
    end
    if type(saved) ~= "table" then
        saved = {}
    end

    -- Fallback recovery from G_reader_settings (new keys + legacy keys)
    if G_reader_settings then
        if (not saved.server_url or saved.server_url == "") then
            local backup_url = G_reader_settings:readSetting("studypanel_server_url")
                or G_reader_settings:readSetting("nasplanner_server_url")
            if type(backup_url) == "string" and backup_url ~= "" then
                saved.server_url = backup_url
                migrated = true
            end
        end
        if (not saved.device_token or saved.device_token == "") then
            local backup_tok = G_reader_settings:readSetting("studypanel_device_token")
                or G_reader_settings:readSetting("nasplanner_device_token")
            if type(backup_tok) == "string" and backup_tok ~= "" then
                saved.device_token = backup_tok
                migrated = true
            end
        end
    end
    for k, v in pairs(DEFAULT_SETTINGS) do
        if saved[k] == nil then
            if type(v) == "table" then
                saved[k] = {}
            else
                saved[k] = v
            end
        end
    end
    self.settings = sanitizeForDump(saved) or {}
    self:ensureServerProfiles()
    if migrated then
        self:saveSettings()
    end
end

function StudyPanel:saveSettings()
    if not self.settings then return end
    local settings_dir = DataStorage:getSettingsDir()
    if lfs.attributes(settings_dir, "mode") ~= "directory" then
        util.makePath(settings_dir)
    end
    if G_reader_settings then
        G_reader_settings:saveSetting("studypanel_server_url", self.settings.server_url or "")
        G_reader_settings:saveSetting("studypanel_device_token", self.settings.device_token or "")
    end
    if StudyPanel.settings_obj then
        local clean = sanitizeForDump(self.settings) or {}
        StudyPanel.settings_obj:saveSetting("studypanel", clean)
        StudyPanel.settings_obj:flush()
    end
    local FM = package.loaded["apps/filemanager/filemanager"]
    if FM and FM.instance and FM.instance.studypanel and FM.instance.studypanel ~= self then
        FM.instance.studypanel.settings = sanitizeForDump(self.settings) or {}
    end
end

function StudyPanel:onDispatcherRegisterActions()
    Dispatcher:registerAction("studypanel_open_tasks", {
        category = "none",
        event = "StudyPanelOpenTasks",
        title = _("StudyPanel：打开面板"),
        general = true,
    })
    Dispatcher:registerAction("studypanel_sync", {
        category = "none",
        event = "StudyPanelSyncNow",
        title = _("StudyPanel：立即同步"),
        general = true,
    })
    Dispatcher:registerAction("studypanel_pomodoro", {
        category = "none",
        event = "StudyPanelPomodoro",
        title = _("StudyPanel：番茄专注钟"),
        general = true,
    })
end

function StudyPanel:init()
    StudyPanel.active_instance = self
    self:ensureDataDir()
    self:loadSettings()
    -- A cached snapshot whose lockscreen was never confirmed (upgraded plugin,
    -- aborted download, crash before the swap) must be refreshed on next sync.
    local cached_fp = self.settings.cached_state and self.settings.cached_state.fingerprint
    if cached_fp and cached_fp ~= "" and self.settings.lockscreen_synced_fp ~= ""
        and self.settings.lockscreen_synced_fp ~= cached_fp then
        self.settings.lockscreen_stale = true
    end
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    SimpleUIBridge.register(function() return StudyPanel.active_instance end)

    self.rest_timer_cb = function()
        self:onRestTimerExpired()
    end
    self.silent_sync_cb = function()
        self:silentSync(false)
    end
    self.auto_refresh_cb = function()
        self:autoRefreshTick()
    end
    self.pomodoro_tick_cb = function()
        self:onPomodoroTick()
    end

    if self.ui.document then
        self:scheduleRestTimer()
    end
    self:schedulePomodoroTimer()

    if self.settings.auto_sync and self.settings.server_url ~= "" then
        UIManager:scheduleIn(2, self.silent_sync_cb)
    end
    self:scheduleAutoRefresh()
end

function StudyPanel:onCloseWidget()
    UIManager:unschedule(self.rest_timer_cb)
    UIManager:unschedule(self.silent_sync_cb)
    UIManager:unschedule(self.auto_refresh_cb)
    UIManager:unschedule(self.pomodoro_tick_cb)
    self.active_menu = nil
    self.active_pomodoro_menu = nil
    self.active_dashboard = nil
    if StudyPanel.active_instance == self then
        StudyPanel.active_instance = nil
    end
end

function StudyPanel:onFlushSettings()
    self:saveSettings()
end

function StudyPanel:onStudyPanelOpenTasks()
    self:openTaskMenu()
    return true
end

function StudyPanel:onStudyPanelSyncNow()
    self:manualSync()
    return true
end

function StudyPanel:onStudyPanelPomodoro()
    self:openPomodoroMenu()
    return true
end

-- --- Networking Helpers ---

function StudyPanel:buildHeaders(extra)
    local headers = {}
    if self.settings.device_token and self.settings.device_token ~= "" then
        headers["X-Device-Token"] = self.settings.device_token
    end
    if extra then
        for k, v in pairs(extra) do
            headers[k] = v
        end
    end
    return headers
end

function StudyPanel:httpJson(method, path, payload_tbl, block_timeout, total_timeout)
    if not self.settings.server_url or self.settings.server_url == "" then
        return false, "未设置服务器地址"
    end

    local url = self.settings.server_url .. path
    local sink = {}
    local headers = self:buildHeaders()
    local source = nil

    if payload_tbl ~= nil then
        local body_str = JSON.encode(payload_tbl)
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#body_str)
        source = ltn12.source.string(body_str)
    elseif method == "POST" then
        headers["Content-Length"] = "0"
    end

    socketutil:set_timeout(block_timeout or 3, total_timeout or 6)
    local code, resp_headers, status = socket.skip(1, http.request{
        url = url,
        method = method,
        headers = headers,
        source = source,
        sink = ltn12.sink.table(sink),
    })
    socketutil:reset_timeout()

    if resp_headers == nil then
        return false, tostring(status or code or "网络不可达")
    end
    if code ~= 200 then
        return false, "HTTP " .. tostring(code)
    end

    local raw = table.concat(sink)
    local ok, decoded = pcall(JSON.decode, raw)
    if not ok or type(decoded) ~= "table" then
        return false, "JSON 解析失败"
    end
    return true, sanitizeForDump(decoded)
end

function StudyPanel:lockscreenUrl(version)
    local base = self.settings.server_url .. "/api/lockscreen.png"
    local v = (version and version ~= "") and tostring(version) or tostring(os.time())
    local qs = "?v=" .. v
    local screen = Device and Device.screen
    if screen and screen.getWidth and screen.getHeight then
        local sw = tonumber(screen:getWidth()) or 0
        local sh = tonumber(screen:getHeight()) or 0
        if sw > 0 and sh > 0 then
            -- Always request portrait lockscreen matching the physical Kindle panel.
            local pw = math.min(sw, sh)
            local ph = math.max(sw, sh)
            qs = qs .. "&w=" .. tostring(pw) .. "&h=" .. tostring(ph)
        end
    end
    return base .. qs
end

-- Replace `final_path` with `tmp_path` without ever leaving the device without
-- a lockscreen: the previous file is kept as `.bak` until the swap succeeded.
local function atomicReplaceFile(tmp_path, final_path)
    local backup_path = final_path .. ".bak"
    local had_old = lfs.attributes(final_path, "mode") == "file"
    if had_old then
        os.remove(backup_path)
        if not os.rename(final_path, backup_path) then
            had_old = false
        end
    end
    local renamed = os.rename(tmp_path, final_path)
    if not renamed then
        if had_old then os.rename(backup_path, final_path) end
        return false
    end
    if had_old then os.remove(backup_path) end
    return true
end

function StudyPanel:downloadLockscreenOnce(block_timeout, total_timeout, version, expected_fp)
    if not self.settings.server_url or self.settings.server_url == "" then
        return false, "未设置服务器地址", nil
    end
    self:ensureDataDir()

    local tmp_path = self:getLockscreenPath() .. ".tmp"
    local final_path = self:getLockscreenPath()
    local f, err = io.open(tmp_path, "wb")
    if not f then
        return false, "无法写入缓存文件: " .. tostring(err), nil
    end

    socketutil:set_timeout(block_timeout or 6, total_timeout or 15)
    local code, resp_headers, status = socket.skip(1, http.request{
        url = self:lockscreenUrl(version),
        method = "GET",
        headers = self:buildHeaders({
            ["Cache-Control"] = "no-cache, no-store, max-age=0",
            ["Pragma"] = "no-cache",
        }),
        sink = ltn12.sink.file(f),
    })
    socketutil:reset_timeout()

    if resp_headers == nil or code ~= 200 then
        os.remove(tmp_path)
        return false, tostring(status or code or "下载失败"), nil
    end

    -- Verify PNG magic header (\137PNG) before swapping
    local check = io.open(tmp_path, "rb")
    local magic = check and check:read(4) or nil
    if check then check:close() end
    if magic ~= "\137PNG" then
        os.remove(tmp_path)
        return false, "锁屏图片格式校验失败", nil
    end

    local fingerprint
    if type(resp_headers) == "table" then
        fingerprint = resp_headers["x-studypanel-fingerprint"]
    end

    -- Guard against a cache/proxy answering with an older (but valid) panel:
    -- never swap in an image that does not belong to the snapshot we synced.
    if expected_fp and expected_fp ~= "" and fingerprint and fingerprint ~= ""
        and fingerprint ~= expected_fp then
        os.remove(tmp_path)
        return false, "锁屏图片与当前数据不一致", fingerprint, true
    end

    if not atomicReplaceFile(tmp_path, final_path) then
        os.remove(tmp_path)
        return false, "替换锁屏文件失败", nil
    end

    return true, final_path, fingerprint
end

-- The lockscreen came back tagged with a snapshot we do not have (typically a
-- parent edit landed between our "/api/state" call and the PNG download). Pull
-- the state once more: if it matches the image, adopt it so page and sleep
-- screen are consistent again instead of reporting a false failure.
function StudyPanel:reconcileLockscreen(server_fp)
    if not server_fp or server_fp == "" then return false end
    local cached = self.settings.cached_state
    if cached and cached.fingerprint == server_fp then return true end

    local ok, fresh = self:httpJson("GET", "/api/state", nil, 2, 4)
    if not ok or type(fresh) ~= "table" or fresh.fingerprint ~= server_fp then
        return false
    end

    self.settings.cached_state = fresh
    self:saveSettings()
    if self.active_menu then
        self:refreshTaskMenu(self.active_menu)
    end
    if self.active_dashboard then
        self.active_dashboard:refreshView()
    end
    -- Widget repaint is left to the caller's signature check against
    -- `cached_state` (now the fresh snapshot), so there is only one repaint.
    logger.info("StudyPanel: adopted a newer server snapshot while downloading the lockscreen")
    return true
end

-- Downloads the lockscreen and makes sure the stored file really belongs to the
-- snapshot we just synced. `expected_fp` comes from "/api/state" (fallback: from
-- the cached snapshot). A mismatch means a cache/DNS/proxy answered with an old
-- panel, so we retry once with a fresh cache buster and only then report failure.
function StudyPanel:downloadLockscreen(block_timeout, total_timeout, expected_fp)
    local last_err = "下载失败"
    for attempt = 1, 2 do
        local version = expected_fp
        if attempt > 1 or not version or version == "" then
            version = tostring(os.time()) .. "." .. tostring(attempt)
        end
        local ok, info, fingerprint, mismatched =
            self:downloadLockscreenOnce(block_timeout, total_timeout, version, expected_fp)
        if ok then
            return true, info, fingerprint
        end
        last_err = tostring(info)
        if mismatched and self:reconcileLockscreen(fingerprint) then
            expected_fp = fingerprint
            local ok_new, info_new, fingerprint_new =
                self:downloadLockscreenOnce(block_timeout, total_timeout, fingerprint, fingerprint)
            if ok_new then
                return true, info_new, fingerprint_new
            end
            last_err = tostring(info_new)
        end
        logger.warn("StudyPanel: lockscreen download failed:", last_err)
    end
    return false, last_err, nil
end

function StudyPanel:getPendingCount()
    if not self.settings then return 0 end
    return #(self.settings.pending_toggles or {})
        + #(self.settings.pending_acks or {})
        + #(self.settings.pending_pomodoros or {})
end

function StudyPanel:pruneStalePendingToggles(today_str)
    if not today_str or today_str == "" then return end
    local list = self.settings.pending_toggles or {}
    if #list == 0 then return end
    local kept = {}
    for _i, op in ipairs(list) do
        if not op.date or op.date == "" or op.date == today_str then
            table.insert(kept, op)
        end
    end
    if #kept ~= #list then
        self.settings.pending_toggles = kept
        self:saveSettings()
    end
end

function StudyPanel:reapplyPendingToState(state)
    if type(state) ~= "table" then return end
    self:pruneStalePendingToggles(state.date)

    local toggles = self.settings.pending_toggles or {}
    if #toggles > 0 and type(state.todos) == "table" then
        for _i, op in ipairs(toggles) do
            for _j, t in ipairs(state.todos) do
                if t.id == op.id then
                    t.done = op.done and true or false
                    break
                end
            end
        end
        local done_cnt = 0
        for _i, t in ipairs(state.todos) do
            if t.done then done_cnt = done_cnt + 1 end
        end
        state.stats = {
            total = #state.todos,
            done = done_cnt,
            percent = #state.todos > 0 and math.floor(done_cnt * 100 / #state.todos + 0.5) or 0,
        }
    end

    local pomos = self.settings.pending_pomodoros or {}
    if #pomos > 0 then
        state.pomodoro = state.pomodoro or { today_count = 0, today_minutes = 0 }
        for _i, p in ipairs(pomos) do
            if not p.session_date or p.session_date == "" or p.session_date == state.date then
                state.pomodoro.today_count = (tonumber(state.pomodoro.today_count) or 0) + 1
                state.pomodoro.today_minutes = (tonumber(state.pomodoro.today_minutes) or 0) + (tonumber(p.minutes) or 25)
            end
        end
    end
end

local function isPermanentHttpError(err)
    local s = tostring(err or "")
    return s == "HTTP 404" or s == "HTTP 400" or s == "HTTP 422"
end

function StudyPanel:flushOfflineQueues()
    local toggles = self.settings.pending_toggles or {}
    local acks = self.settings.pending_acks or {}
    local pomos = self.settings.pending_pomodoros or {}
    if #toggles == 0 and #acks == 0 and #pomos == 0 then
        return nil
    end

    -- Prefer single-roundtrip batch sync on modern servers.
    local payload_toggles = {}
    for _i, op in ipairs(toggles) do
        table.insert(payload_toggles, { id = op.id, done = op.done and true or false })
    end
    local ok_batch, res_or_err = self:httpJson("POST", "/api/offline/sync", {
        toggles = payload_toggles,
        acks = acks,
        pomodoros = pomos,
    }, 3, 6)
    if ok_batch and type(res_or_err) == "table" then
        self.settings.pending_toggles = {}
        self.settings.pending_acks = {}
        self.settings.pending_pomodoros = {}
        self:saveSettings()
        if type(res_or_err.state) == "table" then
            return res_or_err.state
        end
        return nil
    end

    -- Only fall back to legacy per-item endpoints if the server does not have
    -- /api/offline/sync yet (HTTP 404); on network errors keep queues intact.
    if tostring(res_or_err or "") ~= "HTTP 404" then
        return nil
    end

    if #toggles > 0 then
        local remaining = {}
        for _i, op in ipairs(toggles) do
            local ok, err = self:httpJson("POST", "/api/todos/" .. tostring(op.id) .. "/toggle", { done = op.done }, 2, 4)
            if not ok and not isPermanentHttpError(err) then
                table.insert(remaining, op)
            end
        end
        self.settings.pending_toggles = remaining
        self:saveSettings()
    end

    if #acks > 0 then
        local remaining_acks = {}
        for _i, rem_id in ipairs(acks) do
            local ok, err = self:httpJson("POST", "/api/reminders/" .. tostring(rem_id) .. "/ack", nil, 2, 4)
            if not ok and not isPermanentHttpError(err) then
                table.insert(remaining_acks, rem_id)
            end
        end
        self.settings.pending_acks = remaining_acks
        self:saveSettings()
    end

    if #pomos > 0 then
        local remaining_pomos = {}
        for _i, p in ipairs(pomos) do
            local ok, err = self:httpJson("POST", "/api/pomodoro/complete", p, 2, 4)
            if not ok and not isPermanentHttpError(err) then
                table.insert(remaining_pomos, p)
            end
        end
        self.settings.pending_pomodoros = remaining_pomos
        self:saveSettings()
    end
    return nil
end

function StudyPanel:syncAll(interactive, refresh_lockscreen, block_timeout, total_timeout)
    if not self.settings.server_url or self.settings.server_url == "" then
        if interactive then
            UIManager:show(InfoMessage:new{
                text = _("请先在「设置 -> 服务器地址」中填写 StudyPanel 服务地址（例如 http://192.168.1.10:8686）。"),
            })
        end
        return false
    end
    if self._sync_in_flight then
        return false
    end
    self._sync_in_flight = true

    local batch_state = self:flushOfflineQueues()
    local ok, data_or_err
    if type(batch_state) == "table" then
        ok, data_or_err = true, batch_state
    else
        ok, data_or_err = self:httpJson("GET", "/api/state", nil,
            block_timeout or 3, total_timeout or 6)
    end
    if not ok then
        self._sync_in_flight = false
        logger.warn("StudyPanel: sync failed:", data_or_err)
        if interactive then
            UIManager:show(InfoMessage:new{
                text = _("同步失败：") .. tostring(data_or_err),
                timeout = 4,
            })
        end
        return false
    end
    self._sync_in_flight = false

    local previous_sig = SimpleUIBridge.stateSignature(self.settings.cached_state)
    self:reapplyPendingToState(data_or_err)
    self.settings.cached_state = data_or_err
    local state_fp = data_or_err.fingerprint
    StudyPanel.last_global_sync_ts = os.time()

    local lockscreen_ok = true
    local lockscreen_err = nil
    if refresh_lockscreen ~= false then
        local ls_ok, ls_info = self:downloadLockscreen(6, 15, state_fp)
        lockscreen_ok = ls_ok and true or false
        if lockscreen_ok then
            self.settings.lockscreen_stale = false
            self.settings.lockscreen_synced_fp = state_fp or ""
        else
            lockscreen_err = tostring(ls_info)
            -- Keep the old image on screen, but remember that it is outdated so
            -- the menu/auto refresh can retry and the user can be told.
            self.settings.lockscreen_stale = true
        end
    end
    self:saveSettings()

    -- Refresh eye-rest timer if server config changed
    if self.ui.document and self.settings.rest_minutes == nil then
        self:scheduleRestTimer()
    end

    self:processPendingReminders(data_or_err.pending_reminders)

    if self.active_menu then
        self:refreshTaskMenu(self.active_menu)
    end
    if self.active_dashboard then
        self.active_dashboard:refreshView()
    end

    -- A background poll that returned identical data must not repaint e-ink.
    -- Compare against `cached_state`: downloading the lockscreen may have
    -- adopted a newer snapshot, and the repaint must reflect what is stored.
    local final_state = self.settings.cached_state or data_or_err
    if interactive or SimpleUIBridge.stateSignature(final_state) ~= previous_sig then
        if not SimpleUIBridge.refresh() then
            logger.warn("StudyPanel: SimpleUI repaint unavailable; widgets may still show the previous snapshot")
        end
    end
    return true, lockscreen_ok, lockscreen_err
end

-- Retry a lockscreen download that failed during a previous sync, using the
-- fingerprint of the snapshot currently shown so a mismatch is still detected.
function StudyPanel:healLockscreen(block_timeout, total_timeout)
    local cached = self.settings.cached_state
    local expected_fp = cached and cached.fingerprint or nil
    local ok, info = self:downloadLockscreen(block_timeout or 6, total_timeout or 15, expected_fp)
    self.settings.lockscreen_stale = not ok
    if ok then
        self.settings.lockscreen_synced_fp = expected_fp or ""
    end
    self:saveSettings()
    if self.active_menu then
        self:refreshTaskMenu(self.active_menu)
    end
    if self.active_dashboard then
        self.active_dashboard:refreshView()
    end
    return ok, info
end

function StudyPanel:silentSync(force)
    if not self.settings.auto_sync or self.settings.server_url == "" then
        return
    end
    if not NetworkMgr:isConnected() then
        return
    end
    local now = os.time()
    if not force and (now - StudyPanel.last_global_sync_ts) < 20 then
        return
    end
    self:syncAll(false, true)
end

function StudyPanel:manualSync()
    if self.settings.server_url == "" then
        self:promptServerUrl()
        return
    end
    NetworkMgr:runWhenConnected(function()
        local wait_msg = InfoMessage:new{ text = _("正在同步 StudyPanel 数据与锁屏…") }
        UIManager:show(wait_msg)
        UIManager:forceRePaint()
        local ok, lockscreen_ok, lockscreen_err = self:syncAll(true, true)
        UIManager:close(wait_msg)
        if ok then
            local stats = self.settings.cached_state and self.settings.cached_state.stats or {}
            local text = string.format("同步成功！今日已完成 %d / %d 项任务。", stats.done or 0, stats.total or 0)
            if lockscreen_ok == false then
                -- Never fake success: the panel data is fresh, the sleep screen is not.
                text = text .. "\n⚠ 锁屏图片未更新：" .. tostring(lockscreen_err or "下载失败")
                    .. "\n（页面数据已是最新，可再点一次重试）"
            end
            UIManager:show(InfoMessage:new{
                text = text,
                timeout = 4,
            })
        end
    end)
end

-- --- Widget Data Freshness ---

local AUTO_REFRESH_TICK_SECONDS = 60

function StudyPanel:scheduleAutoRefresh()
    if self.auto_refresh_cb then
        UIManager:unschedule(self.auto_refresh_cb)
    end
    if not self.settings or not self.settings.auto_sync then return end
    if self.settings.server_url == "" then return end
    if (tonumber(self.settings.refresh_minutes) or 2) <= 0 then return end
    -- Reader instances have nothing to repaint and must not poll while reading.
    if self.ui and self.ui.document then return end
    UIManager:scheduleIn(AUTO_REFRESH_TICK_SECONDS, self.auto_refresh_cb)
end

function StudyPanel:autoRefreshTick()
    -- Reschedule first so a failed request can never stop the loop.
    self:scheduleAutoRefresh()
    if not self.settings or not self.settings.auto_sync or self.settings.server_url == "" then
        return
    end
    if self.ui and self.ui.document then return end
    local RUI = package.loaded["apps/reader/readerui"]
    if RUI and RUI.instance then return end
    -- Only poll while SimpleUI is actually showing widgets; no Wi-Fi wake-ups.
    if not SimpleUIBridge.isScreenVisible() then return end

    local state = self.settings.cached_state
    local stale = SimpleUIBridge.isStateStale(state)
    local pending = self:getPendingCount()

    if not NetworkMgr:isConnected() then
        -- Repaint once on going stale so the cards can show the stale hint.
        local today = os.date("%Y-%m-%d")
        if stale and self._stale_hint_date ~= today then
            self._stale_hint_date = today
            SimpleUIBridge.refresh()
        end
        return
    end

    local now = os.time()
    if now < (StudyPanel.auto_sync_fail_until or 0) then return end
    if self._sync_in_flight then return end

    local interval = math.max(1, tonumber(self.settings.refresh_minutes) or 2) * 60
    local due = (now - (StudyPanel.last_global_sync_ts or 0)) >= interval
    if not (stale or pending > 0 or due) then
        -- Panel data is fine but the sleep screen failed to update earlier:
        -- retry the PNG alone instead of waiting for the next manual sync.
        if self.settings.lockscreen_stale then
            -- Keep the tick short: a hung server must not freeze the UI for the
            -- full manual-sync timeout on every minute.
            self:healLockscreen(4, 8)
        end
        return
    end

    -- A sync that still owes a lockscreen refresh also re-downloads the PNG.
    local ok = self:syncAll(false, self.settings.lockscreen_stale and true or false, 1.5, 3)
    if ok then
        StudyPanel.auto_sync_fail_count = 0
        StudyPanel.auto_sync_fail_until = 0
        self._stale_hint_date = nil
    else
        -- Back off up to 10 minutes so an unreachable server cannot block the
        -- UI for the request timeout on every tick.
        local fails = math.min((StudyPanel.auto_sync_fail_count or 0) + 1, 4)
        StudyPanel.auto_sync_fail_count = fails
        StudyPanel.auto_sync_fail_until = now + math.min(600, 60 * (2 ^ fails))
    end
end

function StudyPanel:syncFromWidget()
    if self.settings.server_url == "" then
        self:promptServerUrl()
        return
    end
    if not NetworkMgr:isConnected() then
        UIManager:show(InfoMessage:new{
            text = _("未连接 Wi-Fi，已保留本地数据；联网后会自动同步。"),
            timeout = 3,
        })
        return
    end
    local wait_msg = InfoMessage:new{ text = _("正在同步 StudyPanel 数据…") }
    UIManager:show(wait_msg)
    UIManager:forceRePaint()
    -- The widget sync is user-initiated, so the sleep screen is refreshed too:
    -- otherwise the panel would show newer content than the lockscreen.
    local ok, lockscreen_ok, lockscreen_err = self:syncAll(true, true, 3, 8)
    UIManager:close(wait_msg)
    if ok then
        local stats = self.settings.cached_state and self.settings.cached_state.stats or {}
        local text = string.format("已同步：今日完成 %d / %d 项任务。", stats.done or 0, stats.total or 0)
        if lockscreen_ok == false then
            text = text .. "\n⚠ 锁屏图片未更新：" .. tostring(lockscreen_err or "下载失败")
        end
        UIManager:show(InfoMessage:new{
            text = text,
            timeout = 3,
        })
    else
        UIManager:show(InfoMessage:new{
            text = _("同步失败，请检查 Wi-Fi 或服务器地址。"),
            timeout = 3,
        })
    end
end

-- --- Reminders & Eye-Rest Timer ---

function StudyPanel:ackReminder(rem_id)
    if NetworkMgr:isConnected() then
        local ok = self:httpJson("POST", "/api/reminders/" .. tostring(rem_id) .. "/ack", nil, 2, 4)
        if ok then return end
    end
    table.insert(self.settings.pending_acks, rem_id)
    self:saveSettings()
end

function StudyPanel:processPendingReminders(reminders)
    if type(reminders) ~= "table" or #reminders == 0 then
        return
    end
    for _i, rem in ipairs(reminders) do
        local rid = rem.id
        if rid and not StudyPanel.shown_reminder_ids[rid] then
            StudyPanel.shown_reminder_ids[rid] = true
            local prefix = (rem.trigger_time and rem.trigger_time ~= "") and ("[" .. rem.trigger_time .. "] ") or ""
            local box
            box = ConfirmBox:new{
                text = "\u{f0f3} 爸爸妈妈提醒你：\n\n" .. prefix .. tostring(rem.message or ""),
                ok_text = _("我知道了"),
                cancel_text = _("看看任务"),
                dismissable = false,
                ok_callback = function()
                    self:ackReminder(rid)
                end,
                cancel_callback = function()
                    self:ackReminder(rid)
                    self:openTaskMenu()
                end,
            }
            UIManager:show(box)
            break -- Show one modal alert at a time cleanly
        end
    end
end

function StudyPanel:getEffectiveRestMinutes()
    if self.settings.rest_minutes ~= nil then
        return tonumber(self.settings.rest_minutes) or 0
    end
    local state = self.settings.cached_state
    if state and state.settings and state.settings.rest_reminder_minutes ~= nil then
        return tonumber(state.settings.rest_reminder_minutes) or 30
    end
    return 30
end

function StudyPanel:scheduleRestTimer()
    UIManager:unschedule(self.rest_timer_cb)
    local mins = self:getEffectiveRestMinutes()
    if mins > 0 and self.ui.document then
        UIManager:scheduleIn(mins * 60, self.rest_timer_cb)
    end
end

function StudyPanel:onRestTimerExpired()
    if not self.ui.document then return end
    local mins = self:getEffectiveRestMinutes()
    if mins <= 0 then return end

    local box
    box = ConfirmBox:new{
        text = string.format("已经连续看书 %d 分钟啦！起来远眺休息一下眼睛，喝口水吧~", mins),
        ok_text = _("继续看书"),
        cancel_text = _("查看任务"),
        ok_callback = function()
            self:scheduleRestTimer()
        end,
        cancel_callback = function()
            self:scheduleRestTimer()
            self:openTaskMenu()
        end,
    }
    UIManager:show(box)
end

function StudyPanel:onResume()
    StudyPanel.active_instance = self
    if self.ui.document then
        self:scheduleRestTimer()
    end
    self:schedulePomodoroTimer()
    if self.settings.auto_sync and self.settings.server_url ~= "" then
        UIManager:unschedule(self.silent_sync_cb)
        UIManager:scheduleIn(1.5, self.silent_sync_cb)
    end
    self:scheduleAutoRefresh()
end

function StudyPanel:onSuspend()
    UIManager:unschedule(self.rest_timer_cb)
    UIManager:unschedule(self.auto_refresh_cb)
    UIManager:unschedule(self.pomodoro_tick_cb)
    if self.settings.auto_sync and self.settings.server_url ~= "" and NetworkMgr:isConnected() then
        local now = os.time()
        -- NOTE: KOReader draws the sleep screen *after* broadcasting "Suspend",
        -- so this download only lands on screen for the *next* sleep. It is a
        -- background heal, never a substitute for the sync-time download.
        local stale_lockscreen = self.settings.lockscreen_stale
        if stale_lockscreen or (now - StudyPanel.last_global_sync_ts) > 60 then
            self:flushOfflineQueues()
            if stale_lockscreen then
                self:healLockscreen(4, 8)
            else
                local expected_fp = self.settings.cached_state and self.settings.cached_state.fingerprint
                local ok = self:downloadLockscreen(4, 8, expected_fp)
                if not ok then self.settings.lockscreen_stale = true; self:saveSettings() end
            end
            StudyPanel.last_global_sync_ts = now
        end
    end
end

function StudyPanel:onNetworkConnected()
    StudyPanel.auto_sync_fail_until = 0
    StudyPanel.auto_sync_fail_count = 0
    if self.settings.auto_sync and self.settings.server_url ~= "" then
        UIManager:unschedule(self.silent_sync_cb)
        UIManager:scheduleIn(1, self.silent_sync_cb)
    end
    self:scheduleAutoRefresh()
end

-- --- Pomodoro Focus Timer ---

function StudyPanel:getPomodoroRuntime()
    if type(self.settings.pomodoro) ~= "table" then
        self.settings.pomodoro = {
            mode = "idle",
            paused = false,
            focus_minutes = nil,
            break_minutes = nil,
            end_ts = 0,
            remaining_sec = 0,
            task_title = "",
        }
    end
    return self.settings.pomodoro
end

function StudyPanel:getEffectivePomodoroFocusMinutes()
    local pomo = self:getPomodoroRuntime()
    if pomo.focus_minutes ~= nil then
        return math.max(5, tonumber(pomo.focus_minutes) or 25)
    end
    local state = self.settings.cached_state
    if state and state.settings and state.settings.pomodoro_focus_minutes ~= nil then
        return math.max(5, tonumber(state.settings.pomodoro_focus_minutes) or 25)
    end
    return 25
end

function StudyPanel:getEffectivePomodoroBreakMinutes()
    local pomo = self:getPomodoroRuntime()
    if pomo.break_minutes ~= nil then
        return math.max(1, tonumber(pomo.break_minutes) or 5)
    end
    local state = self.settings.cached_state
    if state and state.settings and state.settings.pomodoro_break_minutes ~= nil then
        return math.max(1, tonumber(state.settings.pomodoro_break_minutes) or 5)
    end
    return 5
end

function StudyPanel:getPomodoroRemainingSec()
    local pomo = self:getPomodoroRuntime()
    if pomo.mode == "idle" or not pomo.mode then
        return self:getEffectivePomodoroFocusMinutes() * 60
    end
    if pomo.paused then
        return math.max(0, tonumber(pomo.remaining_sec) or 0)
    end
    local rem = (tonumber(pomo.end_ts) or 0) - os.time()
    return rem > 0 and rem or 0
end

function StudyPanel:getPomodoroTodayStats()
    local state = self.settings.cached_state
    local today = (state and state.date) or os.date("%Y-%m-%d")
    local count = (state and state.pomodoro and tonumber(state.pomodoro.today_count)) or 0
    local minutes = (state and state.pomodoro and tonumber(state.pomodoro.today_minutes)) or 0
    if state and state.date ~= today then
        count = 0
        minutes = 0
    end
    return count, minutes
end

function StudyPanel:getPomodoroStatusText()
    local pomo = self:getPomodoroRuntime()
    local focus_m = self:getEffectivePomodoroFocusMinutes()
    local break_m = self:getEffectivePomodoroBreakMinutes()
    if pomo.mode == "idle" or not pomo.mode then
        return string.format("准备专注 (%d分 / 休%d分)", focus_m, break_m)
    end
    local rem_min = math.max(1, math.ceil(self:getPomodoroRemainingSec() / 60))
    if pomo.paused then
        local label = pomo.mode == "break" and "休息已暂停" or "专注已暂停"
        return string.format("%s · 剩 %d 分钟", label, rem_min)
    end
    if pomo.mode == "break" then
        return string.format("休息中 · 还剩 %d 分钟", rem_min)
    end
    return string.format("专注中 · 还剩 %d 分钟", rem_min)
end

function StudyPanel:schedulePomodoroTimer()
    if self.pomodoro_tick_cb then
        UIManager:unschedule(self.pomodoro_tick_cb)
    end
    local pomo = self:getPomodoroRuntime()
    if pomo.mode == "idle" or not pomo.mode or pomo.paused then
        return
    end
    local rem = self:getPomodoroRemainingSec()
    if rem <= 0 then
        UIManager:scheduleIn(0.2, self.pomodoro_tick_cb)
        return
    end
    -- Low-flash cadence: repaint SimpleUI/dashboard once per minute while visible;
    -- while reading a book, sleep until exact expiry.
    local wait_sec = rem
    if self.active_dashboard or SimpleUIBridge.isScreenVisible() then
        wait_sec = math.min(60, rem)
    end
    UIManager:scheduleIn(math.max(1, wait_sec), self.pomodoro_tick_cb)
end

function StudyPanel:recordPomodoroComplete(minutes, task_title)
    local today_str = (self.settings.cached_state and self.settings.cached_state.date) or os.date("%Y-%m-%d")
    local state = self.settings.cached_state
    if state then
        state.pomodoro = state.pomodoro or { today_count = 0, today_minutes = 0 }
        state.pomodoro.today_count = (tonumber(state.pomodoro.today_count) or 0) + 1
        state.pomodoro.today_minutes = (tonumber(state.pomodoro.today_minutes) or 0) + minutes
    end

    local payload = {
        minutes = minutes,
        task_title = task_title or "",
        session_date = today_str,
    }
    local synced = false
    if NetworkMgr:isConnected() and self.settings.server_url ~= "" then
        local ok, res = self:httpJson("POST", "/api/pomodoro/complete", payload, 2, 4)
        if ok then
            synced = true
            if state and type(res) == "table" and type(res.pomodoro) == "table" then
                state.pomodoro = res.pomodoro
            end
        end
    end
    if not synced then
        self.settings.pending_pomodoros = self.settings.pending_pomodoros or {}
        table.insert(self.settings.pending_pomodoros, payload)
    end
    self:saveSettings()
end

function StudyPanel:onPomodoroTick()
    local pomo = self:getPomodoroRuntime()
    if pomo.mode == "idle" or not pomo.mode or pomo.paused then
        return
    end
    local rem = self:getPomodoroRemainingSec()
    if rem > 0 then
        if SimpleUIBridge.isScreenVisible() then
            SimpleUIBridge.refresh()
        end
        if self.active_pomodoro_menu then
            self:refreshPomodoroMenu(self.active_pomodoro_menu)
        end
        if self.active_dashboard then
            self.active_dashboard:refreshView()
        end
        self:schedulePomodoroTimer()
        return
    end

    local finished_mode = pomo.mode
    local finished_mins = self:getEffectivePomodoroFocusMinutes()
    local break_mins = self:getEffectivePomodoroBreakMinutes()
    local finished_task = pomo.task_title or ""

    pomo.mode = "idle"
    pomo.paused = false
    pomo.end_ts = 0
    pomo.remaining_sec = finished_mins * 60
    self:saveSettings()

    if finished_mode == "focus" then
        self:recordPomodoroComplete(finished_mins, finished_task)
    end

    SimpleUIBridge.refresh()
    if self.active_pomodoro_menu then
        self:refreshPomodoroMenu(self.active_pomodoro_menu)
    end
    if self.active_dashboard then
        self.active_dashboard:refreshView()
    end

    if finished_mode == "focus" then
        local task_note = finished_task ~= "" and ("（" .. finished_task .. "）") or ""
        local box
        box = ConfirmBox:new{
            text = string.format("专注 %d 分钟完成%s！太棒啦，起来远眺休息 %d 分钟吧~", finished_mins, task_note, break_mins),
            ok_text = string.format("开始休息 %d 分钟", break_mins),
            cancel_text = _("先到这里"),
            ok_callback = function()
                self:startPomodoro("break", finished_task)
            end,
        }
        UIManager:show(box)
    else
        local box
        box = ConfirmBox:new{
            text = string.format("休息 %d 分钟结束啦，准备开始下一轮 %d 分钟专注吗？", break_mins, finished_mins),
            ok_text = _("再来一个番茄"),
            cancel_text = _("先休息"),
            ok_callback = function()
                self:startPomodoro("focus", finished_task)
            end,
        }
        UIManager:show(box)
    end
end

function StudyPanel:startPomodoro(mode, task_title)
    local pomo = self:getPomodoroRuntime()
    local target_mode = (mode == "break") and "break" or "focus"
    local mins = target_mode == "break"
        and self:getEffectivePomodoroBreakMinutes()
        or self:getEffectivePomodoroFocusMinutes()
    pomo.mode = target_mode
    pomo.paused = false
    pomo.remaining_sec = mins * 60
    pomo.end_ts = os.time() + mins * 60
    if task_title ~= nil then
        pomo.task_title = tostring(task_title)
    end
    self:saveSettings()
    self:schedulePomodoroTimer()
    SimpleUIBridge.refresh()
    if self.active_pomodoro_menu then
        self:refreshPomodoroMenu(self.active_pomodoro_menu)
    end
    if self.active_dashboard then
        self.active_dashboard:refreshView()
    end
end

function StudyPanel:pauseResumePomodoro()
    local pomo = self:getPomodoroRuntime()
    if pomo.mode == "idle" or not pomo.mode then
        self:startPomodoro("focus")
        return
    end
    if pomo.paused then
        pomo.paused = false
        local rem = math.max(1, tonumber(pomo.remaining_sec) or (self:getEffectivePomodoroFocusMinutes() * 60))
        pomo.end_ts = os.time() + rem
    else
        pomo.remaining_sec = self:getPomodoroRemainingSec()
        pomo.paused = true
        pomo.end_ts = 0
    end
    self:saveSettings()
    self:schedulePomodoroTimer()
    SimpleUIBridge.refresh()
    if self.active_pomodoro_menu then
        self:refreshPomodoroMenu(self.active_pomodoro_menu)
    end
    if self.active_dashboard then
        self.active_dashboard:refreshView()
    end
end

function StudyPanel:resetPomodoro()
    local pomo = self:getPomodoroRuntime()
    pomo.mode = "idle"
    pomo.paused = false
    pomo.end_ts = 0
    pomo.remaining_sec = self:getEffectivePomodoroFocusMinutes() * 60
    self:saveSettings()
    self:schedulePomodoroTimer()
    SimpleUIBridge.refresh()
    if self.active_pomodoro_menu then
        self:refreshPomodoroMenu(self.active_pomodoro_menu)
    end
    if self.active_dashboard then
        self.active_dashboard:refreshView()
    end
end

function StudyPanel:buildPomodoroMenuItems()
    local pomo = self:getPomodoroRuntime()
    local focus_m = self:getEffectivePomodoroFocusMinutes()
    local break_m = self:getEffectivePomodoroBreakMinutes()
    local cnt, mins = self:getPomodoroTodayStats()
    local title = "番茄专注钟"
    local subtitle = string.format("%s · 今日 %d 个 (%d分钟)", self:getPomodoroStatusText(), cnt, mins)
    local items = {}

    if pomo.mode == "idle" or not pomo.mode then
        table.insert(items, {
            text = string.format("开始专注（%d 分钟）", focus_m),
            bold = true,
            pomo_action = "start_focus",
        })
        table.insert(items, {
            text = string.format("开始休息（%d 分钟）", break_m),
            pomo_action = "start_break",
        })
    else
        table.insert(items, {
            text = pomo.paused and "继续倒计时" or "暂停倒计时",
            bold = true,
            pomo_action = "pause_resume",
        })
        table.insert(items, {
            text = pomo.mode == "break"
                and string.format("切回专注（%d 分钟）", focus_m)
                or string.format("切到休息（%d 分钟）", break_m),
            pomo_action = pomo.mode == "break" and "start_focus" or "start_break",
        })
        table.insert(items, {
            text = "重置番茄钟",
            pomo_action = "reset",
        })
    end

    -- Bind an undone task for focus context
    local state = self.settings.cached_state
    if state and type(state.todos) == "table" and #state.todos > 0 then
        local current_task = pomo.task_title or ""
        table.insert(items, {
            text = current_task ~= ""
                and ("当前专注任务：" .. current_task .. "（点此取消绑定）")
                or "自由专注（点下方任务可绑定专注）",
            dim = current_task == "",
            pomo_action = "clear_task",
        })
        for _i, t in ipairs(state.todos) do
            if not t.done then
                table.insert(items, {
                    text = "  专注此项：" .. tostring(t.title or ""),
                    mandatory = (t.title == current_task) and "当前" or nil,
                    pomo_action = "bind_task",
                    task_title = tostring(t.title or ""),
                })
            end
        end
    end

    local presets = {
        { label = "专注时长：跟随服务端设置", val = nil },
        { label = "专注时长：15 分钟（轻量）", val = 15 },
        { label = "专注时长：25 分钟（标准）", val = 25 },
        { label = "专注时长：40 分钟（深度）", val = 40 },
    }
    for _i, pr in ipairs(presets) do
        local is_cur = (pomo.focus_minutes == pr.val)
        table.insert(items, {
            text = pr.label,
            mandatory = is_cur and "✓" or nil,
            pomo_action = "set_focus",
            focus_val = pr.val,
        })
    end

    return items, title, subtitle
end

function StudyPanel:refreshPomodoroMenu(menu_self)
    local items, title, subtitle = self:buildPomodoroMenuItems()
    menu_self:switchItemTable(title, items, -1, nil, subtitle)
end

function StudyPanel:openDashboard(initial_tab)
    local tab = initial_tab or "overview"
    if NetworkMgr:isConnected() and self.settings.auto_sync and self.settings.server_url ~= "" then
        if (os.time() - StudyPanel.last_global_sync_ts) > 10 then
            self:syncAll(false, true)
        end
    end
    if self.active_dashboard then
        self.active_dashboard:switchTab(tab)
        return
    end
    local dash = StudyPanelDashboard:new{
        plugin = self,
        active_tab = tab,
        close_callback = function()
            self.active_dashboard = nil
        end,
    }
    self.active_dashboard = dash
    UIManager:show(dash)
    self:schedulePomodoroTimer()
end

function StudyPanel:openPomodoroMenu()
    self:openDashboard("pomodoro")
end

-- --- Interactive UI: Task Menu & Timetable Viewer ---

function StudyPanel:buildSummaryText(state)
    if not state then
        return "还没有同步过数据，请先连上 Wi-Fi 点击「立即同步」。"
    end
    local lines = {}
    local settings = state.settings or {}
    local child = settings.child_name or "小宝贝"
    local stats = state.stats or {}
    table.insert(lines, string.format("%s  %s   |   %s 今日进度：%d / %d (%d%%)",
        state.date or "", state.weekday_cn or "", child, stats.done or 0, stats.total or 0, stats.percent or 0))
    table.insert(lines, "")
    table.insert(lines, "\u{f075} " .. (settings.parent_title or "爸爸妈妈的话") .. "：")
    table.insert(lines, settings.encouragement or "加油！")
    table.insert(lines, "")

    local function appendCourses(header, list)
        table.insert(lines, "\u{f073} " .. header .. "：")
        if not list or #list == 0 then
            table.insert(lines, "  （暂无安排课程）")
        else
            for _i, c in ipairs(list) do
                local note = (c.note and c.note ~= "") and ("  [带: " .. c.note .. "]") or ""
                table.insert(lines, string.format("  %s  %s%s", c.period_label or "", c.subject or "", note))
            end
        end
        table.insert(lines, "")
    end

    appendCourses("今日课程表 (" .. (state.weekday_cn or "") .. ")", state.today_timetable)
    appendCourses("明日课程预览 (" .. (state.tomorrow_weekday_cn or "") .. ")", state.tomorrow_timetable)

    table.insert(lines, "\u{f046} 今日任务：")
    if not state.todos or #state.todos == 0 then
        table.insert(lines, "  （今天还没有任务）")
    else
        for _i, t in ipairs(state.todos) do
            local box = t.done and "\u{f046}" or "\u{f096}"
            local tm = (t.time_hint and t.time_hint ~= "") and (" (" .. t.time_hint .. ")") or ""
            table.insert(lines, string.format("  %s %s%s", box, t.title or "", tm))
        end
    end

    return table.concat(lines, "\n")
end

function StudyPanel:showTimetableViewer()
    self:openDashboard("timetable")
end

function StudyPanel:toggleTodoItem(todo, menu_self)
    local new_done = not todo.done
    todo.done = new_done

    -- Recompute stats in local cache immediately
    local state = self.settings.cached_state
    if state and state.todos then
        local done_cnt = 0
        for _i, t in ipairs(state.todos) do
            if t.done then done_cnt = done_cnt + 1 end
        end
        state.stats = {
            total = #state.todos,
            done = done_cnt,
            percent = #state.todos > 0 and math.floor(done_cnt * 100 / #state.todos + 0.5) or 0,
        }
        -- The local snapshot just diverged from the server one, so its
        -- fingerprint no longer describes it: drop it rather than comparing the
        -- freshly rendered lockscreen against a value we know is out of date.
        state.fingerprint = nil
    end
    self:saveSettings()

    local synced = false
    if NetworkMgr:isConnected() and self.settings.server_url ~= "" then
        local ok = self:httpJson("POST", "/api/todos/" .. tostring(todo.id) .. "/toggle", { done = new_done }, 2, 4)
        if ok then
            synced = true
            local ls_ok = self:downloadLockscreen(4, 10)
            self.settings.lockscreen_stale = not ls_ok
            self:saveSettings()
        end
    end

    if not synced then
        -- Coalesce pending toggle for same id
        local today_str = (state and state.date) or os.date("%Y-%m-%d")
        local updated_existing = false
        for _i, op in ipairs(self.settings.pending_toggles) do
            if op.id == todo.id then
                op.done = new_done
                op.date = today_str
                updated_existing = true
                break
            end
        end
        if not updated_existing then
            table.insert(self.settings.pending_toggles, { id = todo.id, done = new_done, date = today_str })
        end
        self:saveSettings()
    end

    if menu_self then
        self:refreshTaskMenu(menu_self)
    end
    SimpleUIBridge.refresh()
end

function StudyPanel:buildTaskMenuItems()
    local state = self.settings.cached_state
    local items = {}

    if not state then
        table.insert(items, {
            text = _("尚未同步今日数据，点此立即同步"),
            bold = true,
            action_type = "sync",
        })
        table.insert(items, {
            text = _("设置服务器地址"),
            action_type = "config_url",
        })
        return items, _("StudyPanel"), _("未连接同步")
    end

    local settings = state.settings or {}
    local stats = state.stats or {}
    local title = string.format("今日任务 (%d/%d)", stats.done or 0, stats.total or 0)
    local subtitle = string.format("%s %s · %s", state.date or "", state.weekday_cn or "", settings.child_name or "")

    table.insert(items, {
        text = "\u{f075} " .. (settings.encouragement or "加油！"),
        mandatory = "查看全部",
        action_type = "viewer",
    })

    local tt_list = state.active_timetable or {}
    local subjects = {}
    for _i, c in ipairs(tt_list) do
        table.insert(subjects, c.subject or "")
    end
    local tt_summary = #subjects > 0 and table.concat(subjects, " ") or "今日无课程"
    table.insert(items, {
        text = "\u{f073} " .. (state.active_timetable_title or "课程表") .. "：" .. tt_summary,
        mandatory = "详情",
        action_type = "viewer",
    })

    if not state.todos or #state.todos == 0 then
        table.insert(items, {
            text = _("今天暂无 Todo 任务，尽情看书吧~"),
            dim = true,
            action_type = "noop",
        })
    else
        for _i, todo in ipairs(state.todos) do
            local prefix = todo.done and "\u{f046} " or "\u{f096} "
            local right = (todo.time_hint and todo.time_hint ~= "") and todo.time_hint or (todo.category or "")
            table.insert(items, {
                text = prefix .. (todo.title or ""),
                mandatory = right,
                bold = not todo.done,
                dim = todo.done,
                todo = todo,
                action_type = "toggle_todo",
            })
        end
    end

    local pomo_cnt, pomo_mins = self:getPomodoroTodayStats()
    table.insert(items, {
        text = "\u{f017} 番茄专注钟：" .. self:getPomodoroStatusText(),
        mandatory = string.format("今日%d个(%d分)", pomo_cnt, pomo_mins),
        action_type = "pomodoro",
    })

    local pending_cnt = self:getPendingCount()
    local sync_label
    if pending_cnt > 0 then
        sync_label = string.format("\u{f021} 同步数据并上传离线队列 (%d)", pending_cnt)
    elseif self.settings.lockscreen_stale then
        sync_label = "\u{f021} ⚠ 锁屏图片未更新，点此重新同步"
    else
        sync_label = "\u{f021} 立即同步并更新锁屏"
    end
    table.insert(items, {
        text = sync_label,
        action_type = "sync",
    })

    -- A panel image that KOReader never draws on suspend is invisible to the
    -- user, so surface it here instead of leaving them staring at a stale or
    -- completely different sleep screen.
    if self:screensaverMisbound() then
        table.insert(items, {
            text = "\u{f071} 休眠锁屏未绑定本插件，点此修复",
            bold = true,
            action_type = "bind_screensaver",
        })
    end

    return items, title, subtitle
end

-- True when KOReader's screensaver was configured but does not point at our
-- generated PNG (e.g. a book cover, another image, or a static copy pushed by
-- some other tool). Never configured at all is not reported: that is not a bug.
function StudyPanel:screensaverMisbound()
    if not G_reader_settings then return false end
    local stype = G_reader_settings:readSetting("screensaver_type")
    local bound = G_reader_settings:readSetting("screensaver_document_cover")
    if stype == nil and bound == nil then return false end
    return stype ~= "document_cover" or bound ~= self:getLockscreenPath()
end

function StudyPanel:refreshTaskMenu(menu_self)
    local items, title, subtitle = self:buildTaskMenuItems()
    menu_self:switchItemTable(title, items, -1, nil, subtitle)
end

function StudyPanel:openTaskMenu()
    self:openDashboard("todos")
end

-- --- Settings & Configuration ---

function StudyPanel:applyAsScreensaver()
    self:ensureDataDir()
    local target = self:getLockscreenPath()
    local download_err = nil
    if lfs.attributes(target, "mode") ~= "file" and NetworkMgr:isConnected() and self.settings.server_url ~= "" then
        local expected_fp = self.settings.cached_state and self.settings.cached_state.fingerprint
        local ok, info = self:downloadLockscreen(6, 15, expected_fp)
        if not ok then
            download_err = tostring(info)
            self.settings.lockscreen_stale = true
            self:saveSettings()
        end
    end
    G_reader_settings:saveSetting("screensaver_type", "document_cover")
    G_reader_settings:saveSetting("screensaver_document_cover", target)
    G_reader_settings:saveSetting("screensaver_stretch_images", false)
    G_reader_settings:saveSetting("screensaver_show_message", false)
    G_reader_settings:saveSetting("screensaver_hide_fallback_msg", true)

    local msg
    if lfs.attributes(target, "mode") == "file" then
        msg = _("已设为 KOReader 休眠锁屏壁纸！以后合盖或按电源键休眠就会显示今日课程与任务。")
    elseif download_err then
        msg = _("已绑定锁屏壁纸路径，但锁屏图片下载失败：") .. download_err
            .. _("\n请检查服务器地址与 Wi-Fi 后再点一次「立即同步并更新锁屏」。")
    else
        msg = _("已绑定 KOReader 锁屏壁纸路径！请再点一次「立即同步并更新锁屏」把锁屏图拉到本地即可。")
    end
    UIManager:show(InfoMessage:new{ text = msg, timeout = 5 })
end

-- --- Server Profiles (Multi-Server Quick Switch) ---

local function defaultProfileName(url)
    local host = tostring(url or ""):match("^https?://([^/]+)")
    return (host and host ~= "") and host or "服务器"
end

function StudyPanel:ensureServerProfiles()
    if type(self.settings.server_profiles) ~= "table" then
        self.settings.server_profiles = {}
    end
    local cur_url = normalizeUrl(self.settings.server_url or "")
    if cur_url ~= "" then
        local found = false
        for _i, p in ipairs(self.settings.server_profiles) do
            if normalizeUrl(p.url or "") == cur_url then
                found = true
                break
            end
        end
        if not found then
            table.insert(self.settings.server_profiles, {
                name = defaultProfileName(cur_url),
                url = cur_url,
                token = self.settings.device_token or "",
            })
        end
    end
end

function StudyPanel:upsertServerProfile(name, url, token)
    local clean_url = normalizeUrl(url)
    if clean_url == "" then return end
    local clean_name = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if clean_name == "" then
        clean_name = defaultProfileName(clean_url)
    end
    local clean_tok = tostring(token or ""):gsub("^%s+", ""):gsub("%s+$", "")
    self:ensureServerProfiles()
    for _i, p in ipairs(self.settings.server_profiles) do
        if normalizeUrl(p.url or "") == clean_url then
            p.name = clean_name
            p.url = clean_url
            p.token = clean_tok
            return
        end
    end
    table.insert(self.settings.server_profiles, {
        name = clean_name,
        url = clean_url,
        token = clean_tok,
    })
end

function StudyPanel:selectServerProfile(idx)
    self:ensureServerProfiles()
    local prof = self.settings.server_profiles[idx]
    if not prof or not prof.url or prof.url == "" then return end
    self.settings.server_url = normalizeUrl(prof.url)
    self.settings.device_token = prof.token or ""
    self.settings.lockscreen_stale = true
    self.settings.lockscreen_synced_fp = ""
    StudyPanel.auto_sync_fail_until = 0
    StudyPanel.auto_sync_fail_count = 0
    self:saveSettings()
    if G_reader_settings then G_reader_settings:flush() end
    if self.active_dashboard then
        self.active_dashboard:refreshView()
    end
    self:manualSync()
end

function StudyPanel:deleteServerProfile(idx)
    self:ensureServerProfiles()
    if idx < 1 or idx > #self.settings.server_profiles then return end
    table.remove(self.settings.server_profiles, idx)
    self:saveSettings()
    if self.active_dashboard then
        self.active_dashboard:refreshView()
    end
end

function StudyPanel:promptAddServerProfile()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("新增服务器配置"),
        fields = {
            {
                text = "",
                hint = _("名称（如：本地测试 / 家中NAS）"),
            },
            {
                text = "http://",
                hint = _("地址（如：http://192.168.1.10:8686）"),
            },
            {
                text = "",
                hint = _("设备令牌 DEVICE_TOKEN（可选，无则留空）"),
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("保存并切换"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        local name = fields[1] or ""
                        local url = normalizeUrl(fields[2] or "")
                        local tok = (fields[3] or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        if url == "" or url == "http://" or url == "https://" then
                            UIManager:show(InfoMessage:new{ text = _("请输入有效的服务器地址"), timeout = 3 })
                            return
                        end
                        self:upsertServerProfile(name, url, tok)
                        self.settings.server_url = url
                        self.settings.device_token = tok
                        self.settings.lockscreen_stale = true
                        self.settings.lockscreen_synced_fp = ""
                        self:saveSettings()
                        if G_reader_settings then G_reader_settings:flush() end
                        if self.active_dashboard then
                            self.active_dashboard:refreshView()
                        end
                        self:manualSync()
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function StudyPanel:promptServerUrl()
    self:ensureServerProfiles()
    local cur_url = normalizeUrl(self.settings.server_url or "")
    local active_idx = nil
    local cur_name = ""
    for i, p in ipairs(self.settings.server_profiles) do
        if normalizeUrl(p.url or "") == cur_url and cur_url ~= "" then
            active_idx = i
            cur_name = p.name or ""
            break
        end
    end
    local dialog
    dialog = MultiInputDialog:new{
        title = _("编辑当前服务器"),
        fields = {
            {
                text = cur_name,
                hint = _("别名（如：本地测试 / 家中NAS）"),
            },
            {
                text = cur_url ~= "" and cur_url or "http://192.168.1.10:8686",
                hint = _("地址（如：http://192.168.1.10:8686）"),
            },
            {
                text = self.settings.device_token or "",
                hint = _("设备令牌 DEVICE_TOKEN（可选，无则留空）"),
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("保存并同步"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        local new_name = (fields[1] or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        local new_url = normalizeUrl(fields[2] or "")
                        local new_tok = (fields[3] or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        if new_url == "" or new_url == "http://" or new_url == "https://" then
                            UIManager:show(InfoMessage:new{ text = _("请输入有效的服务器地址"), timeout = 3 })
                            return
                        end
                        if new_name == "" then
                            new_name = defaultProfileName(new_url)
                        end
                        if active_idx and self.settings.server_profiles[active_idx] then
                            self.settings.server_profiles[active_idx].name = new_name
                            self.settings.server_profiles[active_idx].url = new_url
                            self.settings.server_profiles[active_idx].token = new_tok
                        else
                            self:upsertServerProfile(new_name, new_url, new_tok)
                        end
                        self.settings.server_url = new_url
                        self.settings.device_token = new_tok
                        self.settings.lockscreen_stale = true
                        self.settings.lockscreen_synced_fp = ""
                        self:saveSettings()
                        if G_reader_settings then G_reader_settings:flush() end
                        if self.active_dashboard then
                            self.active_dashboard:refreshView()
                        end
                        self:manualSync()
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function StudyPanel:promptDeviceToken()
    local dialog
    dialog = InputDialog:new{
        title = _("设备访问令牌 (可选)"),
        input = self.settings.device_token or "",
        input_hint = _("如果服务端未设置 DEVICE_TOKEN 请留空"),
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("保存"),
                    is_enter_default = true,
                    callback = function()
                        self.settings.device_token = dialog:getInputText():gsub("^%s+", ""):gsub("%s+$", "")
                        self:saveSettings()
                        if G_reader_settings then G_reader_settings:flush() end
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function StudyPanel:addToMainMenu(menu_items)
    menu_items.studypanel = {
        text = _("StudyPanel"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("打开 StudyPanel 详情面板"),
                callback = function()
                    self:openDashboard("overview")
                end,
            },
            {
                text_func = function()
                    local state = self.settings.cached_state
                    if state and state.stats then
                        return string.format("今日任务打卡 (%d/%d)", state.stats.done or 0, state.stats.total or 0)
                    end
                    return _("今日任务打卡")
                end,
                callback = function()
                    self:openDashboard("todos")
                end,
            },
            {
                text = _("查看课程表"),
                callback = function()
                    self:openDashboard("timetable")
                end,
            },
            {
                text_func = function()
                    return "番茄专注钟（" .. self:getPomodoroStatusText() .. "）"
                end,
                callback = function()
                    self:openDashboard("pomodoro")
                end,
            },
            {
                text = _("立即同步并更新锁屏"),
                callback = function()
                    self:manualSync()
                end,
                separator = true,
            },
            {
                text = _("设为 KOReader 休眠锁屏壁纸"),
                callback = function()
                    self:applyAsScreensaver()
                end,
                separator = true,
            },
            {
                text = _("设置"),
                sub_item_table = {
                    {
                        text_func = function()
                            local url = self.settings.server_url ~= "" and self.settings.server_url or "未设置"
                            return "切换 / 管理服务器 (" .. url .. ")"
                        end,
                        sub_item_table_func = function()
                            self:ensureServerProfiles()
                            local rows = {}
                            local cur_url = normalizeUrl(self.settings.server_url or "")
                            for idx, prof in ipairs(self.settings.server_profiles) do
                                local i_copy = idx
                                local is_cur = (normalizeUrl(prof.url or "") == cur_url)
                                table.insert(rows, {
                                    text = tostring(prof.name or "服务器") .. " (" .. tostring(prof.url or "") .. ")",
                                    checked_func = function() return is_cur end,
                                    radio = true,
                                    callback = function()
                                        self:selectServerProfile(i_copy)
                                    end,
                                })
                            end
                            table.insert(rows, {
                                text = _("+ 新增服务器配置"),
                                callback = function()
                                    self:promptAddServerProfile()
                                end,
                            })
                            table.insert(rows, {
                                text = _("手动编辑当前地址"),
                                callback = function()
                                    self:promptServerUrl()
                                end,
                            })
                            return rows
                        end,
                    },
                    {
                        text = _("设备访问令牌 (DEVICE_TOKEN)"),
                        keep_menu_open = true,
                        callback = function()
                            self:promptDeviceToken()
                        end,
                    },
                    {
                        text = _("已联网时自动静默同步"),
                        checked_func = function() return self.settings.auto_sync end,
                        callback = function()
                            self.settings.auto_sync = not self.settings.auto_sync
                            self:saveSettings()
                            self:scheduleAutoRefresh()
                        end,
                    },
                    {
                        text_func = function()
                            local mins = tonumber(self.settings.refresh_minutes) or 2
                            return mins > 0
                                and string.format("小组件自动刷新（每 %d 分钟）", mins)
                                or "小组件自动刷新（已关闭）"
                        end,
                        sub_item_table = {
                            {
                                text = _("关闭（仅手动同步）"),
                                checked_func = function() return (tonumber(self.settings.refresh_minutes) or 2) <= 0 end,
                                radio = true,
                                callback = function()
                                    self.settings.refresh_minutes = 0
                                    self:saveSettings()
                                    self:scheduleAutoRefresh()
                                end,
                            },
                            {
                                text = _("每 1 分钟"),
                                checked_func = function() return tonumber(self.settings.refresh_minutes) == 1 end,
                                radio = true,
                                callback = function()
                                    self.settings.refresh_minutes = 1
                                    self:saveSettings()
                                    self:scheduleAutoRefresh()
                                end,
                            },
                            {
                                text = _("每 2 分钟（推荐）"),
                                checked_func = function() return tonumber(self.settings.refresh_minutes) == 2 end,
                                radio = true,
                                callback = function()
                                    self.settings.refresh_minutes = 2
                                    self:saveSettings()
                                    self:scheduleAutoRefresh()
                                end,
                            },
                            {
                                text = _("每 5 分钟"),
                                checked_func = function() return tonumber(self.settings.refresh_minutes) == 5 end,
                                radio = true,
                                callback = function()
                                    self.settings.refresh_minutes = 5
                                    self:saveSettings()
                                    self:scheduleAutoRefresh()
                                end,
                            },
                            {
                                text = _("每 10 分钟"),
                                checked_func = function() return tonumber(self.settings.refresh_minutes) == 10 end,
                                radio = true,
                                callback = function()
                                    self.settings.refresh_minutes = 10
                                    self:saveSettings()
                                    self:scheduleAutoRefresh()
                                end,
                            },
                        },
                    },
                    {
                        text_func = function()
                            local mins = self:getEffectiveRestMinutes()
                            return mins > 0
                                and string.format("护眼休息提醒（每 %d 分钟）", mins)
                                or "护眼休息提醒（已关闭）"
                        end,
                        sub_item_table = {
                            {
                                text = _("跟随服务端设置"),
                                checked_func = function() return self.settings.rest_minutes == nil end,
                                radio = true,
                                callback = function()
                                    self.settings.rest_minutes = nil
                                    self:saveSettings()
                                    self:scheduleRestTimer()
                                end,
                            },
                            {
                                text = _("每 20 分钟提醒"),
                                checked_func = function() return self.settings.rest_minutes == 20 end,
                                radio = true,
                                callback = function()
                                    self.settings.rest_minutes = 20
                                    self:saveSettings()
                                    self:scheduleRestTimer()
                                end,
                            },
                            {
                                text = _("每 30 分钟提醒"),
                                checked_func = function() return self.settings.rest_minutes == 30 end,
                                radio = true,
                                callback = function()
                                    self.settings.rest_minutes = 30
                                    self:saveSettings()
                                    self:scheduleRestTimer()
                                end,
                            },
                            {
                                text = _("每 45 分钟提醒"),
                                checked_func = function() return self.settings.rest_minutes == 45 end,
                                radio = true,
                                callback = function()
                                    self.settings.rest_minutes = 45
                                    self:saveSettings()
                                    self:scheduleRestTimer()
                                end,
                            },
                            {
                                text = _("关闭护眼提醒"),
                                checked_func = function() return self.settings.rest_minutes == 0 end,
                                radio = true,
                                callback = function()
                                    self.settings.rest_minutes = 0
                                    self:saveSettings()
                                    self:scheduleRestTimer()
                                end,
                            },
                        },
                    },
                },
            },
        },
    }
end

return StudyPanel
