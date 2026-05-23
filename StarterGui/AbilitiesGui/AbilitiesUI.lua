--!strict
--[[
	AbilitiesUI
	-----------
	Builds an ability button per ability declared in CombatConfig and displays
	a cooldown sweep when AbilityCooldownBindable fires.

	The character to display is announced by AbilityUiBindable:Fire(<characterKey>)
	from the CharacterController.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")

local Bindables = ReplicatedStorage:WaitForChild("Bindables")
local AbilityUiBindable = Bindables:WaitForChild("AbilityUI")
local AbilityCooldownBindable = Bindables:WaitForChild("AbilityCooldown")

local CombatConfig = require(ReplicatedStorage:WaitForChild("Modules"):WaitForChild("CombatConfig"))

local gui = script.Parent
local abilitiesFrame = gui:WaitForChild("AbilitiesFrame")
local template = gui:WaitForChild("Templates"):WaitForChild("Template")

-- Build buttons when a character is announced
AbilityUiBindable.Event:Connect(function(characterKey: string)
	local characterConfig = CombatConfig.Characters[characterKey]
	if not characterConfig then
		warn(string.format("[AbilitiesUI] Unknown character: %q", characterKey))
		return
	end

	-- Clear any previous buttons
	for _, child in ipairs(abilitiesFrame:GetChildren()) do
		if child:IsA("GuiObject") then
			child:Destroy()
		end
	end

	for _, ability in pairs(characterConfig.Abilities) do
		local button = template:Clone()
		button.Parent = abilitiesFrame
		button.Name = ability.Name
		button.LayoutOrder = ability.Slot
		button.AbilityButton.Text = string.format("[%d] %s", ability.Slot, ability.Name)
		button.Visible = true
	end
end)

-- Cooldown sweep: shrink the CooldownFrame over <duration>s
AbilityCooldownBindable.Event:Connect(function(abilityName: string, duration: number)
	local button = abilitiesFrame:FindFirstChild(abilityName)
	if not button then
		warn(string.format("[AbilitiesUI] Ability not found: %q", abilityName))
		return
	end

	local cooldownFrame = button:FindFirstChild("CooldownFrame")
	if not cooldownFrame then
		warn("[AbilitiesUI] CooldownFrame missing on " .. abilityName)
		return
	end

	cooldownFrame.Visible = true
	cooldownFrame.Size = UDim2.new(1, 0, 1, 0)

	local tween = TweenService:Create(
		cooldownFrame,
		TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.In),
		{ Size = UDim2.new(1, 0, 0, 0) }
	)
	tween:Play()
	tween.Completed:Connect(function()
		cooldownFrame.Visible = false
		cooldownFrame.Size = UDim2.new(1, 0, 1, 0)
	end)
end)
