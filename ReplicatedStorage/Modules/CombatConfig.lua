--!strict
--[[
	CombatConfig
	------------
	Pure data module. Holds character stats and ability definitions used by
	both client and server. Kept in ReplicatedStorage.Modules.

	Adding a new character: copy the FastGuy entry, give it a unique key,
	and reference it from CharacterController via Characters[<key>].
]]

export type AbilityConfig = {
	Name: string,
	Slot: number,        -- UI slot (1, 2, 3...). Maps to keyboard 1/2/3.
	Cooldown: number,
	Damage: number,
	Range: number,
	PushBack: number,
	MaxHits: number?,    -- For multi-hit abilities (e.g. RapidPunches)
	Distance: number?,   -- For targeted abilities (e.g. FlashSmash)
}

export type CharacterConfig = {
	Health: number,
	MaxHealth: number,
	Attack: number,
	AttackSpeed: number,
	AttackRange: number,
	MaxHits: number,
	PushBack: number,
	Abilities: { [string]: AbilityConfig },
}

local CombatConfig = {}

CombatConfig.Characters = {
	FastGuy = {
		Health = 100,
		MaxHealth = 100,
		Attack = 3,
		AttackSpeed = 0.2,
		AttackRange = 4,
		MaxHits = 4,
		PushBack = 150,
		Abilities = {
			RapidPunches = {
				Name = "Rapid Punches",
				Slot = 1,
				Cooldown = 15,
				Damage = 2,
				Range = 4,
				MaxHits = 16,
				PushBack = 170,
			},
			FlashSmash = {
				Name = "Flash Smash",
				Slot = 2,
				Cooldown = 20,
				Damage = 10,
				Range = 3,
				PushBack = 300,
				Distance = 100,
			},
		},
	},
} :: { [string]: CharacterConfig }

return CombatConfig
