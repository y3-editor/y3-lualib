---@class Cloud.Unit.Data
---@field key py.UnitKey 物编单位 key
---@field x number
---@field y number
---@field face? number 朝向
---@field owner? integer 归属玩家 id
---@field buffs? table[] buff 快照（全量拉取时带）
---@field skills? table[] 技能快照（全量拉取时带）

---@class Cloud.Unit
---@field uid integer 云端单位 id
---@field owner integer 归属玩家 id
---@field unit Unit 对应的引擎单位
---@field buffs table<integer, Cloud.Buff> 按云端 buff id 存放
---@field skills table<string, Cloud.Skill> 按技能名存放
---@field pathing? boolean 正在寻路（用于开始/结束上报）
local M = Class 'Cloud.Unit'

-- 没有归属玩家时用中立玩家创建
local NEUTRAL_PLAYER_ID = 31

-- 寻路位置上报间隔（秒）
local REPORT_INTERVAL = 0.2

---@type table<integer, Cloud.Unit>
local all = {}

---@type table<Unit, Cloud.Unit>
local by_engine_unit = setmetatable({}, { __mode = 'k' })

---@type fun(unit: Unit, name: string, value: number): boolean?
local hook

local report_seq = 0

---@class Cloud.Unit.API
y3.cloud.unit = {}

---@alias Cloud.Unit.BuffListener fun(cloud_unit: Cloud.Unit, buff: Cloud.Buff, removed: boolean)
---@alias Cloud.Unit.SkillListener fun(cloud_unit: Cloud.Unit, skill: Cloud.Skill, removed: boolean)

---@type Cloud.Unit.BuffListener[]
local buff_listeners = {}

---@type Cloud.Unit.SkillListener[]
local skill_listeners = {}

---@param cloud_unit Cloud.Unit
---@param buff Cloud.Buff
---@param removed boolean
local function fire_buff(cloud_unit, buff, removed)
    for i = 1, #buff_listeners do
        xpcall(buff_listeners[i], log.error, cloud_unit, buff, removed)
    end
end

---@param cloud_unit Cloud.Unit
---@param skill Cloud.Skill
---@param removed boolean
local function fire_skill(cloud_unit, skill, removed)
    for i = 1, #skill_listeners do
        xpcall(skill_listeners[i], log.error, cloud_unit, skill, removed)
    end
end

---注册 buff 变化监听；库本身不产生任何默认表现，由业务决定怎么用
---@param listener Cloud.Unit.BuffListener
function y3.cloud.unit.on_buff(listener)
    buff_listeners[#buff_listeners + 1] = listener
end

---注册技能变化监听；库本身不产生任何默认表现，由业务决定怎么用
---@param listener Cloud.Unit.SkillListener
function y3.cloud.unit.on_skill(listener)
    skill_listeners[#skill_listeners + 1] = listener
end


---@param uid integer
---@param unit Unit
---@return self
function M:__init(uid, unit)
    self.uid = uid
    self.unit = unit
    self.buffs = {}
    self.skills = {}
    return self
end

function M:__del()
    local unit = self.unit
    for _, buff in ipairs(self:get_buffs()) do
        fire_buff(self, buff, true)
    end
    for _, skill in ipairs(self:get_skills()) do
        fire_skill(self, skill, true)
    end

    all[self.uid] = nil
    by_engine_unit[unit] = nil
    self.buffs = {}
    self.skills = {}
    unit:remove()
end

---移除单位：先回调 buff 移除，再销毁引擎单位
function M:remove()
    Delete(self)
end

---当前 buff（云端 id 倒序，新的在前）
---@return Cloud.Buff[]
function M:get_buffs()
    local result = {}
    for _, buff in y3.util.sortPairs(self.buffs, function (a, b) return a > b end) do
        result[#result + 1] = buff
    end
    return result
end

---按名称找最近施加的那个实例
---@param name string
---@return Cloud.Buff?
function M:find_buff(name)
    for _, buff in ipairs(self:get_buffs()) do
        if buff.name == name then
            return buff
        end
    end
end

---写入一条 buff 变化；removed 为真时移除
---@param entry table
---@param removed boolean
---@return Cloud.Buff? buff
function M:apply_buff(entry, removed)
    if removed then
        local buff = self.buffs[entry.id]
        self.buffs[entry.id] = nil
        return buff
    end

    local buff = self.buffs[entry.id]
    if buff then
        buff:apply(entry)
    else
        buff = New 'Cloud.Buff' (entry)
        self.buffs[entry.id] = buff
    end
    return buff
end

---当前技能（按名称排序）
---@return Cloud.Skill[]
function M:get_skills()
    local result = {}
    for _, skill in y3.util.sortPairs(self.skills) do
        result[#result + 1] = skill
    end
    return result
end

---@param name string
---@return Cloud.Skill?
function M:find_skill(name)
    return self.skills[name]
end

---写入一条技能变化；removed 为真时移除
---@param entry table
---@param removed boolean
---@return Cloud.Skill? skill
function M:apply_skill(entry, removed)
    local name = entry.name
    if removed then
        local skill = self.skills[name]
        self.skills[name] = nil
        return skill
    end

    local skill = self.skills[name]
    if skill then
        skill:apply(entry)
    else
        skill = New 'Cloud.Skill' (entry)
        self.skills[name] = skill
    end
    return skill
end


---取引擎单位对应的云端单位对象
---@param unit Unit
---@return Cloud.Unit?
function y3.cloud.unit.get(unit)
    return by_engine_unit[unit]
end

---取指定云端 id 的单位对象
---@param uid integer
---@return Cloud.Unit?
function y3.cloud.unit.get_by_uid(uid)
    return all[uid]
end

---设置属性钩子；返回 true 表示已由钩子处理，该属性不再写入 Y3
---@param callback fun(unit: Unit, name: string, value: number): boolean?
function y3.cloud.unit.set_attr_hook(callback)
    hook = callback
end


---@param unit Unit
---@param attrs table<string, number>?
local function apply_attrs(unit, attrs)
    if type(attrs) ~= 'table' then
        return
    end
    for name, value in y3.util.sortPairs(attrs) do
        local handled = hook and hook(unit, name, value)
        if not handled then
            unit:set_attr(name, value)
        end
    end
end

---@param uid integer
---@param data Cloud.Unit.Data
local function create(uid, data)
    local existed = all[uid]
    if existed then
        existed:remove()
    end

    local owner = y3.player.get_by_id(data.owner or NEUTRAL_PLAYER_ID)
    if not owner then
        log.warn('y3.cloud.unit: owner not found, uid=' .. tostring(uid))
        return
    end

    local unit = y3.unit.create_unit(owner, data.key, y3.point(data.x, data.y), data.face or 0)
    unit:add_state('禁止普攻')

    local cloud_unit = New 'Cloud.Unit' (uid, unit)
    cloud_unit.owner = owner:get_id()
    all[uid] = cloud_unit
    by_engine_unit[unit] = cloud_unit
end

---@param list table<integer, Cloud.Unit.Data>?
local function apply_create(list)
    if type(list) ~= 'table' then
        return
    end
    for uid, data in y3.util.sortPairs(list) do
        create(uid, data)
    end
end

---@param list table<integer, true>?
local function apply_remove(list)
    if type(list) ~= 'table' then
        return
    end
    for uid in y3.util.sortPairs(list) do
        local cloud_unit = all[uid]
        if cloud_unit then
            cloud_unit:remove()
        end
    end
end

---@param list table<integer, table<string, number>>?
local function apply_attribute(list)
    if type(list) ~= 'table' then
        return
    end
    for uid, attrs in y3.util.sortPairs(list) do
        local cloud_unit = all[uid]
        if cloud_unit then
            apply_attrs(cloud_unit.unit, attrs)
        end
    end
end

---@param list table<integer, table<string, any>>?
local function apply_command(list)
    if type(list) ~= 'table' then
        return
    end
    for uid, command in y3.util.sortPairs(list) do
        local cloud_unit = all[uid]
        if cloud_unit and type(command) == 'table' then
            local unit = cloud_unit.unit
            if command.move_to then
                unit:move_to_pos(y3.point(command.move_to.x, command.move_to.y, 0))
            elseif command.teleport then
                unit:set_point(y3.point(command.teleport.x, command.teleport.y, 0), false)
            elseif command.stop then
                unit:stop()
            end
        end
    end
end

---@param list table?
local function apply_buff_list(list)
    if type(list) ~= 'table' then
        return
    end

    for _, entry in ipairs(list.set or {}) do
        local cloud_unit = all[entry.uid]
        local buff = cloud_unit and cloud_unit:apply_buff(entry, false)
        if buff then
            fire_buff(cloud_unit, buff, false)
        end
    end

    for _, entry in ipairs(list.remove or {}) do
        local cloud_unit = all[entry.uid]
        if cloud_unit then
            local buff = cloud_unit:apply_buff(entry, true)
            if buff then
                fire_buff(cloud_unit, buff, true)
            end
        end
    end
end

---@param list table?
local function apply_skill_list(list)
    if type(list) ~= 'table' then
        return
    end

    for _, entry in ipairs(list.set or {}) do
        local cloud_unit = all[entry.uid]
        local skill = cloud_unit and cloud_unit:apply_skill(entry, false)
        if skill then
            fire_skill(cloud_unit, skill, false)
        end
    end

    for _, entry in ipairs(list.remove or {}) do
        local cloud_unit = all[entry.uid]
        if cloud_unit then
            local skill = cloud_unit:apply_skill(entry, true)
            if skill then
                fire_skill(cloud_unit, skill, true)
            end
        end
    end
end

---@param data any
local function on_sync(data)
    if type(data) ~= 'table' then
        return
    end
    apply_create(data.create)
    apply_remove(data.remove)
    apply_attribute(data.attribute)
    apply_command(data.command)
    apply_buff_list(data.buff)
    apply_skill_list(data.skill)
end

y3.cloud.rpc.register('$Unit.Sync', on_sync)

local function pull()
    y3.cloud.rpc.local_request('$Unit.GetAll', nil, function (suc, data, err)
        if not suc then
            log.warn('y3.cloud.unit: request failed, ' .. tostring(err))
            return
        end

        local list = data and data.units
        if type(list) ~= 'table' then
            return
        end
        for uid, cloud_unit in y3.util.sortPairs(all) do
            if not list[uid] then
                cloud_unit:remove()
            end
        end
        apply_create(list)
        apply_attribute(data.attribute)
        for uid, item in y3.util.sortPairs(list) do
            local cloud_unit = all[uid]
            if cloud_unit then
                for _, buff in ipairs(item.buffs or {}) do
                    local applied = cloud_unit:apply_buff(buff, false)
                    if applied then
                        fire_buff(cloud_unit, applied, false)
                    end
                end
                for _, skill in ipairs(item.skills or {}) do
                    local applied = cloud_unit:apply_skill(skill, false)
                    if applied then
                        fire_skill(cloud_unit, applied, false)
                    end
                end
            end
        end
    end)
end

y3.cloud.on_ready(pull)


---@param unit Unit
---@return { x: number, y: number }
local function unit_pos(unit)
    local point = unit:get_point()
    return { x = point:get_x(), y = point:get_y() }
end

---@param kind string 'start' | 'move' | 'stop'
---@param list table
local function report(kind, list)
    if not next(list) then
        return
    end
    report_seq = report_seq + 1
    y3.cloud.rpc.local_notify('$Unit.Pos.Report', {
        seq = report_seq,
        [kind] = list,
    })
end

-- 上报者：存活玩家中 role_id 最小的那个，各端结论一致
---@return Player?
local function get_reporter()
    local reporter
    for player in pairs(y3.player_group.get_all_players()) do
        if player and player:is_alive() then
            if not reporter or player:get_id() < reporter:get_id() then
                reporter = player
            end
        end
    end
    return reporter
end

-- 以 is_moving 轮询为准：寻路事件在移动途中也可能触发（到达/失败 3 次）
local function report_units()
    local reporter = get_reporter()
    if not reporter then
        return
    end

    y3.player.with_local(function (local_player)
        if local_player:get_id() ~= reporter:get_id() then
            return
        end

        local moving = {}
        local stopped = {}

        for uid, cloud_unit in y3.util.sortPairs(all) do
            local unit = cloud_unit.unit
            if not IsValid(unit) then
                cloud_unit.pathing = nil
            elseif unit:is_moving() then
                moving[uid] = unit_pos(unit)
                cloud_unit.pathing = true
            elseif cloud_unit.pathing then
                cloud_unit.pathing = nil
                stopped[uid] = unit_pos(unit)
            end
        end

        report('move', moving)
        report('stop', stopped)
    end)
end

y3.ltimer.loop(REPORT_INTERVAL, report_units)

y3.game:event('单位-寻路开始', function (_, data)
    local cloud_unit = by_engine_unit[data.unit]
    if not cloud_unit or cloud_unit.pathing then
        return
    end
    local reporter = get_reporter()
    if not reporter then
        return
    end

    y3.player.with_local(function (local_player)
        if local_player:get_id() ~= reporter:get_id() then
            return
        end
        cloud_unit.pathing = true
        -- 只作为"开始寻路"的信号，起点由云端用上次结束的位置
        report('start', { [cloud_unit.uid] = true })
    end)
end)


-- 调试绘制：圆柱表示位置，线段表示朝向
-- 圆柱的 point 必须用 y3.point(...).handle；坐标直接用单位读数
local DEBUG_DURATION = 60
local DEBUG_RADIUS = 60
local DEBUG_HEIGHT = 180
local DEBUG_FACE_LENGTH = 150
local DEBUG_COLORS = { '#FF0000', '#00FF00', '#0088FF', '#FFFF00', '#FF00FF', '#00FFFF' }

local debug_show = false

---@type table<integer, { x: number, y: number, face: number }>
local debug_units = {}

---@type table<integer, integer[]>
local debug_shapes = {}

---@param uid integer
local function clear_shapes(uid)
    local shapes = debug_shapes[uid]
    if not shapes then
        return
    end
    for i = 1, #shapes do
        GameAPI.delete_debug_draw(shapes[i])
    end
    debug_shapes[uid] = nil
end

---@param uid integer
---@param x number
---@param y number
---@param face number
---@param color string
local function draw_debug_unit(uid, x, y, face, color)
    clear_shapes(uid)

    local point = y3.point(x, y, 0)
    ---@diagnostic disable-next-line: param-type-mismatch
    local cylinder = GameAPI.debug_draw_cylinder(point.handle, Fix32(DEBUG_RADIUS), Fix32(DEBUG_HEIGHT), Fix32(DEBUG_DURATION), color)

    -- 朝向与坐标轴的换算按引擎角度约定，实机校验
    local rad = math.rad(face)
    local line = GameAPI.debug_draw_polyline(
        Fix32(x), Fix32(y), Fix32(0),
        Fix32(x + math.cos(rad) * DEBUG_FACE_LENGTH),
        Fix32(y + math.sin(rad) * DEBUG_FACE_LENGTH),
        Fix32(0),
        Fix32(DEBUG_DURATION), color)

    debug_shapes[uid] = { cylinder, line }
end

-- 云端只在位置变化时发，客户端自己按间隔重绘维持显示
local function redraw_debug()
    for uid, info in y3.util.sortPairs(debug_units) do
        draw_debug_unit(uid, info.x, info.y, info.face or 0, DEBUG_COLORS[uid % #DEBUG_COLORS + 1])
    end
end

---@param data any
local function on_pos_debug(data)
    if not debug_show then
        return
    end
    local list = data and data.units
    if type(list) ~= 'table' then
        return
    end
    for uid, info in y3.util.sortPairs(list) do
        debug_units[uid] = info
    end
    redraw_debug()
end

y3.cloud.rpc.register('$Unit.Pos.Debug', on_pos_debug)

---开关"显示服务器单位位置"：打开后云端定期广播带朝向的位置，客户端绘制圆柱 + 朝向线
---@param enable boolean
function y3.cloud.unit.set_pos_debug(enable)
    debug_show = enable
    if not enable then
        for uid in y3.util.sortPairs(debug_units) do
            clear_shapes(uid)
        end
        debug_units = {}
        debug_shapes = {}
    end
    y3.cloud.rpc.local_notify('$Unit.DebugPos', { enable = enable })
end
