--[[--
NAS Planner plugin for KOReader (Kindle Paperwhite 3).
Syncs timetable, daily todos, parent encouragement, reminders, and lockscreen PNG
with a self-hosted NAS Docker service.
--]]--

local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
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
local _ = require("gettext")

local NasPlanner = WidgetContainer:extend{
    name = "nasplanner",
    is_doc_only = false,
    settings_file = DataStorage:getSettingsDir() .. "/nasplanner.lua",
    data_subdir = DataStorage:getDataDir() .. "/nasplanner",
    lockscreen_filename = "lockscreen.png",

    -- Shared across FileManager <-> ReaderUI transitions
    last_global_sync_ts = 0,
    shown_reminder_ids = {},
}

local DEFAULT_SETTINGS = {
    server_url = "",
    device_token = "",
    auto_sync = true,
    rest_minutes = nil, -- nil = follow NAS server setting; 0 = off; >0 = custom minutes
    cached_state = nil,
    pending_toggles = {},
    pending_acks = {},
}

local function normalizeUrl(raw)
    if not raw then return "" end
    local trimmed = raw:gsub("^%s+", ""):gsub("%s+$", ""):gsub("/+$", "")
    if trimmed ~= "" and not trimmed:match("^https?://") then
        trimmed = "http://" .. trimmed
    end
    return trimmed
end

function NasPlanner:getLockscreenPath()
    return self.data_subdir .. "/" .. self.lockscreen_filename
end

function NasPlanner:ensureDataDir()
    if lfs.attributes(self.data_subdir, "mode") ~= "directory" then
        util.makePath(self.data_subdir)
    end
end

function NasPlanner:loadSettings()
    if not NasPlanner.settings_obj then
        NasPlanner.settings_obj = LuaSettings:open(self.settings_file)
    end
    local saved = NasPlanner.settings_obj:readSetting("nasplanner")
    if type(saved) ~= "table" then
        saved = {}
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
    self.settings = saved
end

function NasPlanner:saveSettings()
    if NasPlanner.settings_obj then
        NasPlanner.settings_obj:saveSetting("nasplanner", self.settings)
        NasPlanner.settings_obj:flush()
    end
end

function NasPlanner:onDispatcherRegisterActions()
    Dispatcher:registerAction("nasplanner_open_tasks", {
        category = "none",
        event = "NasPlannerOpenTasks",
        title = _("今日任务与课表：打开面板"),
        general = true,
    })
    Dispatcher:registerAction("nasplanner_sync", {
        category = "none",
        event = "NasPlannerSyncNow",
        title = _("今日任务与课表：立即同步"),
        general = true,
    })
end

function NasPlanner:init()
    self:ensureDataDir()
    self:loadSettings()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)

    self.rest_timer_cb = function()
        self:onRestTimerExpired()
    end
    self.silent_sync_cb = function()
        self:silentSync(false)
    end

    if self.ui.document then
        self:scheduleRestTimer()
    end

    if self.settings.auto_sync and self.settings.server_url ~= "" then
        UIManager:scheduleIn(2, self.silent_sync_cb)
    end
end

function NasPlanner:onCloseWidget()
    UIManager:unschedule(self.rest_timer_cb)
    UIManager:unschedule(self.silent_sync_cb)
    self.active_menu = nil
end

function NasPlanner:onNasPlannerOpenTasks()
    self:openTaskMenu()
    return true
end

function NasPlanner:onNasPlannerSyncNow()
    self:manualSync()
    return true
end

-- --- Networking Helpers ---

function NasPlanner:buildHeaders(extra)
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

function NasPlanner:httpJson(method, path, payload_tbl, block_timeout, total_timeout)
    if not self.settings.server_url or self.settings.server_url == "" then
        return false, "未设置 NAS 地址"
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
    local _, code, resp_headers, status = socket.skip(1, http.request{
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
    return true, decoded
end

function NasPlanner:downloadLockscreen(block_timeout, total_timeout)
    if not self.settings.server_url or self.settings.server_url == "" then
        return false, "未设置 NAS 地址"
    end
    self:ensureDataDir()

    local tmp_path = self:getLockscreenPath() .. ".tmp"
    local final_path = self:getLockscreenPath()
    local f, err = io.open(tmp_path, "wb")
    if not f then
        return false, "无法写入缓存文件: " .. tostring(err)
    end

    socketutil:set_timeout(block_timeout or 4, total_timeout or 10)
    local _, code, resp_headers, status = socket.skip(1, http.request{
        url = self.settings.server_url .. "/api/lockscreen.png",
        method = "GET",
        headers = self:buildHeaders(),
        sink = ltn12.sink.file(f),
    })
    socketutil:reset_timeout()

    if resp_headers == nil or code ~= 200 then
        os.remove(tmp_path)
        return false, tostring(status or code or "下载失败")
    end

    -- Verify PNG magic header (\137PNG) before swapping
    local check = io.open(tmp_path, "rb")
    local magic = check and check:read(4) or nil
    if check then check:close() end
    if magic ~= "\137PNG" then
        os.remove(tmp_path)
        return false, "锁屏图片格式校验失败"
    end

    os.remove(final_path)
    local renamed, rename_err = os.rename(tmp_path, final_path)
    if not renamed then
        os.remove(tmp_path)
        return false, "替换锁屏文件失败: " .. tostring(rename_err)
    end
    return true, final_path
end

function NasPlanner:flushOfflineQueues()
    if #self.settings.pending_toggles > 0 then
        local remaining = {}
        for _, op in ipairs(self.settings.pending_toggles) do
            local ok = self:httpJson("POST", "/api/todos/" .. tostring(op.id) .. "/toggle", { done = op.done }, 2, 4)
            if not ok then
                table.insert(remaining, op)
            end
        end
        self.settings.pending_toggles = remaining
        self:saveSettings()
    end

    if #self.settings.pending_acks > 0 then
        local remaining_acks = {}
        for _, rem_id in ipairs(self.settings.pending_acks) do
            local ok = self:httpJson("POST", "/api/reminders/" .. tostring(rem_id) .. "/ack", nil, 2, 4)
            if not ok then
                table.insert(remaining_acks, rem_id)
            end
        end
        self.settings.pending_acks = remaining_acks
        self:saveSettings()
    end
end

function NasPlanner:syncAll(interactive, refresh_lockscreen)
    if not self.settings.server_url or self.settings.server_url == "" then
        if interactive then
            UIManager:show(InfoMessage:new{
                text = _("请先在「设置 -> 设置 NAS 地址」中填写你的 NAS IP 与端口（例如 http://192.168.1.10:8686）。"),
            })
        end
        return false
    end

    self:flushOfflineQueues()
    local ok, data_or_err = self:httpJson("GET", "/api/state", nil, 3, 6)
    if not ok then
        logger.warn("NasPlanner: sync failed:", data_or_err)
        if interactive then
            UIManager:show(InfoMessage:new{
                text = _("同步 NAS 失败：") .. tostring(data_or_err),
                timeout = 4,
            })
        end
        return false
    end

    self.settings.cached_state = data_or_err
    self:saveSettings()
    NasPlanner.last_global_sync_ts = os.time()

    if refresh_lockscreen ~= false then
        self:downloadLockscreen(4, 8)
    end

    -- Refresh eye-rest timer if NAS config changed
    if self.ui.document and self.settings.rest_minutes == nil then
        self:scheduleRestTimer()
    end

    self:processPendingReminders(data_or_err.pending_reminders)

    if self.active_menu then
        self:refreshTaskMenu(self.active_menu)
    end
    return true
end

function NasPlanner:silentSync(force)
    if not self.settings.auto_sync or self.settings.server_url == "" then
        return
    end
    if not NetworkMgr:isConnected() then
        return
    end
    local now = os.time()
    if not force and (now - NasPlanner.last_global_sync_ts) < 20 then
        return
    end
    self:syncAll(false, true)
end

function NasPlanner:manualSync()
    if self.settings.server_url == "" then
        self:promptServerUrl()
        return
    end
    NetworkMgr:runWhenConnected(function()
        local wait_msg = InfoMessage:new{ text = _("正在同步 NAS 计划与锁屏看板…") }
        UIManager:show(wait_msg)
        UIManager:forceRePaint()
        local ok = self:syncAll(true, true)
        UIManager:close(wait_msg)
        if ok then
            local stats = self.settings.cached_state and self.settings.cached_state.stats or {}
            UIManager:show(InfoMessage:new{
                text = string.format("同步成功！今日已完成 %d / %d 项任务。", stats.done or 0, stats.total or 0),
                timeout = 3,
            })
        end
    end)
end

-- --- Reminders & Eye-Rest Timer ---

function NasPlanner:ackReminder(rem_id)
    if NetworkMgr:isConnected() then
        local ok = self:httpJson("POST", "/api/reminders/" .. tostring(rem_id) .. "/ack", nil, 2, 4)
        if ok then return end
    end
    table.insert(self.settings.pending_acks, rem_id)
    self:saveSettings()
end

function NasPlanner:processPendingReminders(reminders)
    if type(reminders) ~= "table" or #reminders == 0 then
        return
    end
    for _, rem in ipairs(reminders) do
        local rid = rem.id
        if rid and not NasPlanner.shown_reminder_ids[rid] then
            NasPlanner.shown_reminder_ids[rid] = true
            local prefix = (rem.trigger_time and rem.trigger_time ~= "") and ("[" .. rem.trigger_time .. "] ") or ""
            local box
            box = ConfirmBox:new{
                text = "★ 爸爸妈妈提醒你：\n\n" .. prefix .. tostring(rem.message or ""),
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

function NasPlanner:getEffectiveRestMinutes()
    if self.settings.rest_minutes ~= nil then
        return tonumber(self.settings.rest_minutes) or 0
    end
    local state = self.settings.cached_state
    if state and state.settings and state.settings.rest_reminder_minutes ~= nil then
        return tonumber(state.settings.rest_reminder_minutes) or 30
    end
    return 30
end

function NasPlanner:scheduleRestTimer()
    UIManager:unschedule(self.rest_timer_cb)
    local mins = self:getEffectiveRestMinutes()
    if mins > 0 and self.ui.document then
        UIManager:scheduleIn(mins * 60, self.rest_timer_cb)
    end
end

function NasPlanner:onRestTimerExpired()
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

function NasPlanner:onResume()
    if self.ui.document then
        self:scheduleRestTimer()
    end
    if self.settings.auto_sync and self.settings.server_url ~= "" then
        UIManager:unschedule(self.silent_sync_cb)
        UIManager:scheduleIn(1.5, self.silent_sync_cb)
    end
end

function NasPlanner:onSuspend()
    UIManager:unschedule(self.rest_timer_cb)
    if self.settings.auto_sync and self.settings.server_url ~= "" and NetworkMgr:isConnected() then
        local now = os.time()
        if (now - NasPlanner.last_global_sync_ts) > 60 then
            self:flushOfflineQueues()
            self:downloadLockscreen(2, 4)
            NasPlanner.last_global_sync_ts = now
        end
    end
end

function NasPlanner:onNetworkConnected()
    if self.settings.auto_sync and self.settings.server_url ~= "" then
        UIManager:unschedule(self.silent_sync_cb)
        UIManager:scheduleIn(1, self.silent_sync_cb)
    end
end

-- --- Interactive UI: Task Menu & Timetable Viewer ---

function NasPlanner:buildSummaryText(state)
    if not state then
        return "还没有同步过数据，请先连上家庭 Wi-Fi 点击「立即同步」。"
    end
    local lines = {}
    local settings = state.settings or {}
    local child = settings.child_name or "小宝贝"
    local stats = state.stats or {}
    table.insert(lines, string.format("%s  %s   |   %s 今日进度：%d / %d (%d%%)",
        state.date or "", state.weekday_cn or "", child, stats.done or 0, stats.total or 0, stats.percent or 0))
    table.insert(lines, "")
    table.insert(lines, "★ " .. (settings.parent_title or "爸爸妈妈的话") .. "：")
    table.insert(lines, settings.encouragement or "加油！")
    table.insert(lines, "")

    local function appendCourses(header, list)
        table.insert(lines, "📅 " .. header .. "：")
        if not list or #list == 0 then
            table.insert(lines, "  （暂无安排课程）")
        else
            for _, c in ipairs(list) do
                local note = (c.note and c.note ~= "") and ("  [带: " .. c.note .. "]") or ""
                table.insert(lines, string.format("  %s  %s%s", c.period_label or "", c.subject or "", note))
            end
        end
        table.insert(lines, "")
    end

    appendCourses("今日课程表 (" .. (state.weekday_cn or "") .. ")", state.today_timetable)
    appendCourses("明日课程预览 (" .. (state.tomorrow_weekday_cn or "") .. ")", state.tomorrow_timetable)

    table.insert(lines, "✅ 今日任务：")
    if not state.todos or #state.todos == 0 then
        table.insert(lines, "  （今天还没有任务）")
    else
        for _, t in ipairs(state.todos) do
            local box = t.done and "[✓]" or "[ ]"
            local tm = (t.time_hint and t.time_hint ~= "") and (" (" .. t.time_hint .. ")") or ""
            table.insert(lines, string.format("  %s %s%s", box, t.title or "", tm))
        end
    end

    return table.concat(lines, "\n")
end

function NasPlanner:showTimetableViewer()
    local state = self.settings.cached_state
    local tv = TextViewer:new{
        title = _("课程表与家长鼓励语"),
        text = self:buildSummaryText(state),
    }
    UIManager:show(tv)
end

function NasPlanner:toggleTodoItem(todo, menu_self)
    local new_done = not todo.done
    todo.done = new_done

    -- Recompute stats in local cache immediately
    local state = self.settings.cached_state
    if state and state.todos then
        local done_cnt = 0
        for _, t in ipairs(state.todos) do
            if t.done then done_cnt = done_cnt + 1 end
        end
        state.stats = {
            total = #state.todos,
            done = done_cnt,
            percent = #state.todos > 0 and math.floor(done_cnt * 100 / #state.todos + 0.5) or 0,
        }
    end
    self:saveSettings()

    local synced = false
    if NetworkMgr:isConnected() and self.settings.server_url ~= "" then
        local ok = self:httpJson("POST", "/api/todos/" .. tostring(todo.id) .. "/toggle", { done = new_done }, 2, 4)
        if ok then
            synced = true
            self:downloadLockscreen(3, 6)
        end
    end

    if not synced then
        -- Coalesce pending toggle for same id
        local updated_existing = false
        for _, op in ipairs(self.settings.pending_toggles) do
            if op.id == todo.id then
                op.done = new_done
                updated_existing = true
                break
            end
        end
        if not updated_existing then
            table.insert(self.settings.pending_toggles, { id = todo.id, done = new_done })
        end
        self:saveSettings()
    end

    if menu_self then
        self:refreshTaskMenu(menu_self)
    end
end

function NasPlanner:buildTaskMenuItems()
    local state = self.settings.cached_state
    local items = {}

    if not state then
        table.insert(items, {
            text = _("尚未拉取今日数据，点此立即同步 NAS"),
            bold = true,
            action_type = "sync",
        })
        table.insert(items, {
            text = _("设置 NAS 地址"),
            action_type = "config_url",
        })
        return items, _("今日任务与课表"), _("未连接同步")
    end

    local settings = state.settings or {}
    local stats = state.stats or {}
    local title = string.format("今日任务 (%d/%d)", stats.done or 0, stats.total or 0)
    local subtitle = string.format("%s %s · %s", state.date or "", state.weekday_cn or "", settings.child_name or "")

    table.insert(items, {
        text = "💬 " .. (settings.encouragement or "加油！"),
        mandatory = "查看全部",
        action_type = "viewer",
    })

    local tt_list = state.active_timetable or {}
    local subjects = {}
    for _, c in ipairs(tt_list) do
        table.insert(subjects, c.subject or "")
    end
    local tt_summary = #subjects > 0 and table.concat(subjects, " ") or "今日无课程"
    table.insert(items, {
        text = "📅 " .. (state.active_timetable_title or "课程表") .. "：" .. tt_summary,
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
        for _, todo in ipairs(state.todos) do
            local prefix = todo.done and "[✓] " or "[ ] "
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

    local pending_cnt = #self.settings.pending_toggles
    local sync_label = pending_cnt > 0
        and string.format("🔄 同步 NAS 并上传离线打卡 (%d)", pending_cnt)
        or "🔄 立即同步 NAS 并更新锁屏"
    table.insert(items, {
        text = sync_label,
        action_type = "sync",
    })

    return items, title, subtitle
end

function NasPlanner:refreshTaskMenu(menu_self)
    local items, title, subtitle = self:buildTaskMenuItems()
    menu_self:switchItemTable(title, items, -1, nil, subtitle)
end

function NasPlanner:openTaskMenu()
    if NetworkMgr:isConnected() and self.settings.auto_sync and self.settings.server_url ~= "" then
        if (os.time() - NasPlanner.last_global_sync_ts) > 10 then
            self:syncAll(false, true)
        end
    end

    local items, title, subtitle = self:buildTaskMenuItems()
    local menu
    menu = Menu:new{
        title = title,
        subtitle = subtitle,
        item_table = items,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        items_max_lines = 2,
        onMenuSelect = function(menu_self, item)
            if item.action_type == "toggle_todo" and item.todo then
                self:toggleTodoItem(item.todo, menu_self)
            elseif item.action_type == "viewer" then
                self:showTimetableViewer()
            elseif item.action_type == "sync" then
                NetworkMgr:runWhenConnected(function()
                    self:syncAll(true, true)
                    self:refreshTaskMenu(menu_self)
                end)
            elseif item.action_type == "config_url" then
                UIManager:close(menu_self)
                self:promptServerUrl()
            end
        end,
        close_callback = function()
            self.active_menu = nil
        end,
    }
    self.active_menu = menu
    UIManager:show(menu)
end

-- --- Settings & Configuration ---

function NasPlanner:applyAsScreensaver()
    self:ensureDataDir()
    local target = self:getLockscreenPath()
    if lfs.attributes(target, "mode") ~= "file" and NetworkMgr:isConnected() and self.settings.server_url ~= "" then
        self:downloadLockscreen(4, 8)
    end
    G_reader_settings:saveSetting("screensaver_type", "document_cover")
    G_reader_settings:saveSetting("screensaver_document_cover", target)
    G_reader_settings:saveSetting("screensaver_stretch_images", false)
    G_reader_settings:saveSetting("screensaver_hide_fallback_msg", true)

    local msg = lfs.attributes(target, "mode") == "file"
        and _("已设为 KOReader 休眠锁屏壁纸！以后合盖或按电源键休眠就会显示今日课程与任务。")
        or _("已绑定 KOReader 锁屏壁纸路径！请再点一次「立即同步 NAS」把锁屏图拉到本地即可。")
    UIManager:show(InfoMessage:new{ text = msg, timeout = 4 })
end

function NasPlanner:promptServerUrl()
    local dialog
    dialog = InputDialog:new{
        title = _("设置 NAS 任务服务地址"),
        input = self.settings.server_url ~= "" and self.settings.server_url or "http://192.168.1.10:8686",
        input_hint = "http://你的NAS局域网IP:8686",
        description = _("填写家庭 NAS 上 Docker 运行的端口地址（不加末尾斜杠）。"),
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
                        self.settings.server_url = normalizeUrl(dialog:getInputText())
                        self:saveSettings()
                        UIManager:close(dialog)
                        if self.settings.server_url ~= "" then
                            self:manualSync()
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function NasPlanner:promptDeviceToken()
    local dialog
    dialog = InputDialog:new{
        title = _("设备访问令牌 (可选)"),
        input = self.settings.device_token or "",
        input_hint = _("如果 Docker 没设 DEVICE_TOKEN 请留空"),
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
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function NasPlanner:addToMainMenu(menu_items)
    menu_items.nasplanner = {
        text = _("今日任务与课表"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text_func = function()
                    local state = self.settings.cached_state
                    if state and state.stats then
                        return string.format("打开今日任务 (%d/%d)", state.stats.done or 0, state.stats.total or 0)
                    end
                    return _("打开今日任务（可打卡）")
                end,
                callback = function()
                    self:openTaskMenu()
                end,
            },
            {
                text = _("查看课程表与鼓励语"),
                callback = function()
                    self:showTimetableViewer()
                end,
            },
            {
                text = _("立即同步 NAS 并更新锁屏"),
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
                            return "NAS 地址 (" .. url .. ")"
                        end,
                        keep_menu_open = true,
                        callback = function()
                            self:promptServerUrl()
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
                        end,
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
                                text = _("跟随 NAS 家长设置"),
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

return NasPlanner
