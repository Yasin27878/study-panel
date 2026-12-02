--[[--
Optional integration bridge with doctorhetfield-cmd/simpleui.koplugin.
Registers:
  1. Three independent Home Screen widgets under category "extras":
     - "studypanel_quote":     每日鼓励语 (Parent Encouragement)
     - "studypanel_timetable": 今日课程表 (Active Timetable)
     - "studypanel_todos":     今日待办打卡 (Interactive Todos + Progress)
     Each widget respects Bento column width (`w`), per-module Scale, custom Min Height,
     Text Alignment, `fills_row_height` (`ctx.grow_h`), and SimpleUI Chrome/Background.
  2. Quick Actions ("studypanel_tasks", "studypanel_sync") for Navigation Bar / Quick Actions.
Safe no-op when SimpleUI is not installed.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local logger = require("logger")

local Screen = Device.screen

local SimpleUIBridge = {
    _plugin_getter = nil,
    _registered = false,
}

local function _getPlugin()
    local RUI = package.loaded["apps/reader/readerui"]
    if RUI and RUI.instance and RUI.instance.studypanel then
        return RUI.instance.studypanel
    end
    local FM = package.loaded["apps/filemanager/filemanager"]
    if FM and FM.instance and FM.instance.studypanel then
        return FM.instance.studypanel
    end
    if SimpleUIBridge._plugin_getter then
        return SimpleUIBridge._plugin_getter()
    end
    return nil
end

local function _getState()
    local plugin = _getPlugin()
    return plugin and plugin.settings and plugin.settings.cached_state, plugin
end

-- Identifies everything the three cards render. server_time is deliberately
-- excluded: a periodic poll that returns identical data must not repaint the
-- e-ink screen.
function SimpleUIBridge.stateSignature(state)
    if type(state) ~= "table" then return "" end
    local settings = state.settings or {}
    local stats = state.stats or {}
    local parts = {
        tostring(state.date or ""),
        tostring(state.weekday or ""),
        tostring(state.active_timetable_title or ""),
        state.show_tomorrow_timetable and "1" or "0",
        tostring(settings.evening_switch_hour or ""),
        tostring(settings.child_name or ""),
        tostring(settings.parent_title or ""),
        tostring(settings.encouragement or ""),
        tostring(settings.encouragement_updated_at or ""),
        string.format("%d/%d/%d", stats.done or 0, stats.total or 0, stats.percent or 0),
    }
    -- Every field a card actually paints must be part of the fingerprint,
    -- otherwise a change (e.g. a new class time or task hint) never repaints.
    for _i, c in ipairs(state.active_timetable or {}) do
        parts[#parts + 1] = tostring(c.period_order or "")
            .. "/" .. tostring(c.period_label or "")
            .. "/" .. tostring(c.subject or "")
            .. "/" .. tostring(c.note or "")
    end
    parts[#parts + 1] = "|"
    for _i, t in ipairs(state.todos or {}) do
        parts[#parts + 1] = tostring(t.id or "") .. ":"
            .. (t.done and "1" or "0") .. ":"
            .. tostring(t.title or "") .. ":"
            .. tostring(t.time_hint or "") .. ":"
            .. tostring(t.category or "")
    end
    return table.concat(parts, "#")
end

-- True when the cached snapshot can no longer match what the server would
-- return now: a new day, the evening timetable switch, or a clock that moved
-- back before the switch.
function SimpleUIBridge.isStateStale(state)
    if type(state) ~= "table" then return true end
    if state.date ~= os.date("%Y-%m-%d") then return true end
    local switch_hour = tonumber((state.settings or {}).evening_switch_hour) or 18
    local hour = tonumber(os.date("%H")) or 0
    local tomorrow = state.tomorrow_timetable or {}
    if hour >= switch_hour and #tomorrow > 0 and not state.show_tomorrow_timetable then
        return true
    end
    if hour < switch_hour and state.show_tomorrow_timetable then
        return true
    end
    return false
end

local function _syncHintText(state)
    if SimpleUIBridge.isStateStale(state) then
        return string.format("⚠ 数据为 %s，点此同步", state and state.date or "旧数据")
    end
    local t = state and state.server_time
    return (t and t ~= "") and ("↻ 同步 · 更新于 " .. t) or "↻ 同步最新数据"
end

local function _syncFromWidget()
    local plugin = _getPlugin()
    if plugin and plugin.syncFromWidget then
        plugin:syncFromWidget()
    end
end

local function _suiConfig()
    local ok, cfg = pcall(require, "infra/sui_config")
    return ok and cfg or nil
end

local function _suiStore()
    local ok, st = pcall(require, "infra/sui_store")
    return ok and st or nil
end

local function _getSetting(key, default)
    local Store = _suiStore()
    if Store then
        local v = Store:get(key)
        if v ~= nil then return v end
    end
    if G_reader_settings then
        local v = G_reader_settings:readSetting(key)
        if v ~= nil then return v end
    end
    return default
end

local function _saveSetting(key, val)
    local Store = _suiStore()
    if Store then
        Store:saveSetting(key, val)
    elseif G_reader_settings then
        G_reader_settings:saveSetting(key, val)
    end
end

local function _getScale(mod_id, ctx)
    local Config = _suiConfig()
    local pfx = ctx and ctx.pfx or "simpleui_hs_"
    local lf = (ctx and ctx.landscape_factor) or 1
    local s = 1.0
    if Config and Config.getModuleScale then
        local ok, v = pcall(Config.getModuleScale, mod_id, pfx)
        if ok and tonumber(v) then s = tonumber(v) end
    else
        local pct = tonumber(_getSetting(pfx .. mod_id .. "_scale", 100)) or 100
        s = pct / 100
    end
    return math.max(0.5, math.min(2.5, s)) * lf
end

local function _getScalePct(mod_id, pfx)
    local Config = _suiConfig()
    if Config and Config.getModuleScalePct then
        local ok, v = pcall(Config.getModuleScalePct, mod_id, pfx)
        if ok and tonumber(v) then return tonumber(v) end
    end
    return tonumber(_getSetting((pfx or "simpleui_hs_") .. mod_id .. "_scale", 100)) or 100
end

local function _setScalePct(v, mod_id, pfx)
    local Config = _suiConfig()
    if Config and Config.setModuleScale then
        local ok = pcall(Config.setModuleScale, v, mod_id, pfx)
        if ok then return end
    end
    _saveSetting((pfx or "simpleui_hs_") .. mod_id .. "_scale", v)
end

local function _getMinHeightRaw(mod_id, pfx)
    return tonumber(_getSetting((pfx or "simpleui_hs_") .. mod_id .. "_min_h", 0)) or 0
end

local function _getMinHeightPx(mod_id, ctx)
    local pfx = ctx and ctx.pfx or "simpleui_hs_"
    local raw = _getMinHeightRaw(mod_id, pfx)
    if raw <= 0 then return 0 end
    local lf = (ctx and ctx.landscape_factor) or 1
    return math.floor(Screen:scaleBySize(raw) * lf)
end

local function _getAlign(mod_id, pfx)
    local a = _getSetting((pfx or "simpleui_hs_") .. mod_id .. "_align", "left")
    if a == "center" or a == "right" then return a end
    return "left"
end

local function _estimateColWidth(mod_id, ctx)
    if ctx and ctx.col_w then return ctx.col_w end
    local Config = _suiConfig()
    local pfx = ctx and ctx.pfx or "simpleui_hs_"
    local frac = 1.0
    if Config and Config.getBentoFraction then
        local ok, f = pcall(Config.getBentoFraction, mod_id, pfx)
        if ok and tonumber(f) then frac = tonumber(f) end
    end
    return math.max(Screen:scaleBySize(120), math.floor(Screen:getWidth() * 0.9 * frac))
end

local function _makeTextRow(text, w, font_name, fs, fgcolor, align, pad_bottom)
    local tb = TextBoxWidget:new{
        text = text,
        face = Font:getFace(font_name, fs),
        width = math.max(1, w),
        alignment = align or "left",
        fgcolor = fgcolor,
    }
    if pad_bottom and pad_bottom > 0 then
        return VerticalGroup:new{
            align = align or "left",
            tb,
            VerticalSpan:new{ width = pad_bottom },
        }
    end
    return tb
end

local function _makeTapBox(widget, w, on_tap, ges_name)
    local sz = widget:getSize()
    local box = InputContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = math.max(1, w), h = sz.h },
        [1] = widget,
    }
    if on_tap then
        local ev = ges_name or "TapStudyPanelItem"
        box.ges_events = {
            [ev] = {
                GestureRange:new{
                    ges = "tap",
                    range = function() return box.dimen end,
                },
            },
        }
        box["on" .. ev] = function()
            on_tap()
            return true
        end
    end
    return box
end

-- Wraps a VerticalGroup `vg` in a target height computed from content height,
-- user custom min height (`min_h`), and Bento neighbor `ctx.grow_h`.
local function _finalizeModuleWidget(vg, w, mod_id, ctx, on_card_tap, align)
    local scale = _getScale(mod_id, ctx)
    local pad_v = math.max(2, math.floor(Screen:scaleBySize(6) * scale))
    local framed = VerticalGroup:new{
        align = align or "left",
        VerticalSpan:new{ width = pad_v },
        vg,
        VerticalSpan:new{ width = pad_v },
    }
    local natural_h = framed:getSize().h
    local target_h = math.max(natural_h, _getMinHeightPx(mod_id, ctx))
    if ctx and ctx.grow_h and ctx.grow_h > 0 then
        target_h = math.max(target_h, natural_h + ctx.grow_h)
    end
    local extra = target_h - natural_h
    if extra > 0 then
        local top_extra = math.floor(extra / 2)
        local bot_extra = extra - top_extra
        framed = VerticalGroup:new{
            align = align or "left",
            VerticalSpan:new{ width = top_extra },
            framed,
            VerticalSpan:new{ width = bot_extra },
        }
    end

    local container = InputContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = math.max(1, w), h = target_h },
        [1] = framed,
    }
    if on_card_tap then
        local ev = "Tap_" .. mod_id
        container.ges_events = {
            [ev] = {
                GestureRange:new{
                    ges = "tap",
                    range = function() return container.dimen end,
                },
            },
        }
        container["on" .. ev] = function()
            on_card_tap()
            return true
        end
    end
    return container
end

-- Signature of the data snapshot each module last rendered. SimpleUI calls
-- onResume when a parked screen comes back; comparing signatures there keeps
-- unchanged cards from triggering a full e-ink page rebuild.
local _last_built_sig = {}

local function _makeOnResume(mod_id)
    return function(_content, _ctx)
        local sig = SimpleUIBridge.stateSignature(_getState())
        local previous = _last_built_sig[mod_id]
        _last_built_sig[mod_id] = sig
        return previous ~= nil and previous ~= sig and "rebuild" or false
    end
end

local function _buildCommonMenu(mod_id, ctx_menu, content_rows, extra_rows)
    local Config = _suiConfig()
    local pfx = ctx_menu.pfx or "simpleui_hs_"
    local refresh = ctx_menu.refresh

    if Config and Config.makeScaleItem and Config.makeSpinItem and Config.makeAlignmentItem and Config.buildModuleMenu then
        local size_rows = {
            Config.makeScaleItem({
                text_func    = function() return "整体缩放" end,
                enabled_func = function() return not (Config.isScaleLinked and Config.isScaleLinked()) end,
                title        = "整体缩放",
                info         = "按比例放大或缩小卡片内的文字与间距，100% 为默认大小。",
                get          = function() return _getScalePct(mod_id, pfx) end,
                set          = function(v) _setScalePct(v, mod_id, pfx) end,
                refresh      = refresh,
            }),
            Config.makeSpinItem({
                text_func     = function() return "最小高度 (px)" end,
                title         = "最小高度",
                info          = "自由拉高此小组件以对齐旁边模块。\n设为 0 表示随内容高度自适应；调整宽度请长按模块点左下角「Width and Position」。",
                get           = function() return _getMinHeightRaw(mod_id, pfx) end,
                set           = function(v) _saveSetting(pfx .. mod_id .. "_min_h", v) end,
                refresh       = refresh,
                value_min     = 0,
                value_max     = 520,
                value_step    = 20,
                default_value = 0,
                unit          = "px",
                value_func    = function()
                    local v = _getMinHeightRaw(mod_id, pfx)
                    return v == 0 and "自动" or (tostring(v) .. "px")
                end,
            }),
        }

        local app_extra = {
            Config.makeAlignmentItem{
                key     = pfx .. mod_id .. "_align",
                refresh = refresh,
                _lc     = ctx_menu._,
            },
        }
        if extra_rows then
            for _i, r in ipairs(extra_rows) do
                table.insert(app_extra, r)
            end
        end

        return Config.buildModuleMenu({
            content = content_rows,
            appearance = {
                size  = size_rows,
                extra = app_extra,
            },
        }, ctx_menu)
    end

    -- Plain fallback if SimpleUI Config helper API differs
    local fallback = {}
    if content_rows then
        for _i, r in ipairs(content_rows) do table.insert(fallback, r) end
    end
    return fallback
end

-- ===========================================================================
-- Widget 1: 每日鼓励语 (studypanel_quote)
-- ===========================================================================
local function _buildQuoteWidget(w, ctx)
    local mod_id = "studypanel_quote"
    local pfx = ctx and ctx.pfx or "simpleui_hs_"
    local align = _getAlign(mod_id, pfx)
    local scale = _getScale(mod_id, ctx)
    local ink = (ctx and ctx.ink) or { blk = Blitbuffer.COLOR_BLACK, sub = Blitbuffer.COLOR_DARK_GRAY }
    local state = _getState()

    local title_fs = math.max(11, math.floor(Screen:scaleBySize(14) * scale))
    local body_fs = math.max(12, math.floor(Screen:scaleBySize(17) * scale))
    local gap = math.max(2, math.floor(Screen:scaleBySize(5) * scale))

    local vg = VerticalGroup:new{ align = align }
    local stale = SimpleUIBridge.isStateStale(state)
    if not state then
        table.insert(vg, _makeTextRow("\u{f075} 等待同步鼓励语（点击同步）", w, "smallinfofont", title_fs, ink.sub, align))
    else
        local settings = state.settings or {}
        local show_header = _getSetting(pfx .. mod_id .. "_show_header", true)
        if show_header then
            local ptitle = settings.parent_title or "爸爸妈妈的话"
            table.insert(vg, _makeTextRow("\u{f075} " .. ptitle, w, "x_smallinfofont", title_fs, ink.sub, align, gap))
        end
        local enc = settings.encouragement or "今天也要开心看书哦！"
        table.insert(vg, _makeTextRow(enc, w, "smallinfofont", body_fs, ink.blk, align))
        if stale then
            table.insert(vg, _makeTextRow(_syncHintText(state), w, "x_smallinfofont", title_fs, ink.sub, align, gap))
        end
    end

    return _finalizeModuleWidget(vg, w, mod_id, ctx, function()
        if stale then
            _syncFromWidget()
        else
            local plugin = _getPlugin()
            if plugin then plugin:showTimetableViewer() end
        end
    end, align)
end

local function _makeQuoteModule()
    local mod_id = "studypanel_quote"
    local M = {
        id = mod_id,
        name = "每日鼓励语",
        label = "每日鼓励语",
        category = "extras",
        enabled_key = mod_id .. "_enabled",
        default_on = false,
        fills_row_height = true,
    }

    function M.getSummary()
        local state = _getState()
        local enc = state and state.settings and state.settings.encouragement
        return (enc and enc ~= "") and enc or "家长寄语卡片"
    end

    function M.build(w, ctx)
        local widget = _buildQuoteWidget(w, ctx)
        _last_built_sig[mod_id] = SimpleUIBridge.stateSignature(_getState())
        return widget
    end

    M.onResume = _makeOnResume(mod_id)

    function M.getHeight(ctx)
        local w = _estimateColWidth(mod_id, ctx)
        local widget = _buildQuoteWidget(w, ctx)
        local h = widget:getSize().h
        widget:free()
        return h
    end

    function M.getMenuItems(ctx_menu)
        local pfx = ctx_menu.pfx or "simpleui_hs_"
        local content_rows = {
            {
                text = "显示称呼标题（如：爸爸妈妈的话）",
                checked_func = function() return _getSetting(pfx .. mod_id .. "_show_header", true) end,
                keep_menu_open = true,
                callback = function()
                    _saveSetting(pfx .. mod_id .. "_show_header", not _getSetting(pfx .. mod_id .. "_show_header", true))
                    if ctx_menu.refresh then ctx_menu.refresh() end
                end,
            },
        }
        return _buildCommonMenu(mod_id, ctx_menu, content_rows)
    end

    return M
end

-- ===========================================================================
-- Widget 2: 今日课程表 (studypanel_timetable)
-- ===========================================================================
local function _buildTimetableWidget(w, ctx)
    local mod_id = "studypanel_timetable"
    local pfx = ctx and ctx.pfx or "simpleui_hs_"
    local align = _getAlign(mod_id, pfx)
    local scale = _getScale(mod_id, ctx)
    local ink = (ctx and ctx.ink) or { blk = Blitbuffer.COLOR_BLACK, sub = Blitbuffer.COLOR_DARK_GRAY }
    local state = _getState()

    local title_fs = math.max(11, math.floor(Screen:scaleBySize(14) * scale))
    local body_fs = math.max(12, math.floor(Screen:scaleBySize(16) * scale))
    local gap = math.max(2, math.floor(Screen:scaleBySize(4) * scale))

    local vg = VerticalGroup:new{ align = align }
    local stale = SimpleUIBridge.isStateStale(state)
    if not state then
        table.insert(vg, _makeTextRow("\u{f073} 尚未同步课程表（点击同步）", w, "smallinfofont", title_fs, ink.sub, align))
    else
        local tt_title = state.active_timetable_title or "今日课程表"
        table.insert(vg, _makeTextRow("\u{f073} " .. tt_title, w, "x_smallinfofont", title_fs, ink.sub, align, gap))

        local tt = state.active_timetable or {}
        if #tt == 0 then
            table.insert(vg, _makeTextRow("今日休息，自由安排", w, "smallinfofont", body_fs, ink.sub, align))
        else
            local compact = _getSetting(pfx .. mod_id .. "_compact", false)
            local max_items = tonumber(_getSetting(pfx .. mod_id .. "_max_items", 6)) or 6
            local count = math.min(#tt, max_items)
            if compact then
                local parts = {}
                for i = 1, count do
                    table.insert(parts, tt[i].subject or "")
                end
                local text = table.concat(parts, "  ")
                if #tt > count then text = text .. " …" end
                table.insert(vg, _makeTextRow(text, w, "smallinfofont", body_fs, ink.blk, align))
            else
                for i = 1, count do
                    local c = tt[i]
                    local lbl = (c.period_label and c.period_label ~= "") and (c.period_label .. " ") or ""
                    local note = (c.note and c.note ~= "") and (" [" .. c.note .. "]") or ""
                    local pad = (i < count or #tt > count) and gap or 0
                    table.insert(vg, _makeTextRow(lbl .. (c.subject or "") .. note, w, "smallinfofont", body_fs, ink.blk, align, pad))
                end
                if #tt > count then
                    table.insert(vg, _makeTextRow(string.format("还有 %d 节课，点击查看全部…", #tt - count), w, "x_smallinfofont", title_fs, ink.sub, align))
                end
            end
        end
        if stale then
            table.insert(vg, _makeTextRow(_syncHintText(state), w, "x_smallinfofont", title_fs, ink.sub, align, gap))
        end
    end

    return _finalizeModuleWidget(vg, w, mod_id, ctx, function()
        if stale then
            _syncFromWidget()
        else
            local plugin = _getPlugin()
            if plugin then plugin:showTimetableViewer() end
        end
    end, align)
end

local function _makeTimetableModule()
    local mod_id = "studypanel_timetable"
    local M = {
        id = mod_id,
        name = "今日课程表",
        label = "今日课程表",
        category = "extras",
        enabled_key = mod_id .. "_enabled",
        default_on = false,
        fills_row_height = true,
    }

    function M.getSummary()
        local state = _getState()
        if state and state.active_timetable then
            return (state.active_timetable_title or "今日课程表") .. " · " .. tostring(#state.active_timetable) .. " 节"
        end
        return "自动切换今/明日课表"
    end

    function M.build(w, ctx)
        local widget = _buildTimetableWidget(w, ctx)
        _last_built_sig[mod_id] = SimpleUIBridge.stateSignature(_getState())
        return widget
    end

    M.onResume = _makeOnResume(mod_id)

    function M.getHeight(ctx)
        local w = _estimateColWidth(mod_id, ctx)
        local widget = _buildTimetableWidget(w, ctx)
        local h = widget:getSize().h
        widget:free()
        return h
    end

    function M.getMenuItems(ctx_menu)
        local Config = _suiConfig()
        local pfx = ctx_menu.pfx or "simpleui_hs_"
        local refresh = ctx_menu.refresh
        local content_rows = {
            {
                text = "紧凑横排显示",
                checked_func = function() return _getSetting(pfx .. mod_id .. "_compact", false) end,
                keep_menu_open = true,
                callback = function()
                    _saveSetting(pfx .. mod_id .. "_compact", not _getSetting(pfx .. mod_id .. "_compact", false))
                    if refresh then refresh() end
                end,
            },
        }
        if Config and Config.makeSpinItem then
            table.insert(content_rows, Config.makeSpinItem{
                text_func     = function() return "最多显示节数" end,
                title         = "最多显示节数",
                info          = "限制首页卡片展示的课程条数，超出后点击卡片可看完整课表。",
                get           = function() return tonumber(_getSetting(pfx .. mod_id .. "_max_items", 6)) or 6 end,
                set           = function(v) _saveSetting(pfx .. mod_id .. "_max_items", v) end,
                refresh       = refresh,
                value_min     = 2,
                value_max     = 12,
                value_step    = 1,
                default_value = 6,
                unit          = " 节",
            })
        end
        return _buildCommonMenu(mod_id, ctx_menu, content_rows)
    end

    return M
end

-- ===========================================================================
-- Widget 3: 今日待办打卡 (studypanel_todos)
-- ===========================================================================
local function _buildTodosWidget(w, ctx)
    local mod_id = "studypanel_todos"
    local pfx = ctx and ctx.pfx or "simpleui_hs_"
    local align = _getAlign(mod_id, pfx)
    local scale = _getScale(mod_id, ctx)
    local ink = (ctx and ctx.ink) or { blk = Blitbuffer.COLOR_BLACK, sub = Blitbuffer.COLOR_DARK_GRAY }
    local state, plugin = _getState()

    local title_fs = math.max(11, math.floor(Screen:scaleBySize(14) * scale))
    local body_fs = math.max(12, math.floor(Screen:scaleBySize(16) * scale))
    local gap = math.max(2, math.floor(Screen:scaleBySize(5) * scale))
    local direct_toggle = _getSetting(pfx .. mod_id .. "_direct_toggle", true)

    local vg = VerticalGroup:new{ align = align }
    local stale = SimpleUIBridge.isStateStale(state)
    if not state then
        table.insert(vg, _makeTextRow("\u{f046} 尚未同步今日待办（点此设置或同步）", w, "smallinfofont", body_fs, ink.sub, align))
    else
        local stats = state.stats or {}
        local todos = state.todos or {}
        local hide_done = _getSetting(pfx .. mod_id .. "_hide_done", false)
        local max_items = tonumber(_getSetting(pfx .. mod_id .. "_max_items", 5)) or 5

        local visible_todos = {}
        for _i, t in ipairs(todos) do
            if not (hide_done and t.done) then
                table.insert(visible_todos, t)
            end
        end

        if #todos == 0 then
            table.insert(vg, _makeTapBox(
                _makeTextRow("\u{f046} 今日暂无待办任务（点此打开面板）", w, "smallinfofont", body_fs, ink.sub, align),
                w,
                function()
                    local p = _getPlugin()
                    if p then p:openTaskMenu() end
                end,
                "TapNasTodoEmpty"
            ))
        elseif #visible_todos == 0 then
            table.insert(vg, _makeTapBox(
                _makeTextRow("\u{f046} 今日任务已全部完成！", w, "smallinfofont", body_fs, ink.blk, align),
                w,
                function()
                    local p = _getPlugin()
                    if p then p:openTaskMenu() end
                end,
                "TapNasTodoDone"
            ))
        else
            local count = math.min(#visible_todos, max_items)
            for i = 1, count do
                local t = visible_todos[i]
                local icon = t.done and "\u{f046} " or "\u{f096} "
                local tm = (t.time_hint and t.time_hint ~= "") and (" (" .. t.time_hint .. ")") or ""
                local row = _makeTextRow(icon .. (t.title or "") .. tm, w, "smallinfofont", body_fs, t.done and ink.sub or ink.blk, align, gap)
                if direct_toggle and plugin then
                    local todo_ref = t
                    row = _makeTapBox(row, w, function()
                        local p = _getPlugin()
                        if p then p:toggleTodoItem(todo_ref, nil) end
                    end, "TapStudyTodo_" .. tostring(t.id or i))
                end
                table.insert(vg, row)
            end
            if #visible_todos > count then
                table.insert(vg, _makeTextRow(string.format("还有 %d 项，点底部查看全部…", #visible_todos - count), w, "x_smallinfofont", title_fs, ink.sub, align, gap))
            end
        end

        local hint_text = string.format("进度 %d/%d (%d%%) · %s",
            stats.done or 0, stats.total or 0, stats.percent or 0,
            direct_toggle and "点条目打卡 / 点此看全部" or "点击卡片打开面板")
        if stale then
            hint_text = string.format("⚠ 数据为 %s · ", state.date or "旧数据") .. hint_text
        end
        local footer = _makeTextRow(hint_text, w, "x_smallinfofont", title_fs, ink.sub, align)
        if direct_toggle then
            footer = _makeTapBox(footer, w, function()
                local p = _getPlugin()
                if p then p:openTaskMenu() end
            end, "TapStudyTodoFooter")
        end
        table.insert(vg, footer)

        -- Only on the direct-toggle layout: the parent card then has no tap
        -- handler, so this nested tap box receives the gesture itself.
        if direct_toggle then
            table.insert(vg, _makeTapBox(
                _makeTextRow(_syncHintText(state), w, "x_smallinfofont", title_fs, ink.sub, align),
                w, _syncFromWidget, "TapStudyTodoSync"))
        end
    end

    local card_tap = (not direct_toggle or not state) and function()
        local p = _getPlugin()
        if p then p:openTaskMenu() end
    end or nil

    return _finalizeModuleWidget(vg, w, mod_id, ctx, card_tap, align)
end

local function _makeTodosModule()
    local mod_id = "studypanel_todos"
    local M = {
        id = mod_id,
        name = "今日待办打卡",
        label = "今日待办",
        category = "extras",
        enabled_key = mod_id .. "_enabled",
        default_on = false,
        fills_row_height = true,
    }

    function M.getSummary()
        local state = _getState()
        if state and state.stats then
            return string.format("完成 %d/%d (%d%%)", state.stats.done or 0, state.stats.total or 0, state.stats.percent or 0)
        end
        return "待办列表 · 点按打卡"
    end

    function M.build(w, ctx)
        local widget = _buildTodosWidget(w, ctx)
        _last_built_sig[mod_id] = SimpleUIBridge.stateSignature(_getState())
        return widget
    end

    M.onResume = _makeOnResume(mod_id)

    function M.getHeight(ctx)
        local w = _estimateColWidth(mod_id, ctx)
        local widget = _buildTodosWidget(w, ctx)
        local h = widget:getSize().h
        widget:free()
        return h
    end

    function M.getMenuItems(ctx_menu)
        local Config = _suiConfig()
        local pfx = ctx_menu.pfx or "simpleui_hs_"
        local refresh = ctx_menu.refresh
        local content_rows = {
            {
                text = "点击任务直接在首页打卡",
                checked_func = function() return _getSetting(pfx .. mod_id .. "_direct_toggle", true) end,
                keep_menu_open = true,
                callback = function()
                    _saveSetting(pfx .. mod_id .. "_direct_toggle", not _getSetting(pfx .. mod_id .. "_direct_toggle", true))
                    if refresh then refresh() end
                end,
            },
            {
                text = "隐藏已完成的任务",
                checked_func = function() return _getSetting(pfx .. mod_id .. "_hide_done", false) end,
                keep_menu_open = true,
                callback = function()
                    _saveSetting(pfx .. mod_id .. "_hide_done", not _getSetting(pfx .. mod_id .. "_hide_done", false))
                    if refresh then refresh() end
                end,
            },
        }
        if Config and Config.makeSpinItem then
            table.insert(content_rows, Config.makeSpinItem{
                text_func     = function() return "最多显示任务数" end,
                title         = "最多显示任务数",
                info          = "控制首页待办卡片展示的条数，配合「最小高度」和宽度自由排版。",
                get           = function() return tonumber(_getSetting(pfx .. mod_id .. "_max_items", 5)) or 5 end,
                set           = function(v) _saveSetting(pfx .. mod_id .. "_max_items", v) end,
                refresh       = refresh,
                value_min     = 1,
                value_max     = 12,
                value_step    = 1,
                default_value = 5,
                unit          = " 项",
            })
        end
        return _buildCommonMenu(mod_id, ctx_menu, content_rows)
    end

    return M
end

-- ===========================================================================
-- Registration & Live Refresh
-- ===========================================================================
function SimpleUIBridge.register(plugin_getter)
    SimpleUIBridge._plugin_getter = plugin_getter

    local ok_qa, QA = pcall(require, "features/sui_quickactions")
    if ok_qa and QA and QA.register then
        QA.register({
            id = "studypanel_tasks",
            label = "今日任务",
            get_label = function()
                local state = _getState()
                if state and state.stats then
                    return string.format("任务 %d/%d", state.stats.done or 0, state.stats.total or 0)
                end
                return "今日任务"
            end,
            icon = "nerd:F046",
            is_in_place = true,
            is_async_in_place = true,
            execute = function()
                local plugin = _getPlugin()
                if plugin then
                    plugin:openTaskMenu()
                end
            end,
        })

        QA.register({
            id = "studypanel_sync",
            label = "同步计划",
            icon = "nerd:F021",
            is_in_place = true,
            is_async_in_place = true,
            execute = function()
                local plugin = _getPlugin()
                if plugin then
                    plugin:manualSync()
                end
            end,
        })
    end

    local ok_reg, Registry = pcall(require, "modules/moduleregistry")
    if ok_reg and Registry and Registry.register then
        Registry.register(_makeQuoteModule())
        Registry.register(_makeTimetableModule())
        Registry.register(_makeTodosModule())
    end

    SimpleUIBridge._registered = ok_qa or ok_reg
    if SimpleUIBridge._registered then
        logger.info("StudyPanel: registered SimpleUI QuickActions and 3 resizable Home Screen modules")
    end
end

function SimpleUIBridge.isScreenVisible()
    if not SimpleUIBridge._registered then return false end
    local SE = package.loaded["engines/sui_screen_engine"]
    if not (SE and SE.visibleScreenIds) then return false end
    local ok, ids = pcall(SE.visibleScreenIds)
    return ok and type(ids) == "table" and #ids > 0
end

function SimpleUIBridge.refresh()
    if not SimpleUIBridge._registered then return false end
    local refreshed = false

    local SE = package.loaded["engines/sui_screen_engine"]
    if not SE then
        -- SimpleUI may not have been required yet in this session.
        local ok_req, mod = pcall(require, "engines/sui_screen_engine")
        if ok_req then SE = mod end
    end
    if SE then
        if SE.refreshAllLiveImmediate then
            refreshed = pcall(SE.refreshAllLiveImmediate, false)
        elseif SE.refreshScreen then
            local ids = { "hs" }
            if SE.visibleScreenIds then
                local ok, visible = pcall(SE.visibleScreenIds)
                if ok and type(visible) == "table" and #visible > 0 then ids = visible end
            end
            for _i, id in ipairs(ids) do
                refreshed = pcall(SE.refreshScreen, id, false) or refreshed
            end
        elseif SE.refresh then
            refreshed = pcall(SE.refresh, false)
        end
    end

    pcall(function()
        local QA = package.loaded["features/sui_quickactions"]
        local FM = package.loaded["apps/filemanager/filemanager"]
        local sui = QA and QA.resolveSimpleUIPlugin and QA.resolveSimpleUIPlugin(FM and FM.instance)
        if sui and sui._rebuildAllNavbars then
            sui:_rebuildAllNavbars()
        end
    end)

    if not refreshed then
        logger.warn("StudyPanel: SimpleUI refresh unavailable (screen engine API changed?)")
    end
    return refreshed
end

return SimpleUIBridge
