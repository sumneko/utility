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

local Number  = 'N' -- 本地编码的数字
local Double  = 'D' -- 双精度浮点数
local Float32 = 'f' -- 单精度浮点数（仅当可无损往返时使用）
local NumZero = 'o'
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
local ArrayB  = '[' -- 开始一张数组的定义
local ArrayE  = ']' -- 结束一张数组的定义
local IntArray = 'A'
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
local ShapeRefid  = { '<SHAPE>' } -- 形状 trie 末节点的复用 token 标记键（值为 RTableB + refid 的编码）
local ShapeRef    = { '<REF>' }   -- 形状 trie 末节点的 refid
local ShapeKeys   = { '<KEYS>' }  -- 形状 trie 末节点的键列表（按编码顺序）
local ShapeInfo   = { '<INFO>' }  -- 首次实例值区信息：start * 128 + (end - start) * 16 + kn
local ShapeKinds  = { '<KINDS>' } -- 由 ShapeInfo 推导出的值种类串，false 表示不可按列打包

local SmallInt = { I0, I1, I2, I3, I4, I5, I6, I7, I8, I9 } -- 0~9 整数编码结果

-- 按列打包时每个值的类型
local K_I1, K_I2, K_I3, K_I4, K_I8, K_F32, K_DOUBLE, K_BOOL = 1, 2, 3, 4, 5, 6, 7, 8

-- 值 tag 字节 → 种类；不在表里的 tag（字符串、表等）表示不可按列打包
local byteKind = {}
for _, digit in ipairs { I0, I1, I2, I3, I4, I5, I6, I7, I8, I9 } do
    byteKind[stringByte(digit)] = K_I1
end
byteKind[stringByte(UInt8)] = K_I1
byteKind[stringByte(UInt16)] = K_I2
byteKind[stringByte(UInt24)] = K_I3
byteKind[stringByte(UInt32)] = K_I4
byteKind[stringByte(Int64)] = K_I8
byteKind[stringByte(Float32)] = K_F32
byteKind[stringByte(Double)] = K_DOUBLE
byteKind[stringByte(True)] = K_BOOL
byteKind[stringByte(False)] = K_BOOL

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
---@return string? shapeToken 复用已有形状时，整条 RTableB + refid 的编码结果
---@return table? shapeNode 复用已有形状时的 trie 末节点
local function peekTable(t, ex)
    ---@type integer?
    local maxInteger = #t
    local nkeys = 0
    local allSimpleKey = true
    local interrupt = ex.interrupt
    local count = ex.count
    -- 顺手走一遍 structure 前缀树，省掉简易表之后的一次重复遍历
    local node = maxInteger == 0 and ex.shape or nil
    local shapeToken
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
            return true, nil, nil, cached[ShapeRefid], cached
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
        shapeToken = node[ShapeRefid]
    end
    -- 允许一定程度上的稀疏，毕竟稀疏的部分只占一个字节
    if maxInteger and nkeys * 4 >= maxInteger then
        return allSimpleKey, maxInteger, nkeys, shapeToken, node
    end
    return allSimpleKey, nil, nil, shapeToken, node
end

local UInt8Byte = stringByte(UInt8)
local IntArrayBlock = 256
local IntArrayFormats = {}
for width, spec in ipairs { 'I1', 'I2', 'I3', 'I4', 'i8' } do
    IntArrayFormats[width] = { [IntArrayBlock] = '<' .. stringRep(spec, IntArrayBlock), spec = spec }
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
        local format = formats[n] or ('<' .. stringRep(formats.spec, n))
        buf[#buf+1] = stringPack(format, table.unpack(value, i, i + n - 1))
        if interrupt then
            interrupt()
        end
    end
    return true
end

-- 列类型码 → pack 片段（1..4 = I1..I4, 5 = i8, 6 = f, 7 = d, 8 = bool 用 I1 存 0/1）
local ColumnSpecs = { 'I1', 'I2', 'I3', 'I4', 'i8', 'f', 'd', 'I1' }

-- 同形状简易表数组的按列打包：形状已知、值全是标量且类型稳定、行表未被别处引用时才启用

-- 列格式缓存：列类型 + 块大小 → pack 格式
local ColumnFormats = {}
for _, spec in ipairs { 'I1', 'I2', 'I3', 'I4', 'i8', 'f', 'd' } do
    ColumnFormats[spec] = { [IntArrayBlock] = '<' .. stringRep(spec, IntArrayBlock), spec = spec }
end

--- 取形状的值种类串；未推导过则从首次实例留在 buf 里的 token 反推
---@param node table
---@param buf table
---@return string? kindsStr
local function shapeKinds(node, buf)
    local cached = node[ShapeKinds]
    if cached ~= nil then
        return cached or nil
    end
    local kindsStr = false
    local info = node[ShapeInfo]
    if info then
        local start = info // 128
        local rest = info % 128
        local kn = rest % 16
        if kn >= 2 and kn <= 8 and rest // 16 == kn then
            local parts, ok = {}, true
            for i = 1, kn do
                local kind = byteKind[stringByte(buf[start + i])]
                if kind then
                    parts[i] = kind
                else
                    ok = false
                    break
                end
            end
            if ok then
                kindsStr = stringChar(tableUnpack(parts, 1, kn))
            end
        end
    end
    node[ShapeKinds] = kindsStr
    return kindsStr or nil
end

--- 校验单个值是否符合列类型（kind 是种类编号）
---@param kind integer
---@param v any
---@return boolean
local function checkKind(kind, v)
    if kind == K_I2 then
        return mathType(v) == 'integer' and v >= 0 and v <= 0xffff
    elseif kind == K_I1 then
        return mathType(v) == 'integer' and v >= 0 and v <= 0xff
    elseif kind == K_I3 then
        return mathType(v) == 'integer' and v >= 0 and v <= 0xffffff
    elseif kind == K_I4 then
        return mathType(v) == 'integer' and v >= 0 and v <= 0xffffffff
    elseif kind == K_DOUBLE then
        return mathType(v) == 'float'
    elseif kind == K_BOOL then
        return type(v) == 'boolean'
    elseif kind == K_F32 then
        return mathType(v) == 'float' and stringUnpack('<f', stringPack('<f', v)) == v
    else
        return mathType(v) == 'integer'
    end
end

-- 按列打包同形状简易表的行数组：从 from 开始尝试打包连续的同形状行，返回打包的行数（0 表示没打包）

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
    if not rowKeys or not shapeRef then
        return 0, true
    end
    local nkeys = #rowKeys
    if nkeys < 1 or nkeys > 8 then
        return 0, true
    end
    local kindsStr = shapeKinds(node, buf)
    if not kindsStr or #kindsStr ~= nkeys then
        return 0, true
    end

    -- 每列：1 = 整数（宽度随值域放宽），2 = 浮点，3 = 布尔
    local family, widths = {}, {}
    for c = 1, nkeys do
        local kind = stringByte(kindsStr, c)
        if kind == K_BOOL then
            family[c] = 3
            widths[c] = 8
        elseif kind == K_DOUBLE or kind == K_F32 then
            family[c] = 2
            widths[c] = kind == K_DOUBLE and 7 or 6
        else
            family[c] = 1
            widths[c] = kind == K_I1 and 1 or kind == K_I2 and 2 or kind == K_I3 and 3 or kind == K_I4 and 4 or 5
        end
    end

    -- 顺序校验，直到遇到不符合的行（前面符合的部分照常按列打包）
    local refMap = ex.refMap
    local interrupt, count2 = ex.interrupt, ex.count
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
        -- 形状一致：键的数量相同（缺键会在下面取值为 nil 时被否掉，多键会被这里否掉）
        local count = 0
        for _ in next, row do
            count = count + 1
        end
        if count ~= nkeys then
            break
        end
        local ok = true
        for c = 1, nkeys do
            local v = row[rowKeys[c]]
            local fam = family[c]
            if fam == 1 then
                if mathType(v) == 'integer' then
                    local w = v < 0 and 5
                            or v < 256 and 1
                            or v < 65536 and 2
                            or v < 16777216 and 3
                            or v < 4294967296 and 4
                            or 5
                    if w > widths[c] then
                        widths[c] = w
                    end
                else
                    ok = false
                end
            elseif fam == 2 then
                if mathType(v) ~= 'float' then
                    ok = false
                elseif widths[c] ~= 7 and v ~= 0.0
                    and stringUnpack('<f', stringPack('<f', v)) ~= v then
                    widths[c] = 7 -- 放宽成双精度
                end
            else
                if type(v) ~= 'boolean' then
                    ok = false
                end
            end
            if not ok then
                break
            end
            columns[c][i - from + 1] = v
        end
        if not ok then
            break
        end
        last = i
        if interrupt then
            count2 = count2 + 1
            if count2 >= InterruptStep then
                count2 = 0
                ex.count = 0
                interrupt()
            end
        end
    end
    if interrupt then
        ex.count = count2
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
    -- 每列的类型码（1..4 = I1..I4, 5 = i8, 6 = f, 7 = d, 8 = bool）
    buf[#buf+1] = stringChar(tableUnpack(widths, 1, nkeys))
    for c = 1, nkeys do
        local code = widths[c]
        local spec = ColumnSpecs[code]
        local column = columns[c]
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
            local format = formats[n] or ('<' .. stringRep(spec, n))
            buf[#buf+1] = stringPack(format, tableUnpack(column, i, i + n - 1))
            if interrupt then
                interrupt()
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
    ['nil'] = function (value, buf)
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

        local allSimpleKey, arrayLen, nkeys, shapeToken, shapeNode = peekTable(value, ex)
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
            while i <= arrayLen do
                local packed, knownShape = 0, true
                if packable then
                    packed, knownShape = encodeRowArray(value, i, arrayLen, buf, ex)
                end
                if packed > 0 then
                    i = i + packed
                else
                    if knownShape then
                        -- 形状已知但打不了列（值类型不稳定等），这个数组后面不再尝试
                        packable = false
                    end
                    encode(value[i], buf, ex)
                    i = i + 1
                end
            end

            buf[#buf+1] = ArrayE
        elseif allSimpleKey then
            local node
            if shapeToken then
                buf[#buf+1] = shapeToken
            else
                buf[#buf+1] = STableB
                node = ex.shape
                local keys = {}
                local kn = 0
                local i = 1
                for k in next, value do
                    kn = kn + 1
                    keys[kn] = k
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
                -- 缓存整条 RTableB + refid 的编码，复用形状时直接写一个 slot
                local refBuf = {}
                encode(myRef, refBuf, ex)
                node[ShapeRefid] = RTableB .. tableConcat(refBuf)
                -- 记下形状信息，供数组按列打包时使用（孤儿形状只多这一次赋值）
                if kn >= 1 and kn <= 8 then
                    node[ShapeRef] = myRef
                    node[ShapeKeys] = keys
                    node[ShapeInfo] = #buf * 128 + kn
                end
            end

            for _, v in next, value do
                encode(v, buf, ex)
            end
            if node and node[ShapeInfo] then
                local info = node[ShapeInfo]
                node[ShapeInfo] = (info // 128) * 128 + (#buf - info // 128) * 16 + info % 16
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
            local packed = stringPack('<f', value)
            if stringUnpack('<f', packed) == value then
                buf[#buf+1] = Float32 .. packed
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

local decodeMethods;decodeMethods = {
    [Number] = function (ex)
        local value, newIndex = stringUnpack('<n', ex.str, ex.index)
        ex.index = newIndex
        return value
    end,
    [Double] = function (ex)
        local value, newIndex = stringUnpack('<d', ex.str, ex.index)
        ex.index = newIndex
        return value
    end,
    [Float32] = function (ex)
        local value, newIndex = stringUnpack('<f', ex.str, ex.index)
        ex.index = newIndex
        return value
    end,
    [UInt8] = function (ex)
        local value, newIndex = stringUnpack('<I1', ex.str, ex.index)
        ex.index = newIndex
        return value
    end,
    [UInt16] = function (ex)
        local value, newIndex = stringUnpack('<I2', ex.str, ex.index)
        ex.index = newIndex
        return value
    end,
    [UInt24] = function (ex)
        local value, newIndex = stringUnpack('<I3', ex.str, ex.index)
        ex.index = newIndex
        return value
    end,
    [UInt32] = function (ex)
        local value, newIndex = stringUnpack('<I4', ex.str, ex.index)
        ex.index = newIndex
        return value
    end,
    [Int64] = function (ex)
        local value, newIndex = stringUnpack('<i8', ex.str, ex.index)
        ex.index = newIndex
        return value
    end,
    [NumZero] = function ()
        return 0.0
    end,
    [I0] = function ()
        return 0
    end,
    [I1] = function ()
        return 1
    end,
    [I2] = function ()
        return 2
    end,
    [I3] = function ()
        return 3
    end,
    [I4] = function ()
        return 4
    end,
    [I5] = function ()
        return 5
    end,
    [I6] = function ()
        return 6
    end,
    [I7] = function ()
        return 7
    end,
    [I8] = function ()
        return 8
    end,
    [I9] = function ()
        return 9
    end,
    [Char1] = function (ex)
        local value = stringSub(ex.str, ex.index, ex.index)
        ex.index = ex.index + 1
        if #value > RefStrLen then
            ex.ref = ex.ref + 1
            ex.refMap[ex.ref] = value
        end
        return value
    end,
    [Char2] = function (ex)
        local value = stringSub(ex.str, ex.index, ex.index + 1)
        ex.index = ex.index + 2
        if #value > RefStrLen then
            ex.ref = ex.ref + 1
            ex.refMap[ex.ref] = value
        end
        return value
    end,
    [Str8] = function (ex)
        local value, newIndex = stringUnpack('<s1', ex.str, ex.index)
        ex.index = newIndex
        if #value > RefStrLen then
            ex.ref = ex.ref + 1
            ex.refMap[ex.ref] = value
        end
        return value
    end,
    [Str16] = function (ex)
        local value, newIndex = stringUnpack('<s2', ex.str, ex.index)
        ex.index = newIndex
        if #value > RefStrLen then
            ex.ref = ex.ref + 1
            ex.refMap[ex.ref] = value
        end
        return value
    end,
    [Str32] = function (ex)
        local value, newIndex = stringUnpack('<s4', ex.str, ex.index)
        ex.index = newIndex
        if #value > RefStrLen then
            ex.ref = ex.ref + 1
            ex.refMap[ex.ref] = value
        end
        return value
    end,
    [True] = function ()
        return true
    end,
    [False] = function ()
        return false
    end,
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
            local format = formats[n] or ('<' .. stringRep(formats.spec, n))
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
        local rowArrayByte = stringByte(RowArray)
        while true do
            -- 按列打包的连续行，一次解出一段并展开进数组
            local by = stringByte(ex.str, ex.index)
            if by == rowArrayByte then
                ex.index = ex.index + 1
                local rows = decodeMethods[RowArray](ex)
                for j = 1, #rows do
                    i = i + 1
                    value[i] = rows[j]
                end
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
    [RowArray] = function (ex)
        -- 这里返回的只是行列表容器，不占用 ref 编号（编码端只登记了每一行）
        local value = {}

        local refid = decode(ex)
        local count = decode(ex)
        local keys = ex.simpleMap[refid]
        local nkeys = #keys
        local codesStr = stringSub(ex.str, ex.index, ex.index + nkeys - 1)
        ex.index = ex.index + nkeys
        local index = ex.index
        local str = ex.str

        -- 逐列解出；块大小与编码端一致
        local columns = {}
        for c = 1, nkeys do
            local code = stringByte(codesStr, c)
            local spec = ColumnSpecs[code]
            local formats = ColumnFormats[spec]
            local size = SpecSize[spec]
            local column = {}
            for i = 1, count, IntArrayBlock do
                local n = count - i + 1
                if n > IntArrayBlock then
                    n = IntArrayBlock
                end
                local format = formats[n] or ('<' .. stringRep(spec, n))
                local packing = tablePack(stringUnpack(format, str, index))
                index = index + n * size
                for k = 1, n do
                    column[i + k - 1] = packing[k]
                end
                if ex.interrupt then
                    ex.interrupt()
                end
            end
            columns[c] = column
        end
        ex.index = index

        local interrupt, count2 = ex.interrupt, 0
        local boolPos
        for c = 1, nkeys do
            if stringByte(codesStr, c) == 8 then
                boolPos = boolPos or {}
                boolPos[#boolPos+1] = c
            end
        end
        for i = 1, count do
            local row = {}
            ex.ref = ex.ref + 1
            ex.refMap[ex.ref] = row
            for c = 1, nkeys do
                row[keys[c]] = columns[c][i]
            end
            if boolPos then
                for b = 1, #boolPos do
                    local k = keys[boolPos[b]]
                    row[k] = row[k] == 1
                end
            end
            value[i] = row
            if interrupt then
                count2 = count2 + 1
                if count2 >= InterruptStep then
                    count2 = 0
                    interrupt()
                end
            end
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
        ---@cast value -?
        local tag = decode(ex)
        ---@cast tag string | false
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
---@param hook? fun(value: Serialization.SupportTypes, tag?: string): Serialization.SupportTypes | nil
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
