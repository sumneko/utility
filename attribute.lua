---@class Attribute.API
local API = {}

---@class Attribute.System
---@field package instID integer
---@field package compiled? boolean
---@field package supportUnknown? boolean
---@field package defines table<string, Attribute.Define>
---@field package methods table<string, Attribute.Method>
---@field package links table<string, string[]>
---@field package require table<string, string[]>
---@field package touched table<Attribute.Instance, table<string, number>>
---@field package dirtySet table<Attribute.Instance, true>
local System = Class 'Attribute.System'

System.defaultFormula = '{!} * (1 + 0.01 * {%})'
System.defaultBaseSymbol = '!'

---@package
---@return Attribute.System
function System:__init()
    self.instID    = 0
    self.defines   = {}
    self.methods   = {}
    self.links     = {}
    self.require   = {}
    self.touched   = {}
    self.dirtySet  = {}
    self:installTrap()
    return self
end

---在 methods 上挂编译陷阱，首次访问属性方法时触发编译
---@package
function System:installTrap()
    setmetatable(self.methods, {
        __index = function (methods, key)
            self:compile()
            return methods[key]
        end
    })
end

---@param name string
---@param simple? boolean # 是否是个简易属性
---@param min? number | string
---@param max? number | string
---@return Attribute.Define
function System:define(name, simple, min, max)
    local define = API.createDefine(self, name)
    self.defines[name] = define
    if simple then
        define:setSimple(simple)
    end
    if min then
        define:setMin(min)
    end
    if max then
        define:setMax(max)
    end
    define:setFormula(self.defaultFormula)
    define:setBaseSymbol(self.defaultBaseSymbol)
    self:reset()
    return define
end

---@param customData? any
---@return Attribute.Instance
function System:instance(customData)
    return API.createInstance(self, customData)
end

---@package
function System:clearArtifacts()
    local methods = self.methods
    for key in pairs(methods) do
        methods[key] = nil
    end
    for name in pairs(self.links) do
        self.links[name] = nil
    end
    for name in pairs(self.require) do
        self.require[name] = nil
    end
    for _, define in pairs(self.defines) do
        define.compiled = nil
    end
end

---丢弃已有编译结果，下次访问属性方法时按当前模板重新编译
function System:reset()
    if not self.compiled then
        return
    end
    self.compiled = nil
    self:clearArtifacts()
    self:installTrap()
end

function System:compile()
    if self.compiled then
        return
    end
    setmetatable(self.methods, nil)
    self:clearArtifacts()
    local ok, err = pcall(self.buildCompiled, self)
    if not ok then
        self:installTrap()
        error(err, 0)
    end
    self.compiled = true
end

---@package
function System:buildCompiled()
    ---@type table<string, table<string, true>>
    local linkMap = {}
    for name, define in pairs(self.defines) do
        local requires = define:collectRequires()
        for k in pairs(requires) do
            if not linkMap[k] then
                linkMap[k] = {}
            end
            linkMap[k][name] = true
        end

        self.require[name] = { name }
    end

    local function lookIntoLink(name, visited)
        if visited[name] then
            return visited
        end
        visited[name] = true
        local targets = linkMap[name]
        if not targets then
            return visited
        end
        for target in pairs(targets) do
            lookIntoLink(target, visited)
        end
        return visited
    end

    for name in pairs(linkMap) do
        local result = lookIntoLink(name, {})
        result[name] = nil
        local links = {}
        for k in pairs(result) do
            links[#links+1] = k
        end
        table.sort(links)
        self.links[name] = links

        for _, link in ipairs(links) do
            table.insert(self.require[link], name)
        end
    end

    for _, define in pairs(self.defines) do
        define:compile()
    end
end

---@return table<Attribute.Instance, table<string, number>>? oldValues
function System:getTouched()
    local touched = self.touched
    if not next(touched) then
        return nil
    end
    self.touched = {}
    return touched
end

function System:updateEvent()
    local set = self.dirtySet
    if not next(set) then
        return
    end

    self.dirtySet = {}

    ---@type Attribute.Instance[]
    local list = {}
    for inst in pairs(set) do
        list[#list+1] = inst
    end

    table.sort(list, function (a, b)
        return a.id < b.id
    end)

    for i = 1, #list do
        local instance = list[i]
        local events = instance.events
        if events then
            if instance.needOrderEvents then
                instance.needOrderEvents = false
                table.sort(events, function (a, b)
                    return a[1] < b[1]
                end)
            end
            for j = 1, #events do
                events[j][2](instance)
            end
        end
    end
end

function System:enableUnknown()
    self.supportUnknown = true
end

---@class Attribute.Define
---@field package formula string
---@field package baseSymbol string
---@field package simple? boolean # 是否是个简易属性
---@field package min? number | string
---@field package max? number | string
---@field package minKeepRate? boolean
---@field package maxKeepRate? boolean
---@field package needRecordTouch? boolean
---@field package compiled? boolean
local Define = Class 'Attribute.Define'

---@package
---@param system Attribute.System
---@param name string
---@return Attribute.Define
function Define:__init(system, name)
    self.system = system
    self.name = name
    return self
end

---@param simple boolean
---@return Attribute.Define
function Define:setSimple(simple)
    self.simple = simple
    self.system:reset()
    return self
end

---@param min number | string
---@param keepRate? boolean
---@return Attribute.Define
function Define:setMin(min, keepRate)
    self.min = min
    self.minKeepRate = keepRate
    self.system:reset()
    return self
end

---@param max number | string
---@param keepRate? boolean
---@return Attribute.Define
function Define:setMax(max, keepRate)
    self.max = max
    self.maxKeepRate = keepRate
    self.system:reset()
    return self
end

---@param formula string
---@return Attribute.Define
function Define:setFormula(formula)
    self.formula = formula
    self.system:reset()
    return self
end

---@param baseSymbol string
---@return Attribute.Define
function Define:setBaseSymbol(baseSymbol)
    self.baseSymbol = baseSymbol
    self.system:reset()
    return self
end

---@return Attribute.Define
function Define:recordTouch()
    self.needRecordTouch = true
    self.system:reset()
    return self
end

---@class Attribute.Method
---@field package set fun(instance: Attribute.Instance, value: number)
---@field package add fun(instance: Attribute.Instance, value: number)
---@field package get fun(instance: Attribute.Instance): number
---@field package getMin fun(instance: Attribute.Instance): number
---@field package getMax fun(instance: Attribute.Instance): number
---@field package checkAttention fun(instance: Attribute.Instance)

---@param str string
---@param params table<string, any>
---@return string
local function format(str, params)
    return (str:gsub('{(.-)}', function (symbol)
        local left, right = symbol:match('^(.-):(.-)$')
        local fmt = '%q'
        if left and right then
            symbol = left
            if right and right ~= '' then
                fmt = '%' .. right
            end
        end
        local key = params[symbol]
        if not key then
            error('Unknown symbol: ' .. symbol)
        end
        return string.format(fmt, key)
    end))
end

---@param code string
---@return string
local function simplifyCode(code)
    ---@type string[]
    local lines = {}
    for line in code:gmatch('[^\n]+') do
        lines[#lines+1] = line
    end
    local usedLocals = {}
    for i = #lines, 1, -1 do
        local line = lines[i]
        local locDef, tails = line:match('^local%s+(.-)(=.*)$')
        if locDef then
            local locs = {}
            for name in locDef:gmatch('[%w_]+') do
                if usedLocals[name] then
                    locs[#locs+1] = name
                    usedLocals[name] = nil
                end
            end
            if #locs == 0 then
                table.remove(lines, i)
                goto continue
            end
            line = 'local ' .. table.concat(locs, ', ') .. ' ' .. tails
            lines[i] = line
            for name in tails:gmatch '[%w_]+' do
                usedLocals[name] = true
            end
        else
            for name in line:gmatch '[%w_]+' do
                usedLocals[name] = true
            end
        end
        ::continue::
    end
    return table.concat(lines, '\n')
end

local function loadCode(str, params)
    str = 'return function (instance, value)\n' .. str .. '\nend'
    local code = simplifyCode(format(str, params))
    return assert(load(code, code, 't'))()
end

---@package
---@param name string
---@return string
function Define:getAttrCode(name)
    local def = self.system.defines[name]
    if not def then
        error('Unknown attribute: ' .. name)
    end
    if def.simple then
        return format('(cache[{key}] or 0)', { key = name })
    else
        return format('methods[{key}].get(instance)', { key = name })
    end
end

---@package
---@return string
function Define:compileSaveTouchCode()
    local links = self.system.links[self.name]

    local code = {}

    ---@param def Attribute.Define
    local function checkDef(def)
        if not def.needRecordTouch then
            return
        end
        code[#code+1] = format('if not record[{key}] then record[{key}] = {value:s} end', {
            key = def.name,
            value = self:getAttrCode(def.name)
        })
    end

    checkDef(self)

    if links then
        for _, link in ipairs(links) do
            local def = self.system.defines[link]
            checkDef(def)
        end
    end

    if #code == 0 then
        return ''
    end

    table.insert(code, 1, [[
local touched = instance.system.touched
local record = touched[instance]
if not record then
    record = {}
    touched[instance] = record
end
]])

    return table.concat(code, '\n')
end

---@package
---@return string
function Define:compileSaveRateCode()
    local links = self.system.links[self.name]
    if not links then
        return ''
    end

    local code = {}

    for i, link in ipairs(links) do
        local def = self.system.defines[link]
        if def.minKeepRate or def.maxKeepRate then
            if not def.simple then
                error('Complex attributes "' .. link .. '" cannot keep rates.')
            end
        end

        if def.minKeepRate then
            if type(def.min) ~= 'string' then
                error('Min value of "' .. link .. '" must be another attribute to keep rate.')
            end
            code[#code+1] = format([[
local other = {other:s}
if other == 0 then
    other = 1
end
local rateMin{i} = (cache[{key}] or 0) / other
]], {
    i = i,
    key = link,
    other = self:getAttrCode(def.min --[[@as string]]),
})
        end
        if def.maxKeepRate then
            if type(def.max) ~= 'string' then
                error('Max value of "' .. link .. '" must be another attribute to keep rate.')
            end
            code[#code+1] = format([[
local other = {other:s}
if other == 0 then
    other = 1
end
local rateMax{i} = (cache[{key}] or 0) / other
]], {
    i = i,
    key = link,
    other = self:getAttrCode(def.max --[[@as string]]),
})
        end
    end

    return table.concat(code, '\n')
end

---@package
---@return string
function Define:compileUpdateLinkCode()
    local links = self.system.links[self.name]
    if not links then
        return ''
    end

    local code = {}

    for _, link in ipairs(links) do
        local def = self.system.defines[link]
        if def.simple then
            if not def.minKeepRate and not def.maxKeepRate then
                code[#code+1] = format('local method = methods[{key}]', { key = link })
                code[#code+1] = format('method.set(instance, cache[{key}] or 0)', { key = link })
            end
        else
            code[#code+1] = format('cache[{key}] = nil', { key = link })
        end
    end

    for i, link in ipairs(links) do
        local def = self.system.defines[link]
        if def.minKeepRate then
            code[#code+1] = format('cache[{key}] = {other:s} * rateMin{i}', {
                key = link,
                i = i,
                other = self:getAttrCode(def.min --[[@as string]]),
            })
        end
        if def.maxKeepRate then
            code[#code+1] = format('cache[{key}] = {other:s} * rateMax{i}', {
                key = link,
                i = i,
                other = self:getAttrCode(def.max --[[@as string]]),
            })
        end
    end

    return table.concat(code, '\n')
end

---@package
---@return string
function Define:compileGetMinCode()
    local min = self.min
    if not min then
        return format('{min}', { min = -math.huge })
    end
    if type(min) == 'number' then
        return format('{min}', { min = min })
    end
    return self:getAttrCode(min)
end

---@package
---@return string
function Define:compileGetMaxCode()
    local max = self.max
    if not max then
        return format('{max}', { max = math.huge })
    end
    if type(max) == 'number' then
        return format('{max}', { max = max })
    end
    return self:getAttrCode(max)
end

---@package
---@return string
function Define:compileCheckMinCode()
    local min = self.min
    if not min then
        return ''
    end
    if type(min) == 'number' then
        return format([[
if value < {min} then
    value = {min}
end]], { min = min })
    end
    return format([[
local min = {min:s}
if value < min then
    value = min
end]], { min = self:getAttrCode(min) })
end

---@package
---@return string
function Define:compileCheckMaxCode()
    local max = self.max
    if not max then
        return ''
    end
    if type(max) == 'number' then
        return format([[
if value > {max} then
    value = {max}
end]], { max = max })
    end
    return format([[
local max = {max:s}
if value > max then
    value = max
end]], { max = self:getAttrCode(max) })
end

---@package
function Define:compileCheckAttention(name)
    return loadCode([[
if not instance.attention[{name}] then
    return
end
local system = instance.system
if system.dirtySet[instance] then
    return
end
system.dirtySet[instance] = true
]], { name = name })
end

---@package
function Define:compileSimple()
    local methods = self.system.methods
    local name = self.name
    local params = {
        name = name,
        saveTouch = self:compileSaveTouchCode(),
        saveRate = self:compileSaveRateCode(),
        getMin = self:compileGetMinCode(),
        getMax = self:compileGetMaxCode(),
        checkMin = self:compileCheckMinCode(),
        checkMax = self:compileCheckMaxCode(),
        updateLink = self:compileUpdateLinkCode(),
    }
    methods[name] = {
        set = loadCode([[
local cache = instance.cache
local methods = instance.methods
{saveTouch:s}
{saveRate:s}
{checkMin:s}
{checkMax:s}
cache[{name}] = value
{updateLink:s}
]], params),
        add = loadCode([[
local cache = instance.cache
local methods = instance.methods
if cache[{name}] then
    value = cache[{name}] + value
end
{saveTouch:s}
{saveRate:s}
{checkMin:s}
{checkMax:s}
cache[{name}] = value
{updateLink:s}
]], params),
        get = loadCode([[
local cache = instance.cache
return cache[{name}] or 0
]], params),
        getMin = loadCode([[
local methods = instance.methods
return {getMin:s}
]], params),
        getMax = loadCode([[
local methods = instance.methods
return {getMax:s}
]], params),
        checkAttention = self:compileCheckAttention(name)
    }
end

---@package
function Define:compileComplex()
    local methods = self.system.methods
    local name = self.name

    local params = {
        name = name,
        saveTouch = self:compileSaveTouchCode(),
        saveRate = self:compileSaveRateCode(),
        updateLink = self:compileUpdateLinkCode(),
    }

    local code = self.formula:gsub('{(.-)}', function (symbol)
        if self.system.defines[symbol] then
            return self:getAttrCode(symbol)
        end
        local key = name .. symbol
        if not methods[key] then
            params.key = key
            methods[key] = {
                set = loadCode([[
local cache = instance.cache
local methods = instance.methods
{saveTouch:s}
{saveRate:s}
cache[{key}] = value
cache[{name}] = nil
{updateLink:s}
]], params),
                add = loadCode([[
local cache = instance.cache
local methods = instance.methods
{saveTouch:s}
{saveRate:s}
if cache[{key}] then
    cache[{key}] = cache[{key}] + value
else
    cache[{key}] = value
end
cache[{name}] = nil
{updateLink:s}
]], params),
                get = loadCode([[
local cache = instance.cache
return cache[{key}] or 0
]], params),
                getMin = function ()
                    error('Cannot get min value of middle attribute: ' .. key)
                end,
                getMax = function ()
                    error('Cannot get max value of middle attribute: ' .. key)
                end,
                checkAttention = self:compileCheckAttention(name)
            }
        end
        return string.format('(cache[%q] or 0)', key)
    end)

    local codeParams = {
        name = name,
        code = code,
        getMin = self:compileGetMinCode(),
        getMax = self:compileGetMaxCode(),
        checkMin = self:compileCheckMinCode(),
        checkMax = self:compileCheckMaxCode(),
    }
    local baseMethod = methods[name .. self.baseSymbol]
    methods[name] = {
        set = baseMethod and baseMethod.set or function ()
            error('Attribute "' .. name .. '" is readonly.')
        end,
        add = baseMethod and baseMethod.add or function ()
            error('Attribute "' .. name .. '" is readonly.')
        end,
        get = loadCode([[
local cache = instance.cache
local methods = instance.methods
local value = cache[{name}]
if value then
    return value
end
value = {code:s}
{checkMin:s}
{checkMax:s}
cache[{name}] = value
return value
]], codeParams),
        getMin = loadCode([[
local methods = instance.methods
return {getMin:s}
]], codeParams),
        getMax = loadCode([[
local cache = instance.cache
local methods = instance.methods
return {getMax:s}
]], codeParams),
        checkAttention = self:compileCheckAttention(name),
    }
end

---@package
function Define:compile()
    if self.compiled then
        return
    end

    if self.simple then
        self:compileSimple()
    else
        self:compileComplex()
    end
    self.compiled = true
end

---@package
---@return table<string, true>
function Define:collectRequires()
    local requires = {}

    for name in self.formula:gmatch '{(.-)}' do
        if self.system.defines[name] then
            requires[name] = true
        end
    end
    if type(self.min) == 'string' then
        requires[self.min] = true
    end
    if type(self.max) == 'string' then
        requires[self.max] = true
    end

    return requires
end

---@alias Attribute.EventCallback fun(instance: Attribute.Instance, newValue: number, oldValue: number)

---@class Attribute.Instance
---@field package system Attribute.System
---@field package cache table<string, number>
---@field package methods table<string, Attribute.Method>
---@field package events? [integer, function][]
---@field package eventID integer
---@field package attention? table<string, integer>
local Instance = Class 'Attribute.Instance'

---@package
---@param system Attribute.System
---@param customData? any
---@return Attribute.Instance
function Instance:__init(system, customData)
    system.instID = system.instID + 1
    self.id         = system.instID
    self.system     = system
    self.cache      = {}
    self.methods    = system.methods
    self.customData = customData
    return self
end

---@param name string
---@param value number
function Instance:set(name, value)
    local method = self.methods[name]
    if not method then
        if self.system.supportUnknown then
            self.cache[name] = value
            return
        end
        error('Unknown attribute: ' .. name)
    end
    method.set(self, value)
    if self.attention then
        method.checkAttention(self)
    end
end

---@param name string
---@param value number
function Instance:add(name, value)
    local method = self.methods[name]
    if not method then
        if self.system.supportUnknown then
            self.cache[name] = (self.cache[name] or 0) + value
            return
        end
        error('Unknown attribute: ' .. name)
    end
    method.add(self, value)
    if self.attention then
        method.checkAttention(self)
    end
end

---@param name string
---@return number
function Instance:get(name)
    local value = self.cache[name]
    if value then
        return value
    end
    local method = self.methods[name]
    if not method then
        if self.system.supportUnknown then
            return self.cache[name] or 0
        end
        error('Unknown attribute: ' .. name)
    end
    return method.get(self)
end

---属性（含中间量）是否可用
---@param name string
---@return boolean
function Instance:has(name)
    return self.methods[name] ~= nil
end

---@param name string
---@return number
function Instance:getMin(name)
    local method = self.methods[name]
    if not method then
        error('Unknown attribute: ' .. name)
    end
    return method.getMin(self)
end

---@param name string
---@return number
function Instance:getMax(name)
    local method = self.methods[name]
    if not method then
        error('Unknown attribute: ' .. name)
    end
    return method.getMax(self)
end

---@class Attribute.Modifier
---@field instance Attribute.Instance
---@field name string
---@field value number
local Modifier = Class 'Attribute.Modifier'

---创建一个属性增量持有物，撤销（remove）时自动扣回
---@param name string
---@param value number
---@return Attribute.Modifier
function Instance:modifier(name, value)
    self:add(name, value)
    return New 'Attribute.Modifier' (self, name, value)
end

---@package
---@param instance Attribute.Instance
---@param name string
---@param value number
function Modifier:__init(instance, name, value)
    self.instance = instance
    self.name = name
    self.value = value
end

---更新持有物的值，按差值增量调整
---@param value number
function Modifier:update(value)
    if not IsValid(self) then
        return
    end
    local delta = value - self.value
    if delta == 0 then
        return
    end
    self.value = value
    self.instance:add(self.name, delta)
end

---撤销这个持有物，把增量扣回
function Modifier:remove()
    Delete(self)
end

---@package
function Modifier:__del()
    self.instance:add(self.name, -self.value)
end

---@package
Instance.eventID = 0

---@package
Instance.needOrderEvents = false

---@param name string
---@param callback Attribute.EventCallback
---@return function
function Instance:event(name, callback)
    local events = self.events
    if not events then
        events = {}
        self.events = events
    end

    self.eventID = self.eventID + 1
    local id = self.eventID

    local oldValue = self:get(name)
    local proxy = function ()
        local newValue = self:get(name)
        if newValue == oldValue then
            return
        end
        callback(self, newValue, oldValue)
        oldValue = newValue
    end

    events[#events+1] = { id, proxy }
    local firstTry = #events

    local requires = self.system.require[name]
    local attention = self.attention
    if not attention then
        attention = {}
        self.attention = attention
    end

    for _, attr in ipairs(requires) do
        attention[attr] = (attention[attr] or 0) + 1
    end

    local disposed
    return function ()
        if disposed then
            return
        end
        disposed = true

        if events[firstTry] and events[firstTry][2] == proxy then
            events[firstTry] = events[#events]
            events[#events] = nil
        else
            for i = 1, #events do
                if events[i][2] == proxy then
                    events[i] = events[#events]
                    events[#events] = nil
                    break
                end
            end
        end

        if #events == 0 then
            self.events = nil
            self.attention = nil
        else
            self.needOrderEvents = true
            for _, attr in ipairs(requires) do
                attention[attr] = attention[attr] - 1
                if attention[attr] <= 0 then
                    attention[attr] = nil
                end
            end
        end
    end
end

---@return Attribute.System
function API.create()
    return New 'Attribute.System' ()
end

---@package
---@param system Attribute.System
---@param name string
---@return Attribute.Define
function API.createDefine(system, name)
    return New 'Attribute.Define' (system, name)
end

---@package
---@param system Attribute.System
---@param customData? any
---@return Attribute.Instance
function API.createInstance(system, customData)
    return New 'Attribute.Instance' (system, customData)
end

return API
