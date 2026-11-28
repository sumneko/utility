-- 深度复制性能测试
local util = require 'utility'

local samples = dofile 'test/save-sample.lua'

-- 通用深拷贝（处理共享引用与环状引用）
local function deepcopy(v, seen)
    if type(v) ~= 'table' then
        return v
    end
    seen = seen or {}
    local existing = seen[v]
    if existing then
        return existing
    end
    local copy = {}
    seen[v] = copy
    for k, x in next, v do
        copy[deepcopy(k, seen)] = deepcopy(x, seen)
    end
    return copy
end

local function bench(name, f, times)
    local best = math.huge
    local sum = 0
    for _ = 1, times do
        collectgarbage()
        collectgarbage()
        local t = os.clock()
        f()
        t = os.clock() - t
        if t < best then
            best = t
        end
        sum = sum + t
    end
    local avg = sum / times
    print(string.format('%s：最好 %.1f ms，平均 %.1f ms', name, best * 1000, avg * 1000))
end

local save = samples.build()

local copy
bench('深拷贝 1MB 存档', function()
    copy = deepcopy(save)
end, 5)

print('拷贝正确性：', util.equal(save, copy))
