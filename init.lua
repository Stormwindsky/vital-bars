-- SPDX-License-Identifier: MIT-0 OR 0BSD
-- Vital Bars mod for Luanti

local modname = minetest.get_current_modname()

-- Load core settings
local enable_thirst = minetest.settings:get_bool("vital_bars.enable_thirst", true)
local hunger_interval = tonumber(minetest.settings:get("vital_bars.hunger_tick")) or 45.0
local thirst_interval = tonumber(minetest.settings:get("vital_bars.thirst_tick")) or 30.0
local enable_damage = minetest.settings:get_bool("vital_bars.enable_damage", true)
local damage_interval = tonumber(minetest.settings:get("vital_bars.damage_tick")) or 4.0

-- Load exhaustion & native sprint settings
local exhaustion_threshold = tonumber(minetest.settings:get("vital_bars.exhaustion_threshold")) or 100.0
local sprint_exhaustion = tonumber(minetest.settings:get("vital_bars.sprint_exhaustion")) or 4.0
local dig_exhaustion = tonumber(minetest.settings:get("vital_bars.dig_exhaustion")) or 2.0
local enable_sprint = minetest.settings:get_bool("vital_bars.enable_sprint", true)
local sprint_speed = tonumber(minetest.settings:get("vital_bars.sprint_speed")) or 1.4
local sprint_min_stat = tonumber(minetest.settings:get("vital_bars.sprint_min_stat")) or 4

-- Load health regeneration settings
local enable_regen = minetest.settings:get_bool("vital_bars.enable_regen", true)
local regen_threshold = tonumber(minetest.settings:get("vital_bars.regen_threshold")) or 17
local regen_interval = tonumber(minetest.settings:get("vital_bars.regen_tick")) or 4.0
local regen_exhaustion = tonumber(minetest.settings:get("vital_bars.regen_exhaustion")) or 15.0
local regen_min_stat = tonumber(minetest.settings:get("vital_bars.regen_min_stat")) or 11

-- Load world water & HUD shake settings
local world_water_gain = tonumber(minetest.settings:get("vital_bars.world_water_gain")) or 6
local enable_hud_shake = minetest.settings:get_bool("vital_bars.enable_hud_shake", true)
local shake_threshold = tonumber(minetest.settings:get("vital_bars.shake_threshold")) or 6

local MAX_STAT = 20
local HUNGER_BASE_OFFSET = { x = -265, y = -115 }
local THIRST_BASE_OFFSET = { x = 25, y = -115 }

local player_huds = {}
local player_exhaustion = {}
local player_sprinting = {}
local player_drink_cooldown = {}
local shake_accum = 0

-- Default hydration values for drinks (extensible via API)
local drink_values = {
	["bucket:bucket_water"] = { gain = 10, replace_with = "bucket:bucket_empty" },
	["bucket:bucket_river_water"] = { gain = 10, replace_with = "bucket:bucket_empty" },
}

-- Water node names recognized for sneaking + left-clicking to drink directly
local world_water_nodes = {
	["default:water_source"] = true,
	["default:water_flowing"] = true,
	["default:river_water_source"] = true,
	["default:river_water_flowing"] = true,
}

-- Helper to play a sound with a subtle, natural pitch variation around 1.0
local function play_subtle_sfx(sound_name, player)
	if not player then return end
	local pitch = 0.96 + (math.random() * 0.08)
	minetest.sound_play({
		name = sound_name,
		gain = 0.85,
		pitch = pitch,
	}, {
		to_player = player:get_player_name(),
		ephemeral = true,
	}, true)
end

-- Build HUD texture variants directly from the full icon:
-- full icon -> half-dimmed / mid icon -> transparent empty icon
local function build_stat_textures(base_full_tex)
	local half_tex = base_full_tex .. "^[multiply:#707070"
	local empty_tex = base_full_tex .. "^[opacity:0"
	return base_full_tex, half_tex, empty_tex
end

-- Refresh statbar HUD using full, half-dimmed, and transparent empty states
local function refresh_stat_hud(player, hud_id, value, base_full_tex)
	if not player or not hud_id then return end
	local full_tex, half_tex, empty_tex = build_stat_textures(base_full_tex)

	local is_odd_half = (value % 2) == 1
	local bg_tex = empty_tex
	if value < MAX_STAT and is_odd_half then
		bg_tex = half_tex
	end

	player:hud_change(hud_id, "text", full_tex)
	player:hud_change(hud_id, "text2", bg_tex)
	player:hud_change(hud_id, "number", value)
end

-- Update shake offset for a single statbar when below threshold
local function update_bar_shake(player, hud_entry, base_offset, value, is_shaking_tick)
	if not player or not hud_entry then return end

	local should_shake = enable_hud_shake and (value <= shake_threshold)
	if not should_shake then
		if hud_entry.shaken then
			player:hud_change(hud_entry.id, "offset", { x = base_offset.x, y = base_offset.y })
			hud_entry.shaken = false
		end
		return
	end

	if is_shaking_tick then
		local amp = (value <= 0) and 2.5 or 1.5
		local dx = (math.random() * 2 - 1) * amp
		local dy = (math.random() * 2 - 1) * amp
		player:hud_change(hud_entry.id, "offset", {
			x = base_offset.x + dx,
			y = base_offset.y + dy,
		})
		hud_entry.shaken = true
	end
end

-- Check if the player is looking at a water node within reach (includes liquids)
local function get_pointed_water(player)
	local pos = player:get_pos()
	if not pos then return nil end

	local props = player:get_properties()
	local eye_height = (props and props.eye_height) or 1.625
	local eye_pos = { x = pos.x, y = pos.y + eye_height, z = pos.z }
	local dir = player:get_look_dir()
	local end_pos = {
		x = eye_pos.x + dir.x * 4.5,
		y = eye_pos.y + dir.y * 4.5,
		z = eye_pos.z + dir.z * 4.5,
	}

	local ray = minetest.raycast(eye_pos, end_pos, false, true)
	for hit in ray do
		if hit.type == "node" and hit.under then
			local node = minetest.get_node_or_nil(hit.under)
			if node and world_water_nodes[node.name] then
				return hit.under, node
			end
		end
	end
	return nil
end

-- Try drinking directly from world water when sneaking + left-clicking
local function try_drink_world_water(player)
	if not player or not player:is_player() then return false end
	if not enable_thirst then return false end

	local controls = player:get_player_control()
	if not controls or not controls.sneak or not controls.LMB then return false end

	local current_thirst = vital_bars.get_thirst(player)
	if current_thirst >= MAX_STAT then return false end

	local water_pos = get_pointed_water(player)
	if not water_pos then return false end

	vital_bars.set_thirst(player, current_thirst + world_water_gain)
	play_subtle_sfx("drink-sfx", player)
	return true
end

-- Public API table
vital_bars = {}

function vital_bars.register_drink(itemname, hydration_gain, replace_with)
	drink_values[itemname] = {
		gain = hydration_gain,
		replace_with = replace_with,
	}
end

function vital_bars.get_hunger(player)
	if not player then return 0 end
	return player:get_meta():get_int("vital_bars:hunger")
end

function vital_bars.set_hunger(player, value)
	if not player then return end
	local clamped = math.max(0, math.min(MAX_STAT, math.floor(value)))
	player:get_meta():set_int("vital_bars:hunger", clamped)
	local name = player:get_player_name()
	if player_huds[name] and player_huds[name].hunger then
		refresh_stat_hud(player, player_huds[name].hunger.id, clamped, "vital_bars_hunger_full.png")
		update_bar_shake(player, player_huds[name].hunger, HUNGER_BASE_OFFSET, clamped, true)
	end
end

function vital_bars.get_thirst(player)
	if not player or not enable_thirst then return MAX_STAT end
	return player:get_meta():get_int("vital_bars:thirst")
end

function vital_bars.set_thirst(player, value)
	if not player or not enable_thirst then return end
	local clamped = math.max(0, math.min(MAX_STAT, math.floor(value)))
	player:get_meta():set_int("vital_bars:thirst", clamped)
	local name = player:get_player_name()
	if player_huds[name] and player_huds[name].thirst then
		refresh_stat_hud(player, player_huds[name].thirst.id, clamped, "vital_bars_thirst_full.png")
		update_bar_shake(player, player_huds[name].thirst, THIRST_BASE_OFFSET, clamped, true)
	end
end

-- Drink from a registered water bucket / drink item using left-click (on_use)
local function handle_drink_use(itemstack, user, pointed_thing)
	if not user or not user:is_player() then return itemstack end
	if not enable_thirst then return itemstack end

	local controls = user:get_player_control()
	if controls and controls.sneak then
		if try_drink_world_water(user) then
			player_drink_cooldown[user:get_player_name()] = 0.45
			return itemstack
		end
	end

	local itemname = itemstack:get_name()
	local drink_def = drink_values[itemname]
	if not drink_def then return itemstack end

	local current_thirst = vital_bars.get_thirst(user)
	if current_thirst >= MAX_STAT then
		return itemstack
	end

	vital_bars.set_thirst(user, current_thirst + drink_def.gain)
	play_subtle_sfx("drink-sfx", user)

	itemstack:take_item()
	local replacement = drink_def.replace_with
	if replacement and replacement ~= "" then
		if itemstack:is_empty() then
			return ItemStack(replacement)
		else
			local inv = user:get_inventory()
			if inv:room_for_item("main", replacement) then
				inv:add_item("main", replacement)
			else
				minetest.add_item(user:get_pos(), replacement)
			end
		end
	end

	return itemstack
end

-- Override left-click use on default water buckets so drinking empties the bucket
minetest.register_on_mods_loaded(function()
	for itemname, _ in pairs(drink_values) do
		local def = minetest.registered_items[itemname]
		if def then
			minetest.override_item(itemname, {
				on_use = function(itemstack, user, pointed_thing)
					return handle_drink_use(itemstack, user, pointed_thing)
				end,
			})
		end
	end
end)

-- Add exhaustion points and drain stats when threshold is reached
function vital_bars.add_exhaustion(player, amount)
	if not player or not player:is_player() or amount <= 0 then return end
	if player:get_hp() <= 0 then return end

	local name = player:get_player_name()
	player_exhaustion[name] = (player_exhaustion[name] or 0) + amount

	if player_exhaustion[name] >= exhaustion_threshold then
		player_exhaustion[name] = player_exhaustion[name] - exhaustion_threshold

		local hunger = vital_bars.get_hunger(player)
		if hunger > 0 then
			vital_bars.set_hunger(player, hunger - 1)
		end

		if enable_thirst then
			local thirst = vital_bars.get_thirst(player)
			if thirst > 0 then
				vital_bars.set_thirst(player, thirst - 1)
			end
		end
	end
end

-- Helper to toggle native sprint speed cleanly without overwriting external physics unnecessarily
local function update_sprint_state(player, should_sprint)
	if not enable_sprint then return end
	local name = player:get_player_name()
	if player_sprinting[name] == should_sprint then return end

	player_sprinting[name] = should_sprint
	local physics = player:get_physics_override()
	if should_sprint then
		physics.speed = sprint_speed
	else
		physics.speed = 1.0
	end
	player:set_physics_override(physics)
end

-- Initialize player stats and HUD on join
minetest.register_on_joinplayer(function(player)
	local name = player:get_player_name()
	local meta = player:get_meta()

	if not meta:contains("vital_bars:hunger") then
		meta:set_int("vital_bars:hunger", MAX_STAT)
	end
	if enable_thirst and not meta:contains("vital_bars:thirst") then
		meta:set_int("vital_bars:thirst", MAX_STAT)
	end

	player_huds[name] = {}
	player_exhaustion[name] = 0
	player_sprinting[name] = false
	player_drink_cooldown[name] = 0

	local initial_hunger = vital_bars.get_hunger(player)
	local h_full, h_half, h_empty = build_stat_textures("vital_bars_hunger_full.png")

	local hunger_id = player:hud_add({
		hud_elem_type = "statbar",
		position = { x = 0.5, y = 1 },
		text = h_full,
		text2 = (initial_hunger < MAX_STAT and (initial_hunger % 2) == 1) and h_half or h_empty,
		number = initial_hunger,
		item = MAX_STAT,
		direction = 0,
		size = { x = 24, y = 24 },
		offset = { x = HUNGER_BASE_OFFSET.x, y = HUNGER_BASE_OFFSET.y },
	})
	player_huds[name].hunger = { id = hunger_id, shaken = false }

	if enable_thirst then
		local initial_thirst = vital_bars.get_thirst(player)
		local t_full, t_half, t_empty = build_stat_textures("vital_bars_thirst_full.png")

		local thirst_id = player:hud_add({
			hud_elem_type = "statbar",
			position = { x = 0.5, y = 1 },
			text = t_full,
			text2 = (initial_thirst < MAX_STAT and (initial_thirst % 2) == 1) and t_half or t_empty,
			number = initial_thirst,
			item = MAX_STAT,
			direction = 0,
			size = { x = 24, y = 24 },
			offset = { x = THIRST_BASE_OFFSET.x, y = THIRST_BASE_OFFSET.y },
		})
		player_huds[name].thirst = { id = thirst_id, shaken = false }
	end
end)

minetest.register_on_leaveplayer(function(player)
	local name = player:get_player_name()
	player_huds[name] = nil
	player_exhaustion[name] = nil
	player_sprinting[name] = nil
	player_drink_cooldown[name] = nil
end)

-- Reset stats, exhaustion, and sprint state on respawn
minetest.register_on_respawnplayer(function(player)
	local name = player:get_player_name()
	player_exhaustion[name] = 0
	player_drink_cooldown[name] = 0
	update_sprint_state(player, false)
	vital_bars.set_hunger(player, MAX_STAT)
	if enable_thirst then
		vital_bars.set_thirst(player, MAX_STAT)
	end
end)

-- Add exhaustion when digging blocks
minetest.register_on_dignode(function(pos, oldnode, digger)
	if digger and digger:is_player() then
		vital_bars.add_exhaustion(digger, dig_exhaustion)
	end
end)

-- Intercept eating to restore hunger and play eat sound effect
minetest.register_on_item_eat(function(hp_change, replace_with_item, itemstack, user, pointed_thing)
	if not user or not user:is_player() then return end

	local current_hunger = vital_bars.get_hunger(user)
	local ate_something = false

	if hp_change > 0 then
		if current_hunger >= MAX_STAT then
			return itemstack
		end
		vital_bars.set_hunger(user, current_hunger + hp_change)
		ate_something = true
	end

	if ate_something then
		play_subtle_sfx("eat-sfx", user)
	end

	itemstack:take_item()
	if replace_with_item and replace_with_item ~= "" then
		local inv = user:get_inventory()
		if inv:room_for_item("main", replace_with_item) then
			inv:add_item("main", replace_with_item)
		else
			minetest.add_item(user:get_pos(), replace_with_item)
		end
	end
	return itemstack
end)

-- Passive drain, sprint handling, regeneration, damage, and HUD shake loops
local hunger_timer = 0
local thirst_timer = 0
local damage_timer = 0
local regen_timer = 0

minetest.register_globalstep(function(dtime)
	hunger_timer = hunger_timer + dtime
	thirst_timer = thirst_timer + dtime
	damage_timer = damage_timer + dtime
	regen_timer = regen_timer + dtime
	shake_accum = shake_accum + dtime

	local drain_hunger = hunger_timer >= hunger_interval
	local drain_thirst = enable_thirst and (thirst_timer >= thirst_interval)
	local apply_dmg = enable_damage and (damage_timer >= damage_interval)
	local apply_regen = enable_regen and (regen_timer >= regen_interval)
	local do_shake_step = shake_accum >= 0.05

	if drain_hunger then hunger_timer = 0 end
	if drain_thirst then thirst_timer = 0 end
	if apply_dmg then damage_timer = 0 end
	if apply_regen then regen_timer = 0 end
	if do_shake_step then shake_accum = 0 end

	for _, player in ipairs(minetest.get_connected_players()) do
		local hp = player:get_hp()
		local name = player:get_player_name()
		if hp > 0 then
			local hunger = vital_bars.get_hunger(player)
			local thirst = vital_bars.get_thirst(player)

			local controls = player:get_player_control()

			if player_drink_cooldown[name] and player_drink_cooldown[name] > 0 then
				player_drink_cooldown[name] = math.max(0, player_drink_cooldown[name] - dtime)
			elseif controls and controls.sneak and controls.LMB then
				if try_drink_world_water(player) then
					player_drink_cooldown[name] = 0.45
				end
			end

			local is_moving = controls.up or controls.down or controls.left or controls.right
			local has_energy = (hunger >= sprint_min_stat) and (not enable_thirst or thirst >= sprint_min_stat)
			local is_sprinting = is_moving and controls.aux1 and has_energy

			update_sprint_state(player, is_sprinting)

			if is_sprinting then
				vital_bars.add_exhaustion(player, sprint_exhaustion * dtime)
			end

			if apply_regen then
				local props = player:get_properties()
				local max_hp = (props and props.hp_max) or 20
				local neither_has_5_empty = (hunger >= regen_min_stat) and (not enable_thirst or thirst >= regen_min_stat)
				local stats_high = neither_has_5_empty
					and (hunger >= regen_threshold)
					and (not enable_thirst or thirst >= regen_threshold)

				if hp < max_hp and stats_high then
					player:set_hp(math.min(max_hp, hp + 1), { type = "set_hp", reason = "vital_bars_regen" })
					vital_bars.add_exhaustion(player, regen_exhaustion)
				end
			end

			if drain_hunger and hunger > 0 then
				hunger = hunger - 1
				vital_bars.set_hunger(player, hunger)
			end

			if drain_thirst and thirst > 0 then
				thirst = thirst - 1
				vital_bars.set_thirst(player, thirst)
			end

			if apply_dmg then
				local current_hp = player:get_hp()
				if hunger <= 0 and current_hp > 0 then
					player:set_hp(current_hp - 1, { type = "set_hp", reason = "starvation" })
				end
				current_hp = player:get_hp()
				if enable_thirst and thirst <= 0 and current_hp > 0 then
					player:set_hp(current_hp - 1, { type = "set_hp", reason = "dehydration" })
				end
			end

			if do_shake_step and player_huds[name] then
				update_bar_shake(player, player_huds[name].hunger, HUNGER_BASE_OFFSET, hunger, true)
				if enable_thirst then
					update_bar_shake(player, player_huds[name].thirst, THIRST_BASE_OFFSET, thirst, true)
				end
			end
		else
			update_sprint_state(player, false)
			if do_shake_step and player_huds[name] then
				update_bar_shake(player, player_huds[name].hunger, HUNGER_BASE_OFFSET, MAX_STAT, false)
				if enable_thirst then
					update_bar_shake(player, player_huds[name].thirst, THIRST_BASE_OFFSET, MAX_STAT, false)
				end
			end
		end
	end
end)
