# Battleground

A Roblox combat game featuring a chained M1 combo, blocking, directional dashes, voxel-destructible walls, ragdoll physics, and ability cooldowns. Built in Luau with a server-authoritative architecture.

## Controls

| Input            | Action                          |
|------------------|---------------------------------|
| Left Click       | Melee combo (M1) - 4-hit chain  |
| F (hold)         | Block                           |
| Q + W/A/S/D      | Directional dash                |
| 1                | Ability: Rapid Punches          |
| 2                | Ability: Flash Smash            |

## Repo layout

The folders mirror the Roblox DataModel hierarchy, so you always know where each script lives in Studio:

```
ReplicatedStorage/
  Modules/
    CombatConfig.lua   -- Character + ability stats (data only)
    AbilityUtil.lua    -- Client helpers: target picking, hitbox requests, VFX
    Ragdoll.lua        -- Physics ragdoll toggle with auto-restore
    Breaker.lua        -- Voxel-based destructible parts

ServerScriptService/
  CombatServer.lua     -- Authoritative combat logic + hitbox validation

StarterPlayer/
  StarterCharacterScripts/
    CharacterController.lua  -- State machine, animation, action API
    InputHandler.lua         -- Mouse + keyboard -> ControlActions

StarterGui/
  AbilitiesGui/
    AbilitiesUI.lua    -- Cooldown overlay for ability buttons
```

## Action API

The character controller exposes its actions through `BindableEvent`s under `character.ControlActions/`:

```
ControlActions/
  M1
  BlockStart / BlockEnd
  DashFront / DashBack / DashLeft / DashRight
  Ability1
  Ability2
```

`InputHandler` fires these events. This keeps inputs and logic decoupled - controllers can be tested in isolation, and future input sources (mobile, controller) only need to fire the same events.

## Server / client split

- **Damage, knockback, ragdoll, ability hitbox resolution** - server only.
- **Animation playback, cooldown UI, movement state** - client.
- The server cross-checks each ability's claimed origin against the player's `HumanoidRootPart` position (`ANTI_EXPLOIT_RADIUS = 15`) before accepting the hitbox.

## Required instances in the place file

These need to exist in the place file (created in Studio, not in this repo):

```
ReplicatedStorage/
  Remotes/
    BreakerEvent, HitboxEvent, BlockEvent, RunningEvent, CombatSpeedEvent,
    DashEvent, AbilityHitboxEvent, AbilityVfxEvent, DashHitboxEvent,
    TargetAbilityEvent, SmashEvent       -- all RemoteEvents
  Bindables/
    AbilityUI, AbilityCooldown           -- BindableEvents
  Modules/                                -- (the .lua files in this repo go here)
  VFX/
    Punch, Block, PunchPlr, RapidPunches  -- particle templates
  Sounds/
    Break, RagdollsSound/, HitSounds/Hits/, HitSounds/ParryWin, HitSounds/AirHit,
    Abilities/Rapid Punches
  Anims/
    FastGuy/                              -- animation library (see CharacterController for shape)

StarterGui/
  AbilitiesGui/
    AbilitiesFrame
    Templates/Template/AbilityButton, CooldownFrame
```

## Adding a character

1. Add an entry to `CombatConfig.Characters` (see the `FastGuy` example).
2. Add an animation folder under `ReplicatedStorage.Anims/<key>` matching the same shape (`Idle`, `Run`, `M1_1`..`M1_4`, `Movement.*`, `Abilities.*`).
3. Have the controller call `AbilityUiBindable:Fire("<key>")` on spawn.

## Workflow

This repo holds the source of the scripts only - the place file (.rbxl) lives in Studio.

- To **update Studio from this repo**: open each `.lua` file, copy the contents, and paste into the matching script in Studio (the path matches the folder layout).
- To **back up changes from Studio**: open each script in Studio, copy the source, and paste over the matching `.lua` file here, then commit.

For the bugs and architectural changes applied during the original cleanup, see `docs/MIGRATION.md`.
