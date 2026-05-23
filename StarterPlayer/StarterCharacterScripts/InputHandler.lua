--!strict
--[[
	InputHandler
	------------
	Per-character input -> ControlActions dispatcher. Reads mouse + keyboard
	and fires the corresponding BindableEvent under character.ControlActions
	(populated by CharacterController).

	Also runs the M1 raycast for breakable parts: only the final hit of the
	combo actually triggers Breaker.breakAt.

	Bug fixes vs original:
		- canAttack BoolValue is null-checked.
		- Removes the never-fired Ability3 keybind (only 2 abilities exist).
		- Replaces 4 separate "is W/A/S/D pressed" booleans with a single
		  read via UserInputService:IsKeyDown at the moment Q is pressed.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")

local Modules = ReplicatedStorage:WaitForChild("Modules")
local Breaker = require(Modules:WaitForChild("Breaker"))
local CombatConfig = require(Modules:WaitForChild("CombatConfig"))

local Remotes = ReplicatedStorage:WaitForChild("Remotes")
local HitboxEvent = Remotes:WaitForChild("HitboxEvent")

local player = Players.LocalPlayer
local mouse = player:GetMouse()
local character = script.Parent
local root = character:WaitForChild("HumanoidRootPart") :: BasePart

local characterConfig = CombatConfig.Characters.FastGuy
local MAX_HITS = characterConfig.MaxHits
local M1_BACKUP_DELAY = 0.15
local M1_COMBO_RESET_DELAY = 1.2

local currentHit = 1
local canAttack = true

-- Wait for the controller to expose its action API
local actions = character:WaitForChild("ControlActions") :: Folder

local function fireAction(actionName: string)
	local action = actions:FindFirstChild(actionName) :: BindableEvent?
	if action then action:Fire() end
end

-- ------------------------------------------------
-- Player can-attack check (BoolValue)
-- ------------------------------------------------
local function getCanAttack(): boolean
	local flag = player:FindFirstChild("CanAttack") :: BoolValue?
	return flag ~= nil and flag.Value == true
end

-- ------------------------------------------------
-- M1 combo
-- ------------------------------------------------
mouse.Button1Down:Connect(function()
	if not canAttack then return end
	if not getCanAttack() then return end
	canAttack = false

	fireAction("M1")

	local hitboxPosition = (root.CFrame * CFrame.new(0, 0, -2)).Position

	-- Final hit can break walls in front of the player
	local breakTarget: BasePart? = nil
	if currentHit == MAX_HITS then
		local params = RaycastParams.new()
		params.FilterDescendantsInstances = { character }
		params.FilterType = Enum.RaycastFilterType.Exclude

		local result = workspace:Raycast(
			root.Position,
			root.CFrame.LookVector * characterConfig.AttackRange,
			params
		)
		if result and result.Instance:IsA("BasePart")
			and result.Instance:GetAttribute("Breakable")
			and not result.Instance:GetAttribute("floor")
		then
			breakTarget = result.Instance
		end
	end

	-- Fire-once helper so we never double-trigger
	local fired = false
	local function fireHit()
		if fired then return end
		fired = true
		HitboxEvent:FireServer(
			hitboxPosition,
			characterConfig.AttackRange,
			currentHit,
			MAX_HITS,
			characterConfig
		)
		if breakTarget then
			Breaker.breakAt(breakTarget, hitboxPosition, characterConfig.AttackRange)
		end
	end

	-- Backup trigger in case the animation marker never fires
	task.delay(M1_BACKUP_DELAY, fireHit)

	task.spawn(function()
		task.wait(characterConfig.AttackSpeed)
		currentHit += 1
		if currentHit > MAX_HITS then
			currentHit = 1
			task.wait(M1_COMBO_RESET_DELAY)
		end
		canAttack = true
	end)
end)

-- ------------------------------------------------
-- Keybinds
-- ------------------------------------------------
local function getDashDirection(): string?
	if UserInputService:IsKeyDown(Enum.KeyCode.W) then return "DashFront" end
	if UserInputService:IsKeyDown(Enum.KeyCode.S) then return "DashBack" end
	if UserInputService:IsKeyDown(Enum.KeyCode.A) then return "DashLeft" end
	if UserInputService:IsKeyDown(Enum.KeyCode.D) then return "DashRight" end
	return nil
end

UserInputService.InputBegan:Connect(function(input, processedByGui)
	if processedByGui then return end

	if input.KeyCode == Enum.KeyCode.F then
		fireAction("BlockStart")
	elseif input.KeyCode == Enum.KeyCode.Q then
		local direction = getDashDirection()
		if direction then fireAction(direction) end
	elseif input.KeyCode == Enum.KeyCode.One then
		fireAction("Ability1")
	elseif input.KeyCode == Enum.KeyCode.Two then
		fireAction("Ability2")
	end
end)

UserInputService.InputEnded:Connect(function(input, processedByGui)
	if processedByGui then return end
	if input.KeyCode == Enum.KeyCode.F then
		fireAction("BlockEnd")
	end
end)
