---@class Cloud.Skill
---@field name string 定义名（单位内唯一）
---@field target_type string 'none' | 'point' | 'unit'
---@field cast_range? number 施法距离
---@field cooldown number 冷却总时长（秒）
---@field remaining number 同步时刻的剩余秒数
---@field cost? table<string, number> 消耗，{ 属性名 = 数值 }
---@field at number 同步时刻（本地时钟，毫秒）
local M = Class 'Cloud.Skill'

---@param entry table
---@return self
function M:__init(entry)
    return self:apply(entry)
end

---用一条下发数据写入自身（首次创建与后续刷新共用）
---@param entry table
---@return self
function M:apply(entry)
    self.name = entry.name
    self.target_type = entry.target_type
    self.cast_range = entry.cast_range
    self.cooldown = entry.cooldown or 0
    self.remaining = entry.remaining or 0
    self.cost = entry.cost
    self.at = y3.ltimer.clock()
    return self
end

---剩余冷却秒数（按本地时钟倒计时）
---@return number
function M:get_remaining()
    local left = self.remaining - (y3.ltimer.clock() - self.at) / 1000
    if left < 0 then
        return 0
    end
    return left
end

---写入剩余冷却并重置本地计时起点
---@param remaining number
function M:set_remaining(remaining)
    self.remaining = remaining
    self.at = y3.ltimer.clock()
end

---@class Cloud.Skill.API
y3.cloud.skill = {}

---@alias Cloud.Skill.Listener fun(cloud_unit: Cloud.Unit, name: string, detail: table)

---@type Cloud.Skill.Listener[]
local success_listeners = {}

---@type Cloud.Skill.Listener[]
local fail_listeners = {}

---@param listeners Cloud.Skill.Listener[]
---@param cloud_unit Cloud.Unit
---@param name string
---@param detail table
local function fire(listeners, cloud_unit, name, detail)
    for i = 1, #listeners do
        xpcall(listeners[i], log.error, cloud_unit, name, detail)
    end
end

---注册施法成功监听；库本身不产生任何默认表现
---@param listener Cloud.Skill.Listener
function y3.cloud.skill.on_success(listener)
    success_listeners[#success_listeners + 1] = listener
end

---注册施法失败监听；detail.err 是原因码
---@param listener Cloud.Skill.Listener
function y3.cloud.skill.on_fail(listener)
    fail_listeners[#fail_listeners + 1] = listener
end

---发起施法；应答成功时把剩余冷却写进本地技能，再派发事件与回调
---@param cloud_unit Cloud.Unit
---@param name string
---@param target? { x: number, y: number } | { uid: integer }
---@param callback? fun(ok: boolean, detail: table?)
function y3.cloud.skill.cast(cloud_unit, name, target, callback)
    local sender = cloud_unit.owner and y3.player.get_by_id(cloud_unit.owner)
    y3.cloud.rpc.request(sender, '$Skill.Cast', {
        uid = cloud_unit.uid,
        name = name,
        target = target,
    }, function (suc, data, err)
        if not suc then
            local detail = { ok = false, err = err }
            fire(fail_listeners, cloud_unit, name, detail)
            if callback then
                callback(false, detail)
            end
            return
        end

        local detail = type(data) == 'table' and data or {}
        local ok = detail.ok == true
        if ok then
            local skill = cloud_unit:find_skill(name)
            if skill and detail.remaining then
                skill:set_remaining(detail.remaining)
            end
            fire(success_listeners, cloud_unit, name, detail)
        else
            detail.ok = false
            fire(fail_listeners, cloud_unit, name, detail)
        end

        if callback then
            callback(ok, detail)
        end
    end)
end
