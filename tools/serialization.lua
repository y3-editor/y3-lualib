local type         = type
local tostring     = tostring
local mathType     = math.type
local stringPack   = string.pack
local stringChar   = string.char
local stringUnpack = string.unpack
local stringSub    = string.sub
local stringByte   = string.byte
local stringRep    = string.rep
local tableConcat  = table.concat
local tableMove    = table.move
local tableUnpack  = table.unpack
local tablePack    = table.pack

local Number  = 'N' -- 旧版本的本地数字编码（仅用于兼容解码）
local Double  = 'D' -- 双精度浮点数
local Float32 = 'f' -- 单精度浮点数（仅当可无损往返时使用）
local NumZero = 'o' -- 浮点 0.0
local UInt8   = 'I'
local UInt16  = 'J'
local UInt24  = 'O'
local UInt32  = 'K'
local Int64   = 'L'
local I0      = '0'
local I1      = '1'
local I2      = '2'
local I3      = '3'
local I4      = '4'
local I5      = '5'
local I6      = '6'
local I7      = '7'
local I8      = '8'
local I9      = '9'
local Char1   = 'V'
local Char2   = 'W'
local Str8    = 'X'
local Str16   = 'Y'
local Str32   = 'Z'
local True    = 'T'
local False   = 'F'
local Nil     = '!'
local ArrayB   = '[' -- 开始一张数组的定义
local ArrayE   = ']' -- 结束一张数组的定义
local IntArray = 'A' -- 稠密整数数组
local TableB  = 'B' -- 开始一张表的定义（废弃，仅用于兼容）
local TableE  = 'E' -- 结束一张表的定义（废弃，仅用于兼容）
local MixB    = '{' -- 开始一张混合表的定义
local MixE    = '}' -- 结束一张混合表的定义
local STableB = '<' -- 开始一张简易表的定义，格式为 [ k1, k2, ..., |,  v1, v2, ... ]，其中key的部分会尝试复用
local Sep     = '|' -- 简易表的键值分隔符
local RTableB = '>' -- 开始复用一张简易表，后面跟的数字表示复用的表ID。复用时长度已知，因此不用结束符。
local Array   = '.' -- 此字段为整数部分
local Ref     = 'R' -- 复用之前定义的字符串或表
local Custom  = 'C' -- 自定义数据
local RowArray = 'P' -- 同形状的简易表数组，按列打包（列内不带 tag）

local RefStrLen = 4 -- 字符串长度大于此值时保存引用

local InterruptStep = 1024 -- 每编码这么多个值检查一次中断

local EndSymbol   = { '<END>' }
local ArraySymbol = { '<ARRAY>' }
local SepSymbol   = { '<SEP>' }
local ShapeRefid  = { '<SHAPE>' } -- 首次定义的 refid；复用后缓存 RTableB token
local ShapeRef    = { '<REF>' }   -- 形状 trie 末节点的 refid
local ShapeSample = { '<SAMPLE>' } -- 形状 trie 末节点的样本表（用于按需还原键顺序，避免每个形状都建键数组）
local ShapeKeys   = { '<KEYS>' }   -- 由样本表还原出来的键列表（按编码顺序，惰性生成）
local ShapeKinds  = { '<KINDS>' }  -- 由样本表推导出的列类型串（false 表示不可按列打包）
local ShapeKeyIndex = { '<KEYIDX>' } -- 键 → 列下标（按列打包时用）

local SmallInt = { I0, I1, I2, I3, I4, I5, I6, I7, I8, I9 } -- 0~9 整数编码结果

-- 列类型码 1..4（I1..I4）对应能装下的上界
local WidthLimit = { 256, 65536, 16777216, 4294967296 }

-- 列类型的字节宽度，用于跳过已解出的列数据
local SpecSize = { I1 = 1, I2 = 2, I3 = 3, I4 = 4, i8 = 8, f = 4, d = 8 }

---@alias Serialization.SupportTypes
---| number
---| string
---| boolean
---| table
---| nil

local encode

---@param t table
---@param ex table
---@return boolean allSimpleKey
---@return integer? arrayLen
---@return integer? nkeys
---@return table? shapeNode 复用已有形状时返回其 trie 末节点
local function peekTable(t, ex)
    ---@type integer?
    local maxInteger = #t
    local nkeys = 0
    local allSimpleKey = true
    local interrupt = ex.interrupt
    local count = ex.count
    -- 顺手走一遍 structure 前缀树，省掉简易表之后的一次重复遍历
    local node = maxInteger == 0 and ex.shape or nil
    local shapeNode
    if node then
        local cached, seen = node, 0
        for k in next, t do
            cached = cached[k]
            if not cached then
                break
            end
            if interrupt then
                seen = seen + 1
                if count + seen >= InterruptStep then
                    cached = nil
                    break
                end
            end
        end
        if cached and cached[ShapeRefid] then
            if interrupt then
                ex.count = count + seen
            end
            return true, nil, nil, cached
        end
    end
    if maxInteger > 0 then
        local i = 1
        for k in next, t do
            if maxInteger then
                nkeys = nkeys + 1
            end
            if k == i then
                -- 恰好是数组部分？
                i = i + 1
            else
                local mt = mathType(k)
                if mt then
                    if mt == 'integer' and k > 0 then
                        if maxInteger and k > maxInteger then
                            maxInteger = k --[[@as integer]]
                        end
                    else
                        -- 负整数 / 0 / 浮点 key 不能进入数组形态
                        maxInteger = nil
                    end
                elseif type(k) == 'string' then
                    maxInteger = nil
                else
                    maxInteger = nil
                    allSimpleKey = false
                end
            end
            if interrupt then
                count = count + 1
                if count >= InterruptStep then
                    count = 0
                    ex.count = 0
                    interrupt()
                end
            end
        end
    else
        for k in next, t do
            if maxInteger then
                nkeys = nkeys + 1
            end
            local tp = type(k)
            if tp == 'number' then
                if mathType(k) == 'integer' and k > 0 then
                    if maxInteger and k > maxInteger then
                        maxInteger = k --[[@as integer]]
                    end
                else
                    -- 负整数 / 0 / 浮点 key 不能进入数组形态
                    maxInteger = nil
                end
            elseif tp == 'string' then
                maxInteger = nil
            else
                maxInteger = nil
                allSimpleKey = false
            end
            if node then
                node = node[k]
            end
            if interrupt then
                count = count + 1
                if count >= InterruptStep then
                    count = 0
                    ex.count = 0
                    interrupt()
                end
            end
        end
    end
    ex.count = count
    if node then
        shapeNode = node[ShapeRefid] and node
    end
    -- 允许一定程度上的稀疏，毕竟稀疏的部分只占一个字节
    if maxInteger and nkeys * 4 >= maxInteger then
        return allSimpleKey, maxInteger, nkeys, shapeNode
    end
    return allSimpleKey, nil, nil, shapeNode
end

local UInt8Byte = stringByte(UInt8)
local RowArrayByte = stringByte(RowArray)
local IntArrayBlock = 256
local IntArrayFormats = {}
---@type table<string, { spec: string, [integer]: string? }>
local ColumnFormats = {}
local function packFormat(formats, n)
    local format = '<' .. stringRep(formats.spec, n)
    formats[n] = format
    return format
end
for width, spec in ipairs { 'I1', 'I2', 'I3', 'I4', 'i8', 'f', 'd' } do
    local formats = { [IntArrayBlock] = '<' .. stringRep(spec, IntArrayBlock), spec = spec }
    if width <= 5 then
        IntArrayFormats[width] = formats
    end
    ColumnFormats[spec] = formats
end

local function encodeIntArray(value, len, buf, ex)
    local mid = (len + 1) // 2
    local first, middle, last = value[1], value[mid], value[len]
    if mathType(first) ~= 'integer'
    or mathType(middle) ~= 'integer'
    or mathType(last) ~= 'integer' then
        return false
    end
    if  first >= 0
    and first < 10
    and middle >= 0
    and middle < 10
    and last >= 0
    and last < 10 then
        return false
    end

    local width, oldSize = 1, 2
    local interrupt, count = ex.interrupt, ex.count
    for i = 1, len do
        local v = value[i]
        if mathType(v) ~= 'integer' then
            ex.count = count
            return false
        end
        local w =  v < 0 and 5
                or v < 256 and 1
                or v < 65536 and 2
                or v < 16777216 and 3
                or v < 4294967296 and 4
                or 5
        if w > width then
            width = w
        end
        oldSize = oldSize + (v >= 0 and v < 10 and 1 or w == 5 and 9 or w + 1)
        if interrupt then
            count = count + 1
            if count >= InterruptStep then
                count = 0
                ex.count = 0
                interrupt()
            end
        end
    end
    ex.count = count
    if 6 + len * (width == 5 and 8 or width) >= oldSize then
        return false
    end

    buf[#buf+1] = stringPack('<c1BI4', IntArray, width, len)
    local formats = IntArrayFormats[width]
    for i = 1, len, IntArrayBlock do
        local n = len - i + 1
        if n > IntArrayBlock then
            n = IntArrayBlock
        end
        local format = formats[n] or packFormat(formats, n)
        buf[#buf+1] = stringPack(format, tableUnpack(value, i, i + n - 1))
        if interrupt then
            interrupt()
        end
    end
    return true
end

-- 按列打包同形状简易表的行数组：形状已知、值全是标量且类型可放宽、行表未被别处引用时才启用

-- 列类型码 → pack 片段（1..4 = I1..I4, 5 = i8, 6 = f, 7 = d, 8 = bool 用 I1 存 0/1）
local ColumnSpecs = { 'I1', 'I2', 'I3', 'I4', 'i8', 'f', 'd', 'I1' }

-- 解码建行：用带键的构造器（表会按记录数预留 hash 空间），比逐键赋值少掉 rehash
local function fillRows1(target, offset, keys, cols, ex, i0, i1)
    local k1, c1 = keys[1], cols[1]
    local refMap, ref = ex.refMap, ex.ref
    for i = i0, i1 do
        local row = { [k1] = c1[i] }
        ref = ref + 1
        refMap[ref] = row
        target[offset + i] = row
    end
    ex.ref = ref
end

local function fillRows2(target, offset, keys, cols, ex, i0, i1)
    local k1, k2 = keys[1], keys[2]
    local c1, c2 = cols[1], cols[2]
    local refMap, ref = ex.refMap, ex.ref
    for i = i0, i1 do
        local row = { [k1] = c1[i], [k2] = c2[i] }
        ref = ref + 1
        refMap[ref] = row
        target[offset + i] = row
    end
    ex.ref = ref
end

local function fillRows3(target, offset, keys, cols, ex, i0, i1)
    local k1, k2, k3 = keys[1], keys[2], keys[3]
    local c1, c2, c3 = cols[1], cols[2], cols[3]
    local refMap, ref = ex.refMap, ex.ref
    for i = i0, i1 do
        local row = { [k1] = c1[i], [k2] = c2[i], [k3] = c3[i] }
        ref = ref + 1
        refMap[ref] = row
        target[offset + i] = row
    end
    ex.ref = ref
end

local function fillRows4(target, offset, keys, cols, ex, i0, i1)
    local k1, k2, k3, k4 = keys[1], keys[2], keys[3], keys[4]
    local c1, c2, c3, c4 = cols[1], cols[2], cols[3], cols[4]
    local refMap, ref = ex.refMap, ex.ref
    for i = i0, i1 do
        local row = { [k1] = c1[i], [k2] = c2[i], [k3] = c3[i], [k4] = c4[i] }
        ref = ref + 1
        refMap[ref] = row
        target[offset + i] = row
    end
    ex.ref = ref
end

local function fillRows5(target, offset, keys, cols, ex, i0, i1)
    local k1, k2, k3, k4, k5 = keys[1], keys[2], keys[3], keys[4], keys[5]
    local c1, c2, c3, c4, c5 = cols[1], cols[2], cols[3], cols[4], cols[5]
    local refMap, ref = ex.refMap, ex.ref
    for i = i0, i1 do
        local row = {
            [k1] = c1[i], [k2] = c2[i], [k3] = c3[i], [k4] = c4[i], [k5] = c5[i],
        }
        ref = ref + 1
        refMap[ref] = row
        target[offset + i] = row
    end
    ex.ref = ref
end

local function fillRows6(target, offset, keys, cols, ex, i0, i1)
    local k1, k2, k3, k4, k5, k6 = keys[1], keys[2], keys[3], keys[4], keys[5], keys[6]
    local c1, c2, c3, c4, c5, c6 = cols[1], cols[2], cols[3], cols[4], cols[5], cols[6]
    local refMap, ref = ex.refMap, ex.ref
    for i = i0, i1 do
        local row = {
            [k1] = c1[i], [k2] = c2[i], [k3] = c3[i],
            [k4] = c4[i], [k5] = c5[i], [k6] = c6[i],
        }
        ref = ref + 1
        refMap[ref] = row
        target[offset + i] = row
    end
    ex.ref = ref
end

local function fillRows7(target, offset, keys, cols, ex, i0, i1)
    local k1, k2, k3, k4, k5, k6, k7 = keys[1], keys[2], keys[3], keys[4], keys[5], keys[6], keys[7]
    local c1, c2, c3, c4, c5, c6, c7 = cols[1], cols[2], cols[3], cols[4], cols[5], cols[6], cols[7]
    local refMap, ref = ex.refMap, ex.ref
    for i = i0, i1 do
        local row = {
            [k1] = c1[i], [k2] = c2[i], [k3] = c3[i], [k4] = c4[i],
            [k5] = c5[i], [k6] = c6[i], [k7] = c7[i],
        }
        ref = ref + 1
        refMap[ref] = row
        target[offset + i] = row
    end
    ex.ref = ref
end

local function fillRows8(target, offset, keys, cols, ex, i0, i1)
    local k1, k2, k3, k4, k5, k6, k7, k8 = keys[1], keys[2], keys[3], keys[4], keys[5], keys[6], keys[7], keys[8]
    local c1, c2, c3, c4, c5, c6, c7, c8 = cols[1], cols[2], cols[3], cols[4], cols[5], cols[6], cols[7], cols[8]
    local refMap, ref = ex.refMap, ex.ref
    for i = i0, i1 do
        local row = {
            [k1] = c1[i], [k2] = c2[i], [k3] = c3[i], [k4] = c4[i],
            [k5] = c5[i], [k6] = c6[i], [k7] = c7[i], [k8] = c8[i],
        }
        ref = ref + 1
        refMap[ref] = row
        target[offset + i] = row
    end
    ex.ref = ref
end

local RowFillers = { fillRows1, fillRows2, fillRows3, fillRows4, fillRows5, fillRows6, fillRows7, fillRows8 }

-- 兜底（正常不会用到：编码端只对 1~8 个键的形状做列式打包）
local function fillRowsAny(target, offset, keys, cols, ex, i0, i1)
    local nkeys = #keys
    local refMap, ref = ex.refMap, ex.ref
    for i = i0, i1 do
        local row = {}
        for c = 1, nkeys do
            row[keys[c]] = cols[c][i]
        end
        ref = ref + 1
        refMap[ref] = row
        target[offset + i] = row
    end
    ex.ref = ref
end

--- 从样本表推导每列的类型码；9 表示这一列只能逐行编码
---@param node table
---@param keys table 键列表（顺序与解码端一致）
---@return string? kindsStr
local function shapeKinds(node, keys)
    local cached = node[ShapeKinds]
    if cached ~= nil then
        return cached or nil
    end
    local sample = node[ShapeSample]
    if not sample then
        return nil
    end
    local n = #keys
    local parts = {}
    for c = 1, n do
        local v = sample[keys[c]]
        local mt = mathType(v)
        local code
        if mt == 'integer' then
            code = v < 0 and 5
                or v < 256 and 1
                or v < 65536 and 2
                or v < 16777216 and 3
                or v < 4294967296 and 4
                or 5
        elseif mt == 'float' then
            code = (v == 0.0 or stringUnpack('<f', stringPack('<f', v)) == v) and 6 or 7
        elseif type(v) == 'boolean' then
            code = 8
        else
            code = 9 -- 字符串、表等，只能逐行编码
        end
        parts[c] = code
    end
    local kindsStr = stringChar(tableUnpack(parts, 1, n))
    node[ShapeKinds] = kindsStr
    return kindsStr
end

-- 按列打包的尝试从数组第 from 行开始，返回打包（或顺手编码）的行数，0 表示这次没处理
local RowArrayMin = 4

---@param value table
---@param from integer
---@param to integer
---@param buf table
---@param ex table
---@return integer count 打包（或顺手编码）的行数，0 表示这次没处理
---@return boolean knownShape 形状是否已知（未知说明这行是个新形状，编完可以再试）
local function encodeRowArray(value, from, to, buf, ex)
    if ex.hook then
        return 0, true
    end
    local first = value[from]
    if type(first) ~= 'table' then
        return 0, true
    end
    local node = ex.shape
    for k in next, first do
        node = node[k]
        if not node then
            return 0, false
        end
    end
    local rowKeys = node[ShapeKeys]
    local shapeRef = node[ShapeRef]
    if not shapeRef then
        return 0, true
    end
    if not rowKeys then
        -- 键顺序从样本表恢复（与首次实例编码时的遍历顺序一致），每个形状只做一次
        local sample = node[ShapeSample]
        if not sample then
            return 0, true
        end
        rowKeys = {}
        local n = 0
        for k in next, sample do
            n = n + 1
            rowKeys[n] = k
        end
        node[ShapeKeys] = rowKeys
    end
    local nkeys = #rowKeys
    if nkeys < 1 or nkeys > 8 then
        return 0, true
    end
    local kindsStr = shapeKinds(node, rowKeys)
    if not kindsStr or #kindsStr ~= nkeys then
        return 0, true
    end

    local widths = { stringByte(kindsStr, 1, nkeys) }

    -- 键 → 列下标；顺手把校验和取值合并成一遍遍历
    local keyIndex = node[ShapeKeyIndex]
    if not keyIndex then
        keyIndex = {}
        for c = 1, nkeys do
            keyIndex[rowKeys[c]] = c
        end
        node[ShapeKeyIndex] = keyIndex
    end

    -- 顺序校验，直到遇到不符合的行（前面符合的部分照常按列打包）
    local refMap = ex.refMap
    local interrupt, count = ex.interrupt, ex.count
    local columns = {}
    for c = 1, nkeys do
        columns[c] = {}
    end
    local last = from - 1
    for i = from, to do
        local row = value[i]
        if type(row) ~= 'table' or refMap[row] then
            break
        end
        local ok = true
        local seen = 0
        local slot = i - from + 1
        for k, v in next, row do
            local c = keyIndex[k]
            if not c then
                -- 多出来的键说明形状不同
                ok = false
                break
            end
            seen = seen + 1
            local w = widths[c]
            if w <= 5 then
                if mathType(v) == 'integer' then
                    -- 先看当前宽度够不够，不够才往上放宽
                    if w ~= 5 then
                        if v < 0 then
                            widths[c] = 5
                        elseif v >= WidthLimit[w] then
                            if v < 65536 then
                                widths[c] = 2
                            elseif v < 16777216 then
                                widths[c] = 3
                            elseif v < 4294967296 then
                                widths[c] = 4
                            else
                                widths[c] = 5
                            end
                        end
                    end
                else
                    ok = false
                end
            elseif w <= 7 then
                if mathType(v) ~= 'float' then
                    ok = false
                elseif w == 6 and v ~= 0.0
                    and stringUnpack('<f', stringPack('<f', v)) ~= v then
                    widths[c] = 7 -- 放宽成双精度
                end
            elseif w == 8 then
                if type(v) ~= 'boolean' then
                    ok = false
                end
            end
            -- w == 9：这一列逐行编码，值类型不限
            if not ok then
                break
            end
            columns[c][slot] = v
        end
        -- 少键（没遍历满）同样算形状不同
        if not ok or seen ~= nkeys then
            break
        end
        last = i
        if interrupt then
            count = count + 1
            if count >= InterruptStep then
                count = 0
                ex.count = 0
                interrupt()
            end
        end
    end
    if interrupt then
        ex.count = count
    end

    local len = last - from + 1
    if len == 0 then
        return 0, true
    end
    if len < RowArrayMin then
        -- 不足最小块：这几行照常逐个编码，返回已处理行数避免反复重扫
        for i = from, last do
            encode(value[i], buf, ex)
        end
        return len, true
    end

    -- 确认打包：先按行顺序登记 refid，和逐行编码保持一致
    for i = from, last do
        ex.refid = ex.refid + 1
        refMap[value[i]] = ex.refid
    end

    buf[#buf+1] = RowArray
    encode(shapeRef, buf, ex)
    encode(len, buf, ex)
    -- 每列的类型码（1..4 = I1..I4, 5 = i8, 6 = f, 7 = d, 8 = bool, 9 = 逐行编码）
    buf[#buf+1] = stringChar(tableUnpack(widths, 1, nkeys))
    for c = 1, nkeys do
        local code = widths[c]
        local column = columns[c]
        if code == 9 then
            -- 这一列没法按列存，逐行编码
            for i = 1, len do
                encode(column[i], buf, ex)
            end
            if interrupt then
                interrupt()
            end
        else
            local spec = ColumnSpecs[code]
            if code == 8 then
                for i = 1, len do
                    local v = column[i]
                    column[i] = v and 1 or 0
                end
            end
            local formats = ColumnFormats[spec]
            for i = 1, len, IntArrayBlock do
                local n = len - i + 1
                if n > IntArrayBlock then
                    n = IntArrayBlock
                end
                local format = formats[n] or packFormat(formats, n)
                buf[#buf+1] = stringPack(format, tableUnpack(column, i, i + n - 1))
                if interrupt then
                    interrupt()
                end
            end
        end
    end
    return len, true
end

local encodeMethods;encodeMethods = {
    ['string'] = function (value, buf, ex)
        local len = #value
        if len > RefStrLen then
            local ref = ex.refMap[value]
            if ref then
                buf[#buf+1] = Ref
                encode(ref, buf, ex)
                return
            end
        end
        if len == 1 then
            buf[#buf+1] = Char1 .. value
        elseif len == 2 then
            buf[#buf+1] = Char2 .. value
        elseif len < (1 << 8) then
            buf[#buf+1] = stringPack('<c1s1', Str8, value)
        elseif len < (1 << 16) then
            buf[#buf+1] = stringPack('<c1s2', Str16, value)
        elseif len < (1 << 32) then
            buf[#buf+1] = stringPack('<c1s4', Str32, value)
        else
            error('不支持这么长的字符串！')
        end
        if len > RefStrLen then
            ex.refid = ex.refid + 1
            ex.refMap[value] = ex.refid
        end
    end,
    ['boolean'] = function (value, buf)
        if value then
            buf[#buf+1] = True
        else
            buf[#buf+1] = False
        end
    end,
    ['nil'] = function (_, buf)
        buf[#buf+1] = Nil
    end,
    ['table'] = function (value, buf, ex, disableHook)
        local ref = ex.refMap[value]
        if ref then
            buf[#buf+1] = Ref
            encode(ref, buf, ex)
            return
        end

        if ex.hook and not disableHook then
            local newValue, tag = ex.hook(value)
            if newValue ~= nil then
                buf[#buf+1] = Custom
                encode(newValue, buf, ex, true)
                encode(tag or false, buf, ex, true)
                return
            end
        end

        ex.refid = ex.refid + 1
        ex.refMap[value] = ex.refid

        local myRef = ex.refid

        local allSimpleKey, arrayLen, nkeys, shapeNode = peekTable(value, ex)
        if arrayLen then
            if  arrayLen == nkeys
            and arrayLen >= IntArrayBlock
            and arrayLen <= 0xffffffff
            and encodeIntArray(value, arrayLen, buf, ex) then
                return
            end
            buf[#buf+1] = ArrayB

            local i = 1
            local packable = true
            local unknownStreak = 0
            while i <= arrayLen do
                local packed, knownShape = 0, true
                if packable then
                    packed, knownShape = encodeRowArray(value, i, arrayLen, buf, ex)
                end
                if packed > 0 then
                    i = i + packed
                    unknownStreak = 0
                else
                    if knownShape then
                        -- 形状已知但打不了列（值类型不稳定等），这个数组后面不再尝试
                        packable = false
                    else
                        -- 连续多行都是新形状，说明这个数组的元素形状各不相同，别再逐行试
                        unknownStreak = unknownStreak + 1
                        if unknownStreak >= 4 then
                            packable = false
                        end
                    end
                    encode(value[i], buf, ex)
                    i = i + 1
                end
            end

            buf[#buf+1] = ArrayE
        elseif allSimpleKey then
            if shapeNode then
                local token = shapeNode[ShapeRefid]
                if type(token) == 'number' then
                    local refBuf = { RTableB }
                    encode(token, refBuf, ex)
                    token = tableConcat(refBuf)
                    shapeNode[ShapeRefid] = token
                end
                buf[#buf+1] = token
            else
                buf[#buf+1] = STableB
                local node = ex.shape
                local kn = 0
                local i = 1
                for k in next, value do
                    kn = kn + 1
                    if k == i then
                        -- 数组部分
                        i = i + 1
                        buf[#buf+1] = Array
                    else
                        -- 混合表部分
                        encode(k, buf, ex)
                    end
                    -- 顺便把 structure 前缀树建出来，省一次遍历
                    local n = node[k]
                    if not n then
                        n = {}
                        node[k] = n
                    end
                    node = n
                end
                buf[#buf+1] = Sep
                node[ShapeRefid] = myRef
                -- 记下形状信息，供数组按列打包时使用（孤儿形状只多这几次赋值）
                if kn >= 1 and kn <= 8 then
                    node[ShapeRef] = myRef
                    node[ShapeSample] = value
                end
            end

            for _, v in next, value do
                encode(v, buf, ex)
            end
        else
            buf[#buf+1] = MixB

            local i = 1
            for k, v in next, value do
                if k == i then
                    -- 数组部分
                    i = i + 1
                    buf[#buf+1] = Array
                    encode(v, buf, ex)
                else
                    -- 混合表部分
                    if ex.ignoreUnknownType and not encodeMethods[type(k)] then
                        -- key 类型不支持，整对跳过，避免解码端 value[nil] 报错
                    else
                        encode(k, buf, ex)
                        encode(v, buf, ex)
                    end
                end
            end

            buf[#buf+1] = MixE
        end
    end,
}

function encode(value, buf, ex, disableHook)
    local interrupt = ex.interrupt
    if interrupt then
        local c = ex.count + 1
        if c >= InterruptStep then
            ex.count = 0
            interrupt()
        else
            ex.count = c
        end
    end
    -- 数字是最常见的类型，内联处理，避免 type() 分发和方法调用
    local mt = mathType(value)
    if mt then
        if mt == 'integer' then
            if value >= 0 then
                if value < 10 then
                    buf[#buf+1] = SmallInt[value + 1]
                    return
                end
                if value < (1 << 16) then
                    -- 16 位以内的整数（id、等级、数量等）重复度很高，缓存打包结果省掉重复 pack
                    local cache = ex.numCache
                    local s = cache[value]
                    if not s then
                        if value < (1 << 8) then
                            s = stringChar(UInt8Byte, value)
                        else
                            s = stringPack('<c1I2', UInt16, value)
                        end
                        cache[value] = s
                    end
                    buf[#buf+1] = s
                    return
                elseif value < (1 << 24) then
                    buf[#buf+1] = stringPack('<c1I3', UInt24, value)
                    return
                elseif value < (1 << 32) then
                    buf[#buf+1] = stringPack('<c1I4', UInt32, value)
                    return
                end
            end
            buf[#buf+1] = stringPack('<c1i8', Int64, value)
        else
            if value == 0.0 then
                buf[#buf+1] = NumZero
                return
            end
            -- 双精度里绝大多数数值本就来自单精度（引擎侧 float），能无损往返时省 4 字节
            local packed = stringPack('<c1f', Float32, value)
            if stringUnpack('<f', packed, 2) == value then
                buf[#buf+1] = packed
                return
            end
            buf[#buf+1] = stringPack('<c1d', Double, value)
        end
        return
    end
    local tp = type(value)
    local f = encodeMethods[tp]
    if f then
        f(value, buf, ex, disableHook)
        return
    end
    if ex.ignoreUnknownType then
        -- 写入 Nil 占位，避免破坏外层结构（数组长度、哈希 k/v 配对等）
        buf[#buf+1] = Nil
        return
    end
    error('不支持的类型：' .. tp)
end

local decode

--- 解一段按列打包的同形状行数组，行直接写进 target（紧跟 from 之后），返回新的末尾下标
---@param ex table
---@param target table
---@param from integer
---@return integer
local function decodeRowArray(ex, target, from)
    local refid = decode(ex)
    local count = decode(ex)
    local keys = ex.simpleMap[refid]
    local nkeys = #keys
    local codesStr = stringSub(ex.str, ex.index, ex.index + nkeys - 1)
    ex.index = ex.index + nkeys
    local index = ex.index
    local str = ex.str
    local interrupt = ex.interrupt

    -- 有「逐行编码」的列时，行先建空表再逐列填；否则走构造器快路径
    local hasDeferred = false
    for c = 1, nkeys do
        if stringByte(codesStr, c) == 9 then
            hasDeferred = true
            break
        end
    end

    if hasDeferred then
        local rows = {}
        for i = 1, count do
            local row = {}
            ex.ref = ex.ref + 1
            ex.refMap[ex.ref] = row
            rows[i] = row
            target[from + i] = row
        end
        for c = 1, nkeys do
            local code = stringByte(codesStr, c)
            local key = keys[c]
            if code == 9 then
                -- 逐行编码的列：按行顺序解出（decode 走 ex.index，解完再同步回来）
                ex.index = index
                for i = 1, count do
                    rows[i][key] = decode(ex)
                    if interrupt then
                        interrupt()
                    end
                end
                index = ex.index
            else
                local spec = ColumnSpecs[code]
                local formats = ColumnFormats[spec]
                local size = SpecSize[spec]
                for i = 1, count, IntArrayBlock do
                    local n = count - i + 1
                    if n > IntArrayBlock then
                        n = IntArrayBlock
                    end
                    local format = formats[n] or packFormat(formats, n)
                    local packing = tablePack(stringUnpack(format, str, index))
                    index = index + n * size
                    for k = 1, n do
                        local v = packing[k]
                        if code == 8 then
                            v = v == 1
                        end
                        rows[i + k - 1][key] = v
                    end
                    if interrupt then
                        interrupt()
                    end
                end
            end
        end
        ex.index = index
        return from + count
    end

    -- 逐列解出（块大小与编码端一致）
    local cols = {}
    for c = 1, nkeys do
        local code = stringByte(codesStr, c)
        local spec = ColumnSpecs[code]
        local formats = ColumnFormats[spec]
        local col
        if count <= IntArrayBlock then
            local format = formats[count] or packFormat(formats, count)
            col = { stringUnpack(format, str, index) }
            index = col[count + 1]
            if interrupt then
                interrupt()
            end
        else
            col = {}
            for i = 1, count, IntArrayBlock do
                local n = count - i + 1
                if n > IntArrayBlock then
                    n = IntArrayBlock
                end
                local format = formats[n] or packFormat(formats, n)
                local packing = { stringUnpack(format, str, index) }
                index = packing[n + 1]
                tableMove(packing, 1, n, i, col)
                if interrupt then
                    interrupt()
                end
            end
        end
        if code == 8 then
            -- bool 列按 1 字节 0/1 存
            for i = 1, count do
                col[i] = col[i] == 1
            end
        end
        cols[c] = col
    end
    ex.index = index

    -- 按列数组建行（直接写进目标数组），分块调用便于中断分帧
    local filler = RowFillers[nkeys] or fillRowsAny
    local i = 1
    while true do
        local last = i + InterruptStep - 1
        if last > count then
            last = count
        end
        filler(target, from, keys, cols, ex, i, last)
        if last >= count then
            break
        end
        i = last + 1
        if interrupt then
            interrupt()
        end
    end

    return from + count
end

local decodeMethods;decodeMethods = {
    [Nil] = function ()
        return nil
    end,
    [TableB] = function (ex)
        local value = {}
        ex.ref = ex.ref + 1
        ex.refMap[ex.ref] = value
        while true do
            local k = decode(ex)
            if k == EndSymbol then
                break
            end
            local v = decode(ex)
            ---@diagnostic disable-next-line: need-check-nil
            value[k] = v
        end
        return value
    end,
    [TableE] = function ()
        return EndSymbol
    end,
    [IntArray] = function (ex)
        local width, len, index = stringUnpack('<BI4', ex.str, ex.index)
        local formats = IntArrayFormats[width]
        local value = {}
        ex.ref = ex.ref + 1
        ex.refMap[ex.ref] = value
        local interrupt = ex.interrupt
        for i = 1, len, IntArrayBlock do
            local n = len - i + 1
            if n > IntArrayBlock then
                n = IntArrayBlock
            end
            local format = formats[n] or packFormat(formats, n)
            local chunk = { stringUnpack(format, ex.str, index) }
            index = chunk[n+1]
            tableMove(chunk, 1, n, i, value)
            if interrupt then
                interrupt()
            end
        end
        ex.index = index
        return value
    end,
    [ArrayB] = function (ex)
        local value = {}
        ex.ref = ex.ref + 1
        ex.refMap[ex.ref] = value
        local i = 0
        while true do
            -- 按列打包的连续行，直接往这个数组里填，省掉再拷一遍
            local by = stringByte(ex.str, ex.index)
            if by == RowArrayByte then
                ex.index = ex.index + 1
                i = decodeRowArray(ex, value, i)
            else
                local v = decode(ex)
                if v == EndSymbol then
                    break
                end
                i = i + 1
                value[i] = v
            end
        end
        return value
    end,
    [ArrayE] = function ()
        return EndSymbol
    end,
    [Array] = function ()
        return ArraySymbol
    end,
    [MixE] = function ()
        return EndSymbol
    end,
    [MixB] = function (ex)
        local value = {}
        ex.ref = ex.ref + 1
        ex.refMap[ex.ref] = value
        local i = 1
        while true do
            local k = decode(ex)
            if k == EndSymbol then
                break
            end
            if k == ArraySymbol then
                -- 数组部分
                local v = decode(ex)
                value[i] = v
                i = i + 1
            else
                -- 哈希部分
                local v = decode(ex)
                ---@diagnostic disable-next-line: need-check-nil
                value[k] = v
            end
        end
        return value
    end,
    [STableB] = function (ex)
        local value = {}
        ex.ref = ex.ref + 1
        ex.refMap[ex.ref] = value

        local myRef = ex.ref

        local i = 1
        local keys = {}
        while true do
            local v = decode(ex)
            if v == SepSymbol then
                break
            end
            if v == ArraySymbol then
                keys[#keys+1] = i
                i = i + 1
            else
                keys[#keys+1] = v
            end
        end

        ex.simpleMap[myRef] = keys

        for n = 1, #keys do
            local k = keys[n]
            local v = decode(ex)
            value[k] = v
        end

        return value
    end,
    [RTableB] = function (ex)
        local value = {}
        ex.ref = ex.ref + 1
        ex.refMap[ex.ref] = value

        local refid = decode(ex)
        local keys = ex.simpleMap[refid]

        for n = 1, #keys do
            local k = keys[n]
            local v = decode(ex)
            value[k] = v
        end

        return value
    end,
    [Ref] = function (ex)
        local value = decode(ex)
        value = ex.refMap[value]
        return value
    end,
    [Sep] = function ()
        return SepSymbol
    end,
    [Custom] = function (ex)
        local value = decode(ex)
        local tag = decode(ex)
        if not ex.hook then
            error('反序列化遇到自定义数据但未提供 hook，tag=' .. tostring(tag or nil))
        end
        value = ex.hook(value, tag or nil)
        return value
    end,
}

local decodeByte = {}
for k, v in next, decodeMethods do
    decodeByte[stringByte(k)] = v
end
for tag, format in pairs {
    [Number] = '<n', [Double] = '<d', [Float32] = '<f', [UInt8] = '<I1',
    [UInt16] = '<I2', [UInt24] = '<I3', [UInt32] = '<I4', [Int64] = '<i8',
} do
    decodeByte[stringByte(tag)] = function (ex)
        local value, newIndex = stringUnpack(format, ex.str, ex.index)
        ex.index = newIndex
        return value
    end
end
for tag, format in pairs { [Str8] = '<s1', [Str16] = '<s2', [Str32] = '<s4' } do
    decodeByte[stringByte(tag)] = function (ex)
        local value, newIndex = stringUnpack(format, ex.str, ex.index)
        ex.index = newIndex
        if #value > RefStrLen then
            ex.ref = ex.ref + 1
            ex.refMap[ex.ref] = value
        end
        return value
    end
end
for tag, len in pairs { [Char1] = 1, [Char2] = 2 } do
    decodeByte[stringByte(tag)] = function (ex)
        local index = ex.index
        ex.index = index + len
        return stringSub(ex.str, index, index + len - 1)
    end
end
for tag, value in pairs { [True] = true, [False] = false, [NumZero] = 0.0 } do
    decodeByte[stringByte(tag)] = function () return value end
end

---@param ex table
---@return any
function decode(ex)
    local interrupt = ex.interrupt
    if interrupt then
        local c = ex.count + 1
        if c >= InterruptStep then
            ex.count = 0
            interrupt()
        else
            ex.count = c
        end
    end
    local index = ex.index
    local by = stringByte(ex.str, index)
    ex.index = index + 1
    if by >= 48 and by <= 57 then
        -- I0~I9 直接由字节换算，免去一次分发
        return by - 48
    end
    return decodeByte[by](ex)
end

---@class Serialization
local M = {}

--- 版本号，中间的版本号变化会导致不兼容（新版本序列化的结果旧版本不可反序列化）
M.version = '1.5.0'

-- 将一个Lua值序列化为二进制数据。新版本的序列化结果，旧版本无法反序列化。
---@param data Serialization.SupportTypes | nil
---@param hook? fun(value: table): Serialization.SupportTypes | nil, string?
---@param ignoreUnknownType? boolean
---@param interrupt? fun() 中断函数，在协程中调用时可在此 coroutine.yield() 。请勿在中断过程中修改传入的data
---@return string
function M.encode(data, hook, ignoreUnknownType, interrupt)
    if data == nil then
        return ''
    end
    local buf = {}

    encode(data, buf, {
        refid = 0,
        refMap = {},
        shape = {},
        numCache = {},
        hook = hook,
        ignoreUnknownType = ignoreUnknownType,
        interrupt = interrupt,
        count = 0,
    })

    return tableConcat(buf)
end

-- 反序列化二进制数据为Lua值。新版本的序列化结果，旧版本无法反序列化。
---@param str string
---@param hook? fun(value: Serialization.SupportTypes - nil, tag?: string): Serialization.SupportTypes | nil
---@param interrupt? fun() 中断函数，在协程中调用时可在此 coroutine.yield()
---@return Serialization.SupportTypes | nil
function M.decode(str, hook, interrupt)
    if str == '' then
        return nil
    end

    local ex = {
        str = str,
        index = 1,
        ref = 0,
        refMap = {},
        simpleMap = {},
        hook = hook,
        interrupt = interrupt,
        count = 0,
    }

    local value = decode(ex)
    assert(ex.index == #str + 1)
    return value
end

return M
