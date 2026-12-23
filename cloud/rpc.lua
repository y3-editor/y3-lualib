-- 请求 / 应答 / 通知：y3.cloud.rpc
-- 报文 = base64(y3.seri)；上行直接发字符串，下行发 JSON 字符串字面量
-- 超长报文按窗口预算切成 `#<组><序号><总片数>|` 头部的 ASCII 分片，收端重组后走同一套解码

---@class Cloud.Rpc
local M = {
    timeout = 30,
}

local EVENT = '$Y3Cloud'

-- 官方限制：事件名最长 32 字节，单条消息最长 10240 字节
local MAX_EVENT_BYTES = 32

-- 每 100ms 最多发出的字节数；单条消息超过它就切片
local SEND_LIMIT = 5120
local SEND_WINDOW_MS = 100

-- 分片组的收齐超时，超时后丢弃半截报文；与请求超时保持一致，避免长报文被提前丢组
local CHUNK_TIMEOUT_MS = 30000

if #EVENT > MAX_EVENT_BYTES then
    log.warn('y3.cloud.rpc: event name too long, bytes=' .. #EVENT)
end

local seq = 0

-- 本地请求 id 的高位段：与全局 seq（≤ 0x7FFFFFFF）不重叠
local LOCAL_ID_BASE = 0x100000000

---@type table<integer, { callback: fun(suc: boolean, data: any, err: string?)?, timer: LocalTimer? }>
local pending = {}

---@type table<string, fun(data: any, player: Player?): any, string?>
local handlers = {}

---@return integer
local function next_id()
    repeat
        seq = seq + 1
        if seq > 0x7FFFFFFF then
            seq = 1
        end
    until not pending[seq]
    return seq
end

---本地请求 id：逻辑时间 + 本机玩家 id，同一毫秒内撞号时递增
---@param local_player Player
---@return integer
local function next_local_id(local_player)
    local id = LOCAL_ID_BASE + math.floor(y3.ltimer.clock()) * 0x10000 + local_player:get_id()
    while pending[id] do
        id = id + 1
    end
    return id
end

-- 分片组 id：同一帧内可能有多条超限报文，靠它区分各自的片
local chunk_gid = 0

---@return integer
local function next_chunk_gid()
    chunk_gid = chunk_gid % 255 + 1
    return chunk_gid
end

---@param payload table
---@return string?
local function pack_payload(payload)
    local ok, text = pcall(y3.seri.encode, payload)
    if not ok then
        log.warn('y3.cloud.rpc: encode failed, ' .. tostring(text))
        return nil
    end
    return y3.base64.encode(text)
end

---@class Cloud.Rpc.Send
---@field body string 线上字节串；分片后置为空字符串
---@field method string?
---@field parts? string[] 切好的分片（首次 flush 时生成）
---@field part_index? integer 已发出的片数

---@type Cloud.Rpc.Send[]
local send_queue = {}

---@param item Cloud.Rpc.Send
---@return boolean ok
---@return string? err
local function transmit(item)
    -- 引擎的上行发送是同步函数，要在本机玩家上下文里调用
    local ok, err = true, nil
    y3.player.with_local(function ()
        ---@diagnostic disable-next-line: param-type-mismatch
        ok, err = pcall(y3.game.send_mlscript_msg, EVENT, item.body)
    end)
    if not ok then
        log.warn('y3.cloud.rpc: send failed, method=' .. tostring(item.method) .. ', ' .. tostring(err))
        return false, 'send_failed'
    end
    return true
end

-- 分片头：'#' .. hex(组 id) .. hex(序号) .. hex(总片数) .. '|'，全是可打印 ASCII
local HEAD_MARK = '#'
local HEAD_SEP = '|'
local HEAD_BYTES = 8
local MAX_PARTS = 255

---@param text string
---@param gid integer
---@return string[]? parts
---@return string? err
local function split_text(text, gid)
    local budget = SEND_LIMIT - HEAD_BYTES
    if budget <= 0 then
        return nil, 'budget_too_small'
    end

    local total = math.ceil(#text / budget)
    if total > MAX_PARTS then
        return nil, 'too_many_parts'
    end

    local head_group = string.format('%02X', gid % 256)
    local head_total = string.format('%02X', total)
    local parts = {}
    for i = 1, total do
        local from = (i - 1) * budget + 1
        local to = math.min(i * budget, #text)
        parts[i] = HEAD_MARK .. head_group .. string.format('%02X', i) .. head_total
            .. HEAD_SEP .. text:sub(from, to)
    end
    return parts
end

-- 每个窗口给满 SEND_LIMIT 预算，一轮 flush 发不完的留到下一次 tick
local function flush_send_queue()
    if not send_queue[1] then
        return
    end

    local limit = SEND_LIMIT
    while send_queue[1] and limit > 0 do
        local item = send_queue[1]
        -- 本轮是否还有进展；没进展就跳出，避免预算不足时原地打转
        local progressed = false

        if item.parts then
            -- 已在分片中：继续挤进当前预算，挤不下就留到下一轮
            ---@type string[]
            local parts = item.parts
            local total = #parts
            local sent_upto = item.part_index or 0

            for i = sent_upto + 1, total do
                local part = assert(parts[i], 'chunk part missing')
                if #part > limit then
                    break
                end
                limit = limit - #part
                transmit { body = part, method = item.method }
                sent_upto = i
                progressed = true
            end

            item.part_index = sent_upto
            if sent_upto >= total then
                table.remove(send_queue, 1)
            end
        elseif #item.body > SEND_LIMIT then
            local parts, split_err = split_text(item.body, next_chunk_gid())
            if parts == nil then
                log.warn('y3.cloud.rpc: payload too large, method=' .. tostring(item.method)
                    .. ', bytes=' .. #item.body .. ', ' .. tostring(split_err))
                table.remove(send_queue, 1)
            else
                item.parts = parts
                item.part_index = 0
                item.body = ''
                progressed = true
            end
        elseif #item.body > limit then
            -- 本条放不下当前窗口余量，留到下一轮
            break
        else
            local body = item.body
            limit = limit - #body
            transmit(item)
            table.remove(send_queue, 1)
            progressed = true
        end

        -- 有分片切开算进展（下一轮继续挤），否则预算不足就退出等下一窗口
        if not progressed then
            break
        end
    end
end

-- 固定节奏驱动 flush：每个窗口给满预算，队列空时这个循环几乎零开销
-- 用客户端计时器：ltimer 随逻辑帧停住，游戏暂停期间入队的报文发不出去
y3.ctimer.loop(SEND_WINDOW_MS / 1000, flush_send_queue)

---编码后入发送队列
---@param payload table
---@return boolean ok
---@return string? err
local function enqueue(payload)
    local text = pack_payload(payload)
    if text == nil then
        return false, 'encode_failed'
    end

    send_queue[#send_queue + 1] = {
        body = text,
        method = payload.m,
    }
    return true
end

---@param player Player 发起方玩家；只有该玩家所在的客户端会真正发送
---@param payload table
---@return boolean ok
---@return string? err
local function send(player, payload)
    local ok = false
    ---@type string?
    local err = 'not_local'
    y3.player.with_local(function (local_player)
        if local_player:get_id() ~= player:get_id() then
            return
        end
        ok, err = enqueue(payload)
    end)
    return ok, err
end

---@param id integer
---@param err string?
---@param data any
local function settle(id, err, data)
    local entry = pending[id]
    if not entry then
        return
    end
    pending[id] = nil
    if entry.timer then
        entry.timer:remove()
    end
    if entry.callback then
        entry.callback(err == nil, data, err)
    end
end

---@param method string
---@param data any
---@param player Player?
---@return any result
---@return string? err
local function dispatch(method, data, player)
    local handler = handlers[method]
    if not handler then
        log.warn('y3.cloud.rpc: no handler, method=' .. tostring(method))
        return nil, 'no_handler'
    end

    local ok, result, err = pcall(handler, data, player)
    if not ok then
        log.warn('y3.cloud.rpc: handler error, method=' .. tostring(method) .. ', ' .. tostring(result))
        return nil, tostring(result)
    end
    return result, err
end

---@class Cloud.Rpc.Group
---@field total integer
---@field parts table<integer, string>
---@field received integer 已连续收到的最大序号
---@field at number

---@type table<integer, Cloud.Rpc.Group>
local groups = {}

---收齐的分片组逐个拼接；flush 保证同组连续发送，正常情况不会有多组并行
---@param raw string
---@return string?
---@return boolean pending 是否只是分片未收齐（不是错误）
local function feed_chunk(raw)
    local now = y3.ltimer.clock()

    -- 顺手清掉超时未收齐的组，避免半截报文长期驻留
    for gid, g in pairs(groups) do
        if now - g.at > CHUNK_TIMEOUT_MS then
            groups[gid] = nil
            log.warn('y3.cloud.rpc: chunk group timeout, gid=' .. gid)
        end
    end

    local gid = tonumber(raw:sub(2, 3), 16)
    local index = tonumber(raw:sub(4, 5), 16)
    local total = tonumber(raw:sub(6, 7), 16)
    if not gid or not index or not total or total < 1 or total > MAX_PARTS
        or index < 1 or index > total then
        groups[gid or 0] = nil
        return nil, false
    end

    local body = raw:sub(HEAD_BYTES + 1)

    if index == 1 then
        if total == 1 then
            groups[gid] = nil
            return body, false
        end
        groups[gid] = { total = total, parts = { body }, received = 1, at = now }
        return nil, true
    end

    local g = groups[gid]
    if not g then
        return nil, true
    end
    if g.total ~= total or index ~= g.received + 1 then
        groups[gid] = nil
        log.warn('y3.cloud.rpc: chunk dropped, gid=' .. gid .. ', index=' .. index)
        return nil, false
    end

    g.parts[index] = body
    g.received = index
    g.at = now
    if index == total then
        groups[gid] = nil
        return table.concat(g.parts, '', 1, total), false
    end
    return nil, true
end

---@param raw string 已脱引号的报文
---@return table?
---@return boolean pending 是否只是分片未收齐（不是错误）
local function unpack_payload(raw)
    if #raw > HEAD_BYTES and raw:sub(1, 1) == HEAD_MARK and raw:sub(HEAD_BYTES, HEAD_BYTES) == HEAD_SEP then
        local text, pending = feed_chunk(raw)
        if text == nil then
            return nil, pending
        end
        raw = text
    end

    local text = y3.base64.decode(raw)
    if text == nil then
        log.warn('y3.cloud.rpc: base64 decode failed')
        return nil, false
    end

    local ok, payload = pcall(y3.seri.decode, text)
    if not ok or type(payload) ~= 'table' then
        log.warn('y3.cloud.rpc: invalid message')
        return nil, false
    end
    return payload, false
end

---@param data EventParam.玩家-收到云脚本消息
local function on_message(_, data)
    if data.mlscript_event_name ~= EVENT then
        return
    end

    local raw = data.mlscript_event_data
    if type(raw) ~= 'string' then
        log.warn('y3.cloud.rpc: invalid payload type, ' .. type(raw))
        return
    end

    local payload = unpack_payload(raw)
    if payload == nil then
        return
    end

    local id = payload.i
    local method = payload.m
    local body = payload.d
    if id ~= nil and method ~= nil then        -- 请求
        local result, err = dispatch(method, body, data.player)
        local ok2, send_err = enqueue({ i = id, d = result, e = err })
        if not ok2 and send_err == 'too_large' then
            enqueue({ i = id, e = 'payload_too_large' })
        end
    elseif id ~= nil then                      -- 应答
        settle(id, payload.e, body)
    elseif method ~= nil then                  -- 通知
        dispatch(method, body, data.player)
    end
end

y3.game:event('玩家-收到云脚本消息', on_message)

---本机玩家
---@return Player
local function local_player()
    local player
    y3.player.with_local(function (lp)
        player = lp
    end)
    return player
end

---向云脚本发起请求，callback(suc, data, err)
---@param player Player 发起方玩家
---@param method string
---@param data any
---@param callback? fun(suc: boolean, data: any, err: string?)
---@return integer 请求 id
function M.request(player, method, data, callback)
    local id = next_id()

    local entry = { callback = callback }
    pending[id] = entry
    entry.timer = y3.ltimer.wait(M.timeout, function ()
        settle(id, 'timeout')
    end)

    local ok, send_err = send(player, { i = id, m = method, d = data })
    if not ok then
        settle(id, send_err or 'send_failed')
    end
    return id
end

---本地上下文的请求：直接由本机玩家发出，id 用逻辑时间拼接
---@param method string
---@param data any
---@param callback? fun(suc: boolean, data: any, err: string?)
---@return integer 请求 id
function M.local_request(method, data, callback)
    local id = next_local_id(local_player())

    local entry = { callback = callback }
    pending[id] = entry
    entry.timer = y3.ltimer.wait(M.timeout, function ()
        settle(id, 'timeout')
    end)

    local ok, send_err = enqueue({ i = id, m = method, d = data })
    if not ok then
        settle(id, send_err or 'send_failed')
    end
    return id
end

---向云脚本发通知（不等待应答）
---@param player Player 发起方玩家
---@param method string
---@param data any
---@return boolean
function M.notify(player, method, data)
    return send(player, { m = method, d = data })
end

---本地上下文的通知：直接由本机玩家发出
---@param method string
---@param data any
---@return boolean
function M.local_notify(method, data)
    return enqueue({ m = method, d = data })
end

---注册云脚本请求 / 通知的处理函数；回调返回值作为请求应答
---@param method string
---@param callback fun(data: any, player: Player?): any, string?
function M.register(method, callback)
    handlers[method] = callback
end

---等待云脚本应答（必须在协程中调用），返回 suc, data, err
---@async
---@param player Player 发起方玩家
---@param method string
---@param data any
---@return boolean suc
---@return any data
---@return string? err
function M.await_request(player, method, data)
    return y3.await.yield(function (resume)
        M.request(player, method, data, resume)
    end)
end

---本地上下文的等待应答（必须在协程中调用），返回 suc, data, err
---@async
---@param method string
---@param data any
---@return boolean suc
---@return any data
---@return string? err
function M.local_await_request(method, data)
    return y3.await.yield(function (resume)
        M.local_request(method, data, resume)
    end)
end

y3.cloud.rpc = M
