local assert       = assert
local pairs        = pairs
local setmetatable = setmetatable

_ENV = nil

---@class SpatialHash
local M = {}
M.__index = M

---@param cx integer|number
---@param cy integer|number
---@return integer
local function hashKey(cx, cy)
    return (cx << 32) | (cy & 0xFFFFFFFF)
end

---@package
---@param cellSize? number
function M:init(cellSize)
    cellSize = cellSize or 500
    assert(cellSize > 0, 'cellSize must be > 0')
    self.cellSize = cellSize
    self.buckets  = {} ---@type table<integer, { units: any[], xs: number[], ys: number[], count: integer }>
    self.unitKey  = {} ---@type table<any, integer>
    self.unitIdx  = {} ---@type table<any, integer>
    self.count    = 0
end

--- 插入单位；若单位已存在则更新坐标
---@param unit any
---@param x number
---@param y number
function M:insert(unit, x, y)
    if self.unitKey[unit] then
        self:update(unit, x, y)
        return
    end
    local cellSize = self.cellSize
    local key = hashKey(x // cellSize, y // cellSize)
    local b = self.buckets[key]
    if not b then
        b = { units = {}, xs = {}, ys = {}, count = 0 }
        self.buckets[key] = b
    end
    local n = b.count + 1
    b.count = n
    b.units[n] = unit
    b.xs[n] = x
    b.ys[n] = y
    self.unitKey[unit] = key
    self.unitIdx[unit] = n
    self.count = self.count + 1
end

--- 移除单位
---@param unit any
---@return boolean
function M:remove(unit)
    local key = self.unitKey[unit]
    if not key then
        return false
    end
    local b = self.buckets[key]
    local i = self.unitIdx[unit]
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
    self.unitKey[unit] = nil
    self.unitIdx[unit] = nil
    self.count = self.count - 1
    return true
end

--- 更新单位坐标；若单位不存在则自动插入
---@param unit any
---@param x number
---@param y number
function M:update(unit, x, y)
    local oldKey = self.unitKey[unit]
    if not oldKey then
        self:insert(unit, x, y)
        return
    end
    local cellSize = self.cellSize
    local newKey = hashKey(x // cellSize, y // cellSize)
    if newKey == oldKey then
        local b = self.buckets[oldKey]
        local i = self.unitIdx[unit]
        b.xs[i] = x
        b.ys[i] = y
        return
    end

    local oldB = self.buckets[oldKey]
    local i = self.unitIdx[unit]
    local n = oldB.count
    if i ~= n then
        local last = oldB.units[n]
        oldB.units[i] = last
        oldB.xs[i] = oldB.xs[n]
        oldB.ys[i] = oldB.ys[n]
        self.unitIdx[last] = i
    end
    oldB.units[n] = nil
    oldB.xs[n] = nil
    oldB.ys[n] = nil
    oldB.count = n - 1
    if oldB.count == 0 then
        self.buckets[oldKey] = nil
    end

    local newB = self.buckets[newKey]
    if not newB then
        newB = { units = {}, xs = {}, ys = {}, count = 0 }
        self.buckets[newKey] = newB
    end
    local nn = newB.count + 1
    newB.count = nn
    newB.units[nn] = unit
    newB.xs[nn] = x
    newB.ys[nn] = y
    self.unitKey[unit] = newKey
    self.unitIdx[unit] = nn
end

--- 查询单位当前坐标
---@param unit any
---@return number? x, number? y
function M:getPosition(unit)
    local key = self.unitKey[unit]
    if not key then
        return nil, nil
    end
    local b = self.buckets[key]
    local i = self.unitIdx[unit]
    return b.xs[i], b.ys[i]
end

--- 判断单位是否在索引中
---@param unit any
---@return boolean
function M:has(unit)
    return self.unitKey[unit] ~= nil
end

--- 获取当前总单位数
---@return integer
function M:getCount()
    return self.count
end

--- 清空所有单位
function M:clear()
    self.buckets = {}
    self.unitKey = {}
    self.unitIdx = {}
    self.count = 0
end

--- 圆形范围查询；传入 out 可复用结果数组（请按 1..count 遍历）
---@param qx number
---@param qy number
---@param radius number
---@param out? any[]
---@return any[] out, integer count
function M:query(qx, qy, radius, out)
    out = out or {}
    if self.count == 0 or radius < 0 then
        return out, 0
    end
    local cellSize = self.cellSize
    local minX = (qx - radius) // cellSize
    local maxX = (qx + radius) // cellSize
    local minY = (qy - radius) // cellSize
    local maxY = (qy + radius) // cellSize
    local r2 = radius * radius
    local k = 0
    local buckets = self.buckets

    local gridCount = (maxX - minX + 1) * (maxY - minY + 1)
    if gridCount > self.count * 2 then
        for _, b in pairs(buckets) do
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
        return out, k
    end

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
    return out, k
end

--- 矩形范围查询（闭区间）
---@param minX number
---@param minY number
---@param maxX number
---@param maxY number
---@param out? any[]
---@return any[] out, integer count
function M:queryRect(minX, minY, maxX, maxY, out)
    out = out or {}
    if self.count == 0 or maxX < minX or maxY < minY then
        return out, 0
    end
    local cellSize = self.cellSize
    local cMinX = minX // cellSize
    local cMaxX = maxX // cellSize
    local cMinY = minY // cellSize
    local cMaxY = maxY // cellSize
    local k = 0
    local buckets = self.buckets

    local gridCount = (cMaxX - cMinX + 1) * (cMaxY - cMinY + 1)
    if gridCount > self.count * 2 then
        for _, b in pairs(buckets) do
            local units, xs, ys = b.units, b.xs, b.ys
            for i = 1, b.count do
                local x, y = xs[i], ys[i]
                if x >= minX and x <= maxX and y >= minY and y <= maxY then
                    k = k + 1
                    out[k] = units[i]
                end
            end
        end
        return out, k
    end

    for cx = cMinX, cMaxX do
        local hi = cx << 32
        for cy = cMinY, cMaxY do
            local b = buckets[hi | (cy & 0xFFFFFFFF)]
            if b then
                local units, xs, ys = b.units, b.xs, b.ys
                for i = 1, b.count do
                    local x, y = xs[i], ys[i]
                    if x >= minX and x <= maxX and y >= minY and y <= maxY then
                        k = k + 1
                        out[k] = units[i]
                    end
                end
            end
        end
    end
    return out, k
end

--- 回调遍历圆形范围内的单位（零结果表分配）
---@param qx number
---@param qy number
---@param radius number
---@param callback fun(unit: any, x: number, y: number)
function M:eachInRange(qx, qy, radius, callback)
    if self.count == 0 or radius < 0 then
        return
    end
    local cellSize = self.cellSize
    local minX = (qx - radius) // cellSize
    local maxX = (qx + radius) // cellSize
    local minY = (qy - radius) // cellSize
    local maxY = (qy + radius) // cellSize
    local r2 = radius * radius
    local buckets = self.buckets

    local gridCount = (maxX - minX + 1) * (maxY - minY + 1)
    if gridCount > self.count * 2 then
        for _, b in pairs(buckets) do
            local units, xs, ys = b.units, b.xs, b.ys
            for i = 1, b.count do
                local x, y = xs[i], ys[i]
                local dx = x - qx
                local dy = y - qy
                if dx * dx + dy * dy <= r2 then
                    callback(units[i], x, y)
                end
            end
        end
        return
    end

    for cx = minX, maxX do
        local hi = cx << 32
        for cy = minY, maxY do
            local b = buckets[hi | (cy & 0xFFFFFFFF)]
            if b then
                local units, xs, ys = b.units, b.xs, b.ys
                for i = 1, b.count do
                    local x, y = xs[i], ys[i]
                    local dx = x - qx
                    local dy = y - qy
                    if dx * dx + dy * dy <= r2 then
                        callback(units[i], x, y)
                    end
                end
            end
        end
    end
end

---@class SpatialHash.API
local API = {}

---@param cellSize? number # 默认 500，建议接近常用查询半径
---@return SpatialHash
function API.create(cellSize)
    local self = setmetatable({}, M)
    self:init(cellSize)
    return self
end

return API
