local sh = require 'spatial-hash'

-- 1. 基础增删改查 & 非侵入性检查
do
    local grid = sh.create(500)
    local u1 = { id = 1 }
    local u2 = { id = 2 }
    local u3 = { id = 3 }

    grid:insert(u1, 100.5, 200.25)
    grid:insert(u2, 400.0, 300.0)
    grid:insert(u3, -150.75, -250.5)

    -- 非侵入性：原表不应被添加任何字段
    assert(next(u1) == 'id' and next(u1, 'id') == nil)
    assert(grid:getCount() == 3)
    assert(grid:has(u1) and grid:has(u2) and grid:has(u3))

    local x1, y1 = grid:getPosition(u1)
    assert(x1 == 100.5 and y1 == 200.25)

    -- 重复 insert 自动转为 update
    grid:insert(u1, 150.25, 250.5)
    assert(grid:getCount() == 3)
    x1, y1 = grid:getPosition(u1)
    assert(x1 == 150.25 and y1 == 250.5)

    -- 跨格与同格 update
    grid:update(u1, 160.0, 260.0)   -- 同格
    grid:update(u1, 1200.0, 1200.0) -- 跨格
    x1, y1 = grid:getPosition(u1)
    assert(x1 == 1200.0 and y1 == 1200.0)

    local res, n = grid:query(1200.0, 1200.0, 50)
    assert(n == 1 and res[1] == u1)

    -- 跨 0 边界负坐标查询
    res, n = grid:query(0, 0, 500)
    assert(n == 2) -- u2 (400, 300) 距离 500, u3 (-150.75, -250.5) 距离 ~292

    -- 移除
    assert(grid:remove(u2) == true)
    assert(grid:remove(u2) == false)
    assert(not grid:has(u2))
    assert(grid:getCount() == 2)
    assert(grid:getPosition(u2) == nil)

    grid:clear()
    assert(grid:getCount() == 0)
    assert(not grid:has(u1))
    local _, emptyN = grid:query(0, 0, 500)
    assert(emptyN == 0)
end

-- 2. 超大半径兜底查询 + 矩形查询 + 回调遍历 + 复用 out
do
    local grid = sh.create(250)
    local units = {}
    for i = 1, 20 do
        local u = { id = i }
        units[i] = u
        grid:insert(u, i * 1000.0, i * 1000.0)
    end

    -- 超大半径触发全量兜底分支
    local out = {}
    local res, n = grid:query(10000, 10000, 50000, out)
    assert(res == out and n == 20)

    -- 矩形查询
    local _, rn = grid:queryRect(2000, 2000, 5000, 5000)
    assert(rn == 4)

    -- 超大矩形查询兜底
    local bigRect, brn = grid:queryRect(-100000, -100000, 100000, 100000)
    assert(brn == 20 and #bigRect == 20)

    -- 回调遍历
    local seen = {}
    local cnt = 0
    grid:eachInRange(3000, 3000, 1500, function(u, x, y)
        cnt = cnt + 1
        seen[u] = true
        assert(x == u.id * 1000.0 and y == u.id * 1000.0)
    end)
    assert(cnt == 3 and seen[units[2]] and seen[units[3]] and seen[units[4]])
end

-- 3. 随机动态压力校验（与暴力遍历 100% 一致）
do
    math.randomseed(2026)
    local grid = sh.create(250)
    local truth = {} -- unit -> { x, y }
    local list = {}
    local nextId = 1

    local function addUnit(x, y)
        local u = { id = nextId }
        nextId = nextId + 1
        truth[u] = { x = x, y = y }
        list[#list + 1] = u
        grid:insert(u, x, y)
    end

    for _ = 1, 200 do
        addUnit((math.random() - 0.5) * 4000, (math.random() - 0.5) * 4000)
    end

    local out = {}
    for step = 1, 300 do
        -- 死 1 生 1
        local idx = math.random(1, #list)
        local dead = list[idx]
        list[idx] = list[#list]
        list[#list] = nil
        truth[dead] = nil
        assert(grid:remove(dead) == true)

        addUnit((math.random() - 0.5) * 4000, (math.random() - 0.5) * 4000)

        -- 移动 20 个单位
        for _ = 1, 20 do
            local u = list[math.random(1, #list)]
            local nx = truth[u].x + (math.random() - 0.5) * 600
            local ny = truth[u].y + (math.random() - 0.5) * 600
            truth[u].x, truth[u].y = nx, ny
            grid:update(u, nx, ny)
        end

        -- 圆形查询校验
        local qx = (math.random() - 0.5) * 4000
        local qy = (math.random() - 0.5) * 4000
        local r = (step % 5 == 0) and 3000 or 500
        local r2 = r * r
        local expected = {}
        local expCount = 0
        for u, pos in pairs(truth) do
            local dx, dy = pos.x - qx, pos.y - qy
            if dx * dx + dy * dy <= r2 then
                expected[u] = true
                expCount = expCount + 1
            end
        end

        local _, gotCount = grid:query(qx, qy, r, out)
        assert(gotCount == expCount, string.format('step %d: expected %d, got %d', step, expCount, gotCount))
        for i = 1, gotCount do
            assert(expected[out[i]], 'unexpected unit in query')
        end

        local cbCount = 0
        grid:eachInRange(qx, qy, r, function(u)
            cbCount = cbCount + 1
            assert(expected[u], 'unexpected unit in eachInRange')
        end)
        assert(cbCount == expCount)
    end
end

print('spatial-hash 测试通过')
