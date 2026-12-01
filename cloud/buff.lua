---@class Cloud.Buff
---@field id integer 实例 id（云端自增，用于增删匹配）
---@field name string 定义名
---@field stack integer 层数
---@field duration? number 本次施加的总时长（无限时为空）
---@field remaining? number 同步时刻的剩余秒数（无限时为空）
---@field at number 同步时刻（本地时钟，毫秒）
local M = Class 'Cloud.Buff'

---@param entry table
---@return self
function M:__init(entry)
    return self:apply(entry)
end

---用一条下发数据写入自身（首次创建与后续刷新共用）
---@param entry table
---@return self
function M:apply(entry)
    self.id = entry.id
    self.name = entry.name
    self.stack = entry.stack or 1
    self.duration = entry.duration
    self.remaining = entry.remaining
    self.at = y3.ltimer.clock()
    return self
end

---剩余秒数（按本地时钟倒计时）；无限时返回 nil
---@return number?
function M:get_remaining()
    if not self.remaining then
        return nil
    end
    local left = self.remaining - (y3.ltimer.clock() - self.at) / 1000
    if left < 0 then
        left = 0
    end
    return left
end
