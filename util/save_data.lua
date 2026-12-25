--存档
---@class SaveData
local M = {}

---@private
M.table_cache = setmetatable({}, { __mode = 'k' })

-- 获取玩家的存档数据（布尔）
---@param player Player
---@param slot integer
---@return boolean
function M.load_boolean(player, slot)
    return player.handle:get_save_data_bool_value(slot) or false
end

-- 保存玩家的存档数据（布尔）
---@param player Player
---@param slot integer
---@param value boolean
function M.save_boolean(player, slot, value)
    player.handle:set_save_data_bool_value(slot, value)
end

-- 获取玩家的存档数据（整数）
---@param player Player
---@param slot integer
---@return integer
function M.load_integer(player, slot)
    return player.handle:get_save_data_int_value(slot) or 0
end

-- 保存玩家的存档数据（整数）
---@param player Player
---@param slot integer
---@param value integer
function M.save_integer(player, slot, value)
    local int = math.tointeger(value)
    if not int then
        error('存档数据必须是整数')
    end
    player.handle:set_save_data_int_value(slot, int)
end

---增加玩家的存档数据（整数）
---@param player Player
---@param slot integer
---@param value integer
function M.add_integer(player, slot, value)
    local int = math.tointeger(value)
    if not int then
        error('存档数据必须是整数')
    end
    player.handle:add_save_data_int_value(slot, int)
end

-- 获取玩家的存档数据（实数）
---@param player Player
---@param slot integer
---@return number
function M.load_real(player, slot)
    return y3.helper.tonumber(player.handle:get_save_data_fixed_value(slot)) or 0.0
end

-- 保存玩家的存档数据（实数）
---@param player Player
---@param slot integer
---@param value number
function M.save_real(player, slot, value)
    player.handle:set_save_data_fixed_value(slot, Fix32(value))
end

---增加玩家的存档数据（实数）
---@param player Player
---@param slot integer
---@param value number
function M.add_real(player, slot, value)
    player.handle:add_save_data_fixed_value(slot, Fix32(value))
end

-- 获取玩家的存档数据（字符串）
---@param player Player
---@param slot integer
---@return string
function M.load_string(player, slot)
    return player.handle:get_save_data_str_value(slot) or ''
end

-- 保存玩家的存档数据（字符串）
---@param player Player
---@param slot integer
---@param value string
function M.save_string(player, slot, value)
    player.handle:set_save_data_str_value(slot, value)
end

local cover_error = '存档不再支持整表覆盖，请使用 y3.save_data.load_table(player, slot) 获取存档表并直接修改字段。'

---@type table<Player, table<integer, table>>
M.player_tables = y3.util.multiTable(2)

---获取玩家的存档数据（表）。修改这个表中的字段会自动更新到存档中。
---@param player Player
---@param slot integer
---@param disable_cover? boolean # 只支持省略或传 true，传 false 会报错。
---@return table
function M.load_table(player, slot, disable_cover)
    if disable_cover == false then
        error(cover_error, 2)
    end
    local slots = M.player_tables[player]
    local data = slots[slot]
    if not data then
        data = M.load_table_with_cover_disable(player, slot)
        slots[slot] = data
    end
    return data
end

---整表覆盖已停用，请直接修改 load_table 返回的存档表。
---@deprecated
---@param player Player
---@param slot integer
---@param t table
function M.save_table(player, slot, t)
    error(cover_error, 2)
end

---@private
---@param player Player
---@param slot integer
---@return table
function M.load_table_with_cover_disable(player, slot)
    local save_data = player.handle:get_save_data_table_value(slot) or {}
    local create_proxy

    local function unpack_path(key, path)
        local key1 = path and path[1]
        if not key1 then
            key1 = key
            key = ''
        end
        local key2 = path and path[2]
        if not key2 then
            key2 = key
            key = ''
        end
        local key3 = path and path[3] or key
        return key1, key2, key3
    end

    local function set_value(key, value, path)
        local key1, key2, key3 = unpack_path(key, path)
        if value == nil then
            player.handle:remove_save_table_key_value(slot
                , key1
                , key2
                , key3
            )
        else
            player.handle:set_save_table_key_value(slot
                , key1
                , value
                , key2
                , key3
                , ''
            )
        end
    end

    local function get_value(key, path)
        local key1, key2, key3 = unpack_path(key, path)
        return player.handle:get_save_table_key_value(slot
            , key1
            , key2
            , key3
            ---@diagnostic disable-next-line: param-type-mismatch
            , nil
            , ''
        )
    end

    ---@type Proxy.Config
    local proxy_config = {
        anySetter = function (self, raw, key, value, config, path)
            if type(key) ~= 'string'
            and math.type(key) ~= 'integer' then
                error('表的key必须是字符串或者整数')
            end
            value = y3.helper.as_lua(value)
            local vtype = type(value)
            if path and #path >= 3 then
                error('存档表最多只支持3层嵌套')
            end
            if vtype == 'table' then
                if next(value) ~= nil then
                    error('禁止覆盖模式下非空表不能作为存档的值')
                end
                if y3.proxy.raw(value) then
                    value = y3.proxy.raw(value)
                end
            elseif vtype ~= 'nil'
            and    vtype ~= 'string'
            and    vtype ~= 'boolean'
            and    vtype ~= 'number' then
                error('存档的值只能是基础类型')
            end
            raw[key] = value

            set_value(key, value, path)
        end,
        anyGetter = function (self, raw, key, config, path)
            local value = get_value(key, path)
            if type(value) == 'table' then
                local new_path = path and { table.unpack(path) } or {}
                new_path[#new_path+1] = key
                return create_proxy(value, new_path)
            end

            return y3.helper.as_lua(value)
        end
    }

    function create_proxy(raw, path)
        if M.table_cache[raw] then
            return M.table_cache[raw]
        end
        local v = y3.proxy.new(raw, proxy_config, path)
        M.table_cache[raw] = v
        return v
    end

    local proxy_save_data = create_proxy(save_data)

    return proxy_save_data
end

return M
