-- 约 1M 的游戏存档样本
local M = {}

M.achCount = 1000
M.itemCount = 12000
M.equipCount = 3500
M.entryPerEquip = 12

local ENTRY_POOL = {
    { id = 4001, min = 10, max = 100 },
    { id = 4002, min = 5, max = 50 },
    { id = 4003, min = 1, max = 20 },
    { id = 4004, min = 0.5, max = 8 },
    { id = 4005, min = 100, max = 1000 },
    { id = 4006, min = 2, max = 30 },
    { id = 4007, min = 10, max = 200 },
    { id = 4008, min = 1, max = 15 },
    { id = 4009, min = 20, max = 300 },
    { id = 4010, min = 3, max = 40 },
    { id = 4011, min = 0.1, max = 5 },
    { id = 4012, min = 50, max = 500 },
}

-- 构建存档
function M.build()
    local save = {
        version = 3,
        uid = 100012345,
        savedAt = 1732000000,
        playTime = 123456.789,
        player = {
            level = 60,
            exp = 987654321,
            currency = {
                gold = 9999999,
                diamond = 88888,
                ticket = 1234,
            },
            position = {
                x = 123.5,
                y = 45.25,
                z = -67.75,
            },
        },
        achievements = {},
        items = {},
        equips = {},
    }
    for i = 1, M.achCount do
        save.achievements[i] = {
            id = string.format('ACH_%05d', i),
            finished = i % 7 ~= 0,
            time = 1700000000 + i * 3600,
            progress = i % 7 ~= 0 and 1 or (i % 100) / 100,
        }
    end
    for i = 1, M.itemCount do
        save.items[i] = {
            id = 100001 + (i % 5000),
            count = 1 + (i * 37) % 999,
            bind = i % 3 == 0,
            expire = i % 9 == 0 and 0 or 1735000000 + i * 60,
        }
    end
    for i = 1, M.equipCount do
        local entries = {}
        for j = 1, M.entryPerEquip do
            local pool = ENTRY_POOL[(i + j) % #ENTRY_POOL + 1]
            local ratio = ((i * 13 + j * 7) % 1000) / 1000
            entries[j] = {
                id = pool.id,
                value = pool.min + ratio * (pool.max - pool.min),
                tier = 1 + (j % 5),
            }
        end
        save.equips[i] = {
            uid = 30000000 + i,
            id = 300100 + (i % 200),
            level = 1 + (i % 60),
            quality = 1 + (i % 5),
            locked = i % 11 == 0,
            equipped = i % 17 == 0,
            entries = entries,
        }
    end
    return save
end

M.orphanSharedCount = 20000
M.orphanCount = 20000

-- 一半表格共享形状，一半表格各自带着独有字段（形状永不重复，即"孤儿表"）
function M.buildOrphan()
    local save = {
        version = 3,
        uid = 100012345,
        shared = {},
        orphans = {},
    }
    for i = 1, M.orphanSharedCount do
        save.shared[i] = {
            id = 100001 + (i % 5000),
            count = 1 + (i * 37) % 999,
            bind = i % 3 == 0,
            expire = 1735000000 + i * 60,
        }
    end
    for i = 1, M.orphanCount do
        save.orphans[i] = {
            id = 100001 + (i % 5000),
            count = 1 + (i * 37) % 999,
            ['flag_' .. i] = i % 2 == 0, -- 每个表多一个独有 key，形状不会重复
            expire = 1735000000 + i * 60,
        }
    end
    return save
end

return M
