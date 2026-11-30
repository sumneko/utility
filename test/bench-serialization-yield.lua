-- 可中断序列化/反序列化（协程分帧）测试
local seri = require 'serialization'
local util = require 'utility'
local samples = dofile 'test/save-sample.lua'

collectgarbage('stop')
print('基准测试自动 GC：关闭')

local save = samples.build()
local binRef = seri.encode(save)

print('encode 字节一致：', seri.encode(save) == seri.encode(save, nil, nil, function() end))
print('decode 结果一致：', util.equal(save, seri.decode(binRef, nil, function() end)))

local function benchOnce(name, f, times)
    local best = math.huge
    local sum = 0
    for _ = 1, times do
        collectgarbage('collect')
        local t = os.clock()
        f()
        t = os.clock() - t
        if t < best then
            best = t
        end
        sum = sum + t
    end
    print(string.format('%s：最好 %.1f ms，平均 %.1f ms', name, best * 1000, (sum / times) * 1000))
end

benchOnce('无中断 encode', function()
    seri.encode(save)
end, 5)

benchOnce('encode 中断不 yield', function()
    seri.encode(save, nil, nil, function() end)
end, 5)

benchOnce('无中断 decode', function()
    seri.decode(binRef)
end, 5)

benchOnce('decode 中断不 yield', function()
    seri.decode(binRef, nil, function() end)
end, 5)

local BUDGET = 0.010
local ROUNDS = 5

local function runFramed(name, f)
    local bestTotal = math.huge
    local totalSum = 0
    local maxSum = 0
    local maxWorst = 0
    local frames = 0
    local result
    for _ = 1, ROUNDS do
        result = nil
        collectgarbage('collect')
        local frameStart = os.clock()
        local function interrupt()
            if os.clock() - frameStart >= BUDGET then
                coroutine.yield()
                frameStart = os.clock()
            end
        end
        local co = coroutine.create(function()
            return f(interrupt)
        end)
        local n = 0
        local maxFrame = 0
        local totalStart = os.clock()
        while true do
            local fs = os.clock()
            local ok, res = coroutine.resume(co)
            local elapsed = os.clock() - fs
            n = n + 1
            if elapsed > maxFrame then
                maxFrame = elapsed
            end
            if not ok then
                error(res)
            end
            if coroutine.status(co) == 'dead' then
                result = res
                break
            end
        end
        local total = os.clock() - totalStart
        frames = n
        if total < bestTotal then
            bestTotal = total
        end
        totalSum = totalSum + total
        maxSum = maxSum + maxFrame
        if maxFrame > maxWorst then
            maxWorst = maxFrame
        end
    end
    print(string.format('分帧 %s（budget 10 ms）：总(最好) %.1f ms，总(平均) %.1f ms，帧数 %d，最大帧(平均) %.2f ms，最大帧(最坏) %.2f ms',
        name, bestTotal * 1000, (totalSum / ROUNDS) * 1000, frames, (maxSum / ROUNDS) * 1000, maxWorst * 1000))
    return result
end

local bin = runFramed('encode', function(interrupt)
    return seri.encode(save, nil, nil, interrupt)
end)
assert(bin == binRef, '分帧 encode 输出与一次性不一致')

local copy = runFramed('decode', function(interrupt)
    return seri.decode(binRef, nil, interrupt)
end)
assert(util.equal(save, copy), '分帧 decode 结果不一致')

-- 大单表：验证 peekTable 与表构建的分帧
do
    local big = {}
    for i = 1, 200000 do
        big[i] = i * 2
    end
    local bigBin = seri.encode(big)
    print(string.format('大单表：200000 个元素，序列化 %d 字节', #bigBin))

    benchOnce('大单表 encode', function()
        seri.encode(big)
    end, 3)

    benchOnce('大单表 decode', function()
        seri.decode(bigBin)
    end, 3)

    local bigEncoded = runFramed('encode 大单表', function(interrupt)
        return seri.encode(big, nil, nil, interrupt)
    end)
    assert(bigEncoded == bigBin, '大单表分帧 encode 输出不一致')

    local bigCopy = runFramed('decode 大单表', function(interrupt)
        return seri.decode(bigBin, nil, interrupt)
    end)
    assert(bigCopy)
    assert(#bigCopy == 200000 and bigCopy[200000] == 400000, '大单表分帧 decode 结果不一致')
end
