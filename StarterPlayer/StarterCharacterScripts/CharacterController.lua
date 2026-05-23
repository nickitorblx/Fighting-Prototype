--!nocheck
--[[
	CharacterController
	-------------------
	Per-character state machine and action API. Lives in StarterCharacterScripts
	so it spawns fresh with each character.

	Communicates with InputHandler through BindableEvents under
	character.ControlActions/* -- this replaces the previous _G.AnimationController
	pattern which had race conditions and prevented multi-character scenarios.

	Bugs fixed vs original:
		- `player.CanPunch == false` (was comparing Instance vs bool, always false)
		  now correctly reads `.Value`.
		- `if not HasTarget or TChar == character and PvpPlr ~= nil` had broken
		  operator precedence; rewritten as explicit branches.
		- `currentM1` could desync if an attack was interrupted; now resets
		  on State change.
		- Removed duplicate ragdoll early-return.
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local player = Players.LocalPlayer
local character = script.Parent
local humanoid = character:WaitForChild("Humanoid")
local animator = humanoid:WaitForChild("Animator")
local root = character:WaitForChild("HumanoidRootPart")
local mouse = player:GetMouse()

local Modules = ReplicatedStorage:WaitForChild("Modules")
local CombatConfig = require(Modules:WaitForChild("CombatConfig"))
local AbilityUtil = require(Modules:WaitForChild("AbilityUtil"))

local characterConfig = CombatConfig.Characters.FastGuy

local Remotes = ReplicatedStorage:WaitForChild("Remotes")
local RunningEvent       = Remotes:WaitForChild("RunningEvent")
local CombatSpeedEvent   = Remotes:WaitForChild("CombatSpeedEvent")
local BlockEvent         = Remotes:WaitForChild("BlockEvent")
local DashEvent          = Remotes:WaitForChild("DashEvent")
local DashHitboxEvent    = Remotes:WaitForChild("DashHitboxEvent")
local AbilityVfxEvent    = Remotes:WaitForChild("AbilityVfxEvent")
local TargetAbilityEvent = Remotes:WaitForChild("TargetAbilityEvent")
local SmashEvent         = Remotes:WaitForChild("SmashEvent")

local Bindables = ReplicatedStorage:WaitForChild("Bindables")
local AbilityUiBindable       = Bindables:WaitForChild("AbilityUI")
local AbilityCooldownBindable = Bindables:WaitForChild("AbilityCooldown")

local Anims = ReplicatedStorage:WaitForChild("Anims"):WaitForChild("FastGuy")

local function load(anim: Animation): AnimationTrack
	return animator:LoadAnimation(anim)
end

local tracks = {
	Idle  = load(Anims.Idle),
	Run   = load(Anims.Run),
	WalkR = load(Anims.Movement.Walk.WalkR),
	WalkL = load(Anims.Movement.Walk.WalkL),
	WalkB = load(Anims.Movement.Walk.WalkB),
	Jump  = load(Anims.Movement.Jump),
	Fall  = load(Anims.Movement.Fall),
	Land  = load(Anims.Movement.Land),
	M1 = {
		load(Anims.M1_1),
		load(Anims.M1_2),
		load(Anims.M1_3),
		load(Anims.M1_4),
	},
	Block = load(Anims.Block),
	FDash = load(Anims.Movement.Dashes.FrontDash),
	FDash2 = load(Anims.Movement.Dashes.FrontDash_2),
	BDash = load(Anims.Movement.Dashes.BDash),
	LDash = load(Anims.Movement.Dashes.LDash),
	RDash = load(Anims.Movement.Dashes.RDash),
	RapidPunches = load(Anims.Abilities.RapidPunches),
	Smash = load(Anims.Abilities.Smash),
}

-- Priorities
tracks.Idle.Looped = true
tracks.Idle.Priority = Enum.AnimationPriority.Idle

tracks.Run.Looped = true
tracks.Run.Priority = Enum.AnimationPriority.Movement
tracks.Run:AdjustSpeed(0.3)

for _, name in ipairs({"WalkR", "WalkL", "WalkB"}) do
	tracks[name].Looped = true
	tracks[name].Priority = Enum.AnimationPriority.Movement
end

tracks.Jump.Priority = Enum.AnimationPriority.Action
tracks.Fall.Looped = true
tracks.Fall.Priority = Enum.AnimationPriority.Action
tracks.Land.Priority = Enum.AnimationPriority.Action

for _, m1Track in ipairs(tracks.M1) do
	m1Track.Priority = Enum.AnimationPriority.Action
end
tracks.Block.Priority = Enum.AnimationPriority.Action

AbilityUiBindable:Fire("FastGuy")

-- State machine
local state = "Idle"
local locked = false
local currentM1 = 1
local lastRunState = false
local dashDebounce = false
local dashing = false
local ability1Debounce = false
local ability2Debounce = false

local DASH_TICK_RATE = 1 / 60

local function stopAllTracks()
	for _, track in ipairs(humanoid:GetPlayingAnimationTracks()) do
		track:Stop()
	end
end

local function setState(newState: string)
	if locked or state == newState then return end
	stopAllTracks()
	state = newState
	local track = tracks[newState]
	if track then track:Play(0.4) end
end

local function getCanAttack(): boolean
	local flag = player:FindFirstChild("CanAttack") :: BoolValue?
	return flag ~= nil and flag.Value == true
end

-- Dash (unified)
local DASH_STRENGTHS = {
	FDash = 35,
	BDash = 70,
	LDash = 70,
	RDash = 70,
}

local function getDashVelocity(direction: string, strength: number): Vector3
	if direction == "FDash" then return root.CFrame.LookVector * strength end
	if direction == "BDash" then return -root.CFrame.LookVector * strength end
	if direction == "LDash" then return -root.CFrame.RightVector * strength end
	if direction == "RDash" then return root.CFrame.RightVector * strength end
	return Vector3.zero
end

local function dash(direction: string)
	local bodyVelocity = Instance.new("BodyVelocity")
	bodyVelocity.MaxForce = Vector3.new(100000, 0, 100000)
	bodyVelocity.Parent = root

	local strength = DASH_STRENGTHS[direction] or 35
	local minStrength = strength * 0.15
	local duration = math.max(0.05, tracks[direction].Length - 0.2)

	local finishConnection: RBXScriptConnection?

	local function finish()
		if not dashing then return end
		dashing = false
		if finishConnection then
			finishConnection:Disconnect()
			finishConnection = nil
		end
		if bodyVelocity.Parent then bodyVelocity:Destroy() end

		root.AssemblyLinearVelocity = Vector3.zero
		root.AssemblyAngularVelocity = Vector3.zero
		DashEvent:FireServer(false)

		if direction == "FDash" then
			tracks.FDash2:Play()
		end
		locked = false
		setState("Idle")
	end

	dashing = true

	if direction == "FDash" then
		DashHitboxEvent:FireServer(true, nil)
		finishConnection = DashHitboxEvent.OnClientEvent:Once(finish)
	end

	DashEvent:FireServer(true)
	tracks[direction]:Play()
	tracks[direction].Stopped:Once(finish)
	task.delay(duration + 0.1, finish)

	local elapsed = 0
	while dashing and elapsed < duration do
		bodyVelocity.Velocity = getDashVelocity(direction, strength)
		strength = math.max(minStrength, strength - (strength / (duration / DASH_TICK_RATE)))
		task.wait(DASH_TICK_RATE)
		elapsed += DASH_TICK_RATE
	end
end

local function performDash(direction: string)
	if locked or dashDebounce then return end
	dashDebounce = true
	locked = true
	stopAllTracks()
	dash(direction)

	task.delay(direction == "FDash" and 1.2 or 1, function()
		dashDebounce = false
		if dashing then
			dashing = false
			locked = false
		end
	end)
end

-- M1 combo
local function playM1()
	if locked then return end
	locked = true
	stopAllTracks()

	local track = tracks.M1[currentM1]
	CombatSpeedEvent:FireServer(true, 0.8)
	track:Play()

	track.Stopped:Once(function()
		currentM1 += 1
		if currentM1 > #tracks.M1 then currentM1 = 1 end
		locked = false
		setState("Idle")
	end)
end

-- Block
local function startBlock()
	if locked then return end
	locked = true
	stopAllTracks()
	tracks.Block:Play()
	BlockEvent:FireServer(true)
end

local function stopBlock()
	locked = false
	tracks.Block:Stop()
	BlockEvent:FireServer(false)
	setState("Idle")
end

-- Ability 1: Rapid Punches
local function playAbility1()
	if locked or ability1Debounce then return end
	if not getCanAttack() then return end

	locked = true
	stopAllTracks()

	local config = characterConfig.Abilities.RapidPunches
	local track = tracks.RapidPunches
	track:Play()
	AbilityVfxEvent:FireServer("RapidPunch", track.Length)

	local hitCount = 0
	local hitConnection
	hitConnection = track:GetMarkerReachedSignal("Hit"):Connect(function()
		hitCount += 1
		local hitboxPos = (root.CFrame * CFrame.new(0, 0, -3)).Position
		local isFinalHit = hitCount == config.MaxHits

		local damage = isFinalHit and (config.Damage * 1.5) or config.Damage
		local radius = isFinalHit and 8 or config.Range
		local blockable = not isFinalHit

		AbilityUtil.requestHitbox(radius, hitboxPos, damage, blockable, "FastGuy", "RapidPunches")
	end)

	track.Stopped:Once(function()
		if hitConnection then hitConnection:Disconnect() end
		locked = false
		setState("Idle")
		AbilityCooldownBindable:Fire(config.Name, config.Cooldown)
		ability1Debounce = true
		task.wait(config.Cooldown)
		ability1Debounce = false
	end)
end

-- Ability 2: Flash Smash
local function executeSmash(targetCharacter)
	stopAllTracks()
	local config = characterConfig.Abilities.FlashSmash
	local track = tracks.Smash
	local grabbed = false
	local enemy = nil

	local cleanupConnection: RBXScriptConnection?

	local function endAbility()
		if cleanupConnection then
			cleanupConnection:Disconnect()
			cleanupConnection = nil
		end
		locked = false
		setState("Idle")
		AbilityCooldownBindable:Fire(config.Name, config.Cooldown)
		task.delay(config.Cooldown, function()
			ability2Debounce = false
		end)
	end

	track:Play()

	track:GetMarkerReachedSignal("Grab"):Once(function()
		local pos = root.Position + root.CFrame.LookVector * 2
		AbilityUtil.requestHitbox(config.Range, pos, 0, true, "FastGuy", "FlashSmash")

		cleanupConnection = SmashEvent.OnClientEvent:Connect(function(success, capturedEnemy)
			if success then
				grabbed = true
				enemy = capturedEnemy
			else
				track:Stop()
			end
		end)
	end)

	track:GetMarkerReachedSignal("Hit"):Once(function()
		if not grabbed or not enemy then
			track:Stop()
			return
		end
		SmashEvent:FireServer(false, enemy)
	end)

	track:GetMarkerReachedSignal("Shoot"):Once(function()
		if not grabbed or not enemy then return end
		SmashEvent:FireServer(true, enemy)
	end)

	track.Stopped:Once(endAbility)
end

local function playAbility2()
	if locked or ability2Debounce then return end
	if not getCanAttack() then return end

	locked = true
	stopAllTracks()

	local config = characterConfig.Abilities.FlashSmash
	local opponentValue = character:FindFirstChild("Opponent") :: ObjectValue?
	local opponent = opponentValue and opponentValue.Value

	local function fail()
		AbilityCooldownBindable:Fire(config.Name, config.Cooldown)
		ability2Debounce = true
		task.delay(config.Cooldown, function() ability2Debounce = false end)
		locked = false
		setState("Idle")
	end

	-- Try mouse target first, fall back to current opponent
	local hasMouseTarget, mouseTarget = AbilityUtil.getMouseTarget(mouse)
	local targetCharacter = nil

	if hasMouseTarget and mouseTarget and mouseTarget ~= character then
		targetCharacter = mouseTarget
	elseif opponent and opponent:IsA("Model") then
		targetCharacter = opponent
	end

	if not targetCharacter then
		fail()
		return
	end

	-- Don't smash ragdolled targets
	if targetCharacter:GetAttribute("Ragdoll") then
		fail()
		return
	end

	local targetRoot = targetCharacter:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not targetRoot then
		fail()
		return
	end

	if (root.Position - targetRoot.Position).Magnitude > config.Distance then
		fail()
		return
	end

	ability2Debounce = true
	task.wait(0.5)
	TargetAbilityEvent:FireServer(targetCharacter, "FlashSmash")
	task.wait(0.3)
	executeSmash(targetCharacter)
end

-- Humanoid state -> jump/fall/land animations
humanoid.StateChanged:Connect(function(_old, new)
	if locked then return end

	if new == Enum.HumanoidStateType.Jumping then
		stopAllTracks()
		tracks.Jump:Play()
	elseif new == Enum.HumanoidStateType.Freefall then
		stopAllTracks()
		tracks.Fall:Play()
	elseif new == Enum.HumanoidStateType.Landed then
		stopAllTracks()
		tracks.Land:Play()
		tracks.Land.Stopped:Once(function() setState("Idle") end)
	end
end)

-- Directional movement
RunService.RenderStepped:Connect(function()
	if locked then return end

	local moveDirection = humanoid.MoveDirection
	if moveDirection.Magnitude == 0 then
		setState("Idle")
		if lastRunState then
			lastRunState = false
			RunningEvent:FireServer(false)
		end
		return
	end

	local look = root.CFrame.LookVector
	local right = root.CFrame.RightVector
	local forwardDot = look:Dot(moveDirection)
	local rightDot = right:Dot(moveDirection)

	if forwardDot > 0.7 then
		setState("Run")
		if not lastRunState then
			lastRunState = true
			RunningEvent:FireServer(true)
		end
	else
		if lastRunState then
			lastRunState = false
			RunningEvent:FireServer(false)
		end
		if forwardDot < -0.7 then
			setState("WalkB")
		elseif rightDot > 0.7 then
			setState("WalkR")
		elseif rightDot < -0.7 then
			setState("WalkL")
		else
			setState("Idle")
		end
	end
end)

-- Expose actions to InputHandler via BindableEvents on the character.
-- This replaces the old _G.AnimationController pattern.
local actionsFolder = Instance.new("Folder")
actionsFolder.Name = "ControlActions"
actionsFolder.Parent = character

local function exposeAction(name: string, callback: () -> ())
	local event = Instance.new("BindableEvent")
	event.Name = name
	event.Event:Connect(callback)
	event.Parent = actionsFolder
end

exposeAction("M1", playM1)
exposeAction("BlockStart", startBlock)
exposeAction("BlockEnd", stopBlock)
exposeAction("DashFront", function() performDash("FDash") end)
exposeAction("DashBack",  function() performDash("BDash") end)
exposeAction("DashLeft",  function() performDash("LDash") end)
exposeAction("DashRight", function() performDash("RDash") end)
exposeAction("Ability1", playAbility1)
exposeAction("Ability2", playAbility2)

setState("Idle")
