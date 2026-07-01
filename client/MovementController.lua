local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local StandlessConfig = require(Shared.Config:WaitForChild("StandlessConfig"))
local FrameworkFolder = Shared:WaitForChild("Framework")
local PoolManager = require(FrameworkFolder:WaitForChild("PoolManager"))
local CombatRules = require(FrameworkFolder:WaitForChild("CombatRules"))

local LocalPlayer = Players.LocalPlayer

local DEFAULT_MOVEMENT_CATEGORY = "Movement"
local DEFAULT_MOVEMENT_STYLE = "Default"

local MOVEMENT_RAYCAST_INCLUDED = {"Map", "Destructables", "Destructibles", "Destructible"}

local function getMovementRaycastRoots()
	local roots = {}
	local world = workspace:FindFirstChild("World")
	if not world then return roots end
	for _, name in MOVEMENT_RAYCAST_INCLUDED do
		local folder = world:FindFirstChild(name)
		if folder then
			table.insert(roots, folder)
		end
	end
	return roots
end

local function createMovementRaycastParams()
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Include
	params.FilterDescendantsInstances = getMovementRaycastRoots()
	params.IgnoreWater = true
	return params
end

local MovementController = {}
MovementController.__index = MovementController

function MovementController.StartClass()
	local self = PoolManager:GetPool("Character"):CreateClass(MovementController, "MovementController")

	self.Player = LocalPlayer
	self.Character = self.Player.Character or self.Player.CharacterAdded:Wait()
	self.Humanoid = self.Character:WaitForChild("Humanoid")
	self.RootPart = self.Character:WaitForChild("HumanoidRootPart")

	self.RunMultiplier = 2
	self.IsRunning = false
	self.DashCooldown = 0.8
	self.CanDash = true
	self.JumpCooldown = 0.7
	self._lastJumpTime = 0

	self.IsWallRiding = false
	self.WallRideCooldown = 0
	self.WallRideElapsed = 0
	self.WallRideNormal = nil
	self.WallRideDirection = nil
	self.WallRideIntoWall = nil
	self.WallRideSide = nil
	self.WallRideAnimLength = nil
	self.WallRideAnimName = nil
	self.WallRideHopAnimName = nil

	self.IsWallClimbing = false
	self.WallClimbCooldown = 0

	self.IsVaulting = false
	self.VaultCooldown = 0

	self.IsDashing = false
	self.DashDirection = nil
	self.DashAnimName = nil

	self._pendingVault = nil
	self._pendingWallRide = nil
	self._pendingWallClimb = nil

	MovementController._instance = self
	return self
end

function MovementController:EnsureDependencies()
	if self.InputController then return end
	self.InputController = require(script.Parent.InputController)._instance
	self.CharController = require(script.Parent.CharacterController)._instance
	self.AnimController = require(script.Parent.AnimationController)._instance
	self.StatusHandler = require(script.Parent.StatusHandler)._instance
	self.StandCtrl = require(script.Parent.StandController)._instance
	self.CombatCtrl = require(script.Parent.CombatController)._instance
end

function MovementController:IsRunLocked()
	local combat = self.CombatCtrl
	return combat and combat.RunLockUntil and os.clock() < combat.RunLockUntil
end

function MovementController:IsHardMovementLocked()
	local statusRegistry = self.CharController and self.CharController.StatusRegistry
	if CombatRules.IsMovementLocked(statusRegistry) then return true end
	if self.Character and self.Character:GetAttribute("Ragdolled") == true then return true end
	if self.Humanoid and self.Humanoid.PlatformStand then return true end
	return false
end

function MovementController:IsCombatLookLocked()
	local combat = self.CombatCtrl
	if not combat then return false end
	if combat.IsM1LookLocked then
		return combat:IsM1LookLocked()
	end
	return os.clock() < (combat.M1LookLockUntil or 0)
end

function MovementController:UpdateRunLock()
	if not self.CharController then return end
	local SM = self.CharController.StateManager
	if not SM then return end
	if self:IsRunLocked() then
		if SM.HeldKeys["Run"] then
			SM.HeldKeys["Run"] = false
			SM.ProcessedHeldKeys["Run"] = false
		end
	else
		if UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) and not SM.HeldKeys["Run"] then
			SM.HeldKeys["Run"] = true
			SM.ProcessedHeldKeys["Run"] = true
		end
	end
end

function MovementController:GetMovementConfig()
	if self.StandCtrl then
		local config = self.StandCtrl:GetMovementConfig()
		if config then return config end
	end

	return StandlessConfig.MovementConfig
end

function MovementController:ResolveMovementAnim(name)
	local config = self:GetMovementConfig()
	local category = config and config.MovementAnimCategory or DEFAULT_MOVEMENT_CATEGORY
	local style = config and config.MovementAnimStyle or DEFAULT_MOVEMENT_STYLE
	return category, style, name
end

function MovementController:PlayMovementAnim(name, priority, fade, looped)
	local category, style, animName = self:ResolveMovementAnim(name)
	local anim = self.AnimController:GetAnimation(category, style, animName)
	if not anim then return nil end
	anim.Priority = priority or Enum.AnimationPriority.Action
	if looped ~= nil then
		anim.Looped = looped
	end
	self.AnimController:CancelEndSlowdown(anim)
	anim:Play(fade or 0.1)
	self.AnimController:SlowLastFrames(anim)
	return anim
end

function MovementController:StopMovementAnim(name, fade)
	local category, style, animName = self:ResolveMovementAnim(name)
	self.AnimController:StopAnimation(category, style, animName, fade or 0.2)
end

function MovementController:StopAllMovementAnims(fade)
	for _, name in {"WallrunLeft1", "WallrunRight1", "WallrunLeft2", "WallrunRight2", "Vault1", "Vault2", "Vault3", "LedgeClimb", "Fall", "Jump"} do
		self:StopMovementAnim(name, fade or 0.2)
	end
end

function MovementController:RestoreBaseAnims(fadeIn)
	local config = self:GetMovementConfig()
	local restoreFade = fadeIn or (config and config.BaseAnimRestoreFade) or 0.08
	self.AnimController:RestoreWalk(restoreFade)
end

function MovementController:DetectWall()
	local root = self.RootPart
	if not root then return nil, nil end

	local params = createMovementRaycastParams()

	local right = root.CFrame.RightVector
	local origin = root.Position
	local rightResult = workspace:Raycast(origin, right * 3, params)
	local leftResult = workspace:Raycast(origin, -right * 3, params)

	if rightResult and math.abs(rightResult.Normal.Y) < 0.3 then
		return rightResult, "Right"
	end
	if leftResult and math.abs(leftResult.Normal.Y) < 0.3 then
		return leftResult, "Left"
	end
	return nil, nil
end

function MovementController:StartWallRide(wallResult, side)
	if self.IsWallRiding then return end
	if self.IsWallClimbing then return end
	if self.IsVaulting then return end

	local config = self:GetMovementConfig()
	if not config then return end

	self.IsWallRiding = true
	self.WallRideElapsed = 0
	self.WallRideNormal = wallResult.Normal
	self.WallRideSide = side
	self.AnimController:ClearWalk()

	local facing = self.RootPart.CFrame.LookVector
	local flatFacing = Vector3.new(facing.X, 0, facing.Z)
	local wallForward
	if flatFacing.Magnitude > 0.01 then
		wallForward = flatFacing - wallResult.Normal * flatFacing:Dot(wallResult.Normal)
	end
	if not wallForward or wallForward.Magnitude < 0.05 then
		wallForward = wallResult.Normal:Cross(Vector3.new(0, 1, 0))
		if wallForward.Magnitude < 0.01 then
			wallForward = self.RootPart.CFrame.LookVector
		elseif flatFacing.Magnitude > 0.01 and wallForward:Dot(flatFacing.Unit) < 0 then
			wallForward = -wallForward.Unit
		else
			wallForward = wallForward.Unit
		end
	else
		wallForward = wallForward.Unit
	end
	self.WallRideDirection = wallForward

	local forwardSpeed = config.WallRideSpeed * 1.6
	local upSpeed = config.WallRideSpeed * 0.55
	local intoWallDir = -wallResult.Normal
	self.WallRideIntoWall = intoWallDir
	self.StatusHandler.VelocityRegistry:AddValue("WallRide", wallForward * forwardSpeed + intoWallDir * 4 + Vector3.new(0, upSpeed, 0), 6)
	self.StatusHandler.JumpPowerRegistry:AddValue("WallRide", 0, 6)

	local lookCF = CFrame.lookAt(Vector3.zero, wallForward)
	self.StatusHandler.RotationRegistry:AddValue("WallRide", lookCF, 6)

	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Freefall, false)

	self:StopMovementAnim("Fall", 0.1)
	local rideAnimName = side == "Left" and "WallrunLeft1" or "WallrunRight1"
	local hopAnimName = side == "Left" and "WallrunLeft2" or "WallrunRight2"
	local rideAnimSpeed = config.WallRideAnimSpeed or 1.2
	local rideAnim = self:PlayMovementAnim(rideAnimName, Enum.AnimationPriority.Action2, 0.05, true)
	if rideAnim then
		rideAnim:AdjustSpeed(rideAnimSpeed)
	end
	self.WallRideAnimName = rideAnimName
	self.WallRideHopAnimName = hopAnimName
	self.WallRideAnimLength = config.WallRideDuration or 0.5


	if side == "Left" then
		self:SetCameraEffect(math.rad(-3))
	else
		self:SetCameraEffect(math.rad(3))
	end
end

function MovementController:EndWallRide(wallJump, isEarly)
	if not self.IsWallRiding then return end

	local side = self.WallRideSide
	self.IsWallRiding = false
	self.WallRideCooldown = tick()

	local SM = self.CharController.StateManager
	SM.ProcessedHeldKeys["WallRide"] = false
	SM.HeldKeys["WallRide"] = false

	self.StatusHandler.VelocityRegistry:RemoveValue("WallRide")
	self.StatusHandler.JumpPowerRegistry:RemoveValue("WallRide")
	self.StatusHandler.RotationRegistry:RemoveValue("WallRide")

	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Freefall, true)

	self:ClearCameraEffect()

	local rideAnimName = self.WallRideAnimName or (side == "Left" and "WallrunLeft1" or "WallrunRight1")
	local hopAnimName = self.WallRideHopAnimName or (side == "Left" and "WallrunLeft2" or "WallrunRight2")
	local restoreDelay = 0

	if wallJump then
		self:StopMovementAnim(rideAnimName, 0.04)
	else
		self:StopMovementAnim(rideAnimName, 0.06)
	end

	local hopAnim = nil
	if wallJump and self.WallRideNormal then
		local config = self:GetMovementConfig() or {}
		local hopAnimSpeed = config.WallHopOffAnimSpeed or 1.5
		hopAnim = self:PlayMovementAnim(hopAnimName, Enum.AnimationPriority.Action2, 0.03, false)
		if hopAnim then
			hopAnim:AdjustSpeed(hopAnimSpeed)
			restoreDelay = hopAnim.Length and hopAnim.Length > 0 and (hopAnim.Length / hopAnimSpeed) or ((config.WallHopOffDuration or 0.5) / hopAnimSpeed)
		else
			restoreDelay = (config.WallHopOffDuration or 0.5) / hopAnimSpeed
		end
		local forwardForce = config.WallJumpForwardForce or 46
		local awayForce = config.WallJumpAwayForce or 28
		local upForce = config.WallJumpUpForce or 34
		local forward = self.WallRideDirection or self.RootPart.CFrame.LookVector
		local jumpDir = forward * forwardForce + self.WallRideNormal * awayForce + Vector3.new(0, upForce, 0)
		self.StatusHandler.VelocityRegistry:AddValue("WallJump", jumpDir, 5)
		task.delay(0.18, function()
			self.StatusHandler.VelocityRegistry:RemoveValue("WallJump")
		end)
	end

	self.WallRideNormal = nil
	self.WallRideDirection = nil
	self.WallRideSide = nil
	self.WallRideAnimLength = nil
	self.WallRideAnimName = nil
	self.WallRideHopAnimName = nil
	if restoreDelay > 0 then
		task.delay(restoreDelay, function()
			if hopAnim and hopAnim.IsPlaying then
				hopAnim.Stopped:Wait()
			end
			if not self.IsWallRiding and not self.IsWallClimbing and not self.IsVaulting then
				self:RestoreBaseAnims()
			end
		end)
	else
		self:RestoreBaseAnims()
	end
end

function MovementController:UpdateWallRide(dt)
	if not self.IsWallRiding then return end

	local config = self:GetMovementConfig()
	if not config then
		self:EndWallRide(false)
		return
	end

	self.WallRideElapsed = self.WallRideElapsed + dt

	local effectiveDuration = config.WallRideDuration or 0.5

	if self.WallRideElapsed >= effectiveDuration then
		self:EndWallRide(true)
		return
	end

	local wallResult, _ = self:DetectWall()
	if not wallResult then
		self:EndWallRide(true, true)
		return
	end

	if self.WallRideDirection and self.WallRideSide then
		local aheadParams = createMovementRaycastParams()
		local aheadOrigin = self.RootPart.Position + self.WallRideDirection * 3
		local rightVec = self.RootPart.CFrame.RightVector
		local sideCast = (self.WallRideSide == "Right") and (rightVec * 3) or (-rightVec * 3)
		local aheadResult = workspace:Raycast(aheadOrigin, sideCast, aheadParams)
		if not aheadResult or math.abs(aheadResult.Normal.Y) >= 0.3 then
			self:EndWallRide(true, true)
			return
		end
	end

	self.WallRideNormal = wallResult.Normal
	local wallUp = Vector3.new(0, 1, 0)
	local newForward = wallResult.Normal:Cross(wallUp).Unit
	if self.WallRideDirection and newForward:Dot(self.WallRideDirection) < 0 then
		newForward = -newForward
	end
	if self.WallRideDirection then
		self.WallRideDirection = self.WallRideDirection:Lerp(newForward, math.clamp(dt * 8, 0, 1))
	else
		self.WallRideDirection = newForward
	end
	self.WallRideIntoWall = -wallResult.Normal

	local progress = self.WallRideElapsed / effectiveDuration
	local forwardSpeed = config.WallRideSpeed * 1.6
	local upCurve = config.WallRideSpeed * 0.55 * (1 - progress)
	local desiredWallDist = 1.5
	local fromWall = self.RootPart.Position - wallResult.Position
	local currentDist = fromWall:Dot(wallResult.Normal)
	local wallPull = wallResult.Normal * ((desiredWallDist - currentDist) * 15)
	local vel = self.WallRideDirection * forwardSpeed + wallPull + Vector3.new(0, math.max(upCurve, 0), 0)
	local existing = self.StatusHandler.VelocityRegistry.Values["WallRide"]
	if existing then
		existing.Value = vel
	end

	local lookCF = CFrame.lookAt(Vector3.zero, self.WallRideDirection)
	local rotExisting = self.StatusHandler.RotationRegistry.Values["WallRide"]
	if rotExisting then
		rotExisting.Value = lookCF
	end
end

function MovementController:CheckWallRideStart()
	if self.IsWallRiding then return end
	if self.IsWallClimbing then return end
	if self.IsVaulting then return end

	local config = self:GetMovementConfig()
	if not config or not config.CanWallRide then return end

	if tick() - self.WallRideCooldown < 0.5 then return end
	if tick() - self.WallClimbCooldown < 0.3 then return end

	if self.Humanoid.FloorMaterial ~= Enum.Material.Air then return end

	if not UserInputService:IsKeyDown(Enum.KeyCode.Space) then return end

	local moveDir = self.Humanoid.MoveDirection
	local moveFlat = Vector3.new(moveDir.X, 0, moveDir.Z)
	if moveFlat.Magnitude < 0.1 then return end

	local facing = self.RootPart.CFrame.LookVector
	local facingFlat = Vector3.new(facing.X, 0, facing.Z)
	if facingFlat.Magnitude < 0.1 then return end
	moveFlat = moveFlat.Unit
	facingFlat = facingFlat.Unit
	if moveFlat:Dot(facingFlat) < 0.15 then return end

	if self:DetectLedge() then return end

	local wallResult, side = self:DetectWall()
	if not wallResult then return end

	local facingAlongWall = facingFlat - wallResult.Normal * facingFlat:Dot(wallResult.Normal)
	if facingAlongWall.Magnitude < 0.25 then return end
	if moveFlat:Dot(facingAlongWall.Unit) < 0.05 then return end

	self._pendingWallRide = {result = wallResult, side = side}
	local SM = self.CharController.StateManager
	SM.HeldKeys["WallRide"] = true
	SM.ProcessedHeldKeys["WallRide"] = true
end

function MovementController:DetectVault()
	local root = self.RootPart
	if not root then return nil end

	local config = self:GetMovementConfig()
	if not config then return nil end

	local moveDir = self.Humanoid.MoveDirection
	if moveDir.Magnitude < 0.1 then return nil end
	local dir = Vector3.new(moveDir.X, 0, moveDir.Z).Unit

	local params = createMovementRaycastParams()

	local head = self.Character:FindFirstChild("Head")
	local rootResult = workspace:Raycast(root.Position, dir * 2, params)
	if not rootResult then return nil end
	if math.abs(rootResult.Normal.Y) > 0.3 then return nil end

	local hitPart = rootResult.Instance
	local ancestor = hitPart
	while ancestor do
		if ancestor:FindFirstChildOfClass("Humanoid") then return nil end
		ancestor = ancestor.Parent
	end

	local headOrigin = head and head.Position or (root.Position + Vector3.new(0, 2, 0))
	local headResult = workspace:Raycast(headOrigin, dir * 2, params)
	if headResult then return nil end

	local topOrigin = rootResult.Position + Vector3.new(0, config.VaultMaxHeight + 2, 0)
	local downResult = workspace:Raycast(topOrigin, Vector3.new(0, -config.VaultMaxHeight - 4, 0), params)
	if not downResult then return nil end

	local groundRay = workspace:Raycast(root.Position, Vector3.new(0, -6, 0), params)
	local groundY = groundRay and groundRay.Position.Y or (root.Position.Y - 3)
	local obstacleHeight = downResult.Position.Y - groundY
	if obstacleHeight < 1 or obstacleHeight > config.VaultMaxHeight then return nil end

	return {
		Height = obstacleHeight,
		Direction = dir,
		HitPosition = rootResult.Position,
		ObstaclePart = hitPart,
	}
end

function MovementController:SetLegsCollision(canCollide)
	if canCollide then
		self._trove:CleanKey("LegCollision")
	else
		self._trove:Connect("LegCollision", RunService.Stepped, function()
			for _, part in self.Character:GetChildren() do
				if part:IsA("BasePart") then
					part.CanCollide = false
				end
			end
		end)
	end
end

function MovementController:StartVault(vaultData)
	if self.IsVaulting then return end
	if self.IsDashing then return end

	self.IsVaulting = true
	self.AnimController:ClearWalk()
	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Jumping, false)

	local config = self:GetMovementConfig()
	local upForce = math.clamp(math.sqrt(392 * (vaultData.Height + 1.5)), 35, 60)
	local v0 = self.RootPart and self.RootPart.AssemblyLinearVelocity or Vector3.zero
	local horizSpeed = Vector3.new(v0.X, 0, v0.Z).Magnitude
	local forwardForce = horizSpeed

	local obstaclePart = vaultData.ObstaclePart
	local originalCanCollide = nil
	if obstaclePart and obstaclePart:IsA("BasePart") then
		originalCanCollide = obstaclePart.CanCollide
		obstaclePart.CanCollide = false
	end
	self._vaultObstaclePart = obstaclePart
	self._vaultObstacleOriginalCanCollide = originalCanCollide

	if self.StatusHandler and self.StatusHandler.LinearVelocity then
		local lv = self.StatusHandler.LinearVelocity
		self._vaultOrigForceLimitMode = lv.ForceLimitMode
		self._vaultOrigMaxAxesForce = lv.MaxAxesForce
		self._vaultOrigMaxForce = lv.MaxForce
		lv.ForceLimitMode = Enum.ForceLimitMode.PerAxis
		lv.MaxAxesForce = Vector3.new(math.huge, 0, math.huge)
	end
	self.StatusHandler.VelocityRegistry:AddValue("Vault", vaultData.Direction * forwardForce, 7)
	if self.RootPart then
		local v = self.RootPart.AssemblyLinearVelocity
		self.RootPart.AssemblyLinearVelocity = Vector3.new(v.X, upForce, v.Z)
	end
	self.StatusHandler.JumpPowerRegistry:AddValue("Vault", 0, 7)
	local vaultAnims = {"Vault1", "Vault2", "Vault3"}
	self._currentVaultAnim = vaultAnims[math.random(1, #vaultAnims)]
	local vaultAnimTrack = self:PlayMovementAnim(self._currentVaultAnim, Enum.AnimationPriority.Action2, 0.1, false)
	self:SetCameraEffect(0, 0, -0.4)

	local duration = 0.4
	self._vaultToken = (self._vaultToken or 0) + 1
	local token = self._vaultToken

	task.delay(duration, function()
		if token ~= self._vaultToken then return end
		if not self.IsVaulting then return end
		self:EndVault()
	end)
end

function MovementController:EndVault()
	if not self.IsVaulting then return end

	local obstaclePart = self._vaultObstaclePart
	if obstaclePart and obstaclePart:IsA("BasePart") and self._vaultObstacleOriginalCanCollide ~= nil then
		obstaclePart.CanCollide = self._vaultObstacleOriginalCanCollide
	end
	self._vaultObstaclePart = nil
	self._vaultObstacleOriginalCanCollide = nil

	if self.StatusHandler then
		self.StatusHandler.VelocityRegistry:RemoveValue("Vault")
		self.StatusHandler.JumpPowerRegistry:RemoveValue("Vault")
		if self.StatusHandler.LinearVelocity then
			local lv = self.StatusHandler.LinearVelocity
			lv.Enabled = false
			if self._vaultOrigForceLimitMode ~= nil then
				lv.ForceLimitMode = self._vaultOrigForceLimitMode
			end
			if self._vaultOrigMaxAxesForce ~= nil then
				lv.MaxAxesForce = self._vaultOrigMaxAxesForce
			end
			if self._vaultOrigMaxForce ~= nil then
				lv.MaxForce = self._vaultOrigMaxForce
			end
			self._vaultOrigForceLimitMode = nil
			self._vaultOrigMaxAxesForce = nil
			self._vaultOrigMaxForce = nil
		end
	end

	if self.RootPart and self.RootPart.Parent then
		local landVel = self.RootPart.AssemblyLinearVelocity
		self.RootPart.AssemblyLinearVelocity = Vector3.new(landVel.X, math.min(landVel.Y, 0), landVel.Z)
	end

	self.IsVaulting = false
	self.VaultCooldown = tick()
	if self.Humanoid then
		self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)
	end
	if self._currentVaultAnim then
		self:StopMovementAnim(self._currentVaultAnim, 0.2)
		self._currentVaultAnim = nil
	end
	self:ClearCameraEffect()
	if self.CharController and self.CharController.StateManager then
		local SM = self.CharController.StateManager
		SM.ProcessedHeldKeys["Vault"] = false
		SM.HeldKeys["Vault"] = false
	end
	self:RestoreBaseAnims()
end

function MovementController:CheckVaultStart()
	if self.IsVaulting then return end
	if self.IsWallRiding then return end
	if self.IsWallClimbing then return end
	if self.IsDashing then return end

	local config = self:GetMovementConfig()
	if not config or not config.CanVaultObstacle then return end

	if tick() - self.VaultCooldown < 0.2 then return end

	if self.Humanoid.FloorMaterial == Enum.Material.Air then return end

	if self.Humanoid.MoveDirection.Magnitude < 0.1 then return end

	local vaultData = self:DetectVault()
	if not vaultData then return end

	self._pendingVault = vaultData
	local SM = self.CharController.StateManager
	SM.HeldKeys["Vault"] = true
	SM.ProcessedHeldKeys["Vault"] = true
end

function MovementController:DetectLedge()
	local root = self.RootPart
	if not root then return nil end

	local params = createMovementRaycastParams()

	local config = self:GetMovementConfig()
	if not config then return nil end

	local lookDir = root.CFrame.LookVector
	local moveDir = self.Humanoid.MoveDirection
	if moveDir.Magnitude > 0.1 then
		lookDir = moveDir.Unit
	end

	local forwardResult = workspace:Raycast(root.Position, lookDir * 3.5, params)
	if not forwardResult then return nil end
	if math.abs(forwardResult.Normal.Y) > 0.3 then return nil end

	local topCheckOrigin = root.Position + Vector3.new(0, config.WallClimbHeight, 0)
	local topForward = workspace:Raycast(topCheckOrigin, lookDir * 5.5, params)
	if topForward then return nil end

	local sweepOrigin = forwardResult.Position + Vector3.new(0, config.WallClimbHeight + 2, 0)
	local downResult = workspace:Raycast(sweepOrigin, Vector3.new(0, -config.WallClimbHeight - 4, 0), params)
	if not downResult then return nil end

	local ledgeHeight = downResult.Position.Y - root.Position.Y + 3
	if ledgeHeight < 2 then return nil end
	if ledgeHeight > config.WallClimbHeight then return nil end

	return {
		LedgeY = downResult.Position.Y,
		Height = ledgeHeight,
		Direction = lookDir,
		WallNormal = forwardResult.Normal,
		LedgePosition = downResult.Position,
	}
end

function MovementController:StartWallClimb(ledgeData)
	if self.IsWallClimbing then return end

	self.IsWallClimbing = true
	self.AnimController:ClearWalk()

	local ledgeY = ledgeData.LedgeY
	local intoWall = -ledgeData.WallNormal

	local climbTargetY = ledgeY - 1
	local pullOverY = ledgeY + 2

	self.StatusHandler.VelocityRegistry:AddValue("WallClimb", intoWall * 5, 8)
	self.StatusHandler.JumpPowerRegistry:AddValue("WallClimb", 0, 8)

	local lookCF = CFrame.lookAt(Vector3.zero, intoWall)
	self.StatusHandler.RotationRegistry:AddValue("WallClimb", lookCF, 8)

	self:SetLegsCollision(false)

	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Freefall, false)

	self._wallClimbAnimTrack = self:PlayMovementAnim("LedgeClimb", Enum.AnimationPriority.Action2, 0.1, false)
	self:SetCameraEffect(0, 0, 0.4)

	local pulledOver = false

	self._trove:Connect("WallClimb", RunService.Heartbeat, function(dt)
		local existing = self.StatusHandler.VelocityRegistry.Values["WallClimb"]
		if not existing then
			self:EndWallClimb()
			return
		end

		local currentY = self.RootPart.Position.Y

		if not pulledOver then
			local dist = climbTargetY - currentY
			if dist <= 0.3 then
				pulledOver = true
				existing.Value = ledgeData.Direction * 12 + Vector3.new(0, 18, 0)
			else
				local t = 1 - math.clamp(dist / (climbTargetY - (ledgeY - 8)), 0, 1)
				local eased = t * t
				local speed = 2 + eased * 30
				existing.Value = Vector3.new(0, speed, 0) + intoWall * 5
			end
		else
			if currentY >= pullOverY or self.Humanoid.FloorMaterial ~= Enum.Material.Air then
				self:EndWallClimb()
			end
		end
	end)
end

function MovementController:EndWallClimb()
	if not self.IsWallClimbing then return end

	self.IsWallClimbing = false
	self.WallClimbCooldown = tick()

	local SM = self.CharController.StateManager
	SM.ProcessedHeldKeys["WallClimb"] = false
	SM.HeldKeys["WallClimb"] = false

	self.StatusHandler.VelocityRegistry:RemoveValue("WallClimb")
	self.StatusHandler.JumpPowerRegistry:RemoveValue("WallClimb")
	self.StatusHandler.RotationRegistry:RemoveValue("WallClimb")

	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Freefall, true)

	local climbFadeOut = 0.2
	self:StopMovementAnim("LedgeClimb", climbFadeOut)
	self._wallClimbAnimTrack = nil
	self:ClearCameraEffect()
	self:SetLegsCollision(true)

	self._trove:CleanKey("WallClimb")

	task.delay(climbFadeOut, function()
		if not self.IsWallClimbing and not self.IsWallRiding and not self.IsVaulting then
			self:RestoreBaseAnims()
		end
	end)
end

function MovementController:CheckWallClimbStart()
	if self.IsWallClimbing then return end
	if self.IsWallRiding then return end
	if self.IsVaulting then return end

	local config = self:GetMovementConfig()
	if not config or not config.CanWallClimb then return end

	if tick() - self.WallClimbCooldown < 0.5 then return end

	if self.Humanoid.FloorMaterial ~= Enum.Material.Air then return end

	if not UserInputService:IsKeyDown(Enum.KeyCode.Space) then return end

	local ledgeData = self:DetectLedge()
	if not ledgeData then return end

	self._pendingWallClimb = ledgeData
	local SM = self.CharController.StateManager
	SM.HeldKeys["WallClimb"] = true
	SM.ProcessedHeldKeys["WallClimb"] = true
end

function MovementController:RegisterStates()
	self:EnsureDependencies()
	local SM = self.CharController.StateManager

	SM:RegisterState("Run", {
		Action = function()
			if self:IsRunLocked() then return false end
			self.IsRunning = true
			local baseSpeed = self.CharController.StatsRegistry:GetStat("WalkSpeed")
			self.StatusHandler.WalkSpeedRegistry:AddValue("Run", baseSpeed * self.RunMultiplier, 1)
			self.AnimController:SetWalk("Standless", "Base", "Run")
			return true
		end,
		ActionEnd = function()
			self.IsRunning = false
			self.StatusHandler.WalkSpeedRegistry:RemoveValue("Run")
			self.AnimController:SetWalk("Standless", "Base", "Walk")
		end,
		LoopedAction = function(_, dt)
			if self.Humanoid.MoveDirection.Magnitude < 0.1 then
				self.IsRunning = false
				return
			end
			self.IsRunning = true
			local baseSpeed = self.CharController.StatsRegistry:GetStat("WalkSpeed")
			local runValue = self.StatusHandler.WalkSpeedRegistry.Values["Run"]
			if runValue then
				runValue.Value = baseSpeed * self.RunMultiplier
			else
				self.StatusHandler.WalkSpeedRegistry:AddValue("Run", baseSpeed * self.RunMultiplier, 1)
			end
		end,
	}, 3)

	SM:RegisterState("Dash", {
		Action = function()
			if not self.CanDash then return false end
			self:PerformDash()
			return true
		end,
		ActionEnd = function() end,
	}, 5)

	SM:RegisterState("Walk", {
		Action = function()
			return true
		end,
		ActionEnd = function() end,
	}, 2)

	SM:RegisterState("Idle", {
		Action = function()
			return true
		end,
		ActionEnd = function() end,
	}, 1)

	SM:RegisterState("Vault", {
		Action = function()
			if not self._pendingVault then return false end
			self:StartVault(self._pendingVault)
			self._pendingVault = nil
			return true
		end,
		ActionEnd = function()
			self:EndVault()
		end,
	}, 7)

	SM:RegisterState("WallRide", {
		Action = function()
			if not self._pendingWallRide then return false end
			self:StartWallRide(self._pendingWallRide.result, self._pendingWallRide.side)
			self._pendingWallRide = nil
			return true
		end,
		ActionEnd = function()
			self:EndWallRide(false)
		end,
	}, 7)

	SM:RegisterState("WallClimb", {
		Action = function()
			if not self._pendingWallClimb then return false end
			self:StartWallClimb(self._pendingWallClimb)
			self._pendingWallClimb = nil
			return true
		end,
		ActionEnd = function()
			self:EndWallClimb()
		end,
	}, 7)
end

function MovementController:RegisterInputs()
	self:EnsureDependencies()
	local SM = self.CharController.StateManager

	self.InputController:WrapKeybind("Run", {
		Begin = function()
			SM.HeldKeys["Run"] = true
			SM.ProcessedHeldKeys["Run"] = true
		end,
		End = function()
			SM.HeldKeys["Run"] = false
			SM.ProcessedHeldKeys["Run"] = false
		end,
	}, {Enum.KeyCode.LeftShift})

	self.InputController:WrapKeybind("Dash", {
		Begin = function()
			if not self.CanDash then return end
			if not CombatRules.CanDash(self.CharController and self.CharController.StatusRegistry) then return end
			if self.Humanoid.FloorMaterial == Enum.Material.Air then return end
			self.QueuedDashDirection = self.Humanoid.MoveDirection
			SM.HeldKeys["Dash"] = true
			SM.ProcessedHeldKeys["Dash"] = true
		end,
		End = function()
			SM.HeldKeys["Dash"] = false
			SM.ProcessedHeldKeys["Dash"] = false
		end,
	}, {Enum.KeyCode.Q})
end

function MovementController:RegisterAnimations()
	self:EnsureDependencies()

	self.AnimController:SetFall("Movement", "Default", "Fall")
	self.AnimController:SetJump("Movement", "Default", "Jump")

	self.AnimController:SetIdle("Standless", "Base", "Idle")
	self.AnimController:SetWalk("Standless", "Base", "Walk")

	self._trove:Add("WallRideLoop", RunService.Heartbeat:Connect(function(dt)
		self:UpdateWallRide(dt)
		self:CheckWallClimbStart()
		self:CheckVaultStart()
		self:CheckWallRideStart()
		self:UpdateRunLock()
	end))

	self:SetupTilt()
	self:SetupCamera()
	self:SetupShiftlockRotation()
end

function MovementController:SetupTilt()
	local rootJoint = self.RootPart:WaitForChild("RootJoint")
	if not rootJoint then return end
	local torso = self.Character:WaitForChild("Torso", 5)
	if not torso then return end
	local neck = torso:WaitForChild("Neck", 5)
	local rightHip = torso:WaitForChild("Right Hip", 5)
	local leftHip = torso:WaitForChild("Left Hip", 5)
	if not neck or not rightHip or not leftHip then return end

	local RootJointOGC0 = rootJoint.C0
	local NeckOGC0 = neck.C0
	local RightHipOGC0 = rightHip.C0
	local LeftHipOGC0 = leftHip.C0
	self._rootJointC0 = RootJointOGC0
	self._neckC0 = NeckOGC0
	self._rightHipC0 = RightHipOGC0
	self._leftHipC0 = LeftHipOGC0

	local MotionDirectional = math.rad(45)
	local ForwardDirectional = math.rad(8)
	local PreRadMotionDirectional = 25
	local SMOOTH_RATE = 12

	local currentTilt = 0
	local currentPitch = 0
	local currentOffset = 0
	local wasLeftHeld = false
	local wasRightHeld = false
	local lastStrafeIntent = 0

	self._trove:Add("Tilt", RunService.RenderStepped:Connect(function(dt)
		if not rootJoint.Parent or not neck.Parent then return end
		if self.Humanoid.Health < 1 then return end
		if self:IsHardMovementLocked() or self:IsCombatLookLocked() then
			currentTilt = 0
			currentPitch = 0
			currentOffset = 0
			rootJoint.C0 = RootJointOGC0
			neck.C0 = NeckOGC0
			rightHip.C0 = RightHipOGC0
			leftHip.C0 = LeftHipOGC0
			return
		end

		local targetTilt = 0
		local targetPitch = 0
		local targetOffset = 0
		local desiredInputX = 0
		local vz = 0
		local leftHeld = UserInputService:IsKeyDown(Enum.KeyCode.A)
		local rightHeld = UserInputService:IsKeyDown(Enum.KeyCode.D)
		if leftHeld and not wasLeftHeld then
			lastStrafeIntent = -1
		end
		if rightHeld and not wasRightHeld then
			lastStrafeIntent = 1
		end
		wasLeftHeld = leftHeld
		wasRightHeld = rightHeld

		local shiftlocked = UserInputService.MouseBehavior == Enum.MouseBehavior.LockCenter
		if self.Humanoid.WalkSpeed > 0 and (not self.IsRunning or shiftlocked) then
			if leftHeld and rightHeld then
				desiredInputX = lastStrafeIntent
			elseif leftHeld then
				desiredInputX = -1
			elseif rightHeld then
				desiredInputX = 1
			else
				lastStrafeIntent = 0
			end

			local vel = self.RootPart.AssemblyLinearVelocity
			vel = Vector3.new(vel.X, 0, vel.Z)
			local rel = self.RootPart.CFrame:VectorToObjectSpace(vel)
			vz = math.clamp(rel.Z / self.Humanoid.WalkSpeed, -1, 1)
		end

		targetTilt = desiredInputX * (MotionDirectional - math.abs(vz) * MotionDirectional * 0.5)
		targetPitch = -vz * ForwardDirectional
		targetOffset = desiredInputX * (PreRadMotionDirectional/140 - math.abs(vz) * (PreRadMotionDirectional/140) * 0.5)

		local alpha = 1 - math.exp(-SMOOTH_RATE * dt)
		currentTilt = currentTilt + (targetTilt - currentTilt) * alpha
		currentPitch = currentPitch + (targetPitch - currentPitch) * alpha
		currentOffset = currentOffset + (targetOffset - currentOffset) * alpha

		rootJoint.C0 = RootJointOGC0 * CFrame.Angles(currentPitch, 0, -currentTilt)
		neck.C0 = NeckOGC0 * CFrame.Angles(-currentPitch * 0.6, 0, currentTilt)
		rightHip.C0 = RightHipOGC0 * CFrame.new(currentOffset, 0, 0)
		leftHip.C0 = LeftHipOGC0 * CFrame.new(currentOffset, 0, 0)
	end))
end

function MovementController:SetupShiftlockRotation()
	local camera = workspace.CurrentCamera
	self._trove:Add("ShiftlockRot", RunService.RenderStepped:Connect(function()
		if not self.RootPart or not self.RootPart.Parent then return end
		if self.Humanoid.Health < 1 then return end
		local active = UserInputService.MouseBehavior == Enum.MouseBehavior.LockCenter
		local blocked = self.IsWallRiding or self.IsWallClimbing or self.IsVaulting or self:IsHardMovementLocked() or self:IsCombatLookLocked()
		if active and not blocked then
			local lv = camera.CFrame.LookVector
			local flat = Vector3.new(lv.X, 0, lv.Z)
			if flat.Magnitude > 0.01 then
				local lookCF = CFrame.lookAt(Vector3.zero, flat.Unit)
				if self.StatusHandler.RotationRegistry.Values["Shiftlock"] then
					self.StatusHandler.RotationRegistry.Values["Shiftlock"].Value = lookCF
				else
					self.StatusHandler.RotationRegistry:AddValue("Shiftlock", lookCF, 1)
				end
			end
		else
			if self.StatusHandler.RotationRegistry.Values["Shiftlock"] then
				self.StatusHandler.RotationRegistry:RemoveValue("Shiftlock")
			end
		end
	end))
end

function MovementController:SetupCamera()
	self._camRoll = 0
	self._camRollTarget = 0
	self._camOffset = Vector3.zero
	self._camOffsetTarget = Vector3.zero
end

function MovementController:SetCameraEffect(roll, offsetX, offsetY, offsetZ)
end

function MovementController:ClearCameraEffect()
end

function MovementController:PerformDash()
	self.CanDash = false

	if self.Humanoid.FloorMaterial == Enum.Material.Air then
		task.delay(self.DashCooldown, function()
			self.CanDash = true
		end)
		return
	end

	if tick() - self._lastJumpTime < 0.35 then
		task.delay(self.DashCooldown, function()
			self.CanDash = true
		end)
		return
	end

	self.Humanoid:ChangeState(Enum.HumanoidStateType.Running)

	local moveDir = self.QueuedDashDirection or self.Humanoid.MoveDirection
	self.QueuedDashDirection = nil
	if moveDir.Magnitude < 0.1 then
		moveDir = self.RootPart.CFrame.LookVector
	end

	local forward = self.RootPart.CFrame.LookVector
	local right = self.RootPart.CFrame.RightVector
	local forwardDot = forward:Dot(moveDir)
	local rightDot = right:Dot(moveDir)

	local dashAnim = "ForwardDash"
	if forwardDot < -0.5 then
		dashAnim = "RollBack"
	elseif rightDot > 0.5 then
		dashAnim = "RightDash"
	elseif rightDot < -0.5 then
		dashAnim = "LeftDash"
	end

	self.IsDashing = true
	self.DashAnimName = dashAnim
	self.AnimController:ClearWalk()
	self.AnimController:PlayAnimation("Standless", "Base", dashAnim, Enum.AnimationPriority.Action, 0.1)

	local dashForce = 60
	local elapsed = 0
	local dashDuration = 0.4

	self.DashDirection = moveDir.Unit
	self.StatusHandler.JumpPowerRegistry:AddValue("Dash", 0, 4)
	self.StatusHandler.WalkSpeedRegistry:AddValue("Dash", dashForce, 4)
	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Jumping, false)

	local v0 = self.RootPart.AssemblyLinearVelocity
	self.RootPart.AssemblyLinearVelocity = Vector3.new(self.DashDirection.X * dashForce, v0.Y, self.DashDirection.Z * dashForce)

	self._trove:Connect("Dash", RunService.Heartbeat, function(dt)
		elapsed = elapsed + dt
		if elapsed >= dashDuration then
			self.IsDashing = false
			self.StatusHandler.WalkSpeedRegistry:RemoveValue("Dash")
			if self.DashAnimName then
				self.AnimController:StopAnimation("Standless", "Base", self.DashAnimName, 0.15)
				self.DashAnimName = nil
			end
			task.delay(0.3, function()
				self.StatusHandler.JumpPowerRegistry:RemoveValue("Dash")
				self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)
			end)
			self.CharController.StateManager.ProcessedHeldKeys["Dash"] = false
			self.CharController.StateManager.HeldKeys["Dash"] = false
			self._trove:CleanKey("Dash")
			self:RestoreBaseAnims()
			return
		end
	end)

	task.delay(self.DashCooldown, function()
		self.CanDash = true
	end)
end

function MovementController:Destroy()
	if self.IsWallRiding then
		self:EndWallRide(false)
	end
	if self.IsVaulting then
		self:EndVault()
	end
	if self.IsWallClimbing then
		self:EndWallClimb()
	end
	self:StopAllMovementAnims(0)
	self:ClearCameraEffect()
	if self._rootJointC0 then
		local rootJoint = self.RootPart and self.RootPart:FindFirstChild("RootJoint")
		if rootJoint then
			rootJoint.C0 = self._rootJointC0
		end
	end
	local torso = self.Character and self.Character:FindFirstChild("Torso")
	if torso then
		local neck = torso:FindFirstChild("Neck")
		local rightHip = torso:FindFirstChild("Right Hip")
		local leftHip = torso:FindFirstChild("Left Hip")
		if neck and self._neckC0 then neck.C0 = self._neckC0 end
		if rightHip and self._rightHipC0 then rightHip.C0 = self._rightHipC0 end
		if leftHip and self._leftHipC0 then leftHip.C0 = self._leftHipC0 end
	end
	self._trove:Destroy()
	self.IsRunning = false
end

return MovementController