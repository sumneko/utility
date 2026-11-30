-- C++ 版（native/serialization_c）与 Lua 版的互通性测试
-- 运行：native\build\lua54.exe test\serialization-c.lua
package.cpath = 'native/build/?.dll;' .. package.cpath

local luaImpl = assert(dofile('serialization.lua'))
local cpp = assert(require 'serialization_c')

local function deepEqual(a, b, seen)
    if a == b then
        return true
    end
    if type(a) ~= 'table' or type(b) ~= 'table' then
        return false
    end
    seen = seen or {}
    if seen[a] == b then
        return true
    end
    seen[a] = b
    local n = 0
    for k, v in next, a do
        n = n + 1
        local bv = b[k]
        if bv == nil or not deepEqual(v, bv, seen) then
            return false
        end
    end
    for _ in next, b do
        n = n - 1
    end
    return n == 0
end

local samples = dofile 'test/save-sample.lua'
local cases = {
    { '存档', samples.build() },
    { '孤儿表', samples.buildOrphan() },
    { 'mz', require 'test.input.mz' },
}

local function best(f, n)
    local b = math.huge
    for _ = 1, 5 do
        collectgarbage('collect')
        local t = os.clock()
        f()
        t = os.clock() - t
        if t < b then b = t end
    end
    return b
end

local failed = 0
for _, case in ipairs(cases) do
    local name, data = case[1], case[2]
    local binLua = luaImpl.encode(data)
    local binCpp = cpp.encode(data)
    print(string.format('%s：Lua %d 字节 / C++ %d 字节', name, #binLua, #binCpp))

    if binLua ~= binCpp then
        failed = failed + 1
        local i = 1
        while i <= math.min(#binLua, #binCpp) and binLua:byte(i) == binCpp:byte(i) do
            i = i + 1
        end
        print(string.format('  [x] 字节不一致，首个差异 @%d', i))
    end

    local ok1, copy1 = pcall(cpp.decode, binLua)
    if not ok1 or not deepEqual(data, copy1) then
        failed = failed + 1
        print('  [x] C++ 解 Lua 数据失败：', ok1, ok1 and '内容不一致' or copy1)
    end

    local ok2, copy2 = pcall(luaImpl.decode, binCpp)
    if not ok2 or not deepEqual(data, copy2) then
        failed = failed + 1
        print('  [x] Lua 解 C++ 数据失败：', ok2, ok2 and '内容不一致' or copy2)
    end

    local ok3, copy3 = pcall(cpp.decode, binCpp)
    if not ok3 or not deepEqual(data, copy3) then
        failed = failed + 1
        print('  [x] C++ 自往返失败：', ok3, ok3 and '内容不一致' or copy3)
    end

    local eLua = best(function() luaImpl.encode(data) end, 5)
    local eCpp = best(function() cpp.encode(data) end, 5)
    local dLua = best(function() luaImpl.decode(binLua) end, 5)
    local dCpp = best(function() cpp.decode(binLua) end, 5)
    print(string.format('  encode Lua %6.1f ms → C++ %6.1f ms（%.1fx）   decode Lua %6.1f ms → C++ %6.1f ms（%.1fx）',
        eLua * 1000, eCpp * 1000, eLua / eCpp, dLua * 1000, dCpp * 1000, dLua / dCpp))
end

if failed == 0 then
    print('全部通过：字节一致、双向可解')
else
    print(string.format('失败 %d 项', failed))
    os.exit(1)
end
