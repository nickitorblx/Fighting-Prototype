# Migration Notes — original → optimized

This document lists every rename and behavioural change applied during the cleanup. Keep it for reference; once everything works you can delete it.

## Renames in Roblox Studio

These renames must be applied **inside Studio** for the new code to find them. The scripts in `src/` already reference the new names.

### Scripts

| Original                                               | New                          |
|--------------------------------------------------------|------------------------------|
| `ServerScriptService.ServerHandler`                    | `CombatServer`               |
| `StarterCharacterScripts.FastGuyMachine`               | `CharacterController`        |
| `StarterCharacterScripts.FastGuyInputs&M1`             | `InputHandler` *(the `&` breaks Rojo)* |
| `StarterGui.AbilitiesGui.AbilitiesScript`              | `AbilitiesUI`                |

### ModuleScripts (under `ReplicatedStorage.Modules`)

| Original          | New             |
|-------------------|-----------------|
| `CombatModule`    | `CombatConfig`  |
| `RagdollModule`   | `Ragdoll`       |
| `AbilitiesModule` | `AbilityUtil`   |
| `Breaker`         | *(unchanged)*   |

### RemoteEvents (under `ReplicatedStorage.Remotes`)

| Original          | New                  |
|-------------------|----------------------|
| `breakremote`     | `BreakerEvent`       |
| `HitboxRemote`    | `HitboxEvent`        |
| `HitboxAbility`   | `AbilityHitboxEvent` |
| `AbilitiesVFX`    | `AbilityVfxEvent`    |
| `DashHitbox`      | `DashHitboxEvent`    |
| `TargetAbilities` | `TargetAbilityEvent` |
| `SmashRemote`     | `SmashEvent`         |
| `RunningEvent`    | *(unchanged)*        |
| `CombatSpeedEvent`| *(unchanged)*        |
| `BlockEvent`      | *(unchanged)*        |
| `DashEvent`       | *(unchanged)*        |

### Runtime values (created by the server at PlayerAdded / CharacterAdded)

| Original (BoolValue / ObjectValue) | New        |
|------------------------------------|------------|
| `Player.CanPunch`                  | `CanAttack`|
| `Character.PvpPlr`                 | `Opponent` |
| `Character.IsBlocking`             | *(unchanged)* |

These are created by the new `CombatServer` automatically; you only need the rename if other places in your game reference the old names.

### Workspace folder (internal to Breaker)

| Original          | New          |
|-------------------|--------------|
| `Workspace.bin`   | `VoxelBin`   |

This folder is created lazily by the Breaker module; if it already exists in your place file, rename it once.

## Bugs fixed (behavioural changes)

These were real bugs in the original code that I fixed during the cleanup. The original symptoms may or may not have been noticeable.

1. **`FastGuyMachine.PlayAbility1` — `player.CanPunch == false`** compared the *BoolValue Instance* against `false`, which is always `false`. The guard never triggered. The new `getCanAttack()` reads `.Value` correctly. → Ability 1 now properly refuses to fire while blocking/dashing.

2. **`FastGuyMachine.PlayAbility2` — broken operator precedence** in `if not HasTarget or TChar == character and PvpPlr ~= nil`. Lua's `and` binds tighter than `or`, so the original was `if (not HasTarget) or (TChar == character and PvpPlr ~= nil)`, which is not what the comment ("if no mouse target, fall back to opponent") suggested. Rewritten as explicit branches.

3. **`ServerHandler.DashHitbox` — nil deref**: `hit.Parent:FindFirstChild("IsBlocking").Value` crashed if the target's `IsBlocking` BoolValue hadn't replicated yet. New code uses a nil-safe helper.

4. **`ServerHandler.HitboxRemote` — opponent assignment before nil check**: the new code only sets `Opponent` after confirming both characters exist.

5. **`RagdollModule` — stale Touched connections**: characters that despawned mid-ragdoll leaked the connection table forever. New code disconnects on `AncestryChanged`.

6. **`FastGuyInputs&M1` — 4 separate WASD booleans**: now reads `UserInputService:IsKeyDown` directly at the moment Q is pressed. Same behaviour, less state.

7. **Removed `PlayAbility3` keybind** — it was never defined (only Abilities 1 and 2 exist in `CombatConfig`), and pressing `3` would error.

## Architectural changes

1. **`_G.AnimationController` is gone.** The controller now exposes its actions as `BindableEvent`s under `character.ControlActions/`. This removes a class of race conditions (`_G` could be unset when the input handler ran first), prevents memory leaks across respawns, and enables future multi-character setups.

2. **`Workspace.GetChildren()` → `Players:GetPlayers()`** for target iteration in hitboxes. O(numPlayers) vs O(everything in workspace).

3. **VFX templates cached at module load** instead of being looked up via `game.ReplicatedStorage.VFX.X` on every hit.

4. **Dash unified**: 4 near-identical functions (`PlayFrontDash`, `PlayBDash`, `PlayLDash`, `PlayRDash`) became one `performDash(direction)`.

5. **`CombatConfig.Abilities[*].Number` → `.Slot`** — clearer that it's a UI slot, not a hit count or damage tier.

## Things deliberately NOT changed

- `CameraSmooth`, `ShiftLock`, `Maid`, `Spring`, `Signal`, `clampMagnitude`, `Constants` — third-party / community libraries, kept as-is.
- The `Animate` scripts in Workspace.Rig and ServerStorage — Roblox stock animate.
- `DataStore` keys, character names (`FastGuy`), animation asset IDs — unchanged so existing data and assets still work.
- `Workspace.bin` `CollisionGroup = "Debry"` — kept the typo'd name to avoid breaking your collision group config; rename it both places if you want.
