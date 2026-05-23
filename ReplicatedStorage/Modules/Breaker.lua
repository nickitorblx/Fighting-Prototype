--!strict
--[[
	Breaker
	-------
	Voxel-based destructible parts. When a sphere intersects a Breakable part,
	the part is recursively split into 8 child voxels until the intersecting
	pieces are small enough to either despawn or fly off as debris.

	Performance:
		- Uses a recycling "bin" folder under Workspace so we reuse old voxel
		  parts instead of allocating new ones every break.
		- Walls are restored to their original size/CFrame after RESTORE_DELAY.

	Public API:
		Breaker.createSphere(position, size)  -- creates the breaking volume
		Breaker.createVoxel(part, sphere)     -- splits <part> against <sphere>
		Breaker.breakAt(part, pos, size)      -- client helper, fires server
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local Debris = game:GetService("Debris")

local BREAK_REMOTE = ReplicatedStorage:WaitForChild("Remotes"):WaitForChild("BreakerEvent")
local BREAK_SOUND = ReplicatedStorage:WaitForChild("Sounds"):WaitForChild("Break")

local RESTORE_DELAY = 25            -- seconds before broken wall regenerates
local MIN_VOXEL_VOLUME = 1.5 ^ 3    -- below this, the voxel either despawns or becomes debris
local DEBRIS_CHANCE = 20            -- 1-in-N chance a tiny voxel flies off instead of despawning
local DEBRIS_VELOCITY = 10
local DEBRIS_LIFETIME = 3
local POSITION_EPSILON = 1e-6

-- Lazy-create the bin folder so we don't depend on workspace setup order
local function getBin(): Folder
	local bin = workspace:FindFirstChild("VoxelBin") :: Folder?
	if not bin then
		bin = Instance.new("Folder")
		bin.Name = "VoxelBin"
		bin.Parent = workspace
	end
	return bin
end

-- Park a part in the bin: anchored, hidden far below the map, ready to reuse
local function recyclePart(part: BasePart)
	part.Anchored = true
	part.CanCollide = false
	part.AssemblyLinearVelocity = Vector3.zero
	part.AssemblyAngularVelocity = Vector3.zero
	part.CFrame = CFrame.new(0, -10000, 0)
	part.Parent = getBin()
end

local function takeFromBin(): BasePart?
	local children = getBin():GetChildren()
	local count = #children
	if count > 0 then
		local part = children[count] :: BasePart
		part.Parent = nil
		return part
	end
	return nil
end

-- After a wall breaks, restore it to its original state. Push players out
-- if they happened to be standing inside the restoration volume.
local function scheduleRestore(data: {
	size: Vector3, cframe: CFrame, color: Color3,
	material: Enum.Material, parent: Instance, folder: Folder,
}, delay: number)
	task.delay(delay, function()
		if data.folder and data.folder.Parent then
			for _, descendant in ipairs(data.folder:GetDescendants()) do
				if descendant:IsA("BasePart") then
					recyclePart(descendant)
				end
			end
			data.folder:Destroy()
		end

		local restored = Instance.new("Part")
		restored.Size = data.size
		restored.CFrame = data.cframe
		restored.Color = data.color
		restored.Material = data.material
		restored.Anchored = true
		restored.Parent = data.parent
		restored:SetAttribute("Breakable", true)

		-- Eject any players caught inside the restored part
		local halfSize = data.size / 2
		for _, player in ipairs(Players:GetPlayers()) do
			local character = player.Character
			local hrp = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
			if hrp then
				local relative = restored.CFrame:PointToObjectSpace(hrp.Position)
				if math.abs(relative.X) <= halfSize.X
					and math.abs(relative.Y) <= halfSize.Y
					and math.abs(relative.Z) <= halfSize.Z
				then
					local direction = (hrp.Position - restored.Position)
					if direction.Magnitude == 0 then
						direction = Vector3.new(0, 1, 0)
					else
						direction = direction.Unit
					end
					hrp.CFrame = hrp.CFrame + direction * halfSize.Magnitude
				end
			end
		end
	end)
end

local function isVoxelTouchingSphere(voxel: BasePart, sphere: BasePart): boolean
	local voxelHalf = voxel.Size / 2
	local voxelPos = voxel.Position
	local spherePos = sphere.Position
	local sphereRadius = sphere.Size.X / 2

	local closest = Vector3.new(
		math.clamp(spherePos.X, voxelPos.X - voxelHalf.X, voxelPos.X + voxelHalf.X),
		math.clamp(spherePos.Y, voxelPos.Y - voxelHalf.Y, voxelPos.Y + voxelHalf.Y),
		math.clamp(spherePos.Z, voxelPos.Z - voxelHalf.Z, voxelPos.Z + voxelHalf.Z)
	)
	return (closest - spherePos).Magnitude <= sphereRadius
end

-- Returns true if the voxel should keep recursing, false if it was consumed.
local function processSmallVoxel(part: BasePart, sphere: BasePart): boolean
	local volume = part.Size.X * part.Size.Y * part.Size.Z
	if not (isVoxelTouchingSphere(part, sphere) and volume <= MIN_VOXEL_VOLUME) then
		return true
	end

	-- Small chance to fly off as debris instead of silently despawning
	if math.random(0, DEBRIS_CHANCE) == 0 then
		part.CollisionGroup = "Debry"  -- keeping legacy collision group name
		part.Anchored = false
		part.Size = Vector3.new(1, 1, 1)

		local direction = (sphere.Position - part.Position).Unit
		local bodyVelocity = Instance.new("BodyVelocity")
		bodyVelocity.Velocity = direction * DEBRIS_VELOCITY
		bodyVelocity.MaxForce = Vector3.new(4000, 4000, 4000)
		bodyVelocity.Parent = part
		Debris:AddItem(bodyVelocity, 0.2)
		Debris:AddItem(part, DEBRIS_LIFETIME)
		return false
	end

	recyclePart(part)
	return false
end

-- Merge two adjacent voxels of similar size to keep the voxel count down
local function compareSize(a: BasePart, b: BasePart): boolean
	local matches = 0
	if a.Size.X == b.Size.X then matches += 1 end
	if a.Size.Y == b.Size.Y then matches += 1 end
	if a.Size.Z == b.Size.Z then matches += 1 end
	return matches >= 2
end

local function getRelativeDirection(a: BasePart, b: BasePart): string
	local relative = a.CFrame:PointToObjectSpace(b.Position)
	local ax, ay, az = math.abs(relative.X), math.abs(relative.Y), math.abs(relative.Z)

	if ax > ay and ax > az then
		return relative.X > 0 and "Right" or "Left"
	elseif ay > ax and ay > az then
		return relative.Y > 0 and "Up" or "Down"
	else
		return relative.Z > 0 and "Back" or "Front"
	end
end

local function mergeVoxels(a: BasePart, b: BasePart)
	-- Axis-aligned exact-match cases: extend along the differing axis
	if a.Size.X ~= b.Size.X and a.Size.Y == b.Size.Y and a.Size.Z == b.Size.Z then
		a.Size += Vector3.new(b.Size.X, 0, 0)
		a.CFrame *= CFrame.new(b.Size.X / 2, 0, 0)
		b:Destroy()
		return
	end
	if a.Size.Y ~= b.Size.Y and a.Size.X == b.Size.X and a.Size.Z == b.Size.Z then
		a.Size += Vector3.new(0, b.Size.Y, 0)
		a.CFrame *= CFrame.new(0, b.Size.Y / 2, 0)
		b:Destroy()
		return
	end
	if a.Size.Z ~= b.Size.Z and a.Size.X == b.Size.X and a.Size.Y == b.Size.Y then
		a.Size += Vector3.new(0, 0, b.Size.Z)
		a.CFrame *= CFrame.new(0, 0, b.Size.Z / 2)
		b:Destroy()
		return
	end

	-- Fallback: extend in whichever cardinal direction B sits relative to A
	local direction = getRelativeDirection(a, b)
	if direction == "Front" then
		a.Size += Vector3.new(0, 0, b.Size.Z)
		a.CFrame *= CFrame.new(0, 0, -b.Size.Z / 2)
	elseif direction == "Back" then
		a.Size += Vector3.new(0, 0, b.Size.Z)
		a.CFrame *= CFrame.new(0, 0, b.Size.Z / 2)
	elseif direction == "Left" then
		a.Size += Vector3.new(b.Size.X, 0, 0)
		a.CFrame *= CFrame.new(-b.Size.X / 2, 0, 0)
	elseif direction == "Right" then
		a.Size += Vector3.new(b.Size.X, 0, 0)
		a.CFrame *= CFrame.new(b.Size.X / 2, 0, 0)
	elseif direction == "Up" then
		a.Size += Vector3.new(0, b.Size.Y, 0)
		a.CFrame *= CFrame.new(0, b.Size.Y / 2, 0)
	elseif direction == "Down" then
		a.Size += Vector3.new(0, b.Size.Y, 0)
		a.CFrame *= CFrame.new(0, -b.Size.Y / 2, 0)
	end
	b:Destroy()
end

local function areAdjacent(a: BasePart, b: BasePart): boolean
	local size = a.Size
	local diff = a.Position - b.Position
	local dx, dy, dz = math.abs(diff.X), math.abs(diff.Y), math.abs(diff.Z)

	local stepX = math.abs(dx - size.X) < POSITION_EPSILON
	local stepY = math.abs(dy - size.Y) < POSITION_EPSILON
	local stepZ = math.abs(dz - size.Z) < POSITION_EPSILON

	local alignedX = dx < POSITION_EPSILON
	local alignedY = dy < POSITION_EPSILON
	local alignedZ = dz < POSITION_EPSILON

	if stepX and alignedY and alignedZ then return true end
	if stepY and alignedX and alignedZ then return true end
	if stepZ and alignedX and alignedY then return true end
	return false
end

local Breaker = {}

function Breaker.createSphere(position: Vector3, size: number): BasePart
	local sphere = Instance.new("Part")
	sphere.Shape = Enum.PartType.Ball
	sphere.Size = Vector3.new(size, size, size)
	sphere.Color = Color3.fromRGB(255, 0, 0)
	sphere.Material = Enum.Material.Neon
	sphere.Anchored = true
	sphere.CanCollide = false
	sphere.CFrame = CFrame.new(position)
	sphere.Parent = workspace
	return sphere
end

local voxelIndex = 0

function Breaker.createVoxel(part: BasePart, sphere: BasePart, parentFolder: Folder?)
	-- First call for this wall: capture original state and schedule restore
	if not parentFolder then
		local existing = part.Parent:FindFirstChild("Voxels_" .. part.Name) :: Folder?
		if existing then
			parentFolder = existing
		else
			local folder = Instance.new("Folder")
			folder.Name = "Voxels_" .. part.Name
			folder.Parent = part.Parent
			parentFolder = folder

			scheduleRestore({
				size = part.Size,
				cframe = part.CFrame,
				color = part.Color,
				material = part.Material,
				parent = part.Parent,
				folder = folder,
			}, RESTORE_DELAY)
		end
	end

	BREAK_SOUND:Play()

	if not processSmallVoxel(part, sphere) then
		return
	end

	local halfSize = part.Size / 2
	local quarterSize = halfSize / 2

	for x = 0, 1 do
		for y = 0, 1 do
			for z = 0, 1 do
				local voxel = takeFromBin() or part:Clone()
				voxelIndex += 1
				voxel.Name = "voxel" .. voxelIndex
				voxel.Anchored = true
				voxel.Size = halfSize

				local localOffset = Vector3.new(
					x * halfSize.X,
					y * halfSize.Y,
					z * halfSize.Z
				)
				voxel.CFrame = part.CFrame * CFrame.new(localOffset - quarterSize)
				voxel.Parent = parentFolder

				if isVoxelTouchingSphere(voxel, sphere) then
					Breaker.createVoxel(voxel, sphere, parentFolder)
				elseif parentFolder then
					-- Try merging with an existing same-size adjacent voxel
					for _, other in ipairs(parentFolder:GetChildren()) do
						if other ~= voxel and other:IsA("BasePart")
							and compareSize(voxel, other)
							and areAdjacent(voxel, other)
						then
							mergeVoxels(voxel, other)
							break
						end
					end
				end
			end
		end
	end

	recyclePart(part)
end

function Breaker.breakAt(part: BasePart, position: Vector3, size: number)
	BREAK_REMOTE:FireServer(part, position, size)
end

return Breaker
