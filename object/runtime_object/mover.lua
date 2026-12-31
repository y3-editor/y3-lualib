---@diagnostic disable: undefined-field
---@class Mover
---@field handle py.Mover
---@overload fun(handle: py.Mover): self
local M = Class 'Mover'

---@class Mover: Storage
Extends('Mover', 'Storage')
---@class Mover: GCHost
Extends('Mover', 'GCHost')

---@param handle py.Mover
---@return Mover
function M:__init(handle)
    self.handle = handle
    return self
end

function M:__del()
    GameAPI.remove_mover(self.handle)
end

---@param py_mover py.Mover
---@return Mover
function M.get_by_handle(py_mover)
    return New 'Mover' (py_mover)
end

y3.py_converter.register_py_to_lua('py.Mover', M.get_by_handle)
y3.py_converter.register_lua_to_py('py.Mover', function (lua_value)
    return lua_value.handle
end)

---@class Mover.CreateData.Base
---@field on_hit? fun(self: Mover, unit: Unit) # 碰撞单位回调 (特效不支持碰撞单位)
---@field on_block? fun(self: Mover) # 碰撞地形回调 (特效不支持碰撞地形)
---@field on_finish? fun(self: Mover) # 运动结束回调
---@field on_break? fun(self: Mover) # 运动打断回调
---@field on_remove? fun(self: Mover) # 运动移除回调
---@field hit_type? integer # 碰撞类型 0： 敌人；1： 盟友；2： 全部
---@field hit_radius? number # 碰撞范围
---@field hit_same? boolean # 能否重复碰撞同一单位
---@field hit_interval? number # 碰撞同一个单位的间隔
---@field terrain_block? boolean # 是否会被地形阻挡
---@field block_interval? number # 触发地形阻挡事件的间隔
---@field priority? integer # 优先级
---@field absolute_height? boolean # 是否使用绝对高度
---@field face_angle? boolean # 是否始终面向运动方向
---@field ability? Ability # 关联技能
---@field unit? Unit # 关联单位
---@field auto_pitch? boolean # 是否自动调整俯仰角，默认为 `true`

---@class Mover.CreateData.Line: Mover.CreateData.Base
---@field angle number # 运动方向
---@field distance number # 运动距离
---@field speed number # 初始速度
---@field acceleration? number # 加速度
---@field max_speed? number # 最大速度
---@field min_speed? number # 最小速度
---@field init_height? number # 初始高度
---@field fin_height? number # 终点高度
---@field parabola_height? number # 抛物线顶点高度

---@class Mover.CreateData.Target: Mover.CreateData.Base
---@field target Unit|Destructible|Item # 追踪目标
---@field speed number # 初始速度
---@field target_distance number # 撞击目标的距离
---@field acceleration? number # 加速度
---@field max_speed? number # 最大速度
---@field min_speed? number # 最小速度
---@field height? number # 初始高度
---@field parabola_height? number # 抛物线顶点高度
---@field bind_point? string # 绑定点
---@field init_angle? number # 初始角度
---@field rotate_time? number # 过渡时间
---@field missing_distance? number #目标丢失距离
---@field miss_when_target_destroy? boolean #目标销毁时丢失目标
---@field on_miss? fun(self: Mover) #目标丢失时回调
---@field init_max_rotate_angle? number #初始角速度

---@class Mover.CreateData.Curve: Mover.CreateData.Base
---@field angle number # 运动方向
---@field distance number # 运动距离
---@field speed number # 初始速度
---@field path (Point|py.FixedVec2)[] # 路径点
---@field acceleration? number # 加速度
---@field max_speed? number # 最大速度
---@field min_speed? number # 最小速度
---@field init_height? number # 初始高度
---@field fin_height? number # 终点高度

---@class Mover.CreateData.Round: Mover.CreateData.Base
---@field target Unit|Point # 环绕目标
---@field radius? number # 环绕半径
---@field angle_speed? number # 环绕速度
---@field init_angle? number # 初始角度
---@field clock_wise? boolean # 是否顺时针
---@field round_time? number # 环绕时间
---@field radius_speed? number # 半径变化速度
---@field lifting_speed? number # 提升速度
---@field height? number # 环绕高度
---@field target_point? Point # 目标点

---@private
---@param mover_unit Unit | Projectile | Particle
---@param mover_data Mover.CreateData.Base
---@return fun(mover: Mover) # update mover
---@return fun()? # on_hit
---@return fun()? # on_block
---@return fun()? # on_finish
---@return fun()? # on_break
---@return fun()  # on_remove
---@return fun()? # on_miss
function M.wrap_callbacks(mover_unit, mover_data)
    ---@type Mover
    local mover

    ---@param m Mover
    local function update_mover(m)
        mover = m
    end

    local on_hit
    if mover_data.on_hit and mover_unit.type ~= 'particle' then
        on_hit = function ()
            local py_unit = GameAPI.get_mover_collide_unit()
            local unit = y3.unit.get_by_handle(py_unit)
            local callback = mover_data.on_hit
            if callback and unit then xpcall(callback, log.error, mover, unit) end
        end
    end

    local on_block
    if mover_data.on_block and mover_unit.type ~= 'particle' then
        on_block = function ()
            local callback = mover_data.on_block
            if callback then xpcall(callback, log.error, mover) end
        end
    end

    local on_finish
    if mover_data.on_finish then
        on_finish = function ()
            local callback = mover_data.on_finish
            if callback then xpcall(callback, log.error, mover) end
        end
    end

    local on_break
    if mover_data.on_break then
        on_break = function ()
            local callback = mover_data.on_break
            if callback then xpcall(callback, log.error, mover) end
        end
    end

    -- TODO 目前没有运动移除的全局事件，因此在每个运动的移除回调中析构自己
    local on_remove = function ()
        Delete(mover)
        if mover_data.on_remove then
            xpcall(mover_data.on_remove, log.error, mover)
        end
    end

    ---@cast mover_data Mover.CreateData.Target 
    local on_miss
    if mover_data.on_miss then
        local miss_func = mover_data.on_miss
        on_miss = function (_)
            xpcall(miss_func, log.error, mover)
        end
    end

    return update_mover, on_hit, on_block, on_finish, on_break, on_remove, on_miss
end

---@private
---@param mover_data Mover.CreateData.Base
---@return fun(mover: Mover) # update mover
function M.wrap_internal_callbacks(mover_data)
    ---@type Mover
    local mover

    ---@param m Mover
    local function update_mover(m)
        mover = m
    end

    ---@type fun(mover: py.Mover, unit: py.Unit?)?
    if mover_data.on_hit then
        -- 引擎直接引用 mover_data，调用 on_hit 时只传单位 ID。
        -- 先保存业务回调，再原地包装，让业务层收到 Mover 和 Unit 对象。
        local hit_func = mover_data.on_hit
        ---@param unit_id py.UnitID
        ---@diagnostic disable-next-line: type-assign-mismatch
        mover_data.on_hit = function (unit_id)
            -- local py_unit = GameAPI.get_mover_collide_unit()
            local unit = y3.unit.get_by_id(unit_id)
            if unit then xpcall(hit_func, log.error, mover, unit) end
        end
    end

    if mover_data.on_block then
        local block_func = mover_data.on_block
        mover_data.on_block = function ()
            xpcall(block_func, log.error, mover)
        end
    end

    if mover_data.on_finish then
        local finish_func = mover_data.on_finish
        mover_data.on_finish = function ()
            xpcall(finish_func, log.error, mover)
        end
    end

    if mover_data.on_break then
        local break_func = mover_data.on_break
        mover_data.on_break = function ()
            xpcall(break_func, log.error, mover)
        end
    end

    -- TODO 目前没有运动移除的全局事件，因此在每个运动的移除回调中析构自己

    local remove_func = mover_data.on_remove
    mover_data.on_remove = function ()
        Delete(mover)
        if remove_func then
            xpcall(remove_func, log.error, mover)
        end
    end

    ---@cast mover_data Mover.CreateData.Target 
    if mover_data.on_miss then
        local miss_func = mover_data.on_miss
        mover_data.on_miss = function ()
            -- local py_unit = GameAPI.get_mover_collide_unit()
            xpcall(miss_func, log.error, mover)
        end
    end

    return update_mover
end

---@private
---@param builder py.MoverBaseBuilder
---@param args Mover.CreateData.Base
function M.wrap_base_args(builder, args)
    builder.set_collision_type          (args.hit_type or 0)
    builder.set_collision_radius        (Fix32(args.hit_radius or 0.0))
    builder.set_is_face_angle           (args.face_angle or false)
    builder.set_is_multi_collision      (args.hit_same or false)
    builder.set_unit_collide_interval   (Fix32(args.hit_interval or 0.0))
    builder.set_terrain_block           (args.terrain_block or false)
    builder.set_terrain_collide_interval(Fix32(args.block_interval or 0.0))
    builder.set_priority                (args.priority or 1)
    builder.set_is_absolute_height      (args.absolute_height or false)
    builder.dict['is_open_auto_pitch']  = y3.util.default(args.auto_pitch, true)
    --builder.set_related_unit            (args.unit and args.unit.handle or nil)
    --builder.set_related_ability         (args.ability and args.ability.handle or nil)
end

---@private
---@param args Mover.CreateData.Line
---@return table
function M.wrap_line_args(args)
    local builder = StraightMoverArgs()
    M.wrap_base_args(builder, args)
    builder.set_angle              (Fix32(args.angle))
    builder.set_max_dist           (Fix32(args.distance))
    builder.set_init_velocity      (Fix32(args.speed))
    builder.set_acceleration       (Fix32(args.acceleration or 0.0))
    builder.set_max_velocity       (Fix32(args.max_speed or 99999.0))
    builder.set_min_velocity       (Fix32(args.min_speed or 0.0))
    builder.set_init_height        (Fix32(args.init_height or 0.0))
    builder.set_fin_height         (Fix32(args.fin_height or 0.0))
    builder.set_parabola_height    (Fix32(args.parabola_height or 0.0))
    builder.set_is_parabola_height (args.parabola_height ~= nil)
    builder.set_is_open_init_height(args.init_height ~= nil)
    builder.set_is_open_fin_height (args.fin_height ~= nil)

    return builder
end

---@private
---@param args Mover.CreateData.Target
---@return table
function M.wrap_target_args(args)
    local builder = ChasingMoverArgs()
    M.wrap_base_args(builder, args)
    builder.set_stop_distance_to_target(Fix32(args.target_distance or 0.0))
    builder.set_init_velocity          (Fix32(args.speed))
    builder.set_acceleration           (Fix32(args.acceleration or 0.0))
    builder.set_max_velocity           (Fix32(args.max_speed or 99999.0))
    builder.set_min_velocity           (Fix32(args.min_speed or 0.0))
    builder.set_init_height            (Fix32(args.height or 0.0))
    builder.set_bind_point             (args.bind_point or '')
    builder.set_is_open_init_height    (args.height ~= nil)
    builder.set_is_parabola_height     (args.parabola_height ~= nil)
    builder.set_parabola_height        (Fix32(args.parabola_height or 0.0))
    builder.set_is_open_bind_point     (args.bind_point ~= nil)
    builder.set_target_unit_id         (args.target:get_id())
    builder.dict['init_angle']         = (Fix32(args.init_angle or 0.0))
    builder.dict['rotate_time']        = (Fix32(args.rotate_time or 0.0))
    builder.dict['is_open_init_angle'] = (args.init_angle ~= nil)
    builder.dict["target_miss_distance"] = (Fix32(args.missing_distance or 99999999))
    builder.dict["target_miss_when_target_destroy"] =  y3.util.default(args.miss_when_target_destroy, false)
    builder.dict["target_miss_event"] = args.on_miss
    builder.dict["init_max_rotate_angle"] = (Fix32(args.init_max_rotate_angle or 180.0))
    return builder
end

---@private
---@param args Mover.CreateData.Curve
---@return table
function M.wrap_curve_args(args)
    ---@param lua_object Point | py.FixedVec2
    ---@return py.FixedVec2
    ---@type py.CurvedPath
    local path = y3.helper.pack_list(args.path, function (lua_object)
        if type(lua_object) == 'userdata' then
            return lua_object
        end
        ---@cast lua_object Point
        return Fix32Vec2(lua_object:get_x(), lua_object:get_y())
    end)

    local builder = CurvedMoverArgs()
    M.wrap_base_args(builder, args)
    builder.set_angle              (Fix32(args.angle))
    builder.set_max_dist           (Fix32(args.distance))
    builder.set_init_velocity      (Fix32(args.speed))
    builder.set_acceleration       (Fix32(args.acceleration or 0.0))
    builder.set_path               (path)
    builder.set_max_velocity       (Fix32(args.max_speed or 99999.0))
    builder.set_min_velocity       (Fix32(args.min_speed or 0.0))
    builder.set_init_height        (Fix32(args.init_height or 0.0))
    builder.set_fin_height         (Fix32(args.fin_height or 0.0))
    if builder.set_is_open_init_height then
        builder.set_is_open_init_height(args.init_height ~= nil)
    end
    if builder.set_is_open_fin_height then
        builder.set_is_open_fin_height(args.fin_height ~= nil)
    end
    return builder
end

---@private
---@param args Mover.CreateData.Round
---@return table
function M.wrap_round_args(args)
    local target = args.target
    local builder = RoundMoverArgs()
    M.wrap_base_args(builder, args)
    if target.type == 'unit' then
        ---@cast target Unit
        builder.set_is_to_unit(true)
        builder.set_target_unit_id(target:get_id())
    else
        ---@cast target Point
        builder.set_is_to_unit(false)
        -- TODO 见问题2
        ---@diagnostic disable-next-line: param-type-mismatch
        local x, y = target:get_x(), target:get_y()
        builder.set_target_pos(Fix32Vec2(x / 100.0, y / 100.0))
    end
    builder.set_circle_radius          (Fix32(args.radius or 0.0))
    builder.set_angle_velocity         (Fix32(args.angle_speed or 0.0))
    builder.set_init_angle             (Fix32(args.init_angle or 0.0))
    builder.set_counterclockwise       (args.clock_wise == false and 1 or 0)
    builder.set_round_time             (Fix32(args.round_time or 0))
    builder.set_centrifugal_velocity   (Fix32(args.radius_speed or 0.0))
    builder.set_lifting_velocity       (Fix32(args.lifting_speed or 0.0))
    -- hack
    -- 这都能被我找出来，真是太🐮🍺🌶
    builder.dict['init_height']        = (Fix32(args.height or 0.0))
    builder.dict['is_open_bind_point'] = (args.height ~= nil)

    return builder
end

---@private
---@param mover_data Mover.CreateData.Base
function M:init(mover_data)
    if mover_data.ability then
        GameAPI.set_mover_relate_ability(self.handle, mover_data.ability.handle)
    end
end

-- 打断运动器
function M:stop()
    GameAPI.break_mover(self.handle)
end

-- 移除运动器
function M:remove()
    Delete(self)
end

local DUMMY_FUNCTION = function() end

--todo 引擎的cpp接口很久没更新了，是该更一波了...

---@param mover_unit Unit|Projectile|Particle
---@param mover_data Mover.CreateData.Line
---@return Mover
function M.mover_line(mover_unit, mover_data)
    assert(mover_data.speed,    '缺少字段：speed')
    assert(mover_data.angle,    '缺少字段：angle')
    assert(mover_data.distance, '缺少字段：distance')
    if y3.config.mover.enable_internal_regist and mover_unit.type ~= 'particle' then
        --todo 补全一下CreateMoverComponent和MoverSystem的meta
        local update_mover = M.wrap_internal_callbacks(mover_data)
        local comp = CreateMoverComponent.create_line_mover(mover_data)
        local py_mover = MoverSystem():create_mover(mover_unit.handle, comp)
        local mover = M.get_by_handle(py_mover)
        update_mover(mover)
        return mover
    else
        local update_mover, on_hit, on_block, on_finish, on_break, on_remove = M.wrap_callbacks(mover_unit, mover_data)
        local wrapped_args = M.wrap_line_args(mover_data)
        wrapped_args.dict["owner_entity"] = mover_unit.handle
        wrapped_args.dict["owner_type"] = mover_unit:get_type()
        local py_mover = GameAPI.create_mover(
            wrapped_args.dict,
            'StraightMover',
            on_hit    or DUMMY_FUNCTION,
            on_finish or DUMMY_FUNCTION,
            on_block  or DUMMY_FUNCTION,
            on_break  or DUMMY_FUNCTION,
            on_remove or DUMMY_FUNCTION
        )
        local mover = M.get_by_handle(py_mover)
        update_mover(mover)
        mover:init(mover_data)
        return mover
    end
end

---@param mover_unit Unit|Projectile|Particle
---@param mover_data Mover.CreateData.Target
---@return Mover
function M.mover_target(mover_unit, mover_data)
    assert(mover_data.speed,        '缺少字段：speed')
    assert(mover_data.target_distance, '缺少字段：target_distance')
    assert(mover_data.target,       '缺少字段：target')
    if y3.config.mover.enable_internal_regist and mover_unit.type ~= 'particle' then
        --todo 补全一下CreateMoverComponent和MoverSystem的meta
        local update_mover = M.wrap_internal_callbacks(mover_data)
        local comp = CreateMoverComponent.create_chasing_mover(mover_data)
        local py_mover = MoverSystem():create_mover(mover_unit.handle, comp)
        local mover = M.get_by_handle(py_mover)
        update_mover(mover)
        return mover
    else
        local update_mover, on_hit, on_block, on_finish, on_break, on_remove, on_miss = M.wrap_callbacks(mover_unit, mover_data)
        if on_miss then
            mover_data.on_miss = on_miss
        end
        local wrapped_args = M.wrap_target_args(mover_data)
        wrapped_args.dict["owner_entity"] = mover_unit.handle
        wrapped_args.dict["owner_type"] = mover_unit:get_type()
        local py_mover = GameAPI.create_mover(
            wrapped_args.dict,
            'ChasingMover',
            on_hit    or DUMMY_FUNCTION,
            on_finish or DUMMY_FUNCTION,
            on_block  or DUMMY_FUNCTION,
            on_break  or DUMMY_FUNCTION,
            on_remove or DUMMY_FUNCTION
        )
        local mover = M.get_by_handle(py_mover)
        update_mover(mover)
        mover:init(mover_data)
        return mover
    end
end

---@param mover_unit Unit|Projectile|Particle
---@param mover_data Mover.CreateData.Curve
---@return Mover
function M.mover_curve(mover_unit, mover_data)
    assert(mover_data.speed,    '缺少字段：speed')
    assert(mover_data.angle,    '缺少字段：angle')
    assert(mover_data.distance, '缺少字段：distance')
    if y3.config.mover.enable_internal_regist and mover_unit.type ~= 'particle' then
        --todo 补全一下CreateMoverComponent和MoverSystem的meta
        local update_mover = M.wrap_internal_callbacks(mover_data)
        local comp = CreateMoverComponent.create_curved_mover(mover_data)
        local py_mover = MoverSystem():create_mover(mover_unit.handle, comp)
        local mover = M.get_by_handle(py_mover)
        update_mover(mover)
        return mover
    else
        local update_mover, on_hit, on_block, on_finish, on_break, on_remove = M.wrap_callbacks(mover_unit, mover_data)
        local wrapped_args = M.wrap_curve_args(mover_data)
        wrapped_args.dict["owner_entity"] = mover_unit.handle
        wrapped_args.dict["owner_type"] = mover_unit:get_type()
        local py_mover = GameAPI.create_mover(
            wrapped_args.dict,
            'CurvedMover',
            on_hit    or DUMMY_FUNCTION,
            on_finish or DUMMY_FUNCTION,
            on_block  or DUMMY_FUNCTION,
            on_break  or DUMMY_FUNCTION,
            on_remove or DUMMY_FUNCTION
        )
        local mover = M.get_by_handle(py_mover)
        update_mover(mover)
        mover:init(mover_data)
        return mover
    end
end

---@param mover_unit Unit|Projectile|Particle
---@param mover_data Mover.CreateData.Round
---@return Mover
function M.mover_round(mover_unit, mover_data)
    assert(mover_data.target, '缺少字段：target')
    if y3.config.mover.enable_internal_regist and mover_unit.type ~= 'particle' then
        --todo 补全一下CreateMoverComponent和MoverSystem的meta
        local update_mover = M.wrap_internal_callbacks(mover_data)
        local comp = CreateMoverComponent.create_round_mover(mover_data)
        local py_mover = MoverSystem():create_mover(mover_unit.handle, comp)
        local mover = M.get_by_handle(py_mover)
        update_mover(mover)
        return mover
    else
        local update_mover, on_hit, on_block, on_finish, on_break, on_remove = M.wrap_callbacks(mover_unit, mover_data)
        local wrapped_args = M.wrap_round_args(mover_data)
        wrapped_args.dict["owner_entity"] = mover_unit.handle
        wrapped_args.dict["owner_type"] = mover_unit:get_type()
        local py_mover = GameAPI.create_mover(
            wrapped_args.dict,
            'RoundMover',
            on_hit    or DUMMY_FUNCTION,
            on_finish or DUMMY_FUNCTION,
            on_block  or DUMMY_FUNCTION,
            on_break  or DUMMY_FUNCTION,
            on_remove or DUMMY_FUNCTION
        )
        local mover = M.get_by_handle(py_mover)
        update_mover(mover)
        mover:init(mover_data)
        return mover
    end
end

---@class Unit
local Unit = Class 'Unit'

---@class Projectile
local Projectile = Class 'Projectile'

---@class Particle
local Particle = Class 'Particle'

---创建直线运动器
---@param mover_data Mover.CreateData.Line
---@return Mover
function Unit:mover_line(mover_data)
    local mover = M.mover_line(self, mover_data)
    return mover
end

---创建直线运动器
---@param mover_data Mover.CreateData.Line
---@return Mover
function Projectile:mover_line(mover_data)
    local mover = M.mover_line(self, mover_data)
    return mover
end

---创建直线运动器
---@param mover_data Mover.CreateData.Line
---@return Mover
function Particle:mover_line(mover_data)
    local mover = M.mover_line(self, mover_data)
    return mover
end

---创建追踪运动器
---@param mover_data Mover.CreateData.Target
---@return Mover
function Unit:mover_target(mover_data)
    local mover = M.mover_target(self, mover_data)
    return mover
end

---创建追踪运动器
---@param mover_data Mover.CreateData.Target
---@return Mover
function Projectile:mover_target(mover_data)
    local mover = M.mover_target(self, mover_data)
    return mover
end

---创建追踪运动器
---@param mover_data Mover.CreateData.Target
---@return Mover
function Particle:mover_target(mover_data)
    local mover = M.mover_target(self, mover_data)
    return mover
end

---创建曲线运动器
---@param mover_data Mover.CreateData.Curve
---@return Mover
function Unit:mover_curve(mover_data)
    local mover = M.mover_curve(self, mover_data)
    return mover
end

---创建曲线运动器
---@param mover_data Mover.CreateData.Curve
---@return Mover
function Projectile:mover_curve(mover_data)
    local mover = M.mover_curve(self, mover_data)
    return mover
end

---创建曲线运动器
---@param mover_data Mover.CreateData.Curve
---@return Mover
function Particle:mover_curve(mover_data)
    local mover = M.mover_curve(self, mover_data)
    return mover
end

---创建环绕运动器
---@param mover_data Mover.CreateData.Round
---@return Mover
function Unit:mover_round(mover_data)
    local mover = M.mover_round(self, mover_data)
    return mover
end

---创建环绕运动器
---@param mover_data Mover.CreateData.Round
---@return Mover
function Projectile:mover_round(mover_data)
    local mover = M.mover_round(self, mover_data)
    return mover
end

---创建环绕运动器
---@param mover_data Mover.CreateData.Round
---@return Mover
function Particle:mover_round(mover_data)
    local mover = M.mover_round(self, mover_data)
    return mover
end

---打断运动器
function Unit:break_mover()
    GameAPI.break_unit_mover(self.handle)
end

---移除运动器
function Unit:remove_mover()
    GameAPI.remove_unit_mover(self.handle)
end

---打断运动器
function Projectile:break_mover()
    -- TODO 见问题8
    ---@diagnostic disable-next-line: param-type-mismatch
    GameAPI.break_unit_mover(self.handle)
end

---移除运动器
function Projectile:remove_mover()
    -- TODO 见问题8
    ---@diagnostic disable-next-line: param-type-mismatch
    GameAPI.remove_unit_mover(self.handle)
end

return M
