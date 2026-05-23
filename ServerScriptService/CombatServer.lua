--!strict
--[[
	CombatServer
	------------
	Server-side authority for all combat events: melee hits, ability hitboxes,
	dash, block, run, ragdoll, and the FlashSmash grab-and-throw mechanic.

	Architecture:
		- Per-player movement state is stored in playerStates and synced to
		  the Humanoid.WalkSpeed via applyWalkSpeed().
		- Hitbox events accept a position + radius from the client. We sanity-
		  check distance against the player's HRP to mitigate trivial exploits
		  (see ANTI_EXPLOIT_RADIUS), but trust is still required for the position
		  origin -- a server-side reach check is the responsibility of upstream
		  hardening if needed.
		- Targets are iterated through Workspace top-level children (one
		  shallow pass per hit), filtered to Models that have both a Humanoid
		  and a HumanoidRootPart. This covers both players and NPC dummies.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Debris = game:GetService("Debris")

local Modules = ReplicatedStorage:WaitForChild("Modules")
local Breaker = require(Modules:WaitForChild("Breaker"))
local CombatConfig = require(Modules:WaitForChild("CombatConfig"))
local Ragdoll = require(Modules:WaitForChild("Ragdoll"))

-- Constants
local WALK_SPEED_IDLE      = 13
local WALK_SPEED_RUNNING   = 23
local WALK_SPEED_ATTACKING = 10
local WALK_SPEED_BLOCKING  = 10
local WALK_SPEED_DASHING   = 0
local DEFAULT_JUMP_POWER   = 50

local ATTACK_HITSTUN_DURATION = 0.3
local ATTACK_FINISHER_KNOCKBACK_Y = 30
local RAGDOLL_BREAKER_RADIUS_M1 = 5
local RAGDOLL_BREAKER_RADIUS_ABILITY = 8
local RAGDOLL_BREAKER_RADIUS_SMASH = 2
local SMASH_KNOCKBACK_Y = 30
local ABILITY_KNOCKBACK_Y = 40
local ANTI_EXPLOIT_RADIUS = 15

local DASH_HITBOX_SIZE = Vector3.new(5, 5, 3)
local DASH_HITBOX_OFFSET = -5
local DASH_HITBOX_LIFETIME = 1.2
local DASH_BLOCK_DAMAGE = 10

-- Cached references (lookups happen once at startup)
local Sounds = ReplicatedStorage:WaitForChild("Sounds")
local HitSoundsFolder = Sounds:WaitForChild("HitSounds"):WaitForChild("Hits")
local BlockSound = Sounds:WaitForChild("HitSounds"):WaitForChild("ParryWin") :: Sound
local AirHitSound = Sounds:WaitForChild("HitSounds"):WaitForChild("AirHit") :: Sound

local VFX = ReplicatedStorage:WaitForChild("VFX")
local PunchVfxTemplate = VFX:WaitForChild("Punch")
local BlockVfxTemplate = VFX:WaitForChild("Block")
local PunchOnPlayerVfxTemplate = VFX:WaitForChild("PunchPlr")
local RapidPunchesVfxTemplate = VFX:WaitForChild("RapidPunches")
local RapidPunchesSound = Sounds:WaitForChild("Abilities"):WaitForChild("Rapid Punches") :: Sound

local Remotes = ReplicatedStorage:WaitForChild("Remotes")
local BreakerEvent       = Remotes:WaitForChild("BreakerEvent")
local HitboxEvent        = Remotes:WaitForChild("HitboxEvent")
local BlockEvent         = Remotes:WaitForChild("BlockEvent")
local RunningEvent       = Remotes:WaitForChild("RunningEvent")
local CombatSpeedEvent   = Remotes:WaitForChild("CombatSpeedEvent")
local DashEvent          = Remotes:WaitForChild("DashEvent")
local AbilityHitboxEvent = Remotes:WaitForChild("AbilityHitboxEvent")
local AbilityVfxEvent    = Remotes:WaitForChild("AbilityVfxEvent")
local DashHitboxEvent    = Remotes:WaitForChild("DashHitboxEvent")
local TargetAbilityEvent = Remotes:WaitForChild("TargetAbilityEvent")
local SmashEvent         = Remotes:WaitForChild("SmashEvent")

-- M1 combo step -> which limb the impact VFX attaches to
local PUNCH_LIMB_BY_HIT = {
	[1] = "Right Arm",
	[2] = "Left Arm",
	[3] = "Right Arm",
	[4] = "Right Leg",
}

-- Player state
type PlayerState = {
	IsRunning: boolean,
	IsBlocking: boolean,
	IsAttacking: boolean,
	IsDashing: boolean,
}

local playerStates: { [Player]: PlayerState } = {}

local function applyWalkSpeed(player: Player)
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not humanoid then return end

	local state = playerStates[player]
	if not state then return end

	if state.IsBlocking or state.IsAttacking then
		humanoid.WalkSpeed = WALK_SPEED_ATTACKING
	elseif state.IsDashing then
		humanoid.WalkSpeed = WALK_SPEED_DASHING
	elseif state.IsRunning then
		humanoid.WalkSpeed = WALK_SPEED_RUNNING
	else
		humanoid.WalkSpeed = WALK_SPEED_IDLE
	end
end

-- Helpers

local function playAttachmentVfx(template: Instance, parentPart: BasePart, emitCount: number, lifetime: number)
	local attachment = template:Clone()
	attachment.Parent = parentPart

	for _, descendant in ipairs(attachment:GetDescendants()) do
		if descendant:IsA("ParticleEmitter") then
			descendant:Emit(emitCount)
		end
	end
	Debris:AddItem(attachment, lifetime)
end

local function playRandomHitSound()
	local sounds = HitSoundsFolder:GetChildren()
	if #sounds == 0 then return end
	local sound = sounds[math.random(1, #sounds)]
	if sound:IsA("Sound") then
		sound:Play()
	end
end

-- Returns every character in Workspace that can be hit (players + NPCs/dummies).
-- Iterates Workspace top-level only; only Models with both a Humanoid and an
-- HumanoidRootPart qualify, so this is cheap (one shallow pass per hit, not
-- per frame).
local function getOtherCharacters(excluded: Model): { Model }
	local result: { Model } = {}
	for _, child in ipairs(workspace:GetChildren()) do
		if child ~= excluded and child:IsA("Model") then
			local humanoid = child:FindFirstChildOfClass("Humanoid")
			local hrp = child:FindFirstChild("HumanoidRootPart")
			if humanoid and hrp then
				table.insert(result, child)
			end
		end
	end
	return result
end

local function setOpponents(charA: Model, charB: Model)
	local opponentA = charA:FindFirstChild("Opponent") :: ObjectValue?
	local opponentB = charB:FindFirstChild("Opponent") :: ObjectValue?
	if opponentA then opponentA.Value = charB end
	if opponentB then opponentB.Value = charA end
end

local function isCharacterBlocking(character: Model): boolean
	local flag = character:FindFirstChild("IsBlocking") :: BoolValue?
	return flag ~= nil and flag.Value == true
end

local function spawnRagdollBreaker(character: Model, size: number)
	local hrp = character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not hrp then return end

	local sphere = Breaker.createSphere(hrp.Position, size)
	sphere.Transparency = 1
	sphere.Name = "RagdollBreaker"
	sphere.CanCollide = false

	local connection: RBXScriptConnection
	connection = RunService.Heartbeat:Connect(function()
		if not character.Parent or not hrp.Parent then
			connection:Disconnect()
			sphere:Destroy()
			return
		end
		if not character:GetAttribute("Ragdoll") then
			connection:Disconnect()
			sphere:Destroy()
			return
		end

		sphere.Position = hrp.Position
		for _, part in ipairs(workspace:GetPartsInPart(sphere)) do
			if part:IsA("BasePart")
				and part:GetAttribute("Breakable")
				and not part:GetAttribute("floor")
				and part.Parent ~= character
			then
				Breaker.createVoxel(part, sphere)
			end
		end
	end)

	Debris:AddItem(sphere, 5)
end

-- Player lifecycle
Players.PlayerAdded:Connect(function(player)
	playerStates[player] = {
		IsRunning = false,
		IsBlocking = false,
		IsAttacking = false,
		IsDashing = false,
	}

	local canAttack = Instance.new("BoolValue")
	canAttack.Name = "CanAttack"
	canAttack.Value = true
	canAttack.Parent = player

	player.CharacterAdded:Connect(function(character)
		local isBlocking = Instance.new("BoolValue")
		isBlocking.Name = "IsBlocking"
		isBlocking.Value = false
		isBlocking.Parent = character

		local opponent = Instance.new("ObjectValue")
		opponent.Name = "Opponent"
		opponent.Parent = character
	end)
end)

Players.PlayerRemoving:Connect(function(player)
	playerStates[player] = nil
end)

-- Breaker (single-shot from client raycast)
BreakerEvent.OnServerEvent:Connect(function(_player, part, position, size)
	if not part or not part:IsA("BasePart") then return end
	if not position or not size then return end

	local sphere = Breaker.createSphere(position, size)
	Breaker.createVoxel(part, sphere)
	Debris:AddItem(sphere, 0.1)
end)

-- M1 hitbox (every melee swing)
HitboxEvent.OnServerEvent:Connect(function(player, position, size, currentHit, maxHit, characterData)
	if not position or not size or not characterData then return end
	local character = player.Character
	if not character then return end

	local limbName = PUNCH_LIMB_BY_HIT[currentHit]
	if limbName then
		local limb = character:FindFirstChild(limbName) :: BasePart?
		if limb then
			local vfx = PunchOnPlayerVfxTemplate:Clone()
			vfx.Parent = limb
			Debris:AddItem(vfx, 0.5)
		end
	end

	AirHitSound:Play()

	for _, target in ipairs(getOtherCharacters(character)) do
		local targetHumanoid = target:FindFirstChildOfClass("Humanoid")
		local targetRoot = target:FindFirstChild("HumanoidRootPart") :: BasePart?
		if not targetHumanoid or not targetRoot then continue end
		if (targetRoot.Position - position).Magnitude > size then continue end

		setOpponents(character, target)
		playRandomHitSound()

		if isCharacterBlocking(target) then
			BlockSound:Play()
			playAttachmentVfx(BlockVfxTemplate, targetRoot, 10, 1)
		else
			playAttachmentVfx(PunchVfxTemplate, targetRoot, 10, 1)
			targetHumanoid:TakeDamage(characterData.Attack)
			targetHumanoid.WalkSpeed = 0
			targetHumanoid.JumpPower = 0

			if currentHit == maxHit then
				local playerRoot = character:FindFirstChild("HumanoidRootPart") :: BasePart?
				if playerRoot then
					targetRoot.AssemblyLinearVelocity =
						playerRoot.CFrame.LookVector * characterData.PushBack
						+ Vector3.new(0, ATTACK_FINISHER_KNOCKBACK_Y, 0)
				end
				Ragdoll(target, 3)
				spawnRagdollBreaker(target, RAGDOLL_BREAKER_RADIUS_M1)
			end

			task.wait(ATTACK_HITSTUN_DURATION)
			if not target:GetAttribute("Ragdoll") then
				targetHumanoid.WalkSpeed = WALK_SPEED_IDLE
				targetHumanoid.JumpPower = DEFAULT_JUMP_POWER
			end
		end
	end
end)

-- Movement state events
RunningEvent.OnServerEvent:Connect(function(player, running)
	local state = playerStates[player]
	if not state then return end
	state.IsRunning = running == true
	applyWalkSpeed(player)
end)

BlockEvent.OnServerEvent:Connect(function(player, isBlocking)
	local state = playerStates[player]
	if not state then return end
	local character = player.Character
	if not character then return end

	local canAttack = player:FindFirstChild("CanAttack") :: BoolValue?
	local blockFlag = character:FindFirstChild("IsBlocking") :: BoolValue?

	state.IsBlocking = isBlocking == true
	if canAttack then canAttack.Value = not state.IsBlocking end
	if blockFlag then blockFlag.Value = state.IsBlocking end

	applyWalkSpeed(player)
end)

DashEvent.OnServerEvent:Connect(function(player, isDashing)
	local state = playerStates[player]
	if not state then return end
	local character = player.Character
	if not character then return end

	local canAttack = player:FindFirstChild("CanAttack") :: BoolValue?
	state.IsDashing = isDashing == true
	if canAttack then canAttack.Value = not state.IsDashing end

	applyWalkSpeed(player)
end)

CombatSpeedEvent.OnServerEvent:Connect(function(player, slow, duration)
	local state = playerStates[player]
	if not state or not slow then return end

	state.IsAttacking = true
	applyWalkSpeed(player)

	task.delay(duration or 0.5, function()
		if playerStates[player] then
			playerStates[player].IsAttacking = false
			applyWalkSpeed(player)
		end
	end)
end)

-- Ability hitbox (RapidPunches, FlashSmash grab)
AbilityHitboxEvent.OnServerEvent:Connect(function(player, size, position, damage, blockable, characterName, abilityName)
	local character = player.Character
	if not character or not position or not size then return end

	local characterConfig = CombatConfig.Characters[characterName]
	if not characterConfig then return end
	local abilityConfig = characterConfig.Abilities[abilityName]
	if not abilityConfig then return end

	local playerRoot = character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not playerRoot then return end
	if (playerRoot.Position - position).Magnitude > ANTI_EXPLOIT_RADIUS then return end

	if abilityName == "RapidPunches" then
		for _, target in ipairs(getOtherCharacters(character)) do
			local targetHumanoid = target:FindFirstChildOfClass("Humanoid")
			local targetRoot = target:FindFirstChild("HumanoidRootPart") :: BasePart?
			if not targetHumanoid or not targetRoot then continue end
			if (targetRoot.Position - position).Magnitude > size then continue end

			local blockFlag = target:FindFirstChild("IsBlocking") :: BoolValue?
			local isBlocking = blockFlag ~= nil and blockFlag.Value == true

			setOpponents(character, target)

			if blockable and isBlocking then
				BlockSound:Play()
				playAttachmentVfx(BlockVfxTemplate, targetRoot, 10, 1)
				continue
			end

			if not blockable and isBlocking and blockFlag then
				blockFlag.Value = false
				playAttachmentVfx(BlockVfxTemplate, targetRoot, 15, 1)
				Ragdoll(target, 2)
			end

			targetHumanoid:TakeDamage(damage)
			playAttachmentVfx(PunchVfxTemplate, targetRoot, 10, 1)

			if not blockable then
				targetRoot.AssemblyLinearVelocity =
					playerRoot.CFrame.LookVector * abilityConfig.PushBack
					+ Vector3.new(0, ABILITY_KNOCKBACK_Y, 0)
				Ragdoll(target, 3)
				spawnRagdollBreaker(target, RAGDOLL_BREAKER_RADIUS_ABILITY)
			end
		end
		return
	end

	if abilityName == "FlashSmash" then
		local foundTarget = false
		for _, target in ipairs(getOtherCharacters(character)) do
			local targetHumanoid = target:FindFirstChildOfClass("Humanoid")
			local targetRoot = target:FindFirstChild("HumanoidRootPart") :: BasePart?
			if not targetHumanoid or not targetRoot then continue end
			if (targetRoot.Position - position).Magnitude > size then continue end

			setOpponents(character, target)

			if isCharacterBlocking(target) then
				SmashEvent:FireClient(player, false, nil)
				return
			end

			foundTarget = true
			SmashEvent:FireClient(player, true, target)

			for _, descendant in ipairs(target:GetDescendants()) do
				if descendant:IsA("BasePart") then
					descendant.CanCollide = false
					descendant.Massless = true
				end
			end

			local leftArm = character:FindFirstChild("Left Arm") :: BasePart?
			if leftArm then
				targetRoot.CFrame =
					leftArm.CFrame
					* CFrame.new(0, -1, 0)
					* CFrame.Angles(0, math.rad(180), 0)

				targetHumanoid.PlatformStand = true
				local weld = Instance.new("WeldConstraint")
				weld.Part0 = leftArm
				weld.Part1 = targetRoot
				weld.Parent = targetRoot
				weld.Name = "SmashWeld"
			end
			return
		end

		if not foundTarget then
			SmashEvent:FireClient(player, false, nil)
		end
	end
end)

-- Target abilities (teleport-on-target, etc.)
TargetAbilityEvent.OnServerEvent:Connect(function(player, targetCharacter, abilityName)
	local character = player.Character
	if not character or not targetCharacter or not abilityName then return end

	if abilityName == "FlashSmash" then
		local playerRoot = character:FindFirstChild("HumanoidRootPart") :: BasePart?
		local targetRoot = targetCharacter:FindFirstChild("HumanoidRootPart") :: BasePart?
		if not playerRoot or not targetRoot then return end
		playerRoot.CFrame = targetRoot.CFrame * CFrame.new(0, 0, 2)
	end
end)

-- VFX requests (RapidPunches arm trail + slowdown)
AbilityVfxEvent.OnServerEvent:Connect(function(player, animationName, duration)
	local character = player.Character
	if not character then return end

	if animationName == "RapidPunch" then
		local humanoid = character:FindFirstChildOfClass("Humanoid")
		local leftArm = character:FindFirstChild("Left Arm") :: BasePart?
		local rightArm = character:FindFirstChild("Right Arm") :: BasePart?
		local canAttack = player:FindFirstChild("CanAttack") :: BoolValue?
		if not (humanoid and leftArm and rightArm) then return end

		humanoid.WalkSpeed = 3
		RapidPunchesSound:Play()

		leftArm.Transparency = 1
		rightArm.Transparency = 1
		local function spawnVfxOn(limb: BasePart)
			local clone = RapidPunchesVfxTemplate:Clone()
			if clone:IsA("Folder") then
				for _, child in ipairs(clone:GetChildren()) do
					child.Parent = limb
					if duration then Debris:AddItem(child, duration) end
				end
				clone:Destroy()
			else
				clone.Parent = limb
				if duration then Debris:AddItem(clone, duration) end
			end
		end
		spawnVfxOn(leftArm)
		spawnVfxOn(rightArm)

		if canAttack then canAttack.Value = false end
		task.delay(duration, function()
			if canAttack then canAttack.Value = true end
			leftArm.Transparency = 0
			rightArm.Transparency = 0
			if humanoid.Parent then humanoid.WalkSpeed = WALK_SPEED_IDLE end
		end)
	end
end)

-- Dash hitbox (front dash)
local function createDashHitbox(player: Player)
	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not character or not hrp then return end

	local hitbox = Instance.new("Part")
	hitbox.Size = DASH_HITBOX_SIZE
	hitbox.Transparency = 1
	hitbox.CanCollide = false
	hitbox.Anchored = false
	hitbox.Massless = true
	hitbox.Name = "DashHitbox"
	hitbox.CFrame = hrp.CFrame * CFrame.new(0, 0, DASH_HITBOX_OFFSET)
	hitbox.Parent = character

	local weld = Instance.new("WeldConstraint")
	weld.Part0 = hrp
	weld.Part1 = hitbox
	weld.Parent = hitbox

	local hasHit = false
	hitbox.Touched:Connect(function(hit)
		if hasHit then return end

		local hitParent = hit.Parent
		if not hitParent or hitParent == character then return end
		local targetHumanoid = hitParent:FindFirstChildOfClass("Humanoid")
		if not targetHumanoid then return end
		if hitParent:GetAttribute("Ragdoll") then return end

		hasHit = true
		DashHitboxEvent:FireClient(player)
		hitbox:Destroy()

		if isCharacterBlocking(hitParent :: Model) then
			BlockSound:Play()
			local targetRoot = (hitParent :: Model):FindFirstChild("HumanoidRootPart") :: BasePart?
			if targetRoot then
				playAttachmentVfx(BlockVfxTemplate, targetRoot, 15, 1)
			end
		else
			targetHumanoid:TakeDamage(DASH_BLOCK_DAMAGE)
			playRandomHitSound()
			local playerRightArm = character:FindFirstChild("Right Arm") :: BasePart?
			if playerRightArm then
				playAttachmentVfx(PunchVfxTemplate, playerRightArm, 10, 1)
			end
		end
	end)

	Debris:AddItem(hitbox, DASH_HITBOX_LIFETIME)
end

DashHitboxEvent.OnServerEvent:Connect(function(player, _isLocked, hasHitbox)
	if hasHitbox == nil then
		createDashHitbox(player)
	end
end)

-- Smash finisher
SmashEvent.OnServerEvent:Connect(function(player, shouldThrow, enemy)
	local character = player.Character
	if not character or not enemy then return end

	local playerRoot = character:FindFirstChild("HumanoidRootPart") :: BasePart?
	local enemyHumanoid = enemy:FindFirstChildOfClass("Humanoid")
	local enemyRoot = enemy:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not playerRoot or not enemyHumanoid or not enemyRoot then return end

	local flashSmashConfig = CombatConfig.Characters.FastGuy.Abilities.FlashSmash

	if not shouldThrow then
		enemyHumanoid:TakeDamage(flashSmashConfig.Damage)
		return
	end

	local smashWeld = enemyRoot:FindFirstChild("SmashWeld")
	if smashWeld then smashWeld:Destroy() end

	for _, descendant in ipairs(enemy:GetDescendants()) do
		if descendant:IsA("BasePart") then
			descendant.CanCollide = true
			descendant.Massless = false
		end
	end

	playerRoot.Anchored = false
	Ragdoll(enemy, 4)
	spawnRagdollBreaker(enemy, RAGDOLL_BREAKER_RADIUS_SMASH)

	enemyRoot.AssemblyLinearVelocity =
		playerRoot.CFrame.LookVector * flashSmashConfig.PushBack
		+ Vector3.new(0, SMASH_KNOCKBACK_Y, 0)
end)
