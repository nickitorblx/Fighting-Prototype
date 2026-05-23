--!strict
--[[
	Ragdoll
	-------
	Toggles a character between normal animation and physics-based ragdoll.

	Public API:
		Ragdoll(character, seconds)   -- callable, ragdolls for <seconds> then restores
		Ragdoll.enable(character)     -- enable ragdoll, returns motor snapshot
		Ragdoll.disable(character, snapshot)

	Notes:
		- Stores Motor6D state before destroying so we can restore on disable.
		- Cleans up Touched connections, BallSocketConstraints, and Attachments
		  when disabled or when the character despawns.
		- Plays impact sounds when limbs hit something fast (>10 stud/s), rate-limited.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local SOUND_FOLDER = ReplicatedStorage:WaitForChild("Sounds"):WaitForChild("RagdollsSound")
local IMPACT_SPEED_THRESHOLD = 10
local IMPACT_COOLDOWN = 0.25
local DEATH_RAGDOLL_DURATION = 5
local DEFAULT_WALK_SPEED = 13

-- Per-character connection tracking for cleanup
local activeConnections: { [Model]: { RBXScriptConnection } } = {}

type MotorSnapshot = {
	parent: Instance,
	name: string,
	part0: BasePart?,
	part1: BasePart?,
	c0: CFrame,
	c1: CFrame,
}

local Ragdoll = {}

local function playImpactSound(part: BasePart)
	local sounds = SOUND_FOLDER:GetChildren()
	if #sounds == 0 then return end

	local sound = sounds[math.random(1, #sounds)]:Clone() :: Sound
	sound.Volume = 1
	sound.PlayOnRemove = true
	sound.Parent = part
	sound:Destroy()  -- PlayOnRemove triggers on destroy
end

-- Snapshot all Motor6D joints so they can be recreated after ragdoll ends.
local function snapshotMotors(character: Model): { MotorSnapshot }
	local snapshot = {}
	for _, descendant in ipairs(character:GetDescendants()) do
		if descendant:IsA("Motor6D") then
			table.insert(snapshot, {
				parent = descendant.Parent :: Instance,
				name = descendant.Name,
				part0 = descendant.Part0,
				part1 = descendant.Part1,
				c0 = descendant.C0,
				c1 = descendant.C1,
			})
		end
	end
	return snapshot
end

local function restoreMotors(snapshot: { MotorSnapshot })
	for _, info in ipairs(snapshot) do
		local motor = Instance.new("Motor6D")
		motor.Name = info.name
		motor.Part0 = info.part0
		motor.Part1 = info.part1
		motor.C0 = info.c0
		motor.C1 = info.c1
		motor.Parent = info.parent
	end
end

local function trackImpactSounds(character: Model)
	activeConnections[character] = {}
	local lastImpact = 0

	for _, part in ipairs(character:GetDescendants()) do
		if part:IsA("BasePart") then
			local conn = part.Touched:Connect(function(hit)
				if not character:GetAttribute("Ragdoll") then return end
				if not hit or hit:IsDescendantOf(character) then return end

				local speed = part.AssemblyLinearVelocity.Magnitude
				local now = tick()
				if speed > IMPACT_SPEED_THRESHOLD and (now - lastImpact) > IMPACT_COOLDOWN then
					lastImpact = now
					playImpactSound(part)
				end
			end)
			table.insert(activeConnections[character], conn)
		end
	end
end

local function disconnectAll(character: Model)
	local list = activeConnections[character]
	if not list then return end
	for _, conn in ipairs(list) do
		conn:Disconnect()
	end
	activeConnections[character] = nil
end

-- Enable ragdoll. Returns the motor snapshot needed to restore later.
function Ragdoll.enable(character: Model): { MotorSnapshot }?
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not humanoid then return nil end
	if character:GetAttribute("Ragdoll") then return nil end  -- already ragdolled

	local player = Players:GetPlayerFromCharacter(character)
	if player then
		local canAttack = player:FindFirstChild("CanAttack")
		if canAttack then
			(canAttack :: BoolValue).Value = false
		end
	end

	character:SetAttribute("Ragdoll", true)
	humanoid:ChangeState(Enum.HumanoidStateType.Physics)
	humanoid.PlatformStand = true
	humanoid.AutoRotate = false
	humanoid.WalkSpeed = 0

	local snapshot = snapshotMotors(character)

	-- Replace Motor6Ds with BallSocketConstraints so limbs flop
	for _, descendant in ipairs(character:GetDescendants()) do
		if descendant:IsA("Motor6D") then
			local attachment0 = Instance.new("Attachment")
			local attachment1 = Instance.new("Attachment")
			attachment0.CFrame = descendant.C0
			attachment1.CFrame = descendant.C1
			attachment0.Parent = descendant.Part0
			attachment1.Parent = descendant.Part1

			local socket = Instance.new("BallSocketConstraint")
			socket.Attachment0 = attachment0
			socket.Attachment1 = attachment1
			socket.LimitsEnabled = true
			socket.TwistLimitsEnabled = true
			socket.Parent = descendant.Part0
			descendant:Destroy()
		end
	end

	-- Small controlled upward pop so they don't just collapse in place
	local root = character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if root then
		root.AssemblyLinearVelocity += Vector3.new(0, 25, -20)
	end

	trackImpactSounds(character)
	return snapshot
end

-- Restore from ragdoll. snapshot must come from a previous enable() call.
function Ragdoll.disable(character: Model, snapshot: { MotorSnapshot }?)
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not humanoid or humanoid.Health <= 0 then return end
	if not character:GetAttribute("Ragdoll") then return end
	if not snapshot then return end

	local player = Players:GetPlayerFromCharacter(character)
	if player then
		local canAttack = player:FindFirstChild("CanAttack")
		if canAttack then
			(canAttack :: BoolValue).Value = true
		end
	end

	humanoid.WalkSpeed = DEFAULT_WALK_SPEED
	restoreMotors(snapshot)

	for _, obj in ipairs(character:GetDescendants()) do
		if obj:IsA("BallSocketConstraint") or obj:IsA("Attachment") then
			obj:Destroy()
		end
	end

	humanoid.AutoRotate = true
	humanoid.PlatformStand = false
	humanoid:ChangeState(Enum.HumanoidStateType.GettingUp)

	disconnectAll(character)
	character:SetAttribute("Ragdoll", false)
end

-- Callable form: Ragdoll(char, seconds) -- ragdolls and auto-restores
local function ragdollForSeconds(character: Model, seconds: number)
	local snapshot = Ragdoll.enable(character)
	if not snapshot then return end

	task.delay(seconds, function()
		Ragdoll.disable(character, snapshot)
	end)
end

-- Auto-ragdoll on death (for both players and NPCs spawned later)
Players.PlayerAdded:Connect(function(player)
	player.CharacterAdded:Connect(function(character)
		local humanoid = character:WaitForChild("Humanoid") :: Humanoid
		humanoid.Died:Connect(function()
			ragdollForSeconds(character, DEATH_RAGDOLL_DURATION)
		end)
		-- Clean up any leftover connections if the character despawns mid-ragdoll
		character.AncestryChanged:Connect(function(_, parent)
			if not parent then
				disconnectAll(character)
			end
		end)
	end)
end)

-- Make the module callable: Ragdoll(char, seconds)
return setmetatable(Ragdoll, {
	__call = function(_, character: Model, seconds: number)
		ragdollForSeconds(character, seconds)
	end,
}) :: typeof(Ragdoll) & ((Model, number) -> ())
