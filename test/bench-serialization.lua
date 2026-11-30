-- 游戏存档序列化性能基准
-- 对比两次测试时，请各自启动独立的 Lua 进程，不要在同一进程内连续跑两组。
-- 后跑的一组可能受 Lua 运行时或 CPU 缓存预热影响，结果偏快。
local seri = require 'serialization'
local util = require 'utility'

local samples = dofile 'test/save-sample.lua'
local ACH_COUNT = samples.achCount
local ITEM_COUNT = samples.itemCount
local EQUIP_COUNT = samples.equipCount
local ENTRY_PER_EQUIP = samples.entryPerEquip
local TIMES = 5

collectgarbage('stop')
print('基准测试自动 GC：关闭')

local function bench(name, size, f, times)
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
    local avg = sum / times
    print(string.format('%s：最好 %7.1f ms，平均 %7.1f ms，吞吐 %6.1f MB/s',
        name, best * 1000, avg * 1000, size / 1024 / 1024 / avg))
end

local save
local sample = arg and arg[1]
if sample == 'mz' then
    save = require 'test.input.mz'
elseif sample == 'orphan' then
    save = samples.buildOrphan()
else
    save = samples.build()
end
local bin = seri.encode(save)

if arg and arg[1] == 'profile' then
    local counts = {}
    debug.sethook(function()
        local info = debug.getinfo(2, 'Sl')
        local key = string.format('%s:%d', info.short_src, info.currentline or 0)
        counts[key] = (counts[key] or 0) + 1
    end, '', 1000)
    seri.encode(save)
    debug.sethook()
    local list = {}
    for k, v in next, counts do
        list[#list+1] = { k = k, v = v }
    end
    table.sort(list, function(a, b)
        return a.v > b.v
    end)
    local total = 0
    for _, item in next, list do
        total = total + item.v
    end
    for i = 1, math.min(#list, 30) do
        print(string.format('%5.1f%% %6d  %s', list[i].v / total * 100, list[i].v, list[i].k))
    end
    return
end

if arg and arg[1] == 'json' then
    local json = dofile('D:/Github/json.lua/json.lua')
    collectgarbage('collect')
    local t = os.clock()
    local text = json.encode(save)
    local encodeTime = os.clock() - t
    t = os.clock()
    local copy = json.decode(text)
    local decodeTime = os.clock() - t
    print(string.format('JSON 大小：%d 字节（%.2f MB）', #text, #text / 1024 / 1024))
    print(string.format('JSON 编码：%.1f ms，解码：%.1f ms', encodeTime * 1000, decodeTime * 1000))
    print('JSON 往返一致性：', util.equal(save, copy))
    return
end

print('开始基准测试', _VERSION)
if sample == 'mz' then
    print('样本：test/input/mz.lua（真实数据）')
elseif sample == 'orphan' then
    print(string.format('样本：一半孤儿表（共享形状 %d 张，独有形状 %d 张）',
        samples.orphanSharedCount, samples.orphanCount))
else
    print(string.format('存档规模：成就 %d，道具 %d，装备 %d（每件 %d 词条）',
        ACH_COUNT, ITEM_COUNT, EQUIP_COUNT, ENTRY_PER_EQUIP))
end
print(string.format('序列化大小：%d 字节（%.2f MB）', #bin, #bin / 1024 / 1024))
print('往返一致性：', util.equal(save, seri.decode(bin)))

bench('encode', #bin, function()
    seri.encode(save)
end, TIMES)

bench('decode', #bin, function()
    seri.decode(bin)
end, TIMES)
