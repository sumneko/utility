-- 计时与错误处理都由外部接入：`setSleepWaker` / `setTimer` / `setErrorHandler`

---@class Task : GCHost # 可等待的任务：驱动协程、交出结果、叫醒等待者
---@field context table # 任务上下文
---@field resolved boolean # 结果是否已经定下
---@field result? any # 结果
---@field err? any # 失败
---@field private thread? thread # 这个任务的协程（一个任务只驱动一次）
---@field private awaitings fun(result: any, err: any)[] # 正在等它的那些协程
local M = Class 'Task'

Extends('Task', 'GCHost')

---@class Task.API
local API = {}

API.CLOSED   = 'closed'
API.CANCELED = 'canceled'
API.TIMEOUT  = 'timeout'

--- 错误处理器：执行体里报的错（错误值）、协程里逃出来的错（带堆栈的字符串）都走这里
---@type fun(err: any)
local errorHandler = function () end

--- 定时唤醒器：由使用方接上自己的计时器（见 `API.setSleepWaker`）
---@type fun(time: number, callback: fun())?
local waker

--- 定时器：由使用方接上自己的实现（见 `API.setTimer`）；返回的东西要随任务一起被收掉
---@type fun(time: number, callback: fun()): table | function
local timer

---@param co thread
local function presume(co, ...)
    local suc, err = coroutine.resume(co, ...)
    if not suc then
        errorHandler(debug.traceback(co, err))
        coroutine.close(co)
    end
end

---@param context? table
function M:__init(context)
    self.context   = context or {}
    self.resolved  = false
    self.awaitings = {}
end

--- 收口：定结果 → 叫回调 → 叫醒等它的人 → 收掉自己的执行体（只有 `Delete` 会走到这里）
---@private
function M:__del()
    self:reject(API.CLOSED)
    if self.err == nil then
        if self._onResolved then
            self._onResolved(self.result)
        end
        if self._onResolveds then
            for _, cb in ipairs(self._onResolveds) do
                cb(self.result)
            end
        end
    else
        if self._onRejected then
            self._onRejected(self.err)
        end
        if self._onRejecteds then
            for _, cb in ipairs(self._onRejecteds) do
                cb(self.err)
            end
        end
    end
    self:resolveAwaitings()

    local co = self.thread
    if not co then
        return
    end
    if co == coroutine.running() then
        -- 自己就是那个执行体：交给下一个调度再关（当场关会把这一帧后面的一起丢掉）
        API.wake(function ()
            coroutine.close(co)
        end)
    elseif coroutine.status(co) == 'suspended' then
        coroutine.close(co)
    end
end

--- 以「关闭」收尾（由 to-be-closed 变量关闭时触发）
---@param err? any
function M:__close(err)
    self:cancel(err or API.CLOSED)
end

---@param callback fun(result: any)
---@return Task
function M:onResolved(callback)
    if self._onResolved then
        if self._onResolveds then
            self._onResolveds[#self._onResolveds + 1] = callback
        else
            self._onResolveds = { callback }
        end
    else
        self._onResolved = callback
    end
    if self.resolved then
        callback(self.result)
    end
    return self
end

---@param callback fun(err: any)
---@return Task
function M:onRejected(callback)
    if self._onRejected then
        if self._onRejecteds then
            self._onRejecteds[#self._onRejecteds + 1] = callback
        else
            self._onRejecteds = { callback }
        end
    else
        self._onRejected = callback
    end
    if self.resolved and self.err then
        callback(self.err)
    end
    return self
end

--- 完成这次任务：把结果记下来；没人替它收尾的就当场收口（见 `deleteIfOrphan`）
---@param result? any
function M:resolve(result)
    if self.resolved then
        return
    end
    self.resolved = true
    self.result   = result
    self:deleteIfOrphan()
end

--- 让这次任务失败：同上，把原因记下来
---@param err any
function M:reject(err)
    if self.resolved then
        return
    end
    self.resolved = true
    self.err      = err
    self:deleteIfOrphan()
end

--- 没有执行体的任务（建出来直接交给别人等的那种）没人会替它收口：结果一定就当场收掉
--- 有执行体的那些由执行体跑完自己收口（`executeSync` / `executeAsync` 的收尾）
---@private
function M:deleteIfOrphan()
    if self.thread then
        return
    end
    if not IsValid(self) then
        return
    end
    Delete(self)
end

--- 停掉这次任务：优先级最高（结果已经定过也强行改成「取消」），当场收口；已经删除过（收口过）就不再动
---@param err? any
function M:cancel(err)
    if not IsValid(self) then
        return
    end
    self.resolved = true
    self.result   = nil
    self.err      = err or API.CANCELED
    Delete(self)
    if self.thread == coroutine.running() then
        -- 自己就是那个执行体：收口时已登记「下一笔关掉它」，就此让出（不会再被唤醒）
        if coroutine.isyieldable() then
            coroutine.yield()
        end
    end
end

--- 到点还没结完就以「超时」停掉
---@param timeout number
function M:setTimeout(timeout)
    if not timer then
        error('需要先使用 setTimer 设置定时器')
    end
    self:bindGC(timer(timeout, function ()
        self:cancel(API.TIMEOUT)
    end))
end

---@private
function M:resolveAwaitings()
    local result, err = self.result, self.err
    for _, resume in ipairs(self.awaitings) do
        -- 不内联恢复：登记到下一笔调度，C 栈深度与逻辑深度脱钩（见 architecture.md 第 12 节）
        API.wake(function ()
            resume(result, err)
        end)
    end
end

---@type table<thread, Task>
local taskMap = setmetatable({}, { __mode = 'k' })

--- 起一个协程立即跑这次任务；跑完自动完成（执行体的返回值就是结果），报错记成失败
---@param func fun(task: Task): any
---@return Task
function M:executeSync(func)
    self.parent = coroutine.running()

    ---@async
    API.call(function ()
        self.thread = coroutine.running()
        taskMap[self.thread] = self
        local ok, result = xpcall(func, function (err)
            errorHandler(err)
            self:reject(err)
        end, self)
        if ok then
            self:resolve(result)
        end
        Delete(self)
    end)

    return self
end

--- 起一个协程准备这次任务；跑完自动完成（执行体的返回值就是结果），报错记成失败
--- 会在当前协程让出后才会开始跑，或者用 `await` 来跑。
---@param func fun(task: Task): any
---@return Task
function M:executeAsync(func)
    self.parent = coroutine.running()

    ---@async
    API.call(function ()
        self.thread = coroutine.running()
        taskMap[self.thread] = self
        self:delay()
        local ok, result = xpcall(func, function (err)
            errorHandler(err)
            self:reject(err)
        end, self)
        if ok then
            self:resolve(result)
        end
        Delete(self)
    end)

    return self
end

--- 让出一个调度
---@async
function M:delay()
    if coroutine.isyieldable() then
        API.sleep(0)
    end
end

--- 等它结完
---@async
---@return any # 结果
---@return any # 失败
function M:await()
    if self.resolved then
        return self.result, self.err
    end
    return API.yield(function (resume)
        self.awaitings[#self.awaitings+1] = resume
    end)
end

-- ── 协程调度 ──────────────────────────────────────────────

-- 当前协程休眠一会儿
---@async
---@param time number
function API.sleep(time)
    if not waker then
        error('需要先使用 setSleepWaker 设置唤醒器')
    end
    if not coroutine.isyieldable() then
        errorHandler(debug.traceback('当前协程无法让出！'))
        return
    end
    local co = coroutine.running()
    waker(time, function ()
        if coroutine.status(co) ~= 'suspended' then
            return
        end
        presume(co)
    end)
    coroutine.yield()
end

-- 当前协程让出
---@async
---@param callback fun(resume: fun(...)) # 当前协程让出，直到 resume 被调用。调用 resume 传入的参数将作为当前协程的返回值。
---@return ...
function API.yield(callback)
    local co = coroutine.running()
    local resolved, yielded, fastResults
    local function resume(...)
        if resolved then
            return
        end
        resolved = true
        if yielded then
            if coroutine.status(co) ~= 'suspended' then
                return
            end
            presume(co, ...)
        else
            fastResults = table.pack(...)
        end
    end
    callback(resume)
    if resolved then
        return table.unpack(fastResults, 1, fastResults.n)
    else
        yielded = true
        return coroutine.yield()
    end
end

-- 起一个协程立即跑起来（跑出错的进错误处理器）
---@param callback async fun()
---@return thread
function API.call(callback)
    local co = coroutine.create(callback)
    presume(co)
    return co
end

-- 把一笔回调登记到下一个调度（不让当前协程让出）
---@param callback fun()
function API.wake(callback)
    if not waker then
        error('需要先使用 setSleepWaker 设置唤醒器')
    end
    waker(0, callback)
end

-- 当前协程等待多个异步函数执行完毕
---@async
---@param callbacks (async fun())[] # 若干路（各自的返回值就是它这一路的结果）
---@return [boolean, ...][] # 每路的 `xpcall` 结果
function API.waitAll(callbacks)
    local cur = coroutine.running()
    local cos = {}
    local results = {}
    local count = #callbacks
    for i = 1, count do
        local callback = callbacks[i]
        local co = coroutine.create(function ()
            results[i] = { xpcall(callback, errorHandler) }
            count = count - 1
            if count == 0 and coroutine.status(cur) == 'suspended' then
                presume(cur)
            end
        end)
        cos[i] = co
    end
    for i = 1, count do
        local co = cos[i]
        presume(co)
    end
    if count > 0 then
        coroutine.yield()
    end
    return results
end

--- 当前协程并发跑多个异步函数，返回**最先结束的那一路**（报错也算结束；其余各跑各的，这里**不管**它们）
---@async
---@param callbacks (async fun(): any)[] # 若干路（各自的返回值就是它这一路的结果）
---@return integer # 先结束的那条路的编号
---@return [boolean, ...][] # 每路的 `xpcall` 结果
function API.raceAsync(callbacks)
    local cur = coroutine.running()
    local count = #callbacks
    ---@type thread[]
    local cos = {}
    ---@type integer?
    local winner = nil
    local results = {}

    for i = 1, count do
        local callback = callbacks[i]
        local co = coroutine.create(function ()
            results[i] = { xpcall(callback, errorHandler) }
            if winner == nil then
                winner = i
                if coroutine.status(cur) == 'suspended' then
                    presume(cur)
                end
            end
        end)
        cos[i] = co
    end
    for i = 1, count do
        local co = cos[i]
        presume(co)
    end
    if not winner then
        coroutine.yield()
    end
    ---@cast winner -?
    return winner, results
end

--- 当前协程并发跑多个异步函数，返回**最先成功的那一路**（报错不算成功；其余各跑各的，这里**不管**它们）
---@async
---@param callbacks (async fun(): any)[] # 若干路（各自的返回值就是它这一路的结果）
---@return integer # 先成功的那条路的编号
---@return [boolean, ...][] # 每路的 `xpcall` 结果
function API.anyAsync(callbacks)
    local cur = coroutine.running()
    local count = #callbacks
    ---@type thread[]
    local cos = {}
    ---@type integer?
    local winner = nil
    local results = {}

    for i = 1, count do
        local callback = callbacks[i]
        local co = coroutine.create(function ()
            results[i] = { xpcall(callback, errorHandler) }
            if results[i][1] and winner == nil then
                winner = i
                if coroutine.status(cur) == 'suspended' then
                    presume(cur)
                end
            end
        end)
        cos[i] = co
    end
    for i = 1, count do
        local co = cos[i]
        presume(co)
    end
    if not winner then
        coroutine.yield()
    end
    ---@cast winner -?
    return winner, results
end

-- 设置唤醒器
---@param f fun(time: number, callback: fun()) # 需要传入一个计时器实现函数。当时间到达时，实现函数需要调用 callback。
function API.setSleepWaker(f)
    waker = f
end

-- 设置定时器
---@param f fun(time: number, callback: fun()): table | function # 时间到达时调用 callback；返回的东西要能 `Delete`（任务收口时用它取消）
function API.setTimer(f)
    timer = f
end

--- 一次 race 的赢家
---@class Task.RaceWinner
---@field win integer # 赢家编号
---@field task Task

--- 并发跑多路，**谁先结完算谁赢、其余当场取消**（取消会连带收掉挂在它们下面的结算）
---@async
---@param branches (fun(task: Task): any)[] # 各路（各自同步风格地写；要用自己的 task 就收参数）
---@return Task.RaceWinner # 赢家（一路都没结完 = nil）
function API.race(branches)
    local count = #branches
    ---@type Task[]
    local tasks = {}

    for i = 1, count do
        tasks[i] = API.create():executeAsync(branches[i])
    end

    local thunks = {}
    for i = 1, count do
        local task = tasks[i]
        thunks[i] = function ()
            task:await()
        end
    end

    local win = API.raceAsync(thunks)

    -- 输家当场取消：连带收掉挂在它下面的结算
    for i = 1, count do
        if i ~= win then
            tasks[i]:cancel()
        end
    end

    local winner = {
        win = win,
        task = tasks[win],
    }

    return winner
end

--- 并发跑多路，**第一个成功算赢、报错的不算赢**（等别的路；全失败给 nil），其余当场取消
---@async
---@param tasks Task[] # 各路（已经起好的任务）
---@return Task.RaceWinner? # 赢家（一路都没成功 = nil）
function API.anyTask(tasks)
    local count = #tasks

    local win = API.yield(function (resume)
        local alive = count
        for i = 1, count do
            tasks[i]
                : onResolved(function ()
                    resume(i)
                end)
                : onRejected(function ()
                    -- 报错的不算赢；都倒下了才收工
                    alive = alive - 1
                    if alive == 0 then
                        resume(nil)
                    end
                end)
        end
    end)

    if not win then
        return nil
    end

    for i = 1, count do
        if i ~= win then
            tasks[i]:cancel()
        end
    end

    return {
        win = win,
        task = tasks[win],
    }
end

--- 并发跑多路，**第一个成功算赢、报错的不算赢**（等别的路；全失败给 nil），其余当场取消
---@async
---@param branches (fun(task: Task): any)[] # 各路（各自同步风格地写；要用自己的 task 就收参数）
---@return Task.RaceWinner? # 赢家（一路都没成功 = nil）
function API.any(branches)
    local count = #branches
    ---@type Task[]
    local tasks = {}

    local win = API.yield(function (resume)
        local alive = count
        for i = 1, count do
            tasks[i] = API.create()
                : onResolved(function ()
                    resume(i)
                end)
                : onRejected(function ()
                    -- 报错的不算赢；都倒下了才收工
                    alive = alive - 1
                    if alive == 0 then
                        resume(nil)
                    end
                end)
                : executeAsync(branches[i])
        end
    end)

    if not win then
        return nil
    end

    for i = 1, count do
        if i ~= win then
            tasks[i]:cancel()
        end
    end

    return {
        win = win,
        task = tasks[win],
    }
end

--- 设置全局错误处理器（协程里逃出来的错、任务自动失败前都会先调它）
---@param handler? fun(err: any): any
function API.setErrorHandler(handler)
    errorHandler = handler or function () end
end

---@param context? table
---@return Task
function API.create(context)
    return New 'Task' (context)
end

---@return Task? # 当前协程属于哪个任务
function API.getCurrentTask()
    return taskMap[coroutine.running()]
end

return API
