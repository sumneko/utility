-- 空间范围搜索算法基准测试（Lua 5.4，非侵入式）
-- 场景：
--   地图边长 10000（算法不依赖固定边界，支持动态扩容）
--   单位总数：100 / 500 / 2000
--   热点数量：1 / 3 / 5（直径 1000，即半径 500 范围）
--   选取半径：500
--   动态生灭：每秒死亡 1 个（全随机）、新建 1 个（90% 落入热点）
--   热点转移 & 单位移动：热点中心随时间移动，部分单位持续移动

local clock = os.clock

--------------------------------------------------------------------------------
-- 1. 暴力遍历（Brute Force）- 基准线 & 正确性校验
--------------------------------------------------------------------------------
local BruteForce = {}
BruteForce.__index = BruteForce

function BruteForce.new()
    return setmetatable({
        units = {},
        xs = {},
        ys = {},
        idx = {},
        count = 0,
    }, BruteForce)
end

function BruteForce:insert(u, x, y)
    local n = self.count + 1
    self.count = n
    self.units[n] = u
    self.xs[n] = x
    self.ys[n] = y
    self.idx[u] = n
end

function BruteForce:remove(u)
    local i = self.idx[u]
    if not i then return end
    local n = self.count
    if i ~= n then
        local last = self.units[n]
        self.units[i] = last
        self.xs[i] = self.xs[n]
        self.ys[i] = self.ys[n]
        self.idx[last] = i
    end
    self.units[n] = nil
    self.xs[n] = nil
    self.ys[n] = nil
    self.idx[u] = nil
    self.count = n - 1
end

function BruteForce:update(u, x, y)
    local i = self.idx[u]
    if i then
        self.xs[i] = x
        self.ys[i] = y
    end
end

function BruteForce:query(qx, qy, r, out)
    local r2 = r * r
    local k = 0
    local units, xs, ys = self.units, self.xs, self.ys
    for i = 1, self.count do
        local dx = xs[i] - qx
        local dy = ys[i] - qy
        if dx * dx + dy * dy <= r2 then
            k = k + 1
            out[k] = units[i]
        end
    end
    return k
end

--------------------------------------------------------------------------------
-- 2. 空间哈希（Spatial Hashing / 无限网格，非侵入式）
--------------------------------------------------------------------------------
local SpatialHash = {}
SpatialHash.__index = SpatialHash

local floor = math.floor

local function hashKey(cx, cy)
    return (cx << 32) | (cy & 0xFFFFFFFF)
end

function SpatialHash.new(cellSize)
    return setmetatable({
        cellSize = cellSize or 500,
        invCell = 1.0 / (cellSize or 500),
        buckets = {},     -- key -> { units = {}, xs = {}, ys = {}, count = 0 }
        unitKey = {},     -- u -> key
        unitIdx = {},     -- u -> index in bucket
        unitX = {},
        unitY = {},
    }, SpatialHash)
end

function SpatialHash:insert(u, x, y)
    local inv = self.invCell
    local cx = floor(x * inv)
    local cy = floor(y * inv)
    local key = hashKey(cx, cy)
    local b = self.buckets[key]
    if not b then
        b = { units = {}, xs = {}, ys = {}, count = 0 }
        self.buckets[key] = b
    end
    local n = b.count + 1
    b.count = n
    b.units[n] = u
    b.xs[n] = x
    b.ys[n] = y
    self.unitKey[u] = key
    self.unitIdx[u] = n
    self.unitX[u] = x
    self.unitY[u] = y
end

function SpatialHash:remove(u)
    local key = self.unitKey[u]
    if not key then return end
    local b = self.buckets[key]
    local i = self.unitIdx[u]
    local n = b.count
    if i ~= n then
        local last = b.units[n]
        b.units[i] = last
        b.xs[i] = b.xs[n]
        b.ys[i] = b.ys[n]
        self.unitIdx[last] = i
    end
    b.units[n] = nil
    b.xs[n] = nil
    b.ys[n] = nil
    b.count = n - 1
    if b.count == 0 then
        self.buckets[key] = nil
    end
    self.unitKey[u] = nil
    self.unitIdx[u] = nil
    self.unitX[u] = nil
    self.unitY[u] = nil
end

function SpatialHash:update(u, x, y)
    local inv = self.invCell
    local cx = floor(x * inv)
    local cy = floor(y * inv)
    local newKey = hashKey(cx, cy)
    local oldKey = self.unitKey[u]
    if newKey == oldKey then
        local b = self.buckets[oldKey]
        local i = self.unitIdx[u]
        b.xs[i] = x
        b.ys[i] = y
        self.unitX[u] = x
        self.unitY[u] = y
    else
        self:remove(u)
        self:insert(u, x, y)
    end
end

function SpatialHash:query(qx, qy, r, out)
    local inv = self.invCell
    local minX = floor((qx - r) * inv)
    local maxX = floor((qx + r) * inv)
    local minY = floor((qy - r) * inv)
    local maxY = floor((qy + r) * inv)
    local r2 = r * r
    local k = 0
    local buckets = self.buckets
    for cx = minX, maxX do
        local hi = cx << 32
        for cy = minY, maxY do
            local b = buckets[hi | (cy & 0xFFFFFFFF)]
            if b then
                local units, xs, ys = b.units, b.xs, b.ys
                for i = 1, b.count do
                    local dx = xs[i] - qx
                    local dy = ys[i] - qy
                    if dx * dx + dy * dy <= r2 then
                        k = k + 1
                        out[k] = units[i]
                    end
                end
            end
        end
    end
    return k
end

--------------------------------------------------------------------------------
-- 3. 十字链表（Orthogonal Linked List，非侵入式数组池）
--------------------------------------------------------------------------------
local OrthoList = {}
OrthoList.__index = OrthoList

function OrthoList.new()
    return setmetatable({
        xHead = 0,
        xTail = 0,
        yHead = 0,
        yTail = 0,
        xPrev = {},
        xNext = {},
        yPrev = {},
        yNext = {},
        ux = {},
        uy = {},
        uObj = {},
        unitToId = {},
        freeIds = {},
        freeTop = 0,
        nextId = 0,
    }, OrthoList)
end

function OrthoList:allocId()
    local top = self.freeTop
    if top > 0 then
        local id = self.freeIds[top]
        self.freeIds[top] = nil
        self.freeTop = top - 1
        return id
    end
    local id = self.nextId + 1
    self.nextId = id
    return id
end

function OrthoList:insert(u, x, y)
    local id = self:allocId()
    self.unitToId[u] = id
    self.uObj[id] = u
    self.ux[id] = x
    self.uy[id] = y

    local xPrev, xNext, ux = self.xPrev, self.xNext, self.ux
    local cur = self.xHead
    if cur == 0 then
        self.xHead = id
        self.xTail = id
        xPrev[id] = 0
        xNext[id] = 0
    else
        while cur ~= 0 and ux[cur] < x do
            cur = xNext[cur]
        end
        if cur == 0 then
            local tail = self.xTail
            xNext[tail] = id
            xPrev[id] = tail
            xNext[id] = 0
            self.xTail = id
        elseif cur == self.xHead then
            xPrev[cur] = id
            xNext[id] = cur
            xPrev[id] = 0
            self.xHead = id
        else
            local prev = xPrev[cur]
            xNext[prev] = id
            xPrev[id] = prev
            xNext[id] = cur
            xPrev[cur] = id
        end
    end

    local yPrev, yNext, uy = self.yPrev, self.yNext, self.uy
    cur = self.yHead
    if cur == 0 then
        self.yHead = id
        self.yTail = id
        yPrev[id] = 0
        yNext[id] = 0
    else
        while cur ~= 0 and uy[cur] < y do
            cur = yNext[cur]
        end
        if cur == 0 then
            local tail = self.yTail
            yNext[tail] = id
            yPrev[id] = tail
            yNext[id] = 0
            self.yTail = id
        elseif cur == self.yHead then
            yPrev[cur] = id
            yNext[id] = cur
            yPrev[id] = 0
            self.yHead = id
        else
            local prev = yPrev[cur]
            yNext[prev] = id
            yPrev[id] = prev
            yNext[id] = cur
            yPrev[cur] = id
        end
    end
end

function OrthoList:remove(u)
    local id = self.unitToId[u]
    if not id then return end
    self.unitToId[u] = nil
    self.uObj[id] = nil

    local xPrev, xNext = self.xPrev, self.xNext
    local xp, xn = xPrev[id], xNext[id]
    if xp ~= 0 then xNext[xp] = xn else self.xHead = xn end
    if xn ~= 0 then xPrev[xn] = xp else self.xTail = xp end

    local yPrev, yNext = self.yPrev, self.yNext
    local yp, yn = yPrev[id], yNext[id]
    if yp ~= 0 then yNext[yp] = yn else self.yHead = yn end
    if yn ~= 0 then yPrev[yn] = yp else self.yTail = yp end

    local top = self.freeTop + 1
    self.freeTop = top
    self.freeIds[top] = id
end

function OrthoList:update(u, x, y)
    local id = self.unitToId[u]
    if not id then return end
    self.ux[id] = x
    self.uy[id] = y

    local xPrev, xNext, ux = self.xPrev, self.xNext, self.ux
    while xPrev[id] ~= 0 and ux[xPrev[id]] > x do
        local p = xPrev[id]
        local pp = xPrev[p]
        local n = xNext[id]
        if pp ~= 0 then xNext[pp] = id else self.xHead = id end
        xPrev[id] = pp
        xNext[id] = p
        xPrev[p] = id
        xNext[p] = n
        if n ~= 0 then xPrev[n] = p else self.xTail = p end
    end
    while xNext[id] ~= 0 and ux[xNext[id]] < x do
        local n = xNext[id]
        local nn = xNext[n]
        local p = xPrev[id]
        if p ~= 0 then xNext[p] = n else self.xHead = n end
        xPrev[n] = p
        xNext[n] = id
        xPrev[id] = n
        xNext[id] = nn
        if nn ~= 0 then xPrev[nn] = id else self.xTail = id end
    end

    local yPrev, yNext, uy = self.yPrev, self.yNext, self.uy
    while yPrev[id] ~= 0 and uy[yPrev[id]] > y do
        local p = yPrev[id]
        local pp = yPrev[p]
        local n = yNext[id]
        if pp ~= 0 then yNext[pp] = id else self.yHead = id end
        yPrev[id] = pp
        yNext[id] = p
        yPrev[p] = id
        yNext[p] = n
        if n ~= 0 then yPrev[n] = p else self.yTail = p end
    end
    while yNext[id] ~= 0 and uy[yNext[id]] < y do
        local n = yNext[id]
        local nn = yNext[n]
        local p = yPrev[id]
        if p ~= 0 then yNext[p] = n else self.yHead = n end
        yPrev[n] = p
        yNext[n] = id
        yPrev[id] = n
        yNext[id] = nn
        if nn ~= 0 then yPrev[nn] = id else self.yTail = id end
    end
end

function OrthoList:query(qx, qy, r, out)
    local minX, maxX = qx - r, qx + r
    local r2 = r * r
    local k = 0
    local ux, uy, uObj, xNext = self.ux, self.uy, self.uObj, self.xNext
    -- 简单实现：若知道附近哨兵可从哨兵起扫；通用坐标查询使用 X 轴遍历 + 早停
    -- 为了模拟真实带索引的十字链表，这里先用二分/或从头找起点（无哨兵时全表 X 有序扫描早停）
    local cur = self.xHead
    while cur ~= 0 do
        local x = ux[cur]
        if x > maxX then break end
        if x >= minX then
            local dy = uy[cur] - qy
            if dy >= -r and dy <= r then
                local dx = x - qx
                if dx * dx + dy * dy <= r2 then
                    k = k + 1
                    out[k] = uObj[cur]
                end
            end
        end
        cur = xNext[cur]
    end
    return k
end

--------------------------------------------------------------------------------
-- 4. 动态扩容四叉树（Dynamic Quadtree，非侵入式）
--------------------------------------------------------------------------------
local DynQuadtree = {}
DynQuadtree.__index = DynQuadtree

local MAX_CAP = 16
local MAX_DEPTH = 10

---@return table
local function newQNode(cx, cy, half, depth)
    return {
        cx = cx,
        cy = cy,
        half = half,
        depth = depth,
        isLeaf = true,
        units = {},
        xs = {},
        ys = {},
        count = 0,
    }
end

function DynQuadtree.new()
    return setmetatable({
        root = newQNode(5000, 5000, 8192, 0),
        unitLeaf = {},
        unitIdx = {},
        stack = {},
    }, DynQuadtree)
end

function DynQuadtree:expandTo(x, y)
    local root = self.root
    while x < root.cx - root.half or x >= root.cx + root.half
       or y < root.cy - root.half or y >= root.cy + root.half do
        local h = root.half
        local nh = h * 2
        local goRight = x >= root.cx
        local goUp = y >= root.cy
        local ncx = goRight and (root.cx + h) or (root.cx - h)
        local ncy = goUp and (root.cy + h) or (root.cy - h)
        local p = newQNode(ncx, ncy, nh, 0)
        p.isLeaf = false
        -- 旧 root 放入对应的反方向象限
        if goRight and goUp then
            p.c1 = newQNode(ncx + h, ncy + h, h, 1)
            p.c2 = newQNode(ncx - h, ncy + h, h, 1)
            p.c3 = root
            p.c4 = newQNode(ncx + h, ncy - h, h, 1)
        elseif not goRight and goUp then
            p.c1 = newQNode(ncx + h, ncy + h, h, 1)
            p.c2 = newQNode(ncx - h, ncy + h, h, 1)
            p.c3 = newQNode(ncx - h, ncy - h, h, 1)
            p.c4 = root
        elseif not goRight and not goUp then
            p.c1 = root
            p.c2 = newQNode(ncx - h, ncy + h, h, 1)
            p.c3 = newQNode(ncx - h, ncy - h, h, 1)
            p.c4 = newQNode(ncx + h, ncy - h, h, 1)
        else
            p.c1 = newQNode(ncx + h, ncy + h, h, 1)
            p.c2 = root
            p.c3 = newQNode(ncx - h, ncy - h, h, 1)
            p.c4 = newQNode(ncx + h, ncy - h, h, 1)
        end
        -- 更新深度只影响新分裂上限，这里简化保持原 subtree 相对深度
        root = p
        self.root = root
    end
end

local function splitNode(node, unitLeaf, unitIdx)
    local h = node.half * 0.5
    local cx, cy, d = node.cx, node.cy, node.depth + 1
    local c1 = newQNode(cx + h, cy + h, h, d)
    local c2 = newQNode(cx - h, cy + h, h, d)
    local c3 = newQNode(cx - h, cy - h, h, d)
    local c4 = newQNode(cx + h, cy - h, h, d)
    node.c1, node.c2, node.c3, node.c4 = c1, c2, c3, c4
    node.isLeaf = false

    local units, xs, ys = node.units, node.xs, node.ys
    for i = 1, node.count do
        local u, ux, uy = units[i], xs[i], ys[i]
        local child
        if ux >= cx then
            child = (uy >= cy) and c1 or c4
        else
            child = (uy >= cy) and c2 or c3
        end
        local n = child.count + 1
        child.count = n
        child.units[n] = u
        child.xs[n] = ux
        child.ys[n] = uy
        unitLeaf[u] = child
        unitIdx[u] = n
    end
    node.units = nil
    node.xs = nil
    node.ys = nil
    node.count = 0
end

function DynQuadtree:insert(u, x, y)
    local root = self.root
    if x < root.cx - root.half or x >= root.cx + root.half
    or y < root.cy - root.half or y >= root.cy + root.half then
        self:expandTo(x, y)
        root = self.root
    end
    local node = root
    while not node.isLeaf do
        if x >= node.cx then
            node = (y >= node.cy) and node.c1 or node.c4
        else
            node = (y >= node.cy) and node.c2 or node.c3
        end
    end
    local n = node.count + 1
    node.count = n
    node.units[n] = u
    node.xs[n] = x
    node.ys[n] = y
    self.unitLeaf[u] = node
    self.unitIdx[u] = n
    if n > MAX_CAP and node.depth < MAX_DEPTH then
        splitNode(node, self.unitLeaf, self.unitIdx)
    end
end

function DynQuadtree:remove(u)
    local node = self.unitLeaf[u]
    if not node then return end
    local i = self.unitIdx[u]
    local n = node.count
    if i ~= n then
        local last = node.units[n]
        node.units[i] = last
        node.xs[i] = node.xs[n]
        node.ys[i] = node.ys[n]
        self.unitIdx[last] = i
    end
    node.units[n] = nil
    node.xs[n] = nil
    node.ys[n] = nil
    node.count = n - 1
    self.unitLeaf[u] = nil
    self.unitIdx[u] = nil
end

function DynQuadtree:update(u, x, y)
    local node = self.unitLeaf[u]
    if not node then return end
    local h = node.half
    if x >= node.cx - h and x < node.cx + h and y >= node.cy - h and y < node.cy + h then
        local i = self.unitIdx[u]
        node.xs[i] = x
        node.ys[i] = y
    else
        self:remove(u)
        self:insert(u, x, y)
    end
end

function DynQuadtree:query(qx, qy, r, out)
    local stack = self.stack
    local sp = 1
    stack[1] = self.root
    local r2 = r * r
    local k = 0
    while sp > 0 do
        local node = stack[sp]
        sp = sp - 1
        local h = node.half
        local dx = qx - node.cx
        if dx < 0 then dx = -dx end
        local dy = qy - node.cy
        if dy < 0 then dy = -dy end
        if dx <= h + r and dy <= h + r then
            if node.isLeaf then
                local units, xs, ys = node.units, node.xs, node.ys
                for i = 1, node.count do
                    local ux = xs[i] - qx
                    local uy = ys[i] - qy
                    if ux * ux + uy * uy <= r2 then
                        k = k + 1
                        out[k] = units[i]
                    end
                end
            else
                stack[sp + 1] = node.c1
                stack[sp + 2] = node.c2
                stack[sp + 3] = node.c3
                stack[sp + 4] = node.c4
                sp = sp + 4
            end
        end
    end
    return k
end

--------------------------------------------------------------------------------
-- 5. 动态 BVH（Dynamic AABB Tree，非侵入式数组池 + Fat AABB）
--------------------------------------------------------------------------------
local DynBVH = {}
DynBVH.__index = DynBVH

local FAT_MARGIN = 32.0

function DynBVH.new()
    return setmetatable({
        root = 0,
        minX = {}, minY = {},
        maxX = {}, maxY = {},
        parent = {}, left = {}, right = {}, height = {},
        uObj = {}, ux = {}, uy = {},
        unitToId = {},
        freeIds = {}, freeTop = 0, nextId = 0,
        stack = {},
    }, DynBVH)
end

function DynBVH:allocNode()
    local top = self.freeTop
    if top > 0 then
        local id = self.freeIds[top]
        self.freeIds[top] = nil
        self.freeTop = top - 1
        return id
    end
    local id = self.nextId + 1
    self.nextId = id
    return id
end

function DynBVH:freeNode(id)
    local top = self.freeTop + 1
    self.freeTop = top
    self.freeIds[top] = id
    self.uObj[id] = nil
end

function DynBVH:balance(iA)
    local left, right, height, parent = self.left, self.right, self.height, self.parent
    local minX, minY, maxX, maxY = self.minX, self.minY, self.maxX, self.maxY
    if left[iA] == 0 or height[iA] < 2 then return iA end
    local iB = left[iA]
    local iC = right[iA]
    local bal = height[iC] - height[iB]

    if bal > 1 then
        local iF, iG = left[iC], right[iC]
        left[iC] = iA
        parent[iC] = parent[iA]
        parent[iA] = iC
        if parent[iC] ~= 0 then
            if left[parent[iC]] == iA then left[parent[iC]] = iC else right[parent[iC]] = iC end
        else
            self.root = iC
        end
        if height[iF] > height[iG] then
            right[iC] = iF
            right[iA] = iG
            parent[iG] = iA
            minX[iA] = minX[iB] < minX[iG] and minX[iB] or minX[iG]
            minY[iA] = minY[iB] < minY[iG] and minY[iB] or minY[iG]
            maxX[iA] = maxX[iB] > maxX[iG] and maxX[iB] or maxX[iG]
            maxY[iA] = maxY[iB] > maxY[iG] and maxY[iB] or maxY[iG]
            minX[iC] = minX[iA] < minX[iF] and minX[iA] or minX[iF]
            minY[iC] = minY[iA] < minY[iF] and minY[iA] or minY[iF]
            maxX[iC] = maxX[iA] > maxX[iF] and maxX[iA] or maxX[iF]
            maxY[iC] = maxY[iA] > maxY[iF] and maxY[iA] or maxY[iF]
            height[iA] = 1 + (height[iB] > height[iG] and height[iB] or height[iG])
            height[iC] = 1 + (height[iA] > height[iF] and height[iA] or height[iF])
        else
            right[iC] = iG
            right[iA] = iF
            parent[iF] = iA
            minX[iA] = minX[iB] < minX[iF] and minX[iB] or minX[iF]
            minY[iA] = minY[iB] < minY[iF] and minY[iB] or minY[iF]
            maxX[iA] = maxX[iB] > maxX[iF] and maxX[iB] or maxX[iF]
            maxY[iA] = maxY[iB] > maxY[iF] and maxY[iB] or maxY[iF]
            minX[iC] = minX[iA] < minX[iG] and minX[iA] or minX[iG]
            minY[iC] = minY[iA] < minY[iG] and minY[iA] or minY[iG]
            maxX[iC] = maxX[iA] > maxX[iG] and maxX[iA] or maxX[iG]
            maxY[iC] = maxY[iA] > maxY[iG] and maxY[iA] or maxY[iG]
            height[iA] = 1 + (height[iB] > height[iF] and height[iB] or height[iF])
            height[iC] = 1 + (height[iA] > height[iG] and height[iA] or height[iG])
        end
        return iC
    end

    if bal < -1 then
        local iD, iE = left[iB], right[iB]
        left[iB] = iA
        parent[iB] = parent[iA]
        parent[iA] = iB
        if parent[iB] ~= 0 then
            if left[parent[iB]] == iA then left[parent[iB]] = iB else right[parent[iB]] = iB end
        else
            self.root = iB
        end
        if height[iD] > height[iE] then
            right[iB] = iD
            left[iA] = iE
            parent[iE] = iA
            minX[iA] = minX[iC] < minX[iE] and minX[iC] or minX[iE]
            minY[iA] = minY[iC] < minY[iE] and minY[iC] or minY[iE]
            maxX[iA] = maxX[iC] > maxX[iE] and maxX[iC] or maxX[iE]
            maxY[iA] = maxY[iC] > maxY[iE] and maxY[iC] or maxY[iE]
            minX[iB] = minX[iA] < minX[iD] and minX[iA] or minX[iD]
            minY[iB] = minY[iA] < minY[iD] and minY[iA] or minY[iD]
            maxX[iB] = maxX[iA] > maxX[iD] and maxX[iA] or maxX[iD]
            maxY[iB] = maxY[iA] > maxY[iD] and maxY[iA] or maxY[iD]
            height[iA] = 1 + (height[iC] > height[iE] and height[iC] or height[iE])
            height[iB] = 1 + (height[iA] > height[iD] and height[iA] or height[iD])
        else
            right[iB] = iE
            left[iA] = iD
            parent[iD] = iA
            minX[iA] = minX[iC] < minX[iD] and minX[iC] or minX[iD]
            minY[iA] = minY[iC] < minY[iD] and minY[iC] or minY[iD]
            maxX[iA] = maxX[iC] > maxX[iD] and maxX[iC] or maxX[iD]
            maxY[iA] = maxY[iC] > maxY[iD] and maxY[iC] or maxY[iD]
            minX[iB] = minX[iA] < minX[iE] and minX[iA] or minX[iE]
            minY[iB] = minY[iA] < minY[iE] and minY[iA] or minY[iE]
            maxX[iB] = maxX[iA] > maxX[iE] and maxX[iA] or maxX[iE]
            maxY[iB] = maxY[iA] > maxY[iE] and maxY[iA] or maxY[iE]
            height[iA] = 1 + (height[iC] > height[iD] and height[iC] or height[iD])
            height[iB] = 1 + (height[iA] > height[iE] and height[iA] or height[iE])
        end
        return iB
    end
    return iA
end

function DynBVH:insertLeaf(leaf)
    if self.root == 0 then
        self.root = leaf
        self.parent[leaf] = 0
        return
    end
    local minX, minY, maxX, maxY = self.minX, self.minY, self.maxX, self.maxY
    local left, right, parent, height = self.left, self.right, self.parent, self.height
    local lMinX, lMinY, lMaxX, lMaxY = minX[leaf], minY[leaf], maxX[leaf], maxY[leaf]

    local idx = self.root
    while left[idx] ~= 0 do
        local c1, c2 = left[idx], right[idx]
        local perim = (maxX[idx] - minX[idx]) + (maxY[idx] - minY[idx])
        local uMinX = minX[idx] < lMinX and minX[idx] or lMinX
        local uMinY = minY[idx] < lMinY and minY[idx] or lMinY
        local uMaxX = maxX[idx] > lMaxX and maxX[idx] or lMaxX
        local uMaxY = maxY[idx] > lMaxY and maxY[idx] or lMaxY
        local combPerim = (uMaxX - uMinX) + (uMaxY - uMinY)
        local cost = 2.0 * combPerim
        local inheritCost = 2.0 * (combPerim - perim)

        local c1MinX = minX[c1] < lMinX and minX[c1] or lMinX
        local c1MinY = minY[c1] < lMinY and minY[c1] or lMinY
        local c1MaxX = maxX[c1] > lMaxX and maxX[c1] or lMaxX
        local c1MaxY = maxY[c1] > lMaxY and maxY[c1] or lMaxY
        local cost1 = (c1MaxX - c1MinX) + (c1MaxY - c1MinY) + inheritCost
        if left[c1] ~= 0 then
            cost1 = cost1 - ((maxX[c1] - minX[c1]) + (maxY[c1] - minY[c1]))
        end

        local c2MinX = minX[c2] < lMinX and minX[c2] or lMinX
        local c2MinY = minY[c2] < lMinY and minY[c2] or lMinY
        local c2MaxX = maxX[c2] > lMaxX and maxX[c2] or lMaxX
        local c2MaxY = maxY[c2] > lMaxY and maxY[c2] or lMaxY
        local cost2 = (c2MaxX - c2MinX) + (c2MaxY - c2MinY) + inheritCost
        if left[c2] ~= 0 then
            cost2 = cost2 - ((maxX[c2] - minX[c2]) + (maxY[c2] - minY[c2]))
        end

        if cost < cost1 and cost < cost2 then break end
        idx = (cost1 < cost2) and c1 or c2
    end

    local sibling = idx
    local oldParent = parent[sibling]
    local newParent = self:allocNode()
    parent[newParent] = oldParent
    minX[newParent] = minX[sibling] < lMinX and minX[sibling] or lMinX
    minY[newParent] = minY[sibling] < lMinY and minY[sibling] or lMinY
    maxX[newParent] = maxX[sibling] > lMaxX and maxX[sibling] or lMaxX
    maxY[newParent] = maxY[sibling] > lMaxY and maxY[sibling] or lMaxY
    height[newParent] = height[sibling] + 1

    if oldParent ~= 0 then
        if left[oldParent] == sibling then left[oldParent] = newParent else right[oldParent] = newParent end
    else
        self.root = newParent
    end
    left[newParent] = sibling
    right[newParent] = leaf
    parent[sibling] = newParent
    parent[leaf] = newParent

    idx = parent[leaf]
    while idx ~= 0 do
        idx = self:balance(idx)
        local c1, c2 = left[idx], right[idx]
        height[idx] = 1 + (height[c1] > height[c2] and height[c1] or height[c2])
        minX[idx] = minX[c1] < minX[c2] and minX[c1] or minX[c2]
        minY[idx] = minY[c1] < minY[c2] and minY[c1] or minY[c2]
        maxX[idx] = maxX[c1] > maxX[c2] and maxX[c1] or maxX[c2]
        maxY[idx] = maxY[c1] > maxY[c2] and maxY[c1] or maxY[c2]
        idx = parent[idx]
    end
end

function DynBVH:removeLeaf(leaf)
    if leaf == self.root then
        self.root = 0
        return
    end
    local parent, left, right, height = self.parent, self.left, self.right, self.height
    local minX, minY, maxX, maxY = self.minX, self.minY, self.maxX, self.maxY
    local p = parent[leaf]
    local gp = parent[p]
    local sibling = (left[p] == leaf) and right[p] or left[p]
    if gp ~= 0 then
        if left[gp] == p then left[gp] = sibling else right[gp] = sibling end
        parent[sibling] = gp
        self:freeNode(p)
        local idx = gp
        while idx ~= 0 do
            idx = self:balance(idx)
            local c1, c2 = left[idx], right[idx]
            height[idx] = 1 + (height[c1] > height[c2] and height[c1] or height[c2])
            minX[idx] = minX[c1] < minX[c2] and minX[c1] or minX[c2]
            minY[idx] = minY[c1] < minY[c2] and minY[c1] or minY[c2]
            maxX[idx] = maxX[c1] > maxX[c2] and maxX[c1] or maxX[c2]
            maxY[idx] = maxY[c1] > maxY[c2] and maxY[c1] or maxY[c2]
            idx = parent[idx]
        end
    else
        self.root = sibling
        parent[sibling] = 0
        self:freeNode(p)
    end
end

function DynBVH:insert(u, x, y)
    local id = self:allocNode()
    self.unitToId[u] = id
    self.uObj[id] = u
    self.ux[id] = x
    self.uy[id] = y
    self.minX[id] = x - FAT_MARGIN
    self.minY[id] = y - FAT_MARGIN
    self.maxX[id] = x + FAT_MARGIN
    self.maxY[id] = y + FAT_MARGIN
    self.left[id] = 0
    self.right[id] = 0
    self.height[id] = 0
    self:insertLeaf(id)
end

function DynBVH:remove(u)
    local id = self.unitToId[u]
    if not id then return end
    self.unitToId[u] = nil
    self:removeLeaf(id)
    self:freeNode(id)
end

function DynBVH:update(u, x, y)
    local id = self.unitToId[u]
    if not id then return end
    self.ux[id] = x
    self.uy[id] = y
    if x < self.minX[id] or x > self.maxX[id] or y < self.minY[id] or y > self.maxY[id] then
        self:removeLeaf(id)
        self.minX[id] = x - FAT_MARGIN
        self.minY[id] = y - FAT_MARGIN
        self.maxX[id] = x + FAT_MARGIN
        self.maxY[id] = y + FAT_MARGIN
        self:insertLeaf(id)
    end
end

function DynBVH:query(qx, qy, r, out)
    local root = self.root
    if root == 0 then return 0 end
    local qMinX, qMinY, qMaxX, qMaxY = qx - r, qy - r, qx + r, qy + r
    local r2 = r * r
    local k = 0
    local stack = self.stack
    local sp = 1
    stack[1] = root
    local minX, minY, maxX, maxY = self.minX, self.minY, self.maxX, self.maxY
    local left, right, ux, uy, uObj = self.left, self.right, self.ux, self.uy, self.uObj

    while sp > 0 do
        local id = stack[sp]
        sp = sp - 1
        if maxX[id] >= qMinX and minX[id] <= qMaxX and maxY[id] >= qMinY and minY[id] <= qMaxY then
            local l = left[id]
            if l == 0 then
                local dx = ux[id] - qx
                local dy = uy[id] - qy
                if dx * dx + dy * dy <= r2 then
                    k = k + 1
                    out[k] = uObj[id]
                end
            else
                stack[sp + 1] = l
                stack[sp + 2] = right[id]
                sp = sp + 2
            end
        end
    end
    return k
end

--------------------------------------------------------------------------------
-- 场景生成与基准测试驱动
--------------------------------------------------------------------------------
local MAP_SIZE = 10000
local HOTSPOT_RADIUS = 1000 -- 热点半径 1000（直径 2000）
local QUERY_RADIUS = 500
local SIM_SECONDS = 300    -- 模拟 300 秒（300 次生灭 + 移动 + 查询）
local QUERIES_PER_SEC = 50 -- 每秒 50 次范围查询（共 15000 次查询）

local function randomInHotspot(hs, rng)
    local angle = rng() * 6.283185307179586
    local dist = math.sqrt(rng()) * HOTSPOT_RADIUS
    return hs.x + math.cos(angle) * dist, hs.y + math.sin(angle) * dist
end

local function spawnPos(hotspots, rng)
    if rng() < 0.9 then
        local hs = hotspots[math.floor(rng() * #hotspots) + 1]
        return randomInHotspot(hs, rng)
    else
        return rng() * MAP_SIZE, rng() * MAP_SIZE
    end
end

local function makeBenchData(unitCount, hotspotCount)
    math.randomseed(42 + unitCount + hotspotCount * 1000)
    local rng = math.random

    local hotspots = {}
    for i = 1, hotspotCount do
        hotspots[i] = {
            x = 1500 + rng() * (MAP_SIZE - 3000),
            y = 1500 + rng() * (MAP_SIZE - 3000),
            vx = (rng() - 0.5) * 40,
            vy = (rng() - 0.5) * 40,
        }
    end

    local initUnits = {}
    for i = 1, unitCount do
        local x, y = spawnPos(hotspots, rng)
        initUnits[i] = { id = i, x = x, y = y }
    end

    local nextId = unitCount + 1
    local frames = {}
    -- 预生成每帧的确定性操作，确保所有算法跑完全一致的轨迹
    local alive = {}
    for i = 1, unitCount do alive[i] = initUnits[i] end

    for s = 1, SIM_SECONDS do
        -- 热点缓慢移动
        for _, hs in ipairs(hotspots) do
            hs.x = hs.x + hs.vx
            hs.y = hs.y + hs.vy
            if hs.x < 1000 or hs.x > MAP_SIZE - 1000 then hs.vx = -hs.vx end
            if hs.y < 1000 or hs.y > MAP_SIZE - 1000 then hs.vy = -hs.vy end
        end

        -- 死亡 1 个（全随机）
        local dieIdx = math.floor(rng() * #alive) + 1
        local deadUnit = alive[dieIdx]
        alive[dieIdx] = alive[#alive]
        alive[#alive] = nil

        -- 新建 1 个（90% 热点）
        local nx, ny = spawnPos(hotspots, rng)
        local newUnit = { id = nextId, x = nx, y = ny }
        nextId = nextId + 1
        alive[#alive + 1] = newUnit

        -- 随机挑 10% 单位移动（模拟战斗/走位）
        local moveCount = math.max(1, math.floor(unitCount * 0.1))
        local moves = {}
        for m = 1, moveCount do
            local u = alive[math.floor(rng() * #alive) + 1]
            local mx = u.x + (rng() - 0.5) * 60
            local my = u.y + (rng() - 0.5) * 60
            moves[m] = { u = u, x = mx, y = my }
        end

        -- 查询点（90% 以存活单位为中心，10% 全图随机）
        local queries = {}
        for q = 1, QUERIES_PER_SEC do
            if rng() < 0.9 then
                local u = alive[math.floor(rng() * #alive) + 1]
                queries[q] = { x = u.x, y = u.y }
            else
                queries[q] = { x = rng() * MAP_SIZE, y = rng() * MAP_SIZE }
            end
        end

        frames[s] = {
            dead = deadUnit,
            born = newUnit,
            bornX = nx,
            bornY = ny,
            moves = moves,
            queries = queries,
        }
    end

    return initUnits, frames
end

local function verifyAll(algos, unitCount, hotspotCount)
    local initUnits, frames = makeBenchData(unitCount, hotspotCount)
    local instances = {}
    for _, a in ipairs(algos) do
        local inst = a.ctor()
        for _, u in ipairs(initUnits) do
            inst:insert(u, u.x, u.y)
        end
        instances[a.name] = inst
    end

    local outRef, outTest = {}, {}
    for s = 1, 30 do
        local f = frames[s]
        for _, inst in pairs(instances) do
            inst:remove(f.dead)
            inst:insert(f.born, f.bornX, f.bornY)
            for _, mv in ipairs(f.moves) do
                inst:update(mv.u, mv.x, mv.y)
            end
        end
        for _, q in ipairs(f.queries) do
            local nRef = instances['BruteForce']:query(q.x, q.y, QUERY_RADIUS, outRef)
            local refSet = {}
            for i = 1, nRef do refSet[outRef[i]] = true end
            for _, a in ipairs(algos) do
                if a.name ~= 'BruteForce' then
                    local nTest = instances[a.name]:query(q.x, q.y, QUERY_RADIUS, outTest)
                    if nTest ~= nRef then
                        error(string.format('%s 校验失败：期望 %d 个结果，实际 %d 个', a.name, nRef, nTest))
                    end
                    for i = 1, nTest do
                        if not refSet[outTest[i]] then
                            error(string.format('%s 校验失败：存在错误单位', a.name))
                        end
                    end
                end
            end
        end
    end
end

local function runOne(ctor, initUnits, frames)
    collectgarbage()
    collectgarbage()
    local memBefore = collectgarbage('count')

    local inst = ctor()
    local t0 = clock()
    for i = 1, #initUnits do
        local u = initUnits[i]
        inst:insert(u, u.x, u.y)
    end
    local tInsertInit = clock() - t0

    local tChurn, tMove, tQuery = 0, 0, 0
    local out = {}
    local totalHits = 0
    local queryCount = 0

    for s = 1, #frames do
        local f = frames[s]
        local ts = clock()
        inst:remove(f.dead)
        inst:insert(f.born, f.bornX, f.bornY)
        tChurn = tChurn + (clock() - ts)

        ts = clock()
        local moves = f.moves
        for m = 1, #moves do
            local mv = moves[m]
            inst:update(mv.u, mv.x, mv.y)
        end
        tMove = tMove + (clock() - ts)

        ts = clock()
        local queries = f.queries
        for q = 1, #queries do
            local qr = queries[q]
            totalHits = totalHits + inst:query(qr.x, qr.y, QUERY_RADIUS, out)
            queryCount = queryCount + 1
        end
        tQuery = tQuery + (clock() - ts)
    end

    local memAfter = collectgarbage('count')
    return {
        initMs = tInsertInit * 1000,
        churnMs = tChurn * 1000,
        moveMs = tMove * 1000,
        queryMs = tQuery * 1000,
        totalMs = (tChurn + tMove + tQuery) * 1000,
        queryUs = (tQuery * 1e6) / queryCount,
        avgHits = totalHits / queryCount,
        memKB = memAfter - memBefore,
    }
end

local algos = {
    { name = 'BruteForce',      ctor = function() return BruteForce.new() end },
    { name = 'SpatialHash500',  ctor = function() return SpatialHash.new(500) end },
    { name = 'SpatialHash250',  ctor = function() return SpatialHash.new(250) end },
    { name = 'OrthoList',       ctor = function() return OrthoList.new() end },
    { name = 'DynQuadtree',     ctor = function() return DynQuadtree.new() end },
    { name = 'DynBVH',          ctor = function() return DynBVH.new() end },
}

print('=== 正确性校验 ===')
verifyAll(algos, 500, 3)
print('所有算法查询结果与 BruteForce 100% 一致！\n')

local unitCounts = { 100, 500, 2000 }
local hotspotCounts = { 1, 3, 5 }

print(string.format('参数: 地图=%d, 热点半径=%d, 查询半径=%d, 模拟=%ds (每秒1死1生 + 10%%单位移动 + %d次查询/s)',
    MAP_SIZE, HOTSPOT_RADIUS, QUERY_RADIUS, SIM_SECONDS, QUERIES_PER_SEC))
print('')

for _, N in ipairs(unitCounts) do
    for _, H in ipairs(hotspotCounts) do
        local initUnits, frames = makeBenchData(N, H)
        print(string.format('--- 单位数 N=%d, 热点数 H=%d ---', N, H))
        print(string.format('%-13s | %8s | %8s | %8s | %9s | %9s | %8s',
            'Algorithm', 'Total(ms)', 'Query(ms)', 'Move(ms)', 'Churn(ms)', 'us/Query', 'Mem(KB)'))
        print(string.rep('-', 80))
        for _, a in ipairs(algos) do
            local r = runOne(a.ctor, initUnits, frames)
            print(string.format('%-13s | %8.2f | %8.2f | %8.2f | %9.3f | %9.2f | %8.1f',
                a.name, r.totalMs, r.queryMs, r.moveMs, r.churnMs, r.queryUs, r.memKB))
        end
        print('')
    end
end
