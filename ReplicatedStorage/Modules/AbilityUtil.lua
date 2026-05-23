--!strict
--[[
	AbilityUtil
	-----------
	Client-side helpers for ability execution: target acquisition, hitbox
	requests, and one-shot VFX playback.

	The hitbox is created on the server (via AbilityHitboxEvent); this module
	just forwards the request.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Debris = game:GetService("Debris")

local Remotes = ReplicatedStorage:WaitForChild("Remotes")
local AbilityHitboxEvent = Remotes:WaitForChild("AbilityHitboxEvent")

local AbilityUtil = {}

--[[
	Returns (hasTarget, character) by inspecting the mouse target.
	A valid target is any Model with a Humanoid (includes NPCs/dummies).
	IsBlocking is NOT required -- the server resolves block state at hit time.
]]
function AbilityUtil.getMouseTarget(mouse: Mouse): (boolean, Model?)
	if not mouse then
		return false, nil
	end

	local target = mouse.Target
	if not target or not target.Parent then
		return false, nil
	end

	local character = target.Parent
	if not character:IsA("Model") then
		return false, nil
	end

	if character:FindFirstChildOfClass("Humanoid") then
		return true, character
	end
	return false, nil
end

--[[
	Asks the server to spawn a hitbox at <position> with <radius>.
	<blockable> controls whether the hit is absorbed by an enemy's guard.
]]
function AbilityUtil.requestHitbox(
	radius: number,
	position: Vector3,
	damage: number,
	blockable: boolean,
	characterName: string,
	abilityName: string
)
	AbilityHitboxEvent:FireServer(radius, position, damage, blockable, characterName, abilityName)
end

--[[
	Clones a VFX template (Attachment or Folder of attachments) onto <bodyPart>,
	emits all ParticleEmitters once, and auto-cleans after <duration>s.
	If <emitCount> is nil, ParticleEmitters use their own EmitCount attribute or 10.
]]
function AbilityUtil.playVfx(vfxTemplate: Instance, bodyPart: BasePart, emitCount: number?, duration: number?)
	local clone = vfxTemplate:Clone()

	if clone:IsA("Attachment") then
		clone.Parent = bodyPart

		if emitCount then
			for _, descendant in ipairs(clone:GetDescendants()) do
				if descendant:IsA("ParticleEmitter") then
					descendant:Emit(emitCount)
				end
			end
		end

		if duration then
			Debris:AddItem(clone, duration)
		end

	elseif clone:IsA("Folder") then
		for _, child in ipairs(clone:GetChildren()) do
			child.Parent = bodyPart

			if emitCount and child:IsA("ParticleEmitter") then
				child:Emit(emitCount)
			end

			if duration then
				Debris:AddItem(child, duration)
			end
		end
		clone:Destroy()
	end
end

return AbilityUtil
