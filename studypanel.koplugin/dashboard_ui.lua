--[[--
Full-screen StudyPanel detail dashboard for KOReader.
Compact, single-screen E-Ink layout with a pinned TitleBar (always visible at top)
and clean functional separation:
  - "overview"  : 概览   (encouragement, progress strip, quick todos, timetable summary)
  - "todos"     : 任务   (filterable, paginated, tap to check off & bind focus)
  - "timetable" : 课表   (today / tomorrow toggle, period details & bring-items)
  - "pomodoro"  : 番茄钟 (pure focus timer: clock, controls, presets, task binding)
  - "tools"     : 设置   (opened via top-left gear icon: sync, lockscreen, server/token)
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("gettext")

local Screen = Device.screen

local StudyPanelDashboard = InputContainer:extend{
    plugin = nil,
    active_tab = "overview", -- "overview" | "todos" | "timetable" | "pomodoro" | "tools"
    todo_filter = "all",     -- "all" | "undone"
    todo_page = 1,
    timetable_mode = "auto", -- "auto" | "today" | "tomorrow"
    covers_fullscreen = true,
    close_callback = nil,
}

function StudyPanelDashboard:init()
    self.dimen = Geom:new{
        x = 0,
        y = 0,
        w = Screen:getWidth(),
        h = Screen:getHeight(),
    }
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
    end
    self:rebuild()
end

function StudyPanelDashboard:onClose()
    UIManager:close(self)
    return true
end

function StudyPanelDashboard:onCloseWidget()
    if self.close_callback then
        self.close_callback()
    end
    UIManager:setDirty(nil, "ui")
end

function StudyPanelDashboard:switchTab(tab)
    if self.active_tab ~= tab then
        self.active_tab = tab
        if tab == "todos" then
            self.todo_page = 1
        end
        self:rebuild()
        UIManager:setDirty(self, "ui")
    end
end

function StudyPanelDashboard:refreshView()
    self:rebuild()
    UIManager:setDirty(self, "ui")
end

-- --- Compact E-Ink Layout Helpers ---

function StudyPanelDashboard:_sc(px)
    return Screen:scaleBySize(px)
end

function StudyPanelDashboard:_makeText(text, width, font_name, font_size, fgcolor, align, max_height)
    local opts = {
        text = tostring(text or ""),
        face = Font:getFace(font_name or "smallinfofont", font_size or self:_sc(15)),
        width = math.max(1, width),
        alignment = align or "left",
        fgcolor = fgcolor or Blitbuffer.COLOR_BLACK,
    }
    if max_height and max_height > 0 then
        opts.height = max_height
    end
    return TextBoxWidget:new(opts)
end

function StudyPanelDashboard:_makeTapRow(widget, width, on_tap, ges_id)
    local sz = widget:getSize()
    local box = InputContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = math.max(1, width), h = sz.h },
        [1] = widget,
    }
    if on_tap then
        local ev = "TapDash_" .. tostring(ges_id)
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

function StudyPanelDashboard:_makeCard(inner_widget, width, opts)
    opts = opts or {}
    local pad_h = opts.pad_h or self:_sc(10)
    local pad_v = opts.pad_v or self:_sc(8)
    return FrameContainer:new{
        width = width,
        bordersize = opts.bordersize or Size.border.thin,
        radius = opts.radius or Size.radius.window,
        color = opts.border_color or Blitbuffer.COLOR_DARK_GRAY,
        background = opts.background or Blitbuffer.COLOR_WHITE,
        padding_left = pad_h,
        padding_right = pad_h,
        padding_top = pad_v,
        padding_bottom = pad_v,
        inner_widget,
    }
end

function StudyPanelDashboard:_makeDivider(width)
    return LineWidget:new{
        dimen = Geom:new{ w = math.max(1, width), h = Size.line.thin },
        background = Blitbuffer.COLOR_GRAY,
    }
end

function StudyPanelDashboard:_buildSubtitle()
    local state = self.plugin and self.plugin.settings and self.plugin.settings.cached_state
    local pomo_cnt = 0
    if self.plugin and self.plugin.getPomodoroTodayStats then
        pomo_cnt = self.plugin:getPomodoroTodayStats()
    end
    if not state then
        return "未同步 · 点左上角设置或同步"
    end
    local settings = state.settings or {}
    local stats = state.stats or {}
    local short_date = (state.date and #state.date >= 10) and state.date:sub(6, 10) or (state.date or "")
    local parts = {
        string.format("%s %s", short_date, state.weekday_cn or ""),
        settings.child_name or "小宝贝",
        string.format("%d/%d(%d%%)", stats.done or 0, stats.total or 0, stats.percent or 0),
    }
    if pomo_cnt > 0 then
        table.insert(parts, string.format("专注%d次", pomo_cnt))
    end
    local pending = (self.plugin and self.plugin.getPendingCount) and self.plugin:getPendingCount() or 0
    if pending > 0 then
        table.insert(parts, string.format("待传%d", pending))
    end
    return table.concat(parts, " · ")
end

function StudyPanelDashboard:_buildTabBar(width)
    local tabs = {
        { id = "overview", label = "概览" },
        { id = "todos", label = "任务" },
        { id = "timetable", label = "课表" },
        { id = "pomodoro", label = "番茄钟" },
    }
    local row = {}
    for _i, t in ipairs(tabs) do
        local is_cur = (self.active_tab == t.id)
        local tab_id = t.id
        table.insert(row, {
            text = is_cur and ("● " .. t.label) or t.label,
            callback = function()
                self:switchTab(tab_id)
            end,
        })
    end
    return ButtonTable:new{
        width = width,
        buttons = { row },
        show_parent = self,
    }
end

-- --- Tab 1: Overview (今日概览 - 精简一屏) ---

function StudyPanelDashboard:_buildOverviewTab(content_w, avail_h)
    local plugin = self.plugin
    local state = plugin and plugin.settings and plugin.settings.cached_state
    local vg = VerticalGroup:new{ align = "left" }
    local gap = self:_sc(6)
    local card_inner_w = content_w - self:_sc(24)
    local title_fs = self:_sc(12)
    local body_fs = self:_sc(15)
    local meta_fs = self:_sc(12)

    if not state then
        local empty_vg = VerticalGroup:new{
            align = "left",
            self:_makeText("欢迎使用 StudyPanel", card_inner_w, "smallinfofont", self:_sc(17), Blitbuffer.COLOR_BLACK),
            VerticalSpan:new{ width = self:_sc(6) },
            self:_makeText("请先设置服务器地址并同步今日数据。", card_inner_w, "smallinfofont", body_fs, Blitbuffer.COLOR_DARK_GRAY),
            VerticalSpan:new{ width = self:_sc(10) },
            ButtonTable:new{
                width = card_inner_w,
                buttons = {
                    {
                        { text = "设置服务器", callback = function() plugin:promptServerUrl() end },
                        { text = "立即同步", callback = function()
                            plugin:manualSync()
                            self:refreshView()
                        end },
                    },
                },
                show_parent = self,
            },
        }
        table.insert(vg, self:_makeCard(empty_vg, content_w))
        return vg
    end

    local settings = state.settings or {}
    local stats = state.stats or {}
    local pending_cnt = plugin:getPendingCount()

    -- 1. Compact Encouragement Card
    local quote_vg = VerticalGroup:new{
        align = "left",
        self:_makeText("★ " .. (settings.parent_title or "爸爸妈妈的话"), card_inner_w, "x_smallinfofont", title_fs, Blitbuffer.COLOR_DARK_GRAY),
        VerticalSpan:new{ width = self:_sc(3) },
        self:_makeText(settings.encouragement or "今天也要加油看书哦！", card_inner_w, "smallinfofont", body_fs, Blitbuffer.COLOR_BLACK, "left", self:_sc(44)),
    }
    local quote_card = self:_makeCard(quote_vg, content_w, { background = Blitbuffer.COLOR_GRAY_E, pad_v = self:_sc(7) })
    table.insert(vg, quote_card)
    table.insert(vg, VerticalSpan:new{ width = gap })

    -- 2. Compact Action & Pomodoro Status Strip
    local pomo_cnt, pomo_mins = plugin:getPomodoroTodayStats()
    local pomo_status = plugin:getPomodoroStatusText()
    local status_str = string.format(
        "进度 %d/%d (%d%%) · 番茄 %d个(%d分) · %s",
        stats.done or 0, stats.total or 0, stats.percent or 0, pomo_cnt, pomo_mins, pomo_status
    )
    local strip_vg = VerticalGroup:new{
        align = "left",
        self:_makeText(status_str, card_inner_w, "x_smallinfofont", meta_fs, Blitbuffer.COLOR_BLACK),
        VerticalSpan:new{ width = self:_sc(5) },
        ButtonTable:new{
            width = card_inner_w,
            buttons = {
                {
                    {
                        text = (plugin:getPomodoroRuntime().mode == "idle") and "开始番茄" or "番茄钟",
                        callback = function()
                            if plugin:getPomodoroRuntime().mode == "idle" then
                                plugin:startPomodoro("focus")
                            end
                            self:switchTab("pomodoro")
                        end,
                    },
                    {
                        text = pending_cnt > 0 and string.format("上传离线(%d)", pending_cnt) or "同步数据",
                        callback = function()
                            plugin:manualSync()
                            self:refreshView()
                        end,
                    },
                },
            },
            show_parent = self,
        },
    }
    local strip_card = self:_makeCard(strip_vg, content_w, { pad_v = self:_sc(7) })
    table.insert(vg, strip_card)
    table.insert(vg, VerticalSpan:new{ width = gap })

    -- 3. Compact Timetable Summary Card (measure before todos so todos fit cleanly)
    local courses = state.active_timetable or {}
    local subjects = {}
    for _i, c in ipairs(courses) do
        local item = tostring(c.subject or "")
        if c.note and c.note ~= "" then
            item = item .. "(" .. c.note .. ")"
        end
        table.insert(subjects, item)
    end
    local tt_line = #subjects > 0 and table.concat(subjects, " · ") or "今日休息，无学校课程"
    local tt_vg = VerticalGroup:new{
        align = "left",
        self:_makeText("◆ " .. (state.active_timetable_title or "今日课程表") .. "（点此看详情 →）", card_inner_w, "x_smallinfofont", title_fs, Blitbuffer.COLOR_DARK_GRAY),
        VerticalSpan:new{ width = self:_sc(3) },
        self:_makeText(tt_line, card_inner_w, "smallinfofont", self:_sc(14), Blitbuffer.COLOR_BLACK, "left", self:_sc(40)),
    }
    local tt_card = self:_makeTapRow(
        self:_makeCard(tt_vg, content_w, { pad_v = self:_sc(7) }),
        content_w,
        function() self:switchTab("timetable") end,
        "ov_tt_card"
    )

    -- Compute remaining vertical room for Quick Todos so the page NEVER overflows
    local used_h = quote_card:getSize().h + strip_card:getSize().h + tt_card:getSize().h + gap * 3 + self:_sc(52)
    local rem_for_todos = math.max(self:_sc(60), avail_h - used_h)
    local row_est = self:_sc(32)
    local max_quick = math.max(1, math.min(5, math.floor(rem_for_todos / row_est)))

    local todos = state.todos or {}
    local todo_vg = VerticalGroup:new{ align = "left" }
    table.insert(todo_vg, self:_makeText(
        string.format("■ 今日待办（点击直接打卡 · 共 %d 项）", #todos),
        card_inner_w, "x_smallinfofont", title_fs, Blitbuffer.COLOR_DARK_GRAY
    ))
    table.insert(todo_vg, VerticalSpan:new{ width = self:_sc(4) })
    table.insert(todo_vg, self:_makeDivider(card_inner_w))
    table.insert(todo_vg, VerticalSpan:new{ width = self:_sc(3) })

    if #todos == 0 then
        table.insert(todo_vg, self:_makeText("今日暂无待办任务，安心看书吧~", card_inner_w, "smallinfofont", body_fs, Blitbuffer.COLOR_DARK_GRAY))
    else
        local shown = math.min(#todos, max_quick)
        for i = 1, shown do
            local t = todos[i]
            local icon = t.done and "\u{f046} " or "\u{f096} "
            local tm = (t.time_hint and t.time_hint ~= "") and (" [" .. t.time_hint .. "]") or ""
            local row_fg = t.done and Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK
            local row_widget = VerticalGroup:new{
                align = "left",
                VerticalSpan:new{ width = self:_sc(3) },
                self:_makeText(icon .. (t.title or "") .. tm, card_inner_w, "smallinfofont", body_fs, row_fg, "left", self:_sc(24)),
                VerticalSpan:new{ width = self:_sc(3) },
            }
            local todo_ref = t
            table.insert(todo_vg, self:_makeTapRow(row_widget, card_inner_w, function()
                plugin:toggleTodoItem(todo_ref, nil)
                self:refreshView()
            end, "ov_todo_" .. tostring(t.id or i)))
            if i < shown then
                table.insert(todo_vg, self:_makeDivider(card_inner_w))
            end
        end
        if #todos > shown then
            table.insert(todo_vg, VerticalSpan:new{ width = self:_sc(4) })
            table.insert(todo_vg, self:_makeTapRow(
                self:_makeText(string.format("还有 %d 项，点此进「任务」查看全部 →", #todos - shown), card_inner_w, "x_smallinfofont", meta_fs, Blitbuffer.COLOR_DARK_GRAY),
                card_inner_w,
                function() self:switchTab("todos") end,
                "ov_more_todos"
            ))
        end
    end

    table.insert(vg, self:_makeCard(todo_vg, content_w, { pad_v = self:_sc(7) }))
    table.insert(vg, VerticalSpan:new{ width = gap })
    table.insert(vg, tt_card)

    return vg
end

-- --- Tab 2: Todos (任务打卡) ---

function StudyPanelDashboard:_buildTodosTab(content_w, avail_h)
    local plugin = self.plugin
    local state = plugin and plugin.settings and plugin.settings.cached_state
    local vg = VerticalGroup:new{ align = "left" }
    local card_inner_w = content_w - self:_sc(24)
    local body_fs = self:_sc(15)
    local meta_fs = self:_sc(12)

    if not state then
        table.insert(vg, self:_makeCard(
            self:_makeText("尚未同步今日任务，请先点击左上角设置进行同步。", card_inner_w, "smallinfofont", body_fs, Blitbuffer.COLOR_DARK_GRAY),
            content_w
        ))
        return vg
    end

    local all_todos = state.todos or {}
    local filtered = {}
    for _i, t in ipairs(all_todos) do
        if self.todo_filter == "all" or not t.done then
            table.insert(filtered, t)
        end
    end

    local pending_cnt = plugin:getPendingCount()
    local stats = state.stats or {}
    local bar_buttons = {
        {
            text = (self.todo_filter == "all" and "● " or "") .. string.format("全部(%d)", #all_todos),
            callback = function()
                self.todo_filter = "all"
                self.todo_page = 1
                self:refreshView()
            end,
        },
        {
            text = (self.todo_filter == "undone" and "● " or "") .. string.format("未完成(%d)", math.max(0, (stats.total or 0) - (stats.done or 0))),
            callback = function()
                self.todo_filter = "undone"
                self.todo_page = 1
                self:refreshView()
            end,
        },
    }
    if pending_cnt > 0 then
        table.insert(bar_buttons, {
            text = string.format("上传(%d)", pending_cnt),
            callback = function()
                plugin:manualSync()
                self:refreshView()
            end,
        })
    end
    local filter_bar = ButtonTable:new{
        width = content_w,
        buttons = { bar_buttons },
        show_parent = self,
    }
    table.insert(vg, filter_bar)
    table.insert(vg, VerticalSpan:new{ width = self:_sc(6) })

    local reserve_h = filter_bar:getSize().h + self:_sc(74)
    local per_page = math.max(4, math.min(9, math.floor((avail_h - reserve_h) / self:_sc(48))))
    local total_pages = math.max(1, math.ceil(#filtered / per_page))
    if self.todo_page > total_pages then self.todo_page = total_pages end
    if self.todo_page < 1 then self.todo_page = 1 end

    local list_vg = VerticalGroup:new{ align = "left" }
    if #filtered == 0 then
        local empty_msg = (#all_todos == 0)
            and "今天暂无待办任务，尽情看书吧~"
            or "太棒啦！所有任务均已完成！"
        table.insert(list_vg, self:_makeText(empty_msg, card_inner_w, "smallinfofont", body_fs, Blitbuffer.COLOR_DARK_GRAY))
    else
        local start_i = (self.todo_page - 1) * per_page + 1
        local end_i = math.min(#filtered, start_i + per_page - 1)
        local gap_x = self:_sc(10)

        -- Pre-measure a single-line "专注" pill so it NEVER wraps vertically or overflows the card
        local sample_pill = FrameContainer:new{
            bordersize = Size.border.thin,
            radius = Size.radius.button,
            padding_top = self:_sc(4),
            padding_bottom = self:_sc(4),
            padding_left = self:_sc(10),
            padding_right = self:_sc(10),
            TextWidget:new{
                text = "专注",
                face = Font:getFace("x_smallinfofont", meta_fs),
                fgcolor = Blitbuffer.COLOR_BLACK,
            },
        }
        local focus_btn_w = sample_pill:getSize().w
        sample_pill:free()
        local main_col_w = math.max(self:_sc(100), card_inner_w - focus_btn_w - gap_x)

        for i = start_i, end_i do
            local t = filtered[i]
            local todo_ref = t
            local icon = t.done and "\u{f046} " or "\u{f096} "
            local fg = t.done and Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.COLOR_BLACK
            local meta_parts = {}
            if t.category and t.category ~= "" then table.insert(meta_parts, t.category) end
            if t.time_hint and t.time_hint ~= "" then table.insert(meta_parts, t.time_hint) end
            local meta_str = table.concat(meta_parts, " · ")

            local left_vg = VerticalGroup:new{
                align = "left",
                self:_makeText(icon .. (t.title or ""), main_col_w, "smallinfofont", body_fs, fg),
            }
            if meta_str ~= "" then
                table.insert(left_vg, self:_makeText("   " .. meta_str, main_col_w, "x_smallinfofont", meta_fs, Blitbuffer.COLOR_DARK_GRAY))
            end

            local left_tap = self:_makeTapRow(left_vg, main_col_w, function()
                plugin:toggleTodoItem(todo_ref, nil)
                self:refreshView()
            end, "td_chk_" .. tostring(t.id or i))

            local right_widget
            if not t.done then
                local focus_frame = FrameContainer:new{
                    bordersize = Size.border.thin,
                    radius = Size.radius.button,
                    padding_top = self:_sc(4),
                    padding_bottom = self:_sc(4),
                    padding_left = self:_sc(10),
                    padding_right = self:_sc(10),
                    TextWidget:new{
                        text = "专注",
                        face = Font:getFace("x_smallinfofont", meta_fs),
                        fgcolor = Blitbuffer.COLOR_BLACK,
                    },
                }
                right_widget = self:_makeTapRow(focus_frame, focus_frame:getSize().w, function()
                    plugin:startPomodoro("focus", todo_ref.title or "")
                    self:switchTab("pomodoro")
                end, "td_pomo_" .. tostring(t.id or i))
            else
                right_widget = HorizontalSpan:new{ width = focus_btn_w }
            end

            local row_hg = HorizontalGroup:new{
                align = "center",
                left_tap,
                HorizontalSpan:new{ width = gap_x },
                right_widget,
            }
            table.insert(list_vg, VerticalSpan:new{ width = self:_sc(4) })
            table.insert(list_vg, row_hg)
            table.insert(list_vg, VerticalSpan:new{ width = self:_sc(4) })
            if i < end_i then
                table.insert(list_vg, self:_makeDivider(card_inner_w))
            end
        end
    end
    table.insert(vg, self:_makeCard(list_vg, content_w))

    if total_pages > 1 then
        table.insert(vg, VerticalSpan:new{ width = self:_sc(6) })
        table.insert(vg, ButtonTable:new{
            width = content_w,
            buttons = {
                {
                    {
                        text = "← 上一页",
                        enabled = self.todo_page > 1,
                        callback = function()
                            self.todo_page = math.max(1, self.todo_page - 1)
                            self:refreshView()
                        end,
                    },
                    {
                        text = string.format("%d / %d", self.todo_page, total_pages),
                        enabled = false,
                    },
                    {
                        text = "下一页 →",
                        enabled = self.todo_page < total_pages,
                        callback = function()
                            self.todo_page = math.min(total_pages, self.todo_page + 1)
                            self:refreshView()
                        end,
                    },
                },
            },
            show_parent = self,
        })
    end

    return vg
end

-- --- Tab 3: Timetable (课程表) ---

function StudyPanelDashboard:_buildTimetableTab(content_w, avail_h)
    local plugin = self.plugin
    local state = plugin and plugin.settings and plugin.settings.cached_state
    local vg = VerticalGroup:new{ align = "left" }
    local card_inner_w = content_w - self:_sc(24)
    local body_fs = self:_sc(15)
    local meta_fs = self:_sc(12)

    if not state then
        table.insert(vg, self:_makeCard(
            self:_makeText("尚未同步课程表数据，请先同步。", card_inner_w, "smallinfofont", body_fs, Blitbuffer.COLOR_DARK_GRAY),
            content_w
        ))
        return vg
    end

    local show_tomorrow
    if self.timetable_mode == "today" then
        show_tomorrow = false
    elseif self.timetable_mode == "tomorrow" then
        show_tomorrow = true
    else
        show_tomorrow = state.show_tomorrow_timetable and true or false
    end

    local today_label = "今日 (" .. (state.weekday_cn or "") .. ")"
    local tmr_label = "明日 (" .. (state.tomorrow_weekday_cn or "") .. ")"
    local switch_bar = ButtonTable:new{
        width = content_w,
        buttons = {
            {
                {
                    text = (not show_tomorrow and "● " or "") .. today_label,
                    callback = function()
                        self.timetable_mode = "today"
                        self:refreshView()
                    end,
                },
                {
                    text = (show_tomorrow and "● " or "") .. tmr_label,
                    callback = function()
                        self.timetable_mode = "tomorrow"
                        self:refreshView()
                    end,
                },
            },
        },
        show_parent = self,
    }
    table.insert(vg, switch_bar)
    table.insert(vg, VerticalSpan:new{ width = self:_sc(6) })

    local courses = show_tomorrow and (state.tomorrow_timetable or {}) or (state.today_timetable or {})
    local tt_vg = VerticalGroup:new{ align = "left" }
    local notes = {}
    for _i, c in ipairs(courses) do
        if c.note and c.note ~= "" then
            table.insert(notes, tostring(c.subject or "") .. "(" .. c.note .. ")")
        end
    end

    local max_rows = math.max(5, math.min(12, math.floor((avail_h - switch_bar:getSize().h - self:_sc(90)) / self:_sc(34))))
    if #courses == 0 then
        table.insert(tt_vg, self:_makeText("当天暂无安排学校课程，可以自由安排阅读与兴趣活动~", card_inner_w, "smallinfofont", body_fs, Blitbuffer.COLOR_DARK_GRAY))
    else
        local period_w = self:_sc(72)
        local subj_w = card_inner_w - period_w - self:_sc(8)
        local shown = math.min(#courses, max_rows)
        for i = 1, shown do
            local c = courses[i]
            local p_label = (c.period_label and c.period_label ~= "") and c.period_label or ("第" .. tostring(i) .. "节")
            local subj = tostring(c.subject or "")
            local note_suffix = (c.note and c.note ~= "") and ("  [" .. c.note .. "]") or ""
            table.insert(tt_vg, VerticalSpan:new{ width = self:_sc(4) })
            table.insert(tt_vg, HorizontalGroup:new{
                align = "center",
                self:_makeText(p_label, period_w, "x_smallinfofont", self:_sc(14), Blitbuffer.COLOR_DARK_GRAY),
                HorizontalSpan:new{ width = self:_sc(8) },
                self:_makeText(subj .. note_suffix, subj_w, "smallinfofont", body_fs, Blitbuffer.COLOR_BLACK),
            })
            table.insert(tt_vg, VerticalSpan:new{ width = self:_sc(4) })
            if i < shown then
                table.insert(tt_vg, self:_makeDivider(card_inner_w))
            end
        end
    end
    table.insert(vg, self:_makeCard(tt_vg, content_w))

    if #notes > 0 then
        table.insert(vg, VerticalSpan:new{ width = self:_sc(6) })
        local note_vg = VerticalGroup:new{
            align = "left",
            self:_makeText("★ 书包物品提醒：" .. table.concat(notes, "、"), card_inner_w, "x_smallinfofont", meta_fs, Blitbuffer.COLOR_BLACK),
        }
        table.insert(vg, self:_makeCard(note_vg, content_w, { background = Blitbuffer.COLOR_GRAY_E, pad_v = self:_sc(6) }))
    end

    return vg
end

-- --- Tab 4: Pure Pomodoro Focus Timer (纯番茄钟，无锁屏/系统杂项) ---

function StudyPanelDashboard:_buildPomodoroTab(content_w, avail_h)
    local plugin = self.plugin
    local vg = VerticalGroup:new{ align = "left" }
    local card_inner_w = content_w - self:_sc(24)
    local title_fs = self:_sc(13)
    local big_fs = self:_sc(24)
    local body_fs = self:_sc(15)
    local meta_fs = self:_sc(12)

    local pomo = plugin:getPomodoroRuntime()
    local focus_m = plugin:getEffectivePomodoroFocusMinutes()
    local break_m = plugin:getEffectivePomodoroBreakMinutes()
    local cnt, mins = plugin:getPomodoroTodayStats()
    local rem_sec = plugin:getPomodoroRemainingSec()
    local clock_str = string.format("%02d:%02d", math.floor(rem_sec / 60), rem_sec % 60)

    local phase_str
    if pomo.mode == "idle" or not pomo.mode then
        phase_str = string.format("准备专注（%d 分钟专注 / %d 分钟休息）", focus_m, break_m)
    elseif pomo.mode == "focus" then
        phase_str = pomo.paused and "专注已暂停" or "专注进行中 · 到点弹出休息提醒"
    else
        phase_str = pomo.paused and "休息已暂停" or "休息放松中 · 远眺保护眼睛"
    end

    local pomo_vg = VerticalGroup:new{
        align = "left",
        self:_makeText(string.format("\u{f017} 番茄专注钟 · 今日已完成 %d 个 (%d 分钟)", cnt, mins), card_inner_w, "x_smallinfofont", title_fs, Blitbuffer.COLOR_DARK_GRAY),
        VerticalSpan:new{ width = self:_sc(6) },
        self:_makeText(clock_str, card_inner_w, "smallinfofont", big_fs, Blitbuffer.COLOR_BLACK, "center"),
        VerticalSpan:new{ width = self:_sc(3) },
        self:_makeText(phase_str, card_inner_w, "x_smallinfofont", meta_fs, Blitbuffer.COLOR_DARK_GRAY, "center"),
    }
    if pomo.task_title and pomo.task_title ~= "" then
        table.insert(pomo_vg, VerticalSpan:new{ width = self:_sc(4) })
        table.insert(pomo_vg, self:_makeTapRow(
            self:_makeText("当前任务：" .. pomo.task_title .. "（点此取消）", card_inner_w, "x_smallinfofont", meta_fs, Blitbuffer.COLOR_BLACK, "center"),
            card_inner_w,
            function()
                pomo.task_title = ""
                plugin:saveSettings()
                self:refreshView()
            end,
            "pomo_clear_task"
        ))
    end
    table.insert(pomo_vg, VerticalSpan:new{ width = self:_sc(8) })

    local ctrl_row = {}
    if pomo.mode == "idle" or not pomo.mode then
        table.insert(ctrl_row, {
            text = string.format("开始专注(%d分)", focus_m),
            callback = function()
                plugin:startPomodoro("focus")
                self:refreshView()
            end,
        })
        table.insert(ctrl_row, {
            text = string.format("开始休息(%d分)", break_m),
            callback = function()
                plugin:startPomodoro("break")
                self:refreshView()
            end,
        })
    else
        table.insert(ctrl_row, {
            text = pomo.paused and "继续" or "暂停",
            callback = function()
                plugin:pauseResumePomodoro()
                self:refreshView()
            end,
        })
        table.insert(ctrl_row, {
            text = pomo.mode == "break" and "切专注" or "切休息",
            callback = function()
                plugin:startPomodoro(pomo.mode == "break" and "focus" or "break")
                self:refreshView()
            end,
        })
        table.insert(ctrl_row, {
            text = "重置",
            callback = function()
                plugin:resetPomodoro()
                self:refreshView()
            end,
        })
    end

    local preset_row = {}
    local presets = {
        { label = "默认", val = nil },
        { label = "15分", val = 15 },
        { label = "25分", val = 25 },
        { label = "40分", val = 40 },
    }
    for _i, pr in ipairs(presets) do
        local pval = pr.val
        local is_cur = (pomo.focus_minutes == pval)
        table.insert(preset_row, {
            text = (is_cur and "● " or "") .. pr.label,
            callback = function()
                pomo.focus_minutes = pval
                if pomo.mode == "idle" or not pomo.mode then
                    pomo.remaining_sec = plugin:getEffectivePomodoroFocusMinutes() * 60
                end
                plugin:saveSettings()
                self:refreshView()
            end,
        })
    end

    table.insert(pomo_vg, ButtonTable:new{
        width = card_inner_w,
        buttons = { ctrl_row, preset_row },
        show_parent = self,
    })
    local main_card = self:_makeCard(pomo_vg, content_w)
    table.insert(vg, main_card)

    -- Quick bind undone tasks (purely Pomodoro-relevant, dynamically sized to fit screen)
    local state = plugin.settings and plugin.settings.cached_state
    local undone = {}
    if state and type(state.todos) == "table" then
        for _i, t in ipairs(state.todos) do
            if not t.done then table.insert(undone, t) end
        end
    end
    local rem_h = avail_h - main_card:getSize().h - self:_sc(56)
    local max_bind = math.min(4, math.floor(rem_h / self:_sc(32)))
    if #undone > 0 and max_bind >= 1 then
        table.insert(vg, VerticalSpan:new{ width = self:_sc(6) })
        local bind_vg = VerticalGroup:new{
            align = "left",
            self:_makeText("■ 选择待办开始专注（点击即绑定并计时）", card_inner_w, "x_smallinfofont", title_fs, Blitbuffer.COLOR_DARK_GRAY),
            VerticalSpan:new{ width = self:_sc(4) },
            self:_makeDivider(card_inner_w),
        }
        local shown = math.min(#undone, max_bind)
        for i = 1, shown do
            local t = undone[i]
            local task_title = tostring(t.title or "")
            local is_bound = (pomo.task_title == task_title)
            local label = (is_bound and "● " or "○ ") .. task_title
            table.insert(bind_vg, VerticalSpan:new{ width = self:_sc(4) })
            table.insert(bind_vg, self:_makeTapRow(
                self:_makeText(label, card_inner_w, "smallinfofont", body_fs, Blitbuffer.COLOR_BLACK, "left", self:_sc(24)),
                card_inner_w,
                function()
                    plugin:startPomodoro("focus", task_title)
                    self:refreshView()
                end,
                "pomo_bind_" .. tostring(t.id or i)
            ))
            table.insert(bind_vg, VerticalSpan:new{ width = self:_sc(3) })
            if i < shown then
                table.insert(bind_vg, self:_makeDivider(card_inner_w))
            end
        end
        table.insert(vg, self:_makeCard(bind_vg, content_w))
    end

    return vg
end

-- --- Settings / Device Tools View (via top-left gear icon) ---

function StudyPanelDashboard:_buildToolsTab(content_w)
    local plugin = self.plugin
    plugin:ensureServerProfiles()
    local vg = VerticalGroup:new{ align = "left" }
    local card_inner_w = content_w - self:_sc(24)
    local title_fs = self:_sc(14)
    local body_fs = self:_sc(14)
    local meta_fs = self:_sc(12)

    local state = plugin.settings and plugin.settings.cached_state
    local pending_cnt = plugin:getPendingCount()
    local cur_url = (plugin.settings and plugin.settings.server_url) or ""
    local sync_info = (state and state.server_time and state.server_time ~= "")
        and ("上次同步：" .. state.server_time)
        or "尚未同步"
    local ls_status = plugin:screensaverMisbound()
        and "休眠锁屏未绑定"
        or (plugin.settings.lockscreen_stale and "锁屏图片待更新" or "休眠锁屏已就绪")
    local rest_mins = plugin:getEffectiveRestMinutes()
    local rest_text = rest_mins > 0 and string.format("护眼每%d分", rest_mins) or "护眼已关"

    -- 1. Multi-server profile switcher card
    local profiles = plugin.settings.server_profiles or {}
    local srv_vg = VerticalGroup:new{
        align = "left",
        self:_makeText("■ 服务器切换（点选一键切换本地 / 线上并同步）", card_inner_w, "x_smallinfofont", title_fs, Blitbuffer.COLOR_BLACK),
        VerticalSpan:new{ width = self:_sc(4) },
        self:_makeDivider(card_inner_w),
    }

    if #profiles == 0 then
        table.insert(srv_vg, VerticalSpan:new{ width = self:_sc(6) })
        table.insert(srv_vg, self:_makeText("尚未添加服务器，请点击下方「新增服务器」。", card_inner_w, "x_smallinfofont", meta_fs, Blitbuffer.COLOR_DARK_GRAY))
    else
        local del_sample = FrameContainer:new{
            bordersize = Size.border.thin,
            radius = Size.radius.button,
            padding_top = self:_sc(3),
            padding_bottom = self:_sc(3),
            padding_left = self:_sc(8),
            padding_right = self:_sc(8),
            TextWidget:new{
                text = "删",
                face = Font:getFace("x_smallinfofont", meta_fs),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            },
        }
        local del_w = del_sample:getSize().w
        del_sample:free()
        local gap_x = self:_sc(8)
        local prof_col_w = math.max(self:_sc(100), card_inner_w - del_w - gap_x)

        local shown = math.min(#profiles, 5)
        for i = 1, shown do
            local prof = profiles[i]
            local idx_copy = i
            local is_cur = (cur_url ~= "" and prof.url == cur_url)
            local prefix = is_cur and "● " or "○ "
            local line = prefix .. tostring(prof.name or "服务器") .. " · " .. tostring(prof.url or "")
            local left_tap = self:_makeTapRow(
                self:_makeText(line, prof_col_w, "smallinfofont", body_fs, is_cur and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY),
                prof_col_w,
                function()
                    plugin:selectServerProfile(idx_copy)
                end,
                "srv_sel_" .. tostring(i)
            )
            local right_w
            if not is_cur then
                local del_btn = FrameContainer:new{
                    bordersize = Size.border.thin,
                    radius = Size.radius.button,
                    padding_top = self:_sc(3),
                    padding_bottom = self:_sc(3),
                    padding_left = self:_sc(8),
                    padding_right = self:_sc(8),
                    TextWidget:new{
                        text = "删",
                        face = Font:getFace("x_smallinfofont", meta_fs),
                        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                    },
                }
                right_w = self:_makeTapRow(del_btn, del_btn:getSize().w, function()
                    plugin:deleteServerProfile(idx_copy)
                end, "srv_del_" .. tostring(i))
            else
                right_w = HorizontalSpan:new{ width = del_w }
            end

            table.insert(srv_vg, VerticalSpan:new{ width = self:_sc(5) })
            table.insert(srv_vg, HorizontalGroup:new{
                align = "center",
                left_tap,
                HorizontalSpan:new{ width = gap_x },
                right_w,
            })
            table.insert(srv_vg, VerticalSpan:new{ width = self:_sc(5) })
            if i < shown then
                table.insert(srv_vg, self:_makeDivider(card_inner_w))
            end
        end
    end

    table.insert(srv_vg, VerticalSpan:new{ width = self:_sc(6) })
    table.insert(srv_vg, ButtonTable:new{
        width = card_inner_w,
        buttons = {
            {
                { text = "+ 新增服务器", callback = function() plugin:promptAddServerProfile() end },
                { text = "编辑当前地址", callback = function() plugin:promptServerUrl() end },
                { text = "设备令牌", callback = function() plugin:promptDeviceToken() end },
            },
        },
        show_parent = self,
    })
    table.insert(vg, self:_makeCard(srv_vg, content_w))
    table.insert(vg, VerticalSpan:new{ width = self:_sc(6) })

    -- 2. Sync & Lockscreen status card
    local tools_vg = VerticalGroup:new{
        align = "left",
        self:_makeText("■ 同步与休眠锁屏状态", card_inner_w, "x_smallinfofont", title_fs, Blitbuffer.COLOR_BLACK),
        VerticalSpan:new{ width = self:_sc(4) },
        self:_makeText(sync_info .. " · 离线队列 " .. tostring(pending_cnt) .. " 项", card_inner_w, "x_smallinfofont", meta_fs, Blitbuffer.COLOR_DARK_GRAY),
        self:_makeText(ls_status .. " · " .. rest_text, card_inner_w, "x_smallinfofont", meta_fs, Blitbuffer.COLOR_DARK_GRAY),
        VerticalSpan:new{ width = self:_sc(8) },
        ButtonTable:new{
            width = card_inner_w,
            buttons = {
                {
                    {
                        text = pending_cnt > 0 and string.format("同步并上传(%d)", pending_cnt) or "立即同步锁屏",
                        callback = function()
                            plugin:manualSync()
                            self:refreshView()
                        end,
                    },
                    {
                        text = plugin:screensaverMisbound() and "修复锁屏绑定" or "设为休眠锁屏",
                        callback = function()
                            plugin:applyAsScreensaver()
                            self:refreshView()
                        end,
                    },
                },
            },
            show_parent = self,
        },
    }
    table.insert(vg, self:_makeCard(tools_vg, content_w))
    return vg
end

-- --- Full Page Assembly (Top-pinned TitleBar, never clipped!) ---

function StudyPanelDashboard:rebuild()
    local sw = Screen:getWidth()
    local sh = Screen:getHeight()
    local pad_h = self:_sc(12)
    local content_w = sw - pad_h * 2

    local title_bar = TitleBar:new{
        width = sw,
        title = _("StudyPanel"),
        subtitle = self:_buildSubtitle(),
        left_icon = "appbar.settings",
        left_icon_tap_callback = function()
            if self.active_tab == "tools" then
                self:switchTab("overview")
            else
                self:switchTab("tools")
            end
        end,
        close_callback = function()
            self:onClose()
        end,
        show_parent = self,
    }

    local tab_bar = self:_buildTabBar(content_w)
    local top_h = title_bar:getHeight() + tab_bar:getSize().h + self:_sc(18)
    local avail_h = math.max(self:_sc(220), sh - top_h)

    local body_widget
    if self.active_tab == "todos" then
        body_widget = self:_buildTodosTab(content_w, avail_h)
    elseif self.active_tab == "timetable" then
        body_widget = self:_buildTimetableTab(content_w, avail_h)
    elseif self.active_tab == "pomodoro" then
        body_widget = self:_buildPomodoroTab(content_w, avail_h)
    elseif self.active_tab == "tools" then
        body_widget = self:_buildToolsTab(content_w)
    else
        body_widget = self:_buildOverviewTab(content_w, avail_h)
    end

    -- Top-aligned directly inside FrameContainer (no CenterContainer!) so the
    -- TitleBar (settings & close buttons) is ALWAYS pinned at y = 0.
    local page = VerticalGroup:new{
        align = "center",
        title_bar,
        VerticalSpan:new{ width = self:_sc(4) },
        tab_bar,
        VerticalSpan:new{ width = self:_sc(6) },
        body_widget,
    }

    self[1] = FrameContainer:new{
        width = sw,
        height = sh,
        bordersize = 0,
        padding = 0,
        background = Blitbuffer.COLOR_WHITE,
        page,
    }
end

return StudyPanelDashboard
