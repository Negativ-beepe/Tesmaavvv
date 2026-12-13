--[[ TESMA | by Seth
FTAP features on the same UI library as the Nil'e script
(Library / ThemeManager / SaveManager loaded from the same repo as in that script) ]]

print("[Tesma] build 5 starting")
local env = (getgenv and getgenv()) or _G
for _, k in ipairs({ "TesmaCleanup", "FTAPMenuCleanup" }) do
	if env[k] then
		pcall(env[k])
	end
end

local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UIS = game:GetService("UserInputService")
local CoreGui = game:GetService("CoreGui")
local Workspace = game:GetService("Workspace")
local Lighting = game:GetService("Lighting")

local LocalPlayer = Players.LocalPlayer
local conns = {}
local function track(c)
	conns[#conns + 1] = c
	return c
end

local char = LocalPlayer.Character or LocalPlayer.CharacterAdded:Wait()
track(LocalPlayer.CharacterAdded:Connect(function(c)
	char = c
end))

---------------------------------------------------------------- UI library (same one as the Nil'e script)
local Library, ThemeManager, SaveManager
do
	-- Delta on iOS: the library's file-based icon/asset cache is slow (~10s) and its icons can come out blank.
	-- Hiding getcustomasset while the library loads makes it skip those downloads and use Roblox-hosted icon sheets instead.
	local SKIP_FILE_ASSETS = true
	local oldAsset = env.getcustomasset
	if SKIP_FILE_ASSETS then
		pcall(function()
			env.getcustomasset = nil
		end)
	end

	-- pinned to the same commit the Resonance build uses: raw.githubusercontent.com caches a commit-SHA
	-- URL far more aggressively than a branch head ("main" has to be revalidated every few minutes), so
	-- this alone removes a chunk of the network wait on a cold start.
	local BASE = "https://raw.githubusercontent.com/deividcomsono/Obsidian/fb0b7b22604664ab94bea7c67e2a14ab1a47ec27/"

	-- Library/ThemeManager/SaveManager don't need each other until ThemeManager:SetLibrary/
	-- SaveManager:SetLibrary are called, way later in the script, so there's no reason to fetch them one
	-- after another: fire all three HttpGet+loadstring calls in parallel and just wait for the slowest one.
	local loaded, errors = {}, {}
	local function fetchModule(key, path)
		task.spawn(function()
			local ok, result = pcall(function()
				return loadstring(game:HttpGet(BASE .. path))()
			end)
			if ok then
				loaded[key] = result
			else
				errors[key] = result or "unknown error"
			end
		end)
	end

	fetchModule("Library", "Library.lua")
	fetchModule("ThemeManager", "addons/ThemeManager.lua")
	fetchModule("SaveManager", "addons/SaveManager.lua")

	local startT = os.clock()
	repeat
		task.wait()
	until (loaded.Library or errors.Library)
		and (loaded.ThemeManager or errors.ThemeManager)
		and (loaded.SaveManager or errors.SaveManager)
		or os.clock() - startT > 20

	pcall(function()
		env.getcustomasset = oldAsset
	end)

	Library, ThemeManager, SaveManager = loaded.Library, loaded.ThemeManager, loaded.SaveManager

	if not (Library and ThemeManager and SaveManager) then
		local firstError = errors.Library or errors.ThemeManager or errors.SaveManager or "timed out"
		error("Tesma: could not load UI library: " .. tostring(firstError))
	end
end
print("[Tesma] library loaded")
local Options = Library.Options
local Toggles = Library.Toggles
Library.ForceCheckbox = false
Library.ShowToggleFrameInKeybinds = true

-- all notifications are off on purpose. The library's own Notify (SaveManager / ThemeManager use it too) is replaced by a no-op,
-- the only toast that is still shown is "<player> has been kicked." (see Kick notification below)
local kickToast
do
	local libNotify = Library.Notify
	Library.Notify = function() end
	kickToast = function(title, msg)
		pcall(function()
			libNotify(Library, { Title = title, Description = msg, Time = 4, BigIcon = "info" })
		end)
	end
end
local function notify(msg) end

---------------------------------------------------------------- helpers
local function create(class, props, parent)
	local o = Instance.new(class)
	for k, v in pairs(props) do
		o[k] = v
	end
	if parent then
		o.Parent = parent
	end
	return o
end

local function need(parent, name)
	local o = parent:WaitForChild(name, 10)
	if not o then
		error("Tesma: missing " .. name .. " (wrong game?)")
	end
	return o
end

local GrabEvents = need(RS, "GrabEvents")
local SetNetworkOwner = need(GrabEvents, "SetNetworkOwner")
local CreateGrabLine = need(GrabEvents, "CreateGrabLine")
local DestroyGrabLine = need(GrabEvents, "DestroyGrabLine")
local CharacterEvents = need(RS, "CharacterEvents")
local Struggle = need(CharacterEvents, "Struggle")
local RagdollRemote = need(CharacterEvents, "RagdollRemote")
local MenuToys = need(RS, "MenuToys")
local SpawnToyRF = need(MenuToys, "SpawnToyRemoteFunction")
local DestroyToyRE = need(MenuToys, "DestroyToy")
local UpdateLineColorsEvent = need(need(RS, "DataEvents"), "UpdateLineColorsEvent")
local toysFolder = need(Workspace, LocalPlayer.Name .. "SpawnedInToys")

local function getHRH(c)
	if c then
		return c:FindFirstChild("Head"), c:FindFirstChild("HumanoidRootPart"), c:FindFirstChildOfClass("Humanoid")
	end
end

local function destroyToy(t)
	if t then
		pcall(function()
			DestroyToyRE:FireServer(t)
		end)
	end
end

local function getGrabbed()
	local gp = Workspace:FindFirstChild("GrabParts")
	local grabPart = gp and gp:FindFirstChild("GrabPart")
	local weld = grabPart and grabPart:FindFirstChildOfClass("WeldConstraint")
	return weld and weld.Part1
end

local F = {}
local FX = {}

---------------------------------------------------------------- Ragdoll Grab
local HIDE = Vector3.new(0, 67167, 0)
local ragdollGrabOn = false
local ragdollPalete = nil

-- Ragdoll Grab, logic taken from Oblivion: a transparent pallet that you own flies up at 900 speed;
-- when you grab a player the pallet is parked on their root part until the game ragdolls them.
local function rgOwned(part)
	local po = part and part:FindFirstChild("PartOwner")
	return po ~= nil and po.Value == LocalPlayer.Name
end

local function rgSpawnPalete()
	local canSpawn = LocalPlayer:FindFirstChild("CanSpawnToy") or LocalPlayer:WaitForChild("CanSpawnToy", 10)
	if not canSpawn then
		return nil
	end
	local t0 = tick()
	while not canSpawn.Value do
		if tick() - t0 > 5 then
			return nil
		end
		task.wait(0.1)
	end
	local myHRP = char and char:FindFirstChild("HumanoidRootPart")
	if not myHRP then
		return nil
	end
	local spawnCF = myHRP.CFrame * CFrame.new(0, 14, 20)
	local spawned
	local conn = toysFolder.ChildAdded:Connect(function(child)
		if child.Name == "PalletLightBrown" then
			spawned = child
		end
	end)
	task.spawn(function()
		pcall(function()
			SpawnToyRF:InvokeServer("PalletLightBrown", spawnCF, Vector3.zero)
		end)
	end)
	local startT = tick()
	repeat
		task.wait()
	until spawned or tick() - startT > 2.5
	conn:Disconnect()
	if spawned then
		spawned:WaitForChild("SoundPart", 3)
	end
	return spawned
end

local function rgPrepare()
	local old = toysFolder:FindFirstChild("RagdollPalete")
	if old then
		ragdollPalete = old
		return
	end
	ragdollPalete = rgSpawnPalete()
	if not ragdollPalete then
		return
	end
	local soundPart = ragdollPalete:FindFirstChild("SoundPart")
	if not soundPart then
		return
	end
	local oldCF = char and char:GetPivot()
	-- take ownership: stand on the pallet and keep firing SetNetworkOwner
	while not rgOwned(soundPart) do
		if not soundPart.Parent or not ragdollGrabOn then
			return
		end
		if char then
			pcall(function()
				char:PivotTo(soundPart.CFrame)
			end)
		end
		pcall(function()
			SetNetworkOwner:FireServer(soundPart, soundPart.CFrame)
		end)
		task.wait(0.05)
	end
	for _, v in ipairs(ragdollPalete:GetChildren()) do
		if v:IsA("BasePart") then
			v.Transparency = 0.8
			v.CanCollide = false
			v.CanQuery = false
		end
	end
	if oldCF and char then
		pcall(function()
			char:PivotTo(oldCF)
		end)
	end
	ragdollPalete.Name = "RagdollPalete"
	local bv = Instance.new("BodyVelocity")
	bv.MaxForce = Vector3.new(0, math.huge, 0)
	bv.Velocity = Vector3.new(0, 900, 0)
	bv.Parent = soundPart
end

local function rgApply(targetModel)
	local hum = targetModel and targetModel:FindFirstChildOfClass("Humanoid")
	local root = targetModel and targetModel:FindFirstChild("HumanoidRootPart")
	if not (hum and root) then
		return
	end
	task.spawn(function()
		if not ragdollPalete or not ragdollPalete.Parent then
			rgPrepare()
		end
		if not ragdollPalete or not ragdollPalete.Parent then
			return
		end
		local soundPart = ragdollPalete:FindFirstChild("SoundPart")
		if not soundPart then
			return
		end
		if not rgOwned(soundPart) then
			local t0 = tick()
			while not rgOwned(soundPart) and tick() - t0 < 5 do
				pcall(function()
					SetNetworkOwner:FireServer(soundPart, soundPart.CFrame)
				end)
				task.wait(0.05)
			end
		end
		while ragdollGrabOn do
			local ragdolled = hum:FindFirstChild("Ragdolled")
			if not root or not root.Parent then
				break
			end
			if not Workspace:FindFirstChild("GrabParts") then
				break
			end
			if ragdolled and ragdolled.Value then
				break
			end
			soundPart.Position = root.Position
			task.wait(0.1)
		end
	end)
end

track(Workspace.ChildAdded:Connect(function(child)
	if child.Name ~= "GrabParts" or not ragdollGrabOn then
		return
	end
	task.spawn(function()
		task.wait(0.05)
		local grabPart = child:WaitForChild("GrabPart", 1)
		local weld = grabPart and grabPart:WaitForChild("WeldConstraint", 1)
		local part = weld and weld.Part1
		local m = part and part.Parent
		if not m or m == char or Players:GetPlayerFromCharacter(m) == LocalPlayer then
			return
		end
		rgApply(m)
	end)
end))

function F.ragdollGrab(on)
	ragdollGrabOn = on
	if on then
		task.spawn(rgPrepare)
	else
		local p = toysFolder:FindFirstChild("RagdollPalete")
		if p then
			destroyToy(p)
		end
		ragdollPalete = nil
	end
end

---------------------------------------------------------------- Farther Reach
local reachOn, reachConn = false, nil
local GamepassEvents, reachNotifier, reachFake

local function reachInit()
	if reachNotifier and reachFake then
		return true
	end
	GamepassEvents = RS:FindFirstChild("GamepassEvents")
	reachNotifier = GamepassEvents and GamepassEvents:FindFirstChild("FurtherReachBoughtNotifier")
	reachFake = MenuToys:FindFirstChild("LimitedTimeToyEvent")
	return reachNotifier ~= nil and reachFake ~= nil
end

local function reachSwapIn()
	reachNotifier.Parent = nil
	reachFake.Parent = GamepassEvents
	reachFake.Name = "FurtherReachBoughtNotifier"
end

local function reachSwapOut()
	reachNotifier.Parent = GamepassEvents
	reachFake.Parent = MenuToys
	reachFake.Name = "LimitedTimeToyEvent"
end

local function applyReach(character)
	local old = LocalPlayer:FindFirstChild("FartherReach")
	if old then
		old:Destroy()
	end
	local bv = Instance.new("BoolValue")
	bv.Name = "FartherReach"
	bv.Value = true
	bv.Parent = LocalPlayer
	reachSwapIn()
	local gs = character:FindFirstChild("GrabbingScript") or character:WaitForChild("GrabbingScript", 2)
	if gs then
		gs.Enabled = false
		gs.Enabled = true
		task.wait(0.1)
		pcall(function()
			reachFake:FireServer()
		end)
	end
	reachSwapOut()
	return gs ~= nil
end

function F.reach(on)
	if on then
		if not reachInit() then
			return false
		end
		reachOn = true
		if not applyReach(char) then
			reachOn = false
			local old = LocalPlayer:FindFirstChild("FartherReach")
			if old then
				old:Destroy()
			end
			return false
		end
		if reachConn then
			reachConn:Disconnect()
		end
		reachConn = LocalPlayer.CharacterAdded:Connect(function(c)
			if reachOn then
				applyReach(c)
			end
		end)
		return true
	end

	reachOn = false
	if reachConn then
		reachConn:Disconnect()
		reachConn = nil
	end
	if reachNotifier and reachFake then
		reachSwapOut()
		local old = LocalPlayer:FindFirstChild("FartherReach")
		if old then
			old:Destroy()
		end
		local gs = char and char:FindFirstChild("GrabbingScript")
		if gs then
			gs.Enabled = false
			gs.Enabled = true
		end
	end
	return true
end

---------------------------------------------------------------- Line settings
local lineColors = {
	Color3.fromRGB(0, 57, 33),
	Color3.fromRGB(0, 94, 57),
	Color3.fromRGB(0, 197, 114),
	Color3.fromRGB(116, 215, 167),
	Color3.fromRGB(255, 255, 255),
	Color3.fromRGB(98, 137, 225),
	Color3.fromRGB(37, 38, 172),
	Color3.fromRGB(27, 0, 95),
	Color3.fromRGB(17, 0, 77),
}

local lineSkinNames = { "Default", "Gamepass", "Wave", "Fire", "Chain", "Pyramid", "Dots", "Audio Visualizer", "No Texture" }
local lineSkins = {
	["Default"] = "rbxassetid://103833941356941",
	["Gamepass"] = "rbxassetid://90641888604848",
	["Wave"] = "rbxassetid://133861607819149",
	["Fire"] = "rbxassetid://91741727165537",
	["Chain"] = "rbxassetid://81358145120405",
	["Pyramid"] = "rbxassetid://135934660517255",
	["Dots"] = "rbxassetid://9169659357",
	["Audio Visualizer"] = "rbxassetid://81588563590679",
	["No Texture"] = "",
}

local lineSkin, lineSound, lineHand = "Default", "Default", "Right Arm"
local invisibleLine, realisticLine = false, false

track(Workspace.ChildAdded:Connect(function(child)
	if child.Name ~= "GrabParts" or not child:IsA("Model") then
		return
	end

	local kps = {}
	for i = 1, 9 do
		kps[i] = ColorSequenceKeypoint.new((i - 1) / 8, lineColors[i])
	end
	pcall(function()
		UpdateLineColorsEvent:FireServer(ColorSequence.new(kps))
	end)

	if invisibleLine then
		pcall(function()
			CreateGrabLine:FireServer()
		end)
	end

	local grabPart = child:WaitForChild("GrabPart", 1)
	local beamPart = child:WaitForChild("BeamPart", 1)

	if lineSound == "Old" and grabPart then
		pcall(function()
			grabPart.AttachSound.Name = "AttachSound2"
			grabPart.BeamSound.Name = "BeamSound2"
			grabPart.AttachSound1.Name = "AttachSound"
			grabPart.BeamSound1.Name = "BeamSound"
		end)
	end

	if beamPart then
		pcall(function()
			local beam = beamPart:WaitForChild("GrabBeam", 1)
			if not beam then
				return
			end
			if realisticLine and char and char:FindFirstChild(lineHand) then
				local arm = char[lineHand]
				local att = arm:FindFirstChild("HandModeAttachment")
				if not att then
					att = Instance.new("Attachment")
					att.CFrame = CFrame.new(0, -1, 0)
					att.Name = "HandModeAttachment"
					att.Parent = arm
				end
				beam.Attachment0 = att
			end
			beam.Texture = lineSkins[lineSkin]
		end)
	end
end))

---------------------------------------------------------------- camera: blur / third person / fov
local blurOff, thirdOn, fovOn = false, false, false
local fovVal = 90
local tpCache = setmetatable({}, { __mode = "k" })

local function tpRemember(p)
	if tpCache[p] == nil then
		tpCache[p] = p.Transparency
	end
end

local function thirdTick()
	LocalPlayer.CameraMaxZoomDistance = 500
	LocalPlayer.CameraMode = Enum.CameraMode.Classic
	local c = char
	if not c then
		return
	end
	for _, v in ipairs(c:GetChildren()) do
		if v:IsA("Accessory") then
			local h = v:FindFirstChild("Handle")
			if h and v.Name ~= "TypingKeyboardMyWorld" then
				tpRemember(h)
				h.Transparency = 0
			end
		elseif v:IsA("BasePart") and v.Name ~= "HumanoidRootPart" and v.Name ~= "CamPart" then
			tpRemember(v)
			v.Transparency = 0
		end
	end
end

track(RunService.RenderStepped:Connect(function()
	local cam = Workspace.CurrentCamera
	if fovOn and cam then
		cam.FieldOfView = fovVal
	end
	if blurOff and cam then
		local b = cam:FindFirstChild("Blur")
		if b and b.Enabled then
			b.Enabled = false
		end
	end
	if thirdOn then
		thirdTick()
	end
end))

function F.blur(on)
	local was = blurOff
	blurOff = on
	if not on and was then
		local cam = Workspace.CurrentCamera
		local b = cam and cam:FindFirstChild("Blur")
		if b then
			b.Enabled = true
		end
	end
end

function F.third(on)
	local was = thirdOn
	thirdOn = on
	if not on and was then
		LocalPlayer.CameraMaxZoomDistance = 0.5
		LocalPlayer.CameraMode = Enum.CameraMode.LockFirstPerson
		for p, o in pairs(tpCache) do
			if p.Parent then
				p.Transparency = o
			end
		end
		table.clear(tpCache)
	end
end

function F.fov(on)
	local was = fovOn
	fovOn = on
	if not on and was then
		local cam = Workspace.CurrentCamera
		if cam then
			cam.FieldOfView = 70
		end
	end
end

function F.setFov(v)
	fovVal = v
end

---------------------------------------------------------------- Sky (solid color cube around the camera)
local sky = {
	on = false,
	color = Color3.fromRGB(170, 0, 30),
	color2 = Color3.fromRGB(0, 0, 0),
	gradient = true,
	rainbow = false,
	tint = false,
	tinted = false,
	half = 900,
	folder = nil,
	faces = nil,
	saved = nil,
}

local skyFaces = {
	{ Vector3.new(1, 0, 0), Enum.NormalId.Left },
	{ Vector3.new(-1, 0, 0), Enum.NormalId.Right },
	{ Vector3.new(0, 1, 0), Enum.NormalId.Bottom },
	{ Vector3.new(0, -1, 0), Enum.NormalId.Top },
	{ Vector3.new(0, 0, 1), Enum.NormalId.Front },
	{ Vector3.new(0, 0, -1), Enum.NormalId.Back },
}

local function skyBuild()
	local cam = Workspace.CurrentCamera
	if not cam then
		return false
	end
	if sky.folder then
		pcall(function()
			sky.folder:Destroy()
		end)
	end
	local folder = create("Folder", { Name = "TesmaSky" }, cam)
	local faces = {}
	local h = sky.half
	for i, def in ipairs(skyFaces) do
		local dir, face = def[1], def[2]
		local size = Vector3.new(dir.X ~= 0 and 4 or 2 * h, dir.Y ~= 0 and 4 or 2 * h, dir.Z ~= 0 and 4 or 2 * h)
		local part = create("Part", {
			Name = "f" .. i,
			Anchored = true,
			CanCollide = false,
			CanQuery = false,
			CanTouch = false,
			CastShadow = false,
			Transparency = 1,
			Size = size,
		}, folder)
		local sg = create("SurfaceGui", {
			Face = face,
			LightInfluence = 0,
			Brightness = 1,
			SizingMode = Enum.SurfaceGuiSizingMode.FixedSize,
			CanvasSize = Vector2.new(128, 128),
		}, part)
		local fr = create("Frame", {
			Size = UDim2.fromScale(1, 1),
			BorderSizePixel = 0,
			BackgroundColor3 = Color3.new(1, 1, 1),
		}, sg)
		local g = create("UIGradient", { Rotation = 90 }, fr)
		faces[i] = { part = part, dir = dir, fr = fr, g = g }
	end
	sky.folder, sky.faces = folder, faces
	return true
end

local function skyStep(t)
	local cam = Workspace.CurrentCamera
	if not cam then
		return
	end
	if not sky.folder or not sky.folder.Parent or not sky.faces then
		if not skyBuild() then
			return
		end
	end
	if sky.folder.Parent ~= cam then
		sky.folder.Parent = cam
	end

	local c1 = sky.rainbow and Color3.fromHSV((t * 0.08) % 1, 1, 1) or sky.color
	local c2 = sky.gradient and sky.color2 or c1
	local pos = cam.CFrame.Position
	for _, f in ipairs(sky.faces) do
		f.part.Position = pos + f.dir * sky.half
		if f.dir.Y > 0 then
			f.g.Enabled = false
			f.fr.BackgroundColor3 = c1
		elseif f.dir.Y < 0 then
			f.g.Enabled = false
			f.fr.BackgroundColor3 = c2
		else
			f.fr.BackgroundColor3 = Color3.new(1, 1, 1)
			f.g.Enabled = true
			f.g.Color = ColorSequence.new(c1, c2)
		end
	end

	if Lighting.FogEnd < 100000 then
		Lighting.FogEnd = 1000000
	end
	local at = sky.saved and sky.saved.atmo
	if at and at.Parent then
		at.Density = 0
		at.Haze = 0
		at.Glare = 0
	end

	if sky.tint then
		sky.tinted = true
		local amb = c1:Lerp(Color3.new(0, 0, 0), 0.45)
		Lighting.Ambient = amb
		Lighting.OutdoorAmbient = amb
	elseif sky.tinted and sky.saved then
		sky.tinted = false
		Lighting.Ambient = sky.saved.Ambient
		Lighting.OutdoorAmbient = sky.saved.OutdoorAmbient
	end
end

local function skyRestore()
	if sky.folder then
		pcall(function()
			sky.folder:Destroy()
		end)
	end
	sky.folder, sky.faces = nil, nil
	local sv = sky.saved
	if sv then
		pcall(function()
			Lighting.FogEnd = sv.FogEnd
			Lighting.FogStart = sv.FogStart
			Lighting.Ambient = sv.Ambient
			Lighting.OutdoorAmbient = sv.OutdoorAmbient
			if sv.atmo and sv.atmo.Parent then
				sv.atmo.Density = sv.aDensity
				sv.atmo.Haze = sv.aHaze
				sv.atmo.Glare = sv.aGlare
			end
		end)
	end
	sky.saved, sky.tinted = nil, false
end

function F.sky(on)
	if on then
		if not sky.saved then
			local at = Lighting:FindFirstChildOfClass("Atmosphere")
			sky.saved = {
				FogEnd = Lighting.FogEnd,
				FogStart = Lighting.FogStart,
				Ambient = Lighting.Ambient,
				OutdoorAmbient = Lighting.OutdoorAmbient,
				atmo = at,
				aDensity = at and at.Density,
				aHaze = at and at.Haze,
				aGlare = at and at.Glare,
			}
		end
		sky.on = true
	else
		sky.on = false
		skyRestore()
	end
end

---------------------------------------------------------------- Spawn Pallet (Resonance logic)
-- same call as the "Spawn Toy" keybind in Resonance:
-- SpawnToyRemoteFunction:InvokeServer(toyName, camera CFrame, workspace.RotateOrientPart.Rotation)
-- the toy is placed at the camera, rotated like the game's own placement preview
local PB = { locked = false, size = 46, toy = "PalletLightBrown", last = 0, px = 93, py = 50 } -- FILL: toy name, editable in Misc tab

local function spawnPallet()
	if tick() - PB.last < 0.3 then
		return nil
	end
	local _, hrp, hum = getHRH(char)
	if not (hrp and hum and hum.Health > 0) then
		return nil
	end
	local cam = Workspace.CurrentCamera
	if not cam then
		return nil
	end

	-- like api.SpawnToy: wait until the game allows another toy
	local canSpawn = LocalPlayer:FindFirstChild("CanSpawnToy")
	if canSpawn and not canSpawn.Value then
		local t0 = os.clock()
		repeat
			task.wait()
		until canSpawn.Value or os.clock() - t0 > 2
		if not canSpawn.Value then
			return false
		end
	end
	PB.last = tick()

	local rot = Vector3.zero
	local rop = Workspace:FindFirstChild("RotateOrientPart")
	if rop then
		rot = rop.Rotation
	end

	local ok = pcall(function()
		SpawnToyRF:InvokeServer(PB.toy, cam.CFrame, rot)
	end)
	return ok
end

---------------------------------------------------------------- Silent Aim
local silentOn = false
local silentDist = 30
local silentHitbox = "Random"
local silentSel = {}
local silentNoBehind = false
local silentAngle = 90
local hitboxNames = { "Head", "Torso", "Left Leg", "Right Leg" }
local origRaycast, raycastMod, patched = nil, nil, false

local function silentAllowed(p, hrp)
	-- players ticked in the Target tab are the only targets; nobody ticked = everyone in range
	if next(silentSel) ~= nil and not silentSel[p.Name] then
		return false
	end
	if silentNoBehind then
		local cam = Workspace.CurrentCamera
		if cam then
			local dir = hrp.Position - cam.CFrame.Position
			if dir.Magnitude > 0.1 then
				local ang = math.deg(math.acos(math.clamp(cam.CFrame.LookVector:Dot(dir.Unit), -1, 1)))
				if ang > silentAngle then
					return false
				end
			end
		end
	end
	return true
end

local function nearestTarget()
	local _, myHrp = getHRH(char)
	if not myHrp then
		return nil
	end
	local best, bestD
	for _, p in ipairs(Players:GetPlayers()) do
		local c = p ~= LocalPlayer and p.Character
		if c then
			local hrp = c:FindFirstChild("HumanoidRootPart")
			local hum = c:FindFirstChildOfClass("Humanoid")
			local inPlot = p:FindFirstChild("InPlot")
			if hrp and hum and hum.Health > 0 and not (inPlot and inPlot.Value) and silentAllowed(p, hrp) then
				local d = (hrp.Position - myHrp.Position).Magnitude
				if d <= silentDist and (not bestD or d < bestD) then
					best, bestD = p, d
				end
			end
		end
	end
	return best
end

F.ag = { force = nil }
local function silentRaycast(a, b)
	if silentOn or F.ag.force then
		local ok, res, off = pcall(function()
			local target = F.ag.force or nearestTarget()
			if target and target.Character then
				local name = silentHitbox
				if name == "Random" then
					name = hitboxNames[math.random(#hitboxNames)]
				end
				if F.ag.force then
					name = "Torso" -- Auto Grab: always the biggest, steadiest part
				end
				local part = target.Character:FindFirstChild(name) or (F.ag.force and target.Character:FindFirstChild("HumanoidRootPart")) or target.Character:FindFirstChild("Head")
				if part then
					local r = {
						Instance = part,
						Position = part.Position,
						Normal = Vector3.new(0, 1, 0),
						Material = Enum.Material.Plastic,
					}
					return r, part.CFrame:ToObjectSpace(CFrame.new(part.Position))
				end
			end
			return nil
		end)
		if ok and res then
			return res, off
		end
	end
	return origRaycast(a, b)
end

local function patchRaycast()
	if patched then
		return true
	end
	local ps = LocalPlayer:FindFirstChild("PlayerScripts") or LocalPlayer:WaitForChild("PlayerScripts", 5)
	local rm = ps and ps:FindFirstChild("RaycastModule")
	if not rm then
		return false
	end
	local ok, mod = pcall(require, rm)
	if not ok or type(mod) ~= "table" or type(mod.RaycastFromCam) ~= "function" then
		return false
	end
	origRaycast = mod.RaycastFromCam
	if setreadonly then
		pcall(setreadonly, mod, false)
	end
	local set = pcall(function()
		mod.RaycastFromCam = silentRaycast
	end)
	if not set then
		return false
	end
	raycastMod = mod
	patched = true
	return true
end

function F.silent(on)
	if on then
		if not patchRaycast() then
			silentOn = false
			return false
		end
		silentOn = true
		return true
	end
	silentOn = false
	return true
end

function F.unpatch()
	if patched and raycastMod and origRaycast then
		pcall(function()
			raycastMod.RaycastFromCam = origRaycast
		end)
	end
	patched = false
end

---------------------------------------------------------------- ESP (adornments under the camera, billboards in the head)
local ESP = {
	on = false,
	maxDist = 1500,
	hideInPlot = true,
	box = false,
	boxMode = "Both",
	boxColor = Color3.fromRGB(255, 30, 50),
	boxFillTr = 0.7,
	outColor = Color3.fromRGB(255, 255, 255),
	outThick = 0.07,
	boxW = 3.4,
	boxH = 5.4,
	boxD = 2,
	boxY = -0.5,
	chams = false,
	chamFill = Color3.fromRGB(255, 30, 50),
	chamOut = Color3.fromRGB(255, 255, 255),
	chamFillTr = 0.6,
	chamOutTr = 0,
	name = false,
	nameMode = "Display Name",
	nameColor = Color3.fromRGB(255, 255, 255),
	nameSize = 14,
	dist = false,
	distColor = Color3.fromRGB(200, 200, 200),
	distSize = 12,
	hp = false,
	hpText = false,
	hpPos = "Below name",
	hpMode = "Dynamic",
	hpColor = Color3.fromRGB(0, 255, 0),
	hpTextColor = Color3.fromRGB(255, 255, 255),
	hpSize = 12,
	hpBarW = 70,
	hpBarH = 6,
	hideNear = true,
	hideNearAuto = true,
	hideNearDist = 100,
	hideNearAll = false,
	onlyTarget = false,
	outline = false,
	outlineColor = Color3.fromRGB(0, 0, 0),
	outlineWalls = true,
	avatar = false,
	avatarSize = 40,
	self = false,
	thumbs = {},
	gap = 0,
	full = false,
	fullFill = true,
	fullLine = true,
	fullW = 4,
	fullH = 8,
	fullSink = 1.5,
	fullColor = Color3.fromRGB(150, 70, 235),
	fullFillTr = 0.45,
	fullLineColor = Color3.fromRGB(255, 255, 255),
	fullLineThick = 0.08,
	fullWalls = true,
}

-- head-shot thumbnails, loaded once per user and cached (set(img) is called when the image is ready)
function ESP.thumb(uid, set)
	local c = ESP.thumbs[uid]
	if type(c) == "string" then
		set(c)
	elseif type(c) == "table" then
		c[#c + 1] = set
	else
		ESP.thumbs[uid] = { set }
		task.spawn(function()
			local ok, img = pcall(Players.GetUserThumbnailAsync, Players, uid, Enum.ThumbnailType.HeadShot, Enum.ThumbnailSize.Size100x100)
			local waiters = ESP.thumbs[uid]
			if ok and img then
				ESP.thumbs[uid] = img
				for _, f in ipairs(type(waiters) == "table" and waiters or {}) do
					pcall(f, img)
				end
			else
				ESP.thumbs[uid] = nil
			end
		end)
	end
end

local espData = {}
local espFolder = Instance.new("Folder")
espFolder.Name = "TesmaEsp"
espFolder.Parent = Workspace.CurrentCamera or Workspace
local espWasOn = false

local function espDestroy(d)
	if not d then
		return
	end
	local list = { d.box, d.hl, d.ol, d.bb, d.fpart }
	for _, l in ipairs(d.lines or {}) do
		list[#list + 1] = l
	end
	for _, l in ipairs(d.flines or {}) do
		list[#list + 1] = l
	end
	for _, o in ipairs(list) do
		pcall(function()
			o:Destroy()
		end)
	end
end

local function espClear()
	for p, d in pairs(espData) do
		espDestroy(d)
		espData[p] = nil
	end
end

local function espLabel(parent, font)
	return create("TextLabel", {
		BackgroundTransparency = 1,
		Font = font or Enum.Font.GothamBold,
		TextStrokeTransparency = 0.4,
		TextSize = 14,
		Size = UDim2.new(1, 0, 0, 16),
		Text = "",
		Visible = false,
	}, parent)
end

local function espNew(c)
	local head = c:FindFirstChild("Head")
	local hrp = c:FindFirstChild("HumanoidRootPart")
	local hum = c:FindFirstChildOfClass("Humanoid")
	if not (hrp and hum) then
		return nil
	end
	local d = { char = c, hrp = hrp, hum = hum }

	d.box = create("BoxHandleAdornment", { Adornee = hrp, AlwaysOnTop = true, ZIndex = 1, Size = Vector3.one, Visible = false }, espFolder)

	d.lines = {}
	for i = 1, 12 do
		d.lines[i] = create("BoxHandleAdornment", { Adornee = hrp, AlwaysOnTop = true, ZIndex = 2, Size = Vector3.one, Visible = false }, espFolder)
	end
	d.hl = create("Highlight", {
		Adornee = c,
		DepthMode = Enum.HighlightDepthMode.AlwaysOnTop,
		Enabled = false,
	}, espFolder)
	d.ol = create("Highlight", {
		Adornee = c,
		FillTransparency = 1,
		OutlineColor = Color3.new(0, 0, 0),
		OutlineTransparency = 0,
		DepthMode = Enum.HighlightDepthMode.AlwaysOnTop,
		Enabled = false,
	}, espFolder)

	-- ESP Full: square prism sunk into the ground (gradient fill on 4 sides + lid, 12 edge lines)
	d.fpart = create("Part", {
		Anchored = false,
		CanCollide = false,
		CanQuery = false,
		CanTouch = false,
		CastShadow = false,
		Massless = true,
		Transparency = 1,
		Size = Vector3.new(4, 8, 4),
	}, espFolder)
	d.fweld = create("Weld", { Part0 = hrp, Part1 = d.fpart }, d.fpart)
	d.ffaces = {}
	local faces = { Enum.NormalId.Front, Enum.NormalId.Back, Enum.NormalId.Left, Enum.NormalId.Right, Enum.NormalId.Top }
	for i, face in ipairs(faces) do
		local sg = create("SurfaceGui", {
			Face = face,
			Adornee = d.fpart,
			AlwaysOnTop = true,
			LightInfluence = 0,
			SizingMode = Enum.SurfaceGuiSizingMode.FixedSize,
			CanvasSize = Vector2.new(200, 200),
			Enabled = false,
		}, d.fpart)
		local fr = create("Frame", { Size = UDim2.fromScale(1, 1), BorderSizePixel = 0, BackgroundColor3 = Color3.new(1, 1, 1) }, sg)
		local g = create("UIGradient", { Rotation = 60 }, fr)
		d.ffaces[i] = { sg = sg, fr = fr, g = g }
	end
	d.flines = {}
	for i = 1, 12 do
		d.flines[i] = create("BoxHandleAdornment", { Adornee = d.fpart, AlwaysOnTop = true, ZIndex = 3, Size = Vector3.one, Visible = false }, espFolder)
	end

	local anchor = head or hrp
	d.bb = create("BillboardGui", {
		Adornee = anchor,
		AlwaysOnTop = true,
		Size = UDim2.fromOffset(240, 170),
		SizeOffset = Vector2.new(0, 0.5),
		StudsOffset = Vector3.new(0, 1.2, 0),
		LightInfluence = 0,
		Enabled = false,
	}, anchor)
	create("UIListLayout", {
		SortOrder = Enum.SortOrder.LayoutOrder,
		HorizontalAlignment = Enum.HorizontalAlignment.Center,
		VerticalAlignment = Enum.VerticalAlignment.Bottom,
		Padding = UDim.new(0, 0),
	}, d.bb)
	d.lay = d.bb:FindFirstChildOfClass("UIListLayout")
	d.av = create("ImageLabel", {
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		Size = UDim2.fromOffset(40, 40),
		Image = "",
		Visible = false,
		LayoutOrder = 0,
	}, d.bb)
	d.nameL = espLabel(d.bb)
	d.nameL.TextYAlignment = Enum.TextYAlignment.Bottom
	d.userL = espLabel(d.bb, Enum.Font.GothamMedium)
	d.userL.TextYAlignment = Enum.TextYAlignment.Top
	d.distL = espLabel(d.bb, Enum.Font.GothamMedium)
	d.hpBar = create("Frame", {
		BackgroundColor3 = Color3.fromRGB(20, 20, 20),
		BorderSizePixel = 0,
		Size = UDim2.fromOffset(70, 6),
		Visible = false,
	}, d.bb)
	d.hpFill = create("Frame", { Size = UDim2.fromScale(1, 1), BorderSizePixel = 0 }, d.hpBar)
	d.hpT = espLabel(d.bb, Enum.Font.GothamMedium)
	return d
end

local function layoutLines(d)
	local w, h, dp, t, y = ESP.boxW, ESP.boxH, ESP.boxD, ESP.outThick, ESP.boxY
	local hx, hy, hz = w / 2, h / 2, dp / 2
	local i = 0
	for _, sx in ipairs({ -1, 1 }) do
		for _, sz in ipairs({ -1, 1 }) do
			i = i + 1
			d.lines[i].Size = Vector3.new(t, h + t, t)
			d.lines[i].CFrame = CFrame.new(sx * hx, y, sz * hz)
		end
	end
	for _, sy in ipairs({ -1, 1 }) do
		for _, sz in ipairs({ -1, 1 }) do
			i = i + 1
			d.lines[i].Size = Vector3.new(w + t, t, t)
			d.lines[i].CFrame = CFrame.new(0, y + sy * hy, sz * hz)
		end
	end
	for _, sx in ipairs({ -1, 1 }) do
		for _, sy in ipairs({ -1, 1 }) do
			i = i + 1
			d.lines[i].Size = Vector3.new(t, t, dp + t)
			d.lines[i].CFrame = CFrame.new(sx * hx, y + sy * hy, 0)
		end
	end
end

local function espApply(p, d, origin)
	local hrp, hum = d.hrp, d.hum
	local dist = origin and (hrp.Position - origin).Magnitude or 0
	local inPlot = p:FindFirstChild("InPlot")
	local show = hum.Health > 0 and dist <= ESP.maxDist and not (ESP.hideInPlot and inPlot and inPlot.Value)
	-- Show Only Target: every ESP part is hidden for players that are not ticked in the Target tab
	show = show and (not ESP.onlyTarget or silentSel[p.Name] == true)

	local fill = show and ESP.box and (ESP.boxMode == "Filled" or ESP.boxMode == "Both")
	local line = show and ESP.box and (ESP.boxMode == "Outline" or ESP.boxMode == "Both")

	d.box.Visible = fill
	if fill then
		d.box.Size = Vector3.new(ESP.boxW, ESP.boxH, ESP.boxD)
		d.box.CFrame = CFrame.new(0, ESP.boxY, 0)
		d.box.Color3 = ESP.boxColor
		d.box.Transparency = ESP.boxFillTr
	end

	if line then
		local key = ESP.boxW .. "," .. ESP.boxH .. "," .. ESP.boxD .. "," .. ESP.outThick .. "," .. ESP.boxY
		if d.lineKey ~= key then
			d.lineKey = key
			layoutLines(d)
		end
	end
	for _, l in ipairs(d.lines) do
		l.Visible = line
		if line then
			l.Color3 = ESP.outColor
			l.Transparency = 0
		end
	end

	local ch = show and ESP.chams
	d.hl.Enabled = ch
	if ch then
		d.hl.FillColor = ESP.chamFill
		d.hl.OutlineColor = ESP.chamOut
		d.hl.FillTransparency = ESP.chamFillTr
		d.hl.OutlineTransparency = ESP.chamOutTr
	end

	-- ESP Full
	local full = show and ESP.full
	local doFill = full and ESP.fullFill
	local doLine = full and ESP.fullLine
	if full then
		local w, h, sink = ESP.fullW, ESP.fullH, ESP.fullSink
		local feet
		if hum.RigType == Enum.HumanoidRigType.R6 then
			feet = 3
		else
			feet = hum.HipHeight + hrp.Size.Y / 2
		end
		local key = w .. "," .. h .. "," .. sink .. "," .. feet .. "," .. ESP.fullLineThick
		if d.fkey ~= key then
			d.fkey = key
			local total = h + sink
			d.fpart.Size = Vector3.new(w, total, w)
			d.fweld.C0 = CFrame.new(0, (h - sink) / 2 - feet, 0)
			local t = ESP.fullLineThick
			local hx, hy = w / 2, total / 2
			local i = 0
			for _, sx in ipairs({ -1, 1 }) do
				for _, sz in ipairs({ -1, 1 }) do
					i = i + 1
					d.flines[i].Size = Vector3.new(t, total + t, t)
					d.flines[i].CFrame = CFrame.new(sx * hx, 0, sz * hx)
				end
			end
			for _, sy in ipairs({ -1, 1 }) do
				for _, sz in ipairs({ -1, 1 }) do
					i = i + 1
					d.flines[i].Size = Vector3.new(w + t, t, t)
					d.flines[i].CFrame = CFrame.new(0, sy * hy, sz * hx)
				end
			end
			for _, sx in ipairs({ -1, 1 }) do
				for _, sy in ipairs({ -1, 1 }) do
					i = i + 1
					d.flines[i].Size = Vector3.new(t, t, w + t)
					d.flines[i].CFrame = CFrame.new(sx * hx, sy * hy, 0)
				end
			end
		end
	end
	for i, f in ipairs(d.ffaces) do
		f.sg.Enabled = doFill
		if doFill then
			f.sg.AlwaysOnTop = ESP.fullWalls
			f.fr.BackgroundColor3 = ESP.fullColor
			local base = ESP.fullFillTr
			local lid = (i == 5)
			local a = math.clamp(base + (lid and -0.15 or 0.28), 0, 1)
			local b = math.clamp(base - (lid and 0.15 or 0.12), 0, 1)
			f.g.Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, a),
				NumberSequenceKeypoint.new(0.5, b),
				NumberSequenceKeypoint.new(1, a),
			})
		end
	end
	for _, l in ipairs(d.flines) do
		l.Visible = doLine
		if doLine then
			l.AlwaysOnTop = ESP.fullWalls
			l.Color3 = ESP.fullLineColor
			l.Transparency = 0
		end
	end

	-- black (or any colour) outline around the player
	local ol = show and ESP.outline
	d.ol.Enabled = ol
	if ol then
		d.ol.OutlineColor = ESP.outlineColor
		d.ol.DepthMode = ESP.outlineWalls and Enum.HighlightDepthMode.AlwaysOnTop or Enum.HighlightDepthMode.Occluded
	end

	-- Roblox's own nametag is visible -> hide ours so there are not two
	local near = false
	if ESP.hideNear and p ~= LocalPlayer then
		if ESP.hideNearAuto then
			near = hum.DisplayDistanceType ~= Enum.HumanoidDisplayDistanceType.None and dist <= hum.NameDisplayDistance
		else
			near = dist <= ESP.hideNearDist
		end
	end
	local hideAll = near and ESP.hideNearAll
	local showName = show and ESP.name and not near
	local showDist = show and ESP.dist and not hideAll
	local showBar = show and ESP.hp and not hideAll
	local showHpT = show and ESP.hpText and not hideAll
	local showAv = show and ESP.avatar and not hideAll
	local showUser = showName and ESP.nameMode == "Display + @Username"

	d.av.Visible = showAv
	if showAv then
		d.av.Size = UDim2.fromOffset(ESP.avatarSize, ESP.avatarSize)
		if not d.avReq then
			d.avReq = true
			ESP.thumb(p.UserId, function(img)
				if d.av.Parent then
					d.av.Image = img
				end
			end)
		end
	end

	d.nameL.Visible = showName
	if showName then
		d.nameL.Text = (ESP.nameMode == "Username") and p.Name or p.DisplayName
		d.nameL.TextColor3 = ESP.nameColor
		d.nameL.TextSize = ESP.nameSize
		d.nameL.Size = UDim2.new(1, 0, 0, ESP.nameSize)
	end
	d.lay.Padding = UDim.new(0, ESP.gap)

	d.userL.Visible = showUser
	if showUser then
		d.userL.Text = "(@" .. p.Name .. ")"
		d.userL.TextColor3 = ESP.nameColor
		d.userL.TextSize = math.max(ESP.nameSize - 2, 8)
		d.userL.Size = UDim2.new(1, 0, 0, d.userL.TextSize)
	end

	d.distL.Visible = showDist
	if showDist then
		d.distL.Text = math.floor(dist + 0.5) .. " studs"
		d.distL.TextColor3 = ESP.distColor
		d.distL.TextSize = ESP.distSize
		d.distL.Size = UDim2.new(1, 0, 0, ESP.distSize + 2)
	end

	local maxHp = math.max(hum.MaxHealth, 1)
	local frac = math.clamp(hum.Health / maxHp, 0, 1)

	d.hpBar.Visible = showBar
	if showBar then
		d.hpBar.Size = UDim2.fromOffset(ESP.hpBarW, ESP.hpBarH)
		d.hpFill.Size = UDim2.fromScale(frac, 1)
		d.hpFill.BackgroundColor3 = (ESP.hpMode == "Dynamic") and Color3.fromHSV(frac * 0.33, 1, 1) or ESP.hpColor
	end

	d.hpT.Visible = showHpT
	if showHpT then
		d.hpT.Text = math.floor(hum.Health + 0.5) .. " / " .. math.floor(maxHp + 0.5)
		d.hpT.TextColor3 = ESP.hpTextColor
		d.hpT.TextSize = ESP.hpSize
		d.hpT.Size = UDim2.new(1, 0, 0, ESP.hpSize + 2)
	end

	if ESP.hpPos == "Above name" then
		d.hpBar.LayoutOrder, d.hpT.LayoutOrder, d.nameL.LayoutOrder, d.userL.LayoutOrder, d.distL.LayoutOrder = 1, 2, 3, 4, 5
	else
		d.nameL.LayoutOrder, d.userL.LayoutOrder, d.distL.LayoutOrder, d.hpBar.LayoutOrder, d.hpT.LayoutOrder = 1, 2, 3, 4, 5
	end

	d.bb.Enabled = showName or showDist or showBar or showHpT or showAv
end

local function espStep()
	if not ESP.on then
		if espWasOn then
			espClear()
			espWasOn = false
		end
		return
	end
	espWasOn = true
	local cam = Workspace.CurrentCamera
	if cam and espFolder.Parent ~= cam then
		espFolder.Parent = cam
	end
	local origin = cam and cam.CFrame.Position
	for p, d in pairs(espData) do
		if not p.Parent then
			espDestroy(d)
			espData[p] = nil
		end
	end
	if not ESP.self and espData[LocalPlayer] then
		espDestroy(espData[LocalPlayer])
		espData[LocalPlayer] = nil
	end
	for _, p in ipairs(Players:GetPlayers()) do
		if p ~= LocalPlayer or ESP.self then
			local c = p.Character
			local d = espData[p]
			if not c then
				if d then
					espDestroy(d)
					espData[p] = nil
					d = nil
				end
			elseif not d or d.char ~= c or not d.hrp.Parent then
				if d then
					espDestroy(d)
				end
				d = espNew(c)
				espData[p] = d
			end
			if d then
				pcall(espApply, p, d, origin)
			end
		end
	end
end

function F.esp(on)
	ESP.on = on
end

track(Players.PlayerRemoving:Connect(function(p)
	local d = espData[p]
	if d then
		espDestroy(d)
		espData[p] = nil
	end
end))

do
	local accEsp = 0
	track(RunService.RenderStepped:Connect(function(dt)
		if sky.on then
			pcall(skyStep, os.clock())
		end
		accEsp = accEsp + dt
		if accEsp >= 0.1 then
			accEsp = 0
			pcall(espStep)
		end
	end))
end

---------------------------------------------------------------- VISUAL FX (client side only, nothing is sent to the server)
do -- scoped so the module's locals do not count against Luau's 200-locals limit
local TweenService = game:GetService("TweenService")
local SPARK = "rbxasset://textures/particles/sparkles_main.dds"
local SOFT = "rbxasset://textures/particles/smoke_main.dds"

local function rainbowSeq(t, speed)
	local kps = {}
	for i = 0, 4 do
		kps[#kps + 1] = ColorSequenceKeypoint.new(i / 4, Color3.fromHSV((t * (speed or 0.2) + i * 0.12) % 1, 1, 1))
	end
	return ColorSequence.new(kps)
end

local function killList(list)
	for _, o in ipairs(list or {}) do
		pcall(function()
			o:Destroy()
		end)
	end
end

-- single-object slots: st[key] holds one instance
local function ensure(st, key, class, parent, props)
	local o = st[key]
	if not o or not o.Parent then
		o = create(class, props or {}, parent)
		o.Name = "Tesma" .. key
		st[key] = o
	end
	return o
end

local function drop(st, key)
	if st[key] then
		pcall(function()
			st[key]:Destroy()
		end)
		st[key] = nil
	end
end

local function makeTrail(part, y0, y1, extra)
	local p0 = extra and extra.p0 or Vector3.new(extra and extra.x or 0, y0, 0)
	local p1 = extra and extra.p1 or Vector3.new(extra and extra.x or 0, y1, 0)
	local a0 = create("Attachment", { Name = "TesmaA0", Position = p0 }, part)
	local a1 = create("Attachment", { Name = "TesmaA1", Position = p1 }, part)
	local tr = create("Trail", { Name = "TesmaTrail", Attachment0 = a0, Attachment1 = a1, FaceCamera = true, MinLength = 0.05 }, part)
	return tr, { a0, a1, tr }
end

local function styleTrail(tr, cfg, t)
	tr.Color = cfg.rainbow and rainbowSeq(t) or ColorSequence.new(cfg.c1, cfg.c2)
	tr.Lifetime = cfg.life
	tr.LightEmission = cfg.emission
	tr.WidthScale = NumberSequence.new({ NumberSequenceKeypoint.new(0, cfg.width), NumberSequenceKeypoint.new(1, 0) })
	tr.Transparency = NumberSequence.new(cfg.trTr or 0.1, 1)
end

---------------------------------------------------------------- pallet fx
local PFX = {
	scope = "Mine",
	trail = false, count = 4, life = 1.2, width = 0.6, trTr = 0.1, emission = 1,
	c1 = Color3.fromRGB(110, 140, 255), c2 = Color3.fromRGB(255, 255, 255), rainbow = false,
	particles = false, pRate = 30, pSize = 0.5, pSpeed = 3, pLife = 1.2, pColor = Color3.fromRGB(190, 210, 255),
	glow = false, gFill = Color3.fromRGB(110, 140, 255), gOut = Color3.fromRGB(255, 255, 255), gFillTr = 0.6, gTop = false,
	light = false, lColor = Color3.fromRGB(110, 140, 255), lRange = 14, lBright = 2,
	neon = false,
}

local pfxState = {}
local pfxHad = false

-- n trail emitters laid out as an even grid over the whole pallet surface (not one line through the middle).
-- thin axis of the pallet bounding box = "up"; the other two axes are covered by the grid.
-- returns { {p0, p1}, ... } in the local space of `part`
function PFX.points(m, part, n)
	local cf, size
	if m:IsA("Model") then
		cf, size = m:GetBoundingBox()
	else
		cf, size = m.CFrame, m.Size
	end
	local axes = { Vector3.new(1, 0, 0), Vector3.new(0, 1, 0), Vector3.new(0, 0, 1) }
	local dims = { size.X, size.Y, size.Z }
	local thin = 1
	for i = 2, 3 do
		if dims[i] < dims[thin] then
			thin = i
		end
	end
	local o = {}
	for i = 1, 3 do
		if i ~= thin then
			o[#o + 1] = i
		end
	end
	if dims[o[1]] < dims[o[2]] then
		o[1], o[2] = o[2], o[1]
	end
	local L1, L2 = dims[o[1]] * 0.9, dims[o[2]] * 0.9
	local cols = math.clamp(math.floor(math.sqrt(n * L1 / math.max(L2, 0.01)) + 0.5), 1, n)
	local rows = math.ceil(n / cols)
	local pts = {}
	for r = 1, rows do
		local cnt = math.floor(n / rows) + ((r <= n % rows) and 1 or 0)
		for c = 1, cnt do
			local u = ((c - 0.5) / cnt - 0.5) * L1
			local v = ((r - 0.5) / rows - 0.5) * L2
			local off = axes[o[1]] * u + axes[o[2]] * v
			local up = axes[thin] * 0.5
			pts[#pts + 1] = {
				part.CFrame:PointToObjectSpace(cf:PointToWorldSpace(off - up)),
				part.CFrame:PointToObjectSpace(cf:PointToWorldSpace(off + up)),
			}
		end
	end
	return pts
end

local function bigPart(m)
	if m:IsA("BasePart") then
		return m
	end
	local best, bv = nil, -1
	for _, d in ipairs(m:GetDescendants()) do
		if d:IsA("BasePart") then
			local v = d.Size.X * d.Size.Y * d.Size.Z
			if v > bv then
				best, bv = d, v
			end
		end
	end
	return best
end

local function pfxRestoreMats(st)
	if st.mats then
		for p, mat in pairs(st.mats) do
			if p.Parent then
				p.Material = mat
			end
		end
		st.mats = nil
	end
end

local function pfxKill(st)
	killList(st.trailObjs)
	st.trailObjs, st.trails, st.n = {}, {}, 0
	drop(st, "emit")
	drop(st, "light")
	drop(st, "hl")
	pfxRestoreMats(st)
end

local function pfxClear()
	for m, st in pairs(pfxState) do
		pfxKill(st)
		pfxState[m] = nil
	end
end

local function pfxApply(m, t)
	local st = pfxState[m]
	if not st or not st.part or not st.part.Parent then
		if st then
			pfxKill(st)
		end
		st = { part = bigPart(m), trailObjs = {}, trails = {}, n = 0 }
		pfxState[m] = st
	end
	local part = st.part
	if not part then
		return
	end

	-- trails (emitters spread over the whole pallet surface)
	if PFX.trail then
		if st.n ~= PFX.count then
			killList(st.trailObjs)
			st.trailObjs, st.trails, st.n = {}, {}, PFX.count
			for i, pt in ipairs(PFX.points(m, part, PFX.count)) do
				local tr, objs = makeTrail(part, nil, nil, { p0 = pt[1], p1 = pt[2] })
				st.trails[i] = tr
				for _, o in ipairs(objs) do
					st.trailObjs[#st.trailObjs + 1] = o
				end
			end
		end
		for _, tr in ipairs(st.trails) do
			styleTrail(tr, PFX, t)
		end
	elseif st.n ~= 0 then
		killList(st.trailObjs)
		st.trailObjs, st.trails, st.n = {}, {}, 0
	end

	-- particles
	if PFX.particles then
		local e = ensure(st, "emit", "ParticleEmitter", part, {
			Texture = SPARK, LightEmission = 1, SpreadAngle = Vector2.new(180, 180), Rotation = NumberRange.new(0, 360),
			RotSpeed = NumberRange.new(-60, 60), LockedToPart = false,
		})
		e.Rate = PFX.pRate
		e.Size = NumberSequence.new(PFX.pSize, 0)
		e.Speed = NumberRange.new(0, PFX.pSpeed)
		e.Lifetime = NumberRange.new(PFX.pLife * 0.6, PFX.pLife)
		e.Color = ColorSequence.new(PFX.pColor)
		e.Transparency = NumberSequence.new(0.1, 1)
	else
		drop(st, "emit")
	end

	-- glow outline
	if PFX.glow then
		local h = ensure(st, "hl", "Highlight", m, { Adornee = m })
		h.FillColor = PFX.gFill
		h.OutlineColor = PFX.gOut
		h.FillTransparency = PFX.gFillTr
		h.OutlineTransparency = 0
		h.DepthMode = PFX.gTop and Enum.HighlightDepthMode.AlwaysOnTop or Enum.HighlightDepthMode.Occluded
	else
		drop(st, "hl")
	end

	-- point light
	if PFX.light then
		local l = ensure(st, "light", "PointLight", part)
		l.Color = PFX.lColor
		l.Range = PFX.lRange
		l.Brightness = PFX.lBright
	else
		drop(st, "light")
	end

	-- neon material
	if PFX.neon then
		if not st.mats then
			st.mats = {}
			local list = m:IsA("BasePart") and { m } or m:GetDescendants()
			for _, d in ipairs(list) do
				if d:IsA("BasePart") then
					st.mats[d] = d.Material
					d.Material = Enum.Material.Neon
				end
			end
		end
	else
		pfxRestoreMats(st)
	end
end

local function pfxStep(t)
	local active = PFX.trail or PFX.particles or PFX.glow or PFX.light or PFX.neon
	if not active then
		if pfxHad then
			pfxClear()
			pfxHad = false
		end
		return
	end
	pfxHad = true
	local folders = {}
	if PFX.scope == "Everyone" then
		for _, f in ipairs(Workspace:GetChildren()) do
			if f.Name:match("SpawnedInToys$") then
				folders[#folders + 1] = f
			end
		end
	else
		folders[1] = toysFolder
	end
	local seen = {}
	for _, f in ipairs(folders) do
		for _, m in ipairs(f:GetChildren()) do
			if m.Name:lower():find("pallet", 1, true) then
				seen[m] = true
				pcall(pfxApply, m, t)
			end
		end
	end
	for m, st in pairs(pfxState) do
		if not seen[m] or not m.Parent then
			pfxKill(st)
			pfxState[m] = nil
		end
	end
end

---------------------------------------------------------------- ambient particles around the camera
local AMB = {
	on = false, preset = "Snow", rate = 60, size = 0.25, speed = 2, life = 8, radius = 60, glow = 0.3,
	c1 = Color3.fromRGB(255, 255, 255), c2 = Color3.fromRGB(170, 200, 255), rainbow = false, spin = 30,
}
local AMB_PRESETS = {
	Snow = { tex = SOFT, grav = 2.5 },
	Sparkles = { tex = SPARK, grav = 0 },
	Embers = { tex = SPARK, grav = -3 },
	Dust = { tex = SOFT, grav = 0 },
	Fireflies = { tex = SOFT, grav = -0.3 },
}
local ambPart, ambEm

local function ambStep(t)
	local cam = Workspace.CurrentCamera
	if not AMB.on or not cam then
		if ambPart then
			pcall(function()
				ambPart:Destroy()
			end)
			ambPart, ambEm = nil, nil
		end
		return
	end
	if not ambPart or not ambPart.Parent then
		if ambPart then
			pcall(function()
				ambPart:Destroy()
			end)
		end
		ambPart = create("Part", {
			Name = "TesmaAmb", Anchored = true, CanCollide = false, CanQuery = false, CanTouch = false,
			CastShadow = false, Transparency = 1, Size = Vector3.new(60, 40, 60),
		}, cam)
		ambEm = create("ParticleEmitter", { LockedToPart = false, SpreadAngle = Vector2.new(180, 180) }, ambPart)
	end
	if ambPart.Parent ~= cam then
		ambPart.Parent = cam
	end
	local p = AMB_PRESETS[AMB.preset] or AMB_PRESETS.Snow
	ambPart.Size = Vector3.new(AMB.radius * 2, AMB.radius, AMB.radius * 2)
	ambEm.Texture = p.tex
	ambEm.Rate = AMB.rate
	ambEm.Lifetime = NumberRange.new(AMB.life * 0.7, AMB.life)
	ambEm.Speed = NumberRange.new(0, AMB.speed)
	ambEm.Acceleration = Vector3.new(0, -p.grav, 0)
	ambEm.Size = NumberSequence.new(AMB.size)
	ambEm.LightEmission = AMB.glow
	ambEm.Rotation = NumberRange.new(0, 360)
	ambEm.RotSpeed = NumberRange.new(-AMB.spin, AMB.spin)
	ambEm.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(0.15, 0.1),
		NumberSequenceKeypoint.new(0.85, 0.1), NumberSequenceKeypoint.new(1, 1),
	})
	ambEm.Color = AMB.rainbow and rainbowSeq(t) or ColorSequence.new(AMB.c1, AMB.c2)
end

---------------------------------------------------------------- post effects + time
local POST = {
	bloom = false, bInt = 1, bSize = 24, bThr = 1.5,
	cc = false, ccBri = 0, ccCon = 0.1, ccSat = 0.2, ccTint = Color3.fromRGB(255, 255, 255),
	rays = false, rInt = 0.1, rSpread = 0.5,
	dof = false, dofFar = 0.3, dofFocus = 40, dofRadius = 30,
}
local postObj = {}

local function postApply(key, class, on, props)
	local o = postObj[key]
	if on then
		if not o or not o.Parent then
			o = create(class, { Name = "Tesma" .. key }, Lighting)
			postObj[key] = o
		end
		for k, v in pairs(props) do
			if o[k] ~= v then
				o[k] = v
			end
		end
		o.Enabled = true
	elseif o then
		pcall(function()
			o:Destroy()
		end)
		postObj[key] = nil
	end
end

local function postStep()
	postApply("Bloom", "BloomEffect", POST.bloom, { Intensity = POST.bInt, Size = POST.bSize, Threshold = POST.bThr })
	postApply("CC", "ColorCorrectionEffect", POST.cc, { Brightness = POST.ccBri, Contrast = POST.ccCon, Saturation = POST.ccSat, TintColor = POST.ccTint })
	postApply("Rays", "SunRaysEffect", POST.rays, { Intensity = POST.rInt, Spread = POST.rSpread })
	postApply("DoF", "DepthOfFieldEffect", POST.dof, { FarIntensity = POST.dofFar, FocusDistance = POST.dofFocus, InFocusRadius = POST.dofRadius, NearIntensity = 0 })
end

local TIME = { clock = false, clockVal = 0, expo = false, expoVal = 0 }
local timeSaved = {}

local function timeStep()
	if TIME.clock then
		if timeSaved.clock == nil then
			timeSaved.clock = Lighting.ClockTime
		end
		Lighting.ClockTime = TIME.clockVal
	elseif timeSaved.clock ~= nil then
		Lighting.ClockTime = timeSaved.clock
		timeSaved.clock = nil
	end
	if TIME.expo then
		if timeSaved.expo == nil then
			timeSaved.expo = Lighting.ExposureCompensation
		end
		Lighting.ExposureCompensation = TIME.expoVal
	elseif timeSaved.expo ~= nil then
		Lighting.ExposureCompensation = timeSaved.expo
		timeSaved.expo = nil
	end
end

---------------------------------------------------------------- jump / land rings
local RING = {
	jump = false, land = false, color = Color3.fromRGB(120, 170, 255), size = 14, thick = 4,
	dur = 0.8, count = 2, fill = false, rainbow = false, startSize = 2,
}
local ringConns = {}
local ringLast = 0

local function ringSpawn()
	local c = char
	local _, hrp, hum = getHRH(c)
	if not (hrp and hum) then
		return
	end
	if os.clock() - ringLast < 0.15 then
		return
	end
	ringLast = os.clock()
	local rp = RaycastParams.new()
	rp.FilterType = Enum.RaycastFilterType.Exclude
	rp.FilterDescendantsInstances = { c }
	local hit = Workspace:Raycast(hrp.Position, Vector3.new(0, -12, 0), rp)
	local pos = hit and (hit.Position + Vector3.new(0, 0.06, 0)) or (hrp.Position - Vector3.new(0, hum.HipHeight + hrp.Size.Y / 2, 0))
	local t0 = os.clock()
	for i = 1, RING.count do
		task.delay((i - 1) * 0.12, function()
			local col = RING.rainbow and Color3.fromHSV((t0 * 0.3 + i * 0.1) % 1, 1, 1) or RING.color
			local p = create("Part", {
				Name = "TesmaRing", Anchored = true, CanCollide = false, CanQuery = false, CanTouch = false,
				CastShadow = false, Transparency = 1, Size = Vector3.new(RING.startSize, 0.05, RING.startSize),
				CFrame = CFrame.new(pos),
			}, Workspace)
			local sg = create("SurfaceGui", {
				Face = Enum.NormalId.Top, LightInfluence = 0, Brightness = 3,
				SizingMode = Enum.SurfaceGuiSizingMode.FixedSize, CanvasSize = Vector2.new(256, 256),
			}, p)
			local fr = create("Frame", {
				Size = UDim2.fromScale(1, 1), BackgroundColor3 = col, BorderSizePixel = 0,
				BackgroundTransparency = RING.fill and 0.6 or 1,
			}, sg)
			create("UICorner", { CornerRadius = UDim.new(0.5, 0) }, fr)
			local st = create("UIStroke", { Thickness = RING.thick, Color = col, Transparency = 0 }, fr)
			local ti = TweenInfo.new(RING.dur, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
			TweenService:Create(p, ti, { Size = Vector3.new(RING.size, 0.05, RING.size) }):Play()
			TweenService:Create(st, ti, { Transparency = 1 }):Play()
			TweenService:Create(fr, ti, { BackgroundTransparency = 1 }):Play()
			task.delay(RING.dur + 0.1, function()
				p:Destroy()
			end)
		end)
	end
end

local function ringHook(c)
	for _, cn in ipairs(ringConns) do
		pcall(function()
			cn:Disconnect()
		end)
	end
	ringConns = {}
	local hum = c and (c:FindFirstChildOfClass("Humanoid") or c:WaitForChild("Humanoid", 5))
	if not hum then
		return
	end
	ringConns[1] = hum.StateChanged:Connect(function(_, new)
		if new == Enum.HumanoidStateType.Jumping and RING.jump then
			ringSpawn()
		elseif new == Enum.HumanoidStateType.Landed and RING.land then
			ringSpawn()
		end
	end)
end
task.spawn(ringHook, char)
track(LocalPlayer.CharacterAdded:Connect(function(c)
	task.spawn(ringHook, c)
end))

---------------------------------------------------------------- self fx (trail / glow / aura)
local SELF = {
	trail = false, life = 0.8, width = 1, emission = 1, trTr = 0.1,
	c1 = Color3.fromRGB(110, 140, 255), c2 = Color3.fromRGB(255, 255, 255), rainbow = false,
	glow = false, gFill = Color3.fromRGB(110, 140, 255), gOut = Color3.fromRGB(255, 255, 255), gTr = 0.6,
	aura = false, aRate = 30, aSize = 0.4, aColor = Color3.fromRGB(190, 210, 255),
}
local selfObjs = {}

local function selfClear()
	killList(selfObjs.trailObjs)
	selfObjs.trailObjs = nil
	drop(selfObjs, "hl")
	drop(selfObjs, "aura")
end

local function selfStep(t)
	local _, hrp = getHRH(char)
	if not hrp then
		return
	end
	if SELF.trail then
		local o = selfObjs.trailObjs
		if not o or not o[1].Parent then
			killList(o)
			local _, objs = makeTrail(hrp, -1.5, 1, nil)
			selfObjs.trailObjs = objs
			o = objs
		end
		styleTrail(o[3], SELF, t)
	else
		killList(selfObjs.trailObjs)
		selfObjs.trailObjs = nil
	end
	if SELF.glow then
		local h = ensure(selfObjs, "hl", "Highlight", char, { Adornee = char })
		h.FillColor = SELF.gFill
		h.OutlineColor = SELF.gOut
		h.FillTransparency = SELF.gTr
		h.DepthMode = Enum.HighlightDepthMode.Occluded
	else
		drop(selfObjs, "hl")
	end
	if SELF.aura then
		local e = ensure(selfObjs, "aura", "ParticleEmitter", hrp, {
			Texture = SPARK, LightEmission = 1, SpreadAngle = Vector2.new(180, 180), Rotation = NumberRange.new(0, 360),
		})
		e.Rate = SELF.aRate
		e.Size = NumberSequence.new(SELF.aSize, 0)
		e.Speed = NumberRange.new(0, 2)
		e.Lifetime = NumberRange.new(0.5, 1.2)
		e.Color = ColorSequence.new(SELF.aColor)
		e.Transparency = NumberSequence.new(0.1, 1)
	else
		drop(selfObjs, "aura")
	end
end

---------------------------------------------------------------- fling fx (trail + outline on the grabbed target)
local FLG = {
	trail = false, keep = 4, life = 0.8, width = 1.5, emission = 1, trTr = 0.1,
	c1 = Color3.fromRGB(110, 140, 255), c2 = Color3.fromRGB(255, 255, 255), rainbow = false,
	hl = false, gFill = Color3.fromRGB(110, 140, 255), gOut = Color3.fromRGB(255, 255, 255), gTr = 0.6,
}
local flgState = {}

local function flgKill(st)
	killList(st.trailObjs)
	st.trailObjs = nil
	drop(st, "hl")
end

local function flgStep(t)
	local active = FLG.trail or FLG.hl
	local target = active and getGrabbed()
	local m = target and target.Parent
	-- only real players get the trail / outline, never grabbed items (pallets, toys, ...)
	if m and m ~= char and m:IsA("Model") and Players:GetPlayerFromCharacter(m) then
		local st = flgState[m]
		if not st then
			st = {}
			flgState[m] = st
		end
		st.part = m:FindFirstChild("HumanoidRootPart") or target
		st.t = os.clock()
	end
	for mm, st in pairs(flgState) do
		local age = os.clock() - st.t
		if not active or not mm.Parent or not st.part or not st.part.Parent or age > FLG.keep then
			flgKill(st)
			flgState[mm] = nil
		else
			if FLG.trail then
				local o = st.trailObjs
				if not o or not o[1].Parent then
					killList(o)
					local _, objs = makeTrail(st.part, -1, 1, nil)
					st.trailObjs = objs
					o = objs
				end
				styleTrail(o[3], FLG, t)
			else
				killList(st.trailObjs)
				st.trailObjs = nil
			end
			if FLG.hl and age < 0.3 then
				local h = ensure(st, "hl", "Highlight", mm, { Adornee = mm })
				h.FillColor = FLG.gFill
				h.OutlineColor = FLG.gOut
				h.FillTransparency = FLG.gTr
			else
				drop(st, "hl")
			end
		end
	end
end

---------------------------------------------------------------- grab line fx
local LFX = {
	width = false, wVal = 0.6, pulse = false, pSpeed = 4, pAmt = 0.4,
	glow = false, emission = 1,
	curve = false, cVal = 2, segs = 20,
	rainbow = false, rSpeed = 0.3,
	trans = false, tVal = 0,
	sparks = false, sRate = 40, sSize = 0.35, sColor = Color3.fromRGB(190, 210, 255),
	light = false, lColor = Color3.fromRGB(110, 140, 255), lRange = 12, lBright = 2,
}
local lineActive

local function lfxClear()
	if lineActive then
		drop(lineActive.st, "sparks")
		drop(lineActive.st, "light")
		lineActive = nil
	end
end

track(Workspace.ChildAdded:Connect(function(child)
	if child.Name ~= "GrabParts" or not child:IsA("Model") then
		return
	end
	lfxClear()
	local la = { model = child, st = {} }
	lineActive = la
	task.spawn(function()
		la.grab = child:WaitForChild("GrabPart", 2)
		la.beamPart = child:WaitForChild("BeamPart", 2)
		la.beam = la.beamPart and la.beamPart:WaitForChild("GrabBeam", 2)
	end)
end))

local function lfxStep(t)
	local la = lineActive
	if not la then
		return
	end
	if not la.model.Parent then
		lfxClear()
		return
	end
	local beam, grab = la.beam, la.grab
	if beam and beam.Parent then
		if LFX.width then
			local w = LFX.wVal
			if LFX.pulse then
				w = w * (1 + math.sin(t * LFX.pSpeed) * LFX.pAmt)
			end
			beam.Width0 = w
			beam.Width1 = w
		end
		if LFX.glow then
			beam.LightEmission = LFX.emission
			beam.LightInfluence = 0
		end
		if LFX.curve then
			beam.CurveSize0 = LFX.cVal
			beam.CurveSize1 = -LFX.cVal
			beam.Segments = LFX.segs
		end
		if LFX.rainbow then
			beam.Color = rainbowSeq(t, LFX.rSpeed)
		end
		if LFX.trans then
			beam.Transparency = NumberSequence.new(LFX.tVal)
		end
	end
	if grab and grab.Parent then
		if LFX.sparks then
			local e = ensure(la.st, "sparks", "ParticleEmitter", grab, {
				Texture = SPARK, LightEmission = 1, SpreadAngle = Vector2.new(180, 180), Rotation = NumberRange.new(0, 360),
			})
			e.Rate = LFX.sRate
			e.Color = ColorSequence.new(LFX.sColor)
			e.Size = NumberSequence.new(LFX.sSize, 0)
			e.Lifetime = NumberRange.new(0.4, 0.9)
			e.Speed = NumberRange.new(1, 5)
			e.Transparency = NumberSequence.new(0, 1)
		else
			drop(la.st, "sparks")
		end
		if LFX.light then
			local l = ensure(la.st, "light", "PointLight", grab)
			l.Color = LFX.lColor
			l.Range = LFX.lRange
			l.Brightness = LFX.lBright
		else
			drop(la.st, "light")
		end
	end
end

---------------------------------------------------------------- fx driver + cleanup
do
	local acc = 0
	track(RunService.RenderStepped:Connect(function(dt)
		local t = os.clock()
		local cam = Workspace.CurrentCamera
		if ambPart and cam and AMB.on then
			ambPart.Position = cam.CFrame.Position
		end
		pcall(lfxStep, t)
		acc = acc + dt
		if acc >= 0.1 then
			acc = 0
			pcall(pfxStep, t)
			pcall(ambStep, t)
			pcall(postStep)
			pcall(timeStep)
			pcall(selfStep, t)
			pcall(flgStep, t)
		end
	end))
end

function FX.cleanup()
	pcall(pfxClear)
	if ambPart then
		pcall(function()
			ambPart:Destroy()
		end)
		ambPart, ambEm = nil, nil
	end
	for k, o in pairs(postObj) do
		pcall(function()
			o:Destroy()
		end)
		postObj[k] = nil
	end
	TIME.clock, TIME.expo = false, false
	pcall(timeStep)
	for _, cn in ipairs(ringConns) do
		pcall(function()
			cn:Disconnect()
		end)
	end
	ringConns = {}
	pcall(selfClear)
	for mm, st in pairs(flgState) do
		pcall(flgKill, st)
		flgState[mm] = nil
	end
	pcall(lfxClear)
end

FX.PFX, FX.AMB, FX.POST, FX.TIME, FX.RING, FX.SELF, FX.FLG, FX.LFX = PFX, AMB, POST, TIME, RING, SELF, FLG, LFX
FX.ringSpawn, FX.bigPart = ringSpawn, bigPart
end

---------------------------------------------------------------- on-screen Spawn Pallet button (styled from the UI library theme)
-- the old red "T" menu opener is removed: the new menu brings its own toggle button
local hud = create("ScreenGui", {
	Name = "TesmaHud",
	ResetOnSpawn = false,
	ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	DisplayOrder = 998,
	IgnoreGuiInset = true,
})
pcall(function()
	hud.Parent = (gethui and gethui()) or CoreGui
end)
if not hud.Parent then
	hud.Parent = LocalPlayer:WaitForChild("PlayerGui")
end

local function isPointer(i)
	return i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseButton1
end
local function isMove(i)
	return i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseMovement
end

local function scheme(key, fallback)
	local s = Library.Scheme
	local v = s and s[key]
	if v == nil then
		return fallback
	end
	return v
end

local function makeHudButton(props, onTap, isLocked, onDragEnd)
	local btn = create("TextButton", {
		AutoButtonColor = false,
		BorderSizePixel = 0,
		ZIndex = 40,
	}, hud)
	for k, v in pairs(props) do
		btn[k] = v
	end
	local corner = create("UICorner", {}, btn)
	local stroke = create("UIStroke", { Thickness = 1, ApplyStrokeMode = Enum.ApplyStrokeMode.Border }, btn)

	local function restyle()
		btn.BackgroundColor3 = Color3.new(0, 0, 0) -- AMOLED black
		btn.TextColor3 = scheme("FontColor", Color3.new(1, 1, 1))
		stroke.Color = scheme("OutlineColor", Color3.fromRGB(45, 45, 45))
		corner.CornerRadius = UDim.new(0, 8)
		local f = scheme("Font", nil)
		if typeof(f) == "EnumItem" then
			btn.Font = f
		elseif typeof(f) == "Font" then
			btn.FontFace = f
		else
			btn.Font = Enum.Font.GothamMedium
		end
	end
	restyle()

	local acc = 0
	track(RunService.Heartbeat:Connect(function(dt)
		acc = acc + dt
		if acc >= 1 then
			acc = 0
			pcall(restyle)
		end
	end))

	local drag, moved, startPos, startBtn = false, false, nil, nil
	btn.InputBegan:Connect(function(input)
		if isPointer(input) then
			drag, moved = true, false
			startPos = input.Position
			startBtn = btn.Position
			input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then
					drag = false
					if not moved then
						task.spawn(onTap)
					elseif onDragEnd then
						task.spawn(onDragEnd)
					end
				end
			end)
		end
	end)
	track(UIS.InputChanged:Connect(function(input)
		if drag and isMove(input) and not (isLocked and isLocked()) then
			local d = input.Position - startPos
			if d.Magnitude > 8 then
				moved = true
			end
			if moved then
				btn.Position = UDim2.new(startBtn.X.Scale, startBtn.X.Offset + d.X, startBtn.Y.Scale, startBtn.Y.Offset + d.Y)
			end
		end
	end))
	return btn
end

local palletBtn = makeHudButton({
	Size = UDim2.fromOffset(PB.size, PB.size),
	AnchorPoint = Vector2.new(0.5, 0.5),
	Position = UDim2.fromScale(PB.px / 100, PB.py / 100),
	Text = "P",
	TextSize = 18,
	Visible = false,
}, function()
	spawnPallet()
end, function()
	return PB.locked
end, function()
	if F.palletBtnMoved then
		F.palletBtnMoved()
	end
end)

---------------------------------------------------------------- Target ESP (glowing worms that orbit the players picked in the Target tab)
-- drawn as 2D glow on top of the screen (so walls never hide them) and hidden by hand
-- whenever the target's own body is between the camera and the worm
local TG = {
	esp = false,
	color = Color3.fromRGB(150, 70, 255),
	color2 = Color3.fromRGB(80, 140, 255),
	core = Color3.fromRGB(255, 255, 255),
	rainbow = false,
	shift = 1.2,
	glow = true,
	hideBehind = true,
	bodyR = 1.2,
	radius = 2.4,
	speed = 2.2,
	count = 22,
	size = 0.38,
	height = 0.4,
	wave = 0.25,
}
do
	local tgRoot
	local tgData = {}
	local TILT = { math.rad(25), math.rad(-40), math.rad(75) } -- three different orbit planes
	local DIRS = { 1, -1, 1 } -- the middle worm goes the other way round
	local STEP = 0.075 -- angle between two body segments

	local function tgDestroy(d)
		if d and d.holder then
			pcall(function()
				d.holder:Destroy()
			end)
		end
	end

	local function tgClear()
		for p, d in pairs(tgData) do
			tgDestroy(d)
			tgData[p] = nil
		end
	end

	-- shortest distance between segment p1-q1 and segment p2-q2
	local function segSegDist(p1, q1, p2, q2)
		local d1, d2, r = q1 - p1, q2 - p2, p1 - p2
		local a, e, f = d1:Dot(d1), d2:Dot(d2), d2:Dot(r)
		local s, t
		if a <= 1e-6 and e <= 1e-6 then
			return r.Magnitude
		end
		if a <= 1e-6 then
			s = 0
			t = math.clamp(f / e, 0, 1)
		else
			local c = d1:Dot(r)
			if e <= 1e-6 then
				t = 0
				s = math.clamp(-c / a, 0, 1)
			else
				local b = d1:Dot(d2)
				local denom = a * e - b * b
				if denom > 1e-6 then
					s = math.clamp((b * f - c * e) / denom, 0, 1)
				else
					s = 0
				end
				t = (b * s + f) / e
				if t < 0 then
					t = 0
					s = math.clamp(-c / a, 0, 1)
				elseif t > 1 then
					t = 1
					s = math.clamp((b - c) / a, 0, 1)
				end
			end
		end
		return ((p1 + d1 * s) - (p2 + d2 * t)).Magnitude
	end

	local function tgNew(n)
		local holder = create("Frame", {
			Name = "Worms", BackgroundTransparency = 1, BorderSizePixel = 0, Size = UDim2.fromScale(1, 1),
		}, tgRoot)
		local d = { n = n, holder = holder, worms = {} }
		for w = 1, 3 do
			local segs = {}
			for k = 0, n - 1 do
				local halo = create("Frame", {
					AnchorPoint = Vector2.new(0.5, 0.5), BorderSizePixel = 0, ZIndex = (n - k) * 2, Visible = false,
				}, holder)
				create("UICorner", { CornerRadius = UDim.new(0.5, 0) }, halo)
				local core = create("Frame", {
					AnchorPoint = Vector2.new(0.5, 0.5), BorderSizePixel = 0, ZIndex = (n - k) * 2 + 1, Visible = false,
				}, holder)
				create("UICorner", { CornerRadius = UDim.new(0.5, 0) }, core)
				segs[k + 1] = { halo = halo, core = core }
			end
			d.worms[w] = segs
		end
		return d
	end

	local function tgUpdate(d, hrp, cam, t)
		local vp = cam.ViewportSize
		local tanHalf = math.tan(math.rad(cam.FieldOfView) / 2)
		local center = hrp.Position + Vector3.new(0, TG.height, 0)
		local A = hrp.Position - Vector3.new(0, 2.6, 0) -- body = a capsule from the feet to the head
		local B = hrp.Position + Vector3.new(0, 1.9, 0)
		local C = cam.CFrame.Position
		local n = d.n

		for w = 1, 3 do
			local dir = DIRS[w]
			local beta = w * 2.1 + t * 0.35 * dir -- the orbit planes slowly turn as well
			local alpha = TILT[w]
			local u = Vector3.new(math.cos(beta), 0, math.sin(beta))
			local w0 = Vector3.new(-math.sin(beta), 0, math.cos(beta))
			local v = w0 * math.cos(alpha) + Vector3.new(0, math.sin(alpha), 0)
			local head = t * TG.speed * dir + w * 2.094

			for k = 0, n - 1 do
				local seg = d.worms[w][k + 1]
				local halo, core = seg.halo, seg.core
				local th = head - dir * k * STEP -- the body trails behind the head
				local r = TG.radius + TG.wave * math.sin(2.3 * th + t * 1.7 + w)
				local P = center + (u * math.cos(th) + v * math.sin(th)) * r

				local sp = cam:WorldToViewportPoint(P)
				local vis = 1
				if sp.Z <= 0.1 then
					vis = 0
				elseif TG.hideBehind then
					local dist = segSegDist(C, P, A, B)
					vis = math.clamp((dist - TG.bodyR * 0.85) / (TG.bodyR * 0.5), 0, 1)
				end

				if vis <= 0.01 then
					halo.Visible = false
					core.Visible = false
				else
					local u01 = k / math.max(n - 1, 1) -- 0 = nose, 1 = tip of the tail
					local px = vp.Y / (2 * sp.Z * tanHalf)
					local taper = (k == 0) and 1.3 or (0.2 + 0.8 * (1 - u01) ^ 0.8)
					local dia = math.max(TG.size * taper * px, 1.5)

					local base
					if TG.rainbow then
						base = Color3.fromHSV((t * 0.12 * TG.shift + k * 0.012 + w * 0.3) % 1, 0.75, 1)
					else
						local s = 0.5 + 0.5 * math.sin(t * TG.shift + k * 0.22 + w * 2.1)
						base = TG.color:Lerp(TG.color2, s)
					end

					local pos = UDim2.fromOffset(sp.X, sp.Y)
					local coreT = (u01 ^ 1.5) * 0.85
					core.Visible = true
					core.Position = pos
					core.Size = UDim2.fromOffset(dia, dia)
					core.BackgroundColor3 = base:Lerp(TG.core, (k == 0) and 0.9 or 0.65)
					core.BackgroundTransparency = 1 - (1 - coreT) * vis

					if TG.glow then
						local hd = dia * 2.6
						local haloT = 0.84 + u01 * 0.16
						halo.Visible = true
						halo.Position = pos
						halo.Size = UDim2.fromOffset(hd, hd)
						halo.BackgroundColor3 = base
						halo.BackgroundTransparency = 1 - (1 - haloT) * vis
					else
						halo.Visible = false
					end
				end
			end
		end
	end

	local function tgStep(t)
		if not TG.esp then
			if next(tgData) then
				tgClear()
			end
			return
		end
		local cam = Workspace.CurrentCamera
		if not cam then
			return
		end
		if not tgRoot or not tgRoot.Parent then
			tgRoot = create("Frame", {
				Name = "TesmaTgtFx", BackgroundTransparency = 1, BorderSizePixel = 0, Size = UDim2.fromScale(1, 1), ZIndex = 1,
			}, hud)
		end
		for p, d in pairs(tgData) do
			if not p.Parent or not silentSel[p.Name] then
				tgDestroy(d)
				tgData[p] = nil
			end
		end
		local n = math.floor(TG.count)
		for name in pairs(silentSel) do
			local p = Players:FindFirstChild(name)
			local c = p and p.Character
			local hrp = c and c:FindFirstChild("HumanoidRootPart")
			local hum = c and c:FindFirstChildOfClass("Humanoid")
			local d = p and tgData[p]
			if hrp and hum and hum.Health > 0 then
				if d and (d.n ~= n or not d.holder.Parent) then
					tgDestroy(d)
					d = nil
				end
				if not d then
					d = tgNew(n)
					tgData[p] = d
				end
				tgUpdate(d, hrp, cam, t)
			elseif d then
				tgDestroy(d)
				tgData[p] = nil
			end
		end
	end

	track(RunService.RenderStepped:Connect(function()
		pcall(tgStep, os.clock())
	end))

	function TG.cleanup()
		pcall(tgClear)
		if tgRoot then
			pcall(function()
				tgRoot:Destroy()
			end)
			tgRoot = nil
		end
	end
end

---------------------------------------------------------------- Target Frame (corner brackets on whoever Silent Aim is locked onto)
local CUBE = {
	on = false,
	color = Color3.fromRGB(195, 134, 249),
	size = 110,
	spin = 40,
	pulse = true,
}
do
	local bg, spinner, scaleU
	local pieces = {}
	local rot, alpha = 0, 0
	local FADE_IN, FADE_OUT = 0.2, 0.25

	local function cubeBuild()
		bg = create("BillboardGui", {
			Name = "TesmaTargetFrame", Size = UDim2.fromOffset(400, 400), AlwaysOnTop = true, Enabled = false,
			LightInfluence = 0, Brightness = 1,
		}, espFolder)
		spinner = create("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5), Size = UDim2.fromOffset(140, 140),
			BackgroundTransparency = 1, BorderSizePixel = 0,
		}, bg)
		scaleU = create("UIScale", { Scale = CUBE.size / 140 }, spinner)
		pieces = {}
		local CORNER, THICK = 52, 12
		local function bar(parent, size, pos)
			local b = create("Frame", { Size = size, Position = pos, BackgroundColor3 = CUBE.color, BorderSizePixel = 0 }, parent)
			create("UICorner", { CornerRadius = UDim.new(0, 5) }, b)
			local st = create("UIStroke", { Color = CUBE.color, Thickness = 1.5, Transparency = 0.45 }, b)
			pieces[#pieces + 1] = { bar = b, stroke = st }
		end
		for _, kind in ipairs({ "TL", "TR", "BL", "BR" }) do
			local top = (kind == "TL" or kind == "TR")
			local left = (kind == "TL" or kind == "BL")
			local pos
			if kind == "TL" then
				pos = UDim2.new(0, 0, 0, 0)
			elseif kind == "TR" then
				pos = UDim2.new(1, -CORNER, 0, 0)
			elseif kind == "BL" then
				pos = UDim2.new(0, 0, 1, -CORNER)
			else
				pos = UDim2.new(1, -CORNER, 1, -CORNER)
			end
			local c = create("Frame", { Size = UDim2.fromOffset(CORNER, CORNER), Position = pos, BackgroundTransparency = 1, BorderSizePixel = 0 }, spinner)
			bar(c, UDim2.fromOffset(CORNER, THICK), top and UDim2.new(0, 0, 0, 0) or UDim2.new(0, 0, 1, -THICK))
			bar(c, UDim2.fromOffset(THICK, CORNER), left and UDim2.new(0, 0, 0, 0) or UDim2.new(1, -THICK, 0, 0))
		end
	end

	local function cubeStep(dt)
		local target = (CUBE.on and silentOn) and nearestTarget() or nil -- exactly the player Silent Aim is locked onto
		local root = target and target.Character and target.Character:FindFirstChild("HumanoidRootPart")
		local want = root and 1 or 0
		-- the moment you take hold of that player the frame fades out (and fades back in when you let go)
		if root then
			local held = getGrabbed()
			if held and held:IsDescendantOf(target.Character) then
				want = 0
			end
		end
		if root then
			if not bg or not bg.Parent then
				cubeBuild()
			end
			if bg.Adornee ~= root then
				bg.Adornee = root
			end
		end
		local dur = math.max(0.01, (want > alpha) and FADE_IN or FADE_OUT)
		local step = dt / dur
		local diff = want - alpha
		if math.abs(diff) <= step then
			alpha = want
		else
			alpha = alpha + math.sign(diff) * step
		end
		if alpha <= 0.01 then
			if bg and bg.Enabled then
				bg.Enabled = false
			end
			return
		end
		if not bg or not bg.Parent then
			return
		end
		bg.Enabled = true
		rot = (rot + CUBE.spin * dt) % 360
		spinner.Rotation = rot
		scaleU.Scale = CUBE.size / 140
		local col = CUBE.color
		if CUBE.pulse then
			local k = ((math.sin(os.clock() * 1.3) + 1) / 2) ^ 3
			col = CUBE.color:Lerp(Color3.fromRGB(255, 255, 255), k * 0.9)
		end
		for _, pc in ipairs(pieces) do
			pc.bar.BackgroundColor3 = col
			pc.bar.BackgroundTransparency = 1 - alpha
			pc.stroke.Color = col
			pc.stroke.Transparency = 1 - alpha * 0.55
		end
	end

	track(RunService.RenderStepped:Connect(function(dt)
		pcall(cubeStep, dt)
	end))

	function CUBE.cleanup()
		if bg then
			pcall(function()
				bg:Destroy()
			end)
			bg = nil
		end
	end
end

---------------------------------------------------------------- window
local Window = Library:CreateWindow({
	Title = "Tesma",
	CornerRadius = 8,
	Footer = "by Seth",
	NotifySide = "Right",
	EnableSidebarResize = true,
	ShowCustomCursor = false,
	BackgroundImage = nil,
	Size = UDim2.fromOffset(600, 400),
})
Window:SetSidebarWidth(125)

print("[Tesma] window created")
local Tabs = {
	Main = Window:AddTab({ Name = "Main", Description = "Grab and Line Settings", Icon = "layout-dashboard" }),
	Invisibility = Window:AddTab({ Name = "Defense", Description = "Anti Grab, Anti Kick, Anti Lag, Counter-attack", Icon = "shield" }),
	Aim = Window:AddTab({ Name = "Aim", Description = "Silent Aim, Target Frame, Crosshair", Icon = "locate-fixed" }),
	Target = Window:AddTab({ Name = "Target", Description = "Pick players, Silent Aim, Target ESP", Icon = "crosshair" }),
	Bloodman = Window:AddTab({ Name = "Bloodman", Description = "Blobman: Kick, Bring, Void, Kill, Spin Kick", Icon = "skull" }),
	Visual = Window:AddTab({ Name = "Visuals", Description = "Camera, Sky, Shaders, Toys FX and World FX", Icon = "bubbles" }),
	Shaders = Window:AddTab({ Name = "Shaders", Description = "Sunset, Purple, Adaptive, Rainy and Dreamy", Icon = "sun" }),
	ESP = Window:AddTab({ Name = "ESP", Description = "Players ESP", Icon = "user-search" }),
	Misc = Window:AddTab({ Name = "Misc", Description = "Spawn Pallet", Icon = "blocks" }),
	Sounds = Window:AddTab({ Name = "Sounds", Description = "Music player", Icon = "music" }),
	Settings = Window:AddTab({ Name = "Settings", Description = "UI and Config", Icon = "cog" }),
}
-- Toys FX and World FX now live inside Visuals
Tabs.ToysFX = Tabs.Visual
Tabs.WorldFX = Tabs.Visual

-- Main
local GRAB = Tabs.Main:AddLeftGroupbox("Grab", "hand-grab")
local LINE = Tabs.Main:AddRightGroupbox("Line Settings", "wrench")

GRAB:AddToggle("RagdollGrab", {
	Text = "Ragdoll Grab",
	Default = false,
	Callback = function(arg)
		F.ragdollGrab(arg)
	end,
})

GRAB:AddToggle("FartherReachToggle", {
	Text = "Farther Reach",
	Default = false,
	Callback = function(arg)
		if not F.reach(arg) then
			Toggles.FartherReachToggle:SetValue(false)
		end
	end,
})

GRAB:AddLabel("Ragdoll Grab does not work inside a plot.", true)

LINE:AddCheckbox("InvisibleLine", {
	Text = "Invisible Line",
	Default = false,
	Callback = function(arg)
		invisibleLine = arg
	end,
})

LINE:AddCheckbox("HandLine", {
	Text = "Realistic Line",
	Default = false,
	Callback = function(arg)
		realisticLine = arg
	end,
})

LINE:AddDropdown("LineHand", {
	Text = "Arm",
	Values = { "Right Arm", "Left Arm" },
	Default = "Right Arm",
	Multi = false,
	Callback = function(arg)
		lineHand = arg
	end,
})

LINE:AddDropdown("LineSkin", {
	Text = "Line Texture",
	Values = lineSkinNames,
	Default = "Default",
	Multi = false,
	Callback = function(arg)
		lineSkin = arg
	end,
})

LINE:AddDropdown("LineSound", {
	Text = "Line Sounds",
	Values = { "Default", "Old" },
	Default = "Default",
	Multi = false,
	Callback = function(arg)
		lineSound = arg
	end,
})

LINE:AddDivider()

for i = 1, 9 do
	LINE:AddLabel("Color " .. i):AddColorPicker("LineColor" .. i .. "Picker", {
		Default = lineColors[i],
		Callback = function(arg)
			lineColors[i] = arg
		end,
	})
end

-- Aim
local AIM = Tabs.Aim:AddLeftGroupbox("Silent Aim", "locate-fixed")
local CBG = Tabs.Aim:AddRightGroupbox("Target Frame", "box")

AIM:AddToggle("SilentAimToggle", {
	Text = "Silent Aim",
	Default = false,
	Callback = function(arg)
		if not F.silent(arg) then
			Toggles.SilentAimToggle:SetValue(false)
		end
	end,
})

AIM:AddDropdown("SilentHitbox", {
	Text = "Hitbox",
	Values = { "Random", "Head", "Torso", "Left Leg", "Right Leg" },
	Default = "Random",
	Multi = false,
	Callback = function(arg)
		silentHitbox = arg
	end,
})

AIM:AddSlider("SilentDist", {
	Text = "Max Distance",
	Default = 30,
	Min = 10,
	Max = 200,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		silentDist = arg
	end,
})

AIM:AddToggle("SilentNoBehind", {
	Text = "Ignore Targets Behind Me",
	Default = false,
	Callback = function(arg)
		silentNoBehind = arg
	end,
})

AIM:AddSlider("SilentAngle", {
	Text = "Max Angle From Camera",
	Default = 90,
	Min = 20,
	Max = 180,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		silentAngle = arg
	end,
})

AIM:AddLabel("Aims at the nearest player in range. If you ticked players in the Target tab it only aims at them.", true)
AIM:AddLabel("Patches the game's own grab raycast, so a normal tap-grab snaps to the target.", true)

CBG:AddToggle("CubeTarget", {
	Text = "Target Frame",
	Default = false,
	Callback = function(arg)
		CUBE.on = arg
	end,
})

CBG:AddLabel("Color"):AddColorPicker("CubeColor", {
	Default = CUBE.color,
	Callback = function(arg)
		CUBE.color = arg
	end,
})

CBG:AddSlider("CubeSize", {
	Text = "Size",
	Default = CUBE.size,
	Min = 40,
	Max = 300,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		CUBE.size = arg
	end,
})

CBG:AddSlider("CubeSpin", {
	Text = "Spin Speed",
	Default = CUBE.spin,
	Min = 0,
	Max = 120,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		CUBE.spin = arg
	end,
})

CBG:AddToggle("CubePulse", {
	Text = "Pulse To White",
	Default = true,
	Callback = function(arg)
		CUBE.pulse = arg
	end,
})

CBG:AddLabel("Shows on the player Silent Aim is locked onto, so Silent Aim has to be on.", true)

-- Target
local TGT = Tabs.Target:AddLeftGroupbox("Targets", "crosshair")
local TES = Tabs.Target:AddRightGroupbox("ESP Target", "target")

local silentLabelToName = {}

local function silentRefreshPlayers()
	local vals, map, present = {}, {}, {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p ~= LocalPlayer then
			local label = (p.DisplayName ~= p.Name) and (p.DisplayName .. " (@" .. p.Name .. ")") or p.Name
			vals[#vals + 1] = label
			map[label] = p.Name
			present[p.Name] = true
		end
	end
	table.sort(vals)
	silentLabelToName = map
	for n in pairs(silentSel) do
		if not present[n] then
			silentSel[n] = nil
		end
	end
	pcall(function()
		Options.TargetPlayers:SetValues(vals)
	end)
end

TGT:AddDropdown("TargetPlayers", {
	Text = "Players",
	Values = {},
	Default = {},
	Multi = true,
	Callback = function(arg)
		table.clear(silentSel)
		if type(arg) == "table" then
			for k, v in pairs(arg) do
				local label
				if type(k) == "string" and v == true then
					label = k
				elseif type(k) == "number" and type(v) == "string" then
					label = v
				end
				local n = label and silentLabelToName[label]
				if n then
					silentSel[n] = true
				end
			end
		end
	end,
})

TGT:AddButton({
	Text = "Refresh Player List",
	Func = function()
		silentRefreshPlayers()
	end,
})

TGT:AddButton({
	Text = "Clear Selection",
	Func = function()
		table.clear(silentSel)
		pcall(function()
			Options.TargetPlayers:SetValue({})
		end)
	end,
})

TGT:AddToggle("ShowOnlyTarget", {
	Text = "Show Only Target",
	Default = false,
	Callback = function(arg)
		ESP.onlyTarget = arg
		if arg and next(silentSel) == nil then
		end
	end,
})

TGT:AddLabel("Tick the players you want. ESP Target is drawn on them, and Silent Aim only aims at them. Nobody ticked = Silent Aim aims at everyone in range.", true)

track(Players.PlayerAdded:Connect(function()
	task.wait(0.5)
	silentRefreshPlayers()
end))
track(Players.PlayerRemoving:Connect(function()
	task.defer(silentRefreshPlayers)
end))
silentRefreshPlayers()

TES:AddToggle("TargetEsp", {
	Text = "ESP Target",
	Default = false,
	Callback = function(arg)
		TG.esp = arg
	end,
})

TES:AddLabel("Color"):AddColorPicker("TargetEspColor", {
	Default = TG.color,
	Callback = function(arg)
		TG.color = arg
	end,
})

TES:AddLabel("Color 2"):AddColorPicker("TargetEspColor2", {
	Default = TG.color2,
	Callback = function(arg)
		TG.color2 = arg
	end,
})

TES:AddLabel("Core Color"):AddColorPicker("TargetEspCore", {
	Default = TG.core,
	Callback = function(arg)
		TG.core = arg
	end,
})

TES:AddToggle("TargetEspRainbow", {
	Text = "Rainbow",
	Default = false,
	Callback = function(arg)
		TG.rainbow = arg
	end,
})

TES:AddSlider("TargetEspShift", {
	Text = "Color Flow Speed",
	Default = 1.2,
	Min = 0.1,
	Max = 6,
	Rounding = 1,
	Compact = true,
	Callback = function(arg)
		TG.shift = arg
	end,
})

TES:AddToggle("TargetEspGlow", {
	Text = "Glow",
	Default = true,
	Callback = function(arg)
		TG.glow = arg
	end,
})

TES:AddToggle("TargetEspHide", {
	Text = "Hide Behind The Player",
	Default = true,
	Callback = function(arg)
		TG.hideBehind = arg
	end,
})

TES:AddSlider("TargetEspBody", {
	Text = "Player Body Width",
	Default = 1.2,
	Min = 0.5,
	Max = 3,
	Rounding = 1,
	Compact = true,
	Callback = function(arg)
		TG.bodyR = arg
	end,
})

TES:AddSlider("TargetEspRadius", {
	Text = "Orbit Radius",
	Default = 2.4,
	Min = 1,
	Max = 8,
	Rounding = 1,
	Compact = true,
	Callback = function(arg)
		TG.radius = arg
	end,
})

TES:AddSlider("TargetEspSpeed", {
	Text = "Orbit Speed",
	Default = 2.2,
	Min = 0.2,
	Max = 8,
	Rounding = 1,
	Compact = true,
	Callback = function(arg)
		TG.speed = arg
	end,
})

TES:AddSlider("TargetEspCount", {
	Text = "Worm Length",
	Default = 22,
	Min = 8,
	Max = 40,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		TG.count = arg
	end,
})

TES:AddSlider("TargetEspSize", {
	Text = "Worm Thickness",
	Default = 0.38,
	Min = 0.1,
	Max = 1.2,
	Rounding = 2,
	Compact = true,
	Callback = function(arg)
		TG.size = arg
	end,
})

TES:AddSlider("TargetEspHeight", {
	Text = "Height",
	Default = 0.4,
	Min = -2,
	Max = 3,
	Rounding = 1,
	Compact = true,
	Callback = function(arg)
		TG.height = arg
	end,
})

TES:AddSlider("TargetEspWave", {
	Text = "Wobble",
	Default = 0.25,
	Min = 0,
	Max = 1.5,
	Rounding = 2,
	Compact = true,
	Callback = function(arg)
		TG.wave = arg
	end,
})

-- Visual
local CM = Tabs.Visual:AddLeftGroupbox("Camera", "camera")
local SK = Tabs.Visual:AddRightGroupbox("Sky", "moon-star")

CM:AddToggle("Trd", {
	Text = "Unlock Third Person",
	Default = false,
	Callback = function(arg)
		F.third(arg)
	end,
})

CM:AddToggle("DisableBlur", {
	Text = "Disable Ragdoll Blur",
	Default = false,
	Callback = function(arg)
		F.blur(arg)
	end,
})

CM:AddToggle("CustomFov", {
	Text = "Custom FOV",
	Default = false,
	Callback = function(arg)
		F.fov(arg)
	end,
})

CM:AddSlider("FOV", {
	Text = "FOV",
	Default = 90,
	Min = 70,
	Max = 120,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		F.setFov(arg)
	end,
})

SK:AddToggle("SkyOn", {
	Text = "Custom Sky",
	Default = false,
	Callback = function(arg)
		F.sky(arg)
	end,
})

SK:AddLabel("Sky Color (Top)"):AddColorPicker("SkyColor", {
	Default = sky.color,
	Callback = function(arg)
		sky.color = arg
	end,
})

SK:AddCheckbox("SkyGradient", {
	Text = "Gradient",
	Default = true,
	Callback = function(arg)
		sky.gradient = arg
	end,
})

SK:AddLabel("Sky Color (Bottom)"):AddColorPicker("SkyColor2", {
	Default = sky.color2,
	Callback = function(arg)
		sky.color2 = arg
	end,
})

SK:AddCheckbox("SkyRainbow", {
	Text = "Rainbow Sky",
	Default = false,
	Callback = function(arg)
		sky.rainbow = arg
	end,
})

SK:AddCheckbox("SkyTint", {
	Text = "Tint World Lighting",
	Default = false,
	Callback = function(arg)
		sky.tint = arg
	end,
})

-- ===== Ported from Resonance: Shaders, Highlight Your Character, China Hat =====
-- (everything lives in the V table so this block adds almost no top-level locals)
do
	local V = {
		closed = false,
		rcs = {},
		http = game:GetService("HttpService"),
	}

	-- runtime connection helper (Resonance: api.SetRuntimeConnection)
	function V.rc(name, signal, enabled, fn)
		local old = V.rcs[name]
		if old then
			pcall(function()
				old:Disconnect()
			end)
			V.rcs[name] = nil
		end
		if enabled and fn then
			V.rcs[name] = signal:Connect(fn)
		end
	end

	-- RGB toggle (Resonance: api.AddRainbowToggle): cycles the colour picker `optId` while on
	function V.rainbow(box, id, text, optId)
		local st = { saved = nil, gen = 0, active = false }
		box:AddToggle(id, {
			Text = text,
			Default = false,
			Callback = function(on)
				if on == st.active then
					return
				end
				st.active = on
				st.gen = st.gen + 1
				if not on then
					if st.saved and Options[optId] then
						Options[optId]:SetValue(st.saved)
					end
					st.saved = nil
					return
				end
				st.saved = Options[optId] and Options[optId].Value
				local mine = st.gen
				task.spawn(function()
					while st.gen == mine and Toggles[id] and Toggles[id].Value do
						if Options[optId] then
							Options[optId]:SetValue(Color3.fromHSV(os.clock() / 5 % 1, 1, 1))
						end
						task.wait(0.05)
					end
				end)
			end,
		})
	end

	------------------------------------------------------------ Shaders
	V.SH = {
		on = false,
		saved = {},
		fx = {},
		set = {
			Brightness = 2.14,
			Exposure = 0.24,
			BloomIntensity = 0.1,
			Saturation = 0.05,
			TintColor = Color3.fromRGB(255, 224, 219),
		},
		keys = {
			"Ambient", "Brightness", "ColorShift_Bottom", "ColorShift_Top", "ExposureCompensation",
			"FogColor", "FogEnd", "FogStart", "OutdoorAmbient", "ShadowSoftness",
		},
		dir = "Tesma/ShaderPresets",
	}

	function V.shClear()
		for _, c in ipairs(Lighting:GetChildren()) do
			if c:GetAttribute("TesmaShader") then
				c:Destroy()
			end
		end
		table.clear(V.SH.fx)
	end

	function V.shToggle(on)
		local SH = V.SH
		SH.on = on
		V.shClear()
		if on then
			local s = SH.set
			for _, k in ipairs(SH.keys) do
				SH.saved[k] = Lighting[k]
			end
			Lighting.Brightness = s.Brightness
			Lighting.ColorShift_Bottom = Color3.fromRGB(11, 0, 20)
			Lighting.ColorShift_Top = Color3.fromRGB(240, 127, 14)
			Lighting.OutdoorAmbient = Color3.fromRGB(34, 0, 49)
			Lighting.FogColor = Color3.fromRGB(94, 76, 106)
			Lighting.FogEnd = 1000
			Lighting.FogStart = 0
			Lighting.ExposureCompensation = s.Exposure
			Lighting.ShadowSoftness = 0
			Lighting.Ambient = Color3.fromRGB(59, 33, 27)

			for _, def in ipairs({
				{ "BloomEffect", { Intensity = s.BloomIntensity, Threshold = 0, Size = 100 } },
				{ "BlurEffect", { Size = 2 } },
				{ "ColorCorrectionEffect", { Saturation = s.Saturation, TintColor = s.TintColor } },
				{ "SunRaysEffect", { Intensity = 0.05 } },
			}) do
				local inst = Instance.new(def[1])
				inst.Name = "TesmaShader"
				inst:SetAttribute("TesmaShader", true)
				for k, v in pairs(def[2]) do
					inst[k] = v
				end
				inst.Parent = Lighting
				SH.fx[def[1]] = inst
			end
		else
			for k, v in pairs(SH.saved) do
				pcall(function()
					Lighting[k] = v
				end)
			end
		end
	end

	function V.shApply()
		local s = V.SH.set
		Lighting.Brightness = s.Brightness
		Lighting.ExposureCompensation = s.Exposure
		local bloom = V.SH.fx.BloomEffect
		if bloom and bloom.Parent then
			bloom.Intensity = s.BloomIntensity
		end
		local cc = V.SH.fx.ColorCorrectionEffect
		if cc and cc.Parent then
			cc.Saturation = s.Saturation
			cc.TintColor = s.TintColor
		end
	end

	function V.shPreset(p)
		local s = V.SH.set
		s.Brightness, s.Exposure, s.BloomIntensity, s.Saturation, s.TintColor = p.Brightness, p.Exposure, p.BloomIntensity, p.Saturation, p.TintColor
		for opt, val in pairs({
			ShaderBrightness = p.Brightness,
			ShaderExposure = p.Exposure,
			ShaderBloomIntensity = p.BloomIntensity,
			ShaderSaturation = p.Saturation,
			ShaderTintColor = p.TintColor,
		}) do
			if Options[opt] then
				Options[opt]:SetValue(val)
			end
		end
		if V.SH.on then
			V.shApply()
		end
	end

	function V.shNames()
		local names = {}
		if listfiles and isfolder and isfolder(V.SH.dir) then
			for _, path in ipairs(listfiles(V.SH.dir)) do
				local n = path:match("([^/\\]+)%.json$")
				if n then
					names[#names + 1] = n
				end
			end
		end
		table.sort(names)
		if Options.ShaderSavedPreset then
			Options.ShaderSavedPreset:SetValues(names)
		end
		return names
	end

	function V.shPresetName()
		return (Options.ShaderSavedPreset and Options.ShaderSavedPreset.Value)
			or (Options.ShaderPresetName and Options.ShaderPresetName.Value)
			or ""
	end

	------------------------------------------------------------ Highlight Your Character + China Hat
	V.HC = {
		on = false,
		color = Color3.new(1, 1, 1),
		affects = { Character = true, ["China Hat"] = true },
		parts = setmetatable({}, { __mode = "k" }),
		char = nil,
		charConn = nil,
		hat = nil,
		hatOn = false,
		hatColor = Color3.fromRGB(255, 170, 70),
	}

	function V.hcRestore(part, rec)
		V.HC.parts[part] = nil
		if rec.mc then
			rec.mc:Disconnect()
		end
		if rec.cc then
			rec.cc:Disconnect()
		end
		if part.Parent then
			part.Material = rec.Material
			part.Color = rec.Color
			part.CustomPhysicalProperties = rec.Physical
		end
	end

	function V.hcApply(part, affect)
		local HC = V.HC
		if not (part and part:IsA("BasePart")) then
			return
		end
		local rec = HC.parts[part]
		if part.Parent and not V.closed and HC.on and HC.affects[affect] then
			if not rec then
				rec = {
					Material = part.Material,
					Color = part.Color,
					Affect = affect,
					Physical = part.CustomPhysicalProperties,
					CurrentPhysical = part.CurrentPhysicalProperties,
				}
				HC.parts[part] = rec
				rec.mc = part:GetPropertyChangedSignal("Material"):Connect(function()
					if part.Material ~= Enum.Material.ForceField and HC.parts[part] == rec and not V.closed and HC.on and HC.affects[rec.Affect] then
						part.Material = Enum.Material.ForceField
					end
				end)
				rec.cc = part:GetPropertyChangedSignal("Color"):Connect(function()
					if part.Color ~= HC.color and HC.parts[part] == rec and not V.closed and HC.on and HC.affects[rec.Affect] then
						part.Color = HC.color
					end
				end)
			end
			rec.Affect = affect
			if affect == "Character" and part.CustomPhysicalProperties ~= rec.CurrentPhysical then
				part.CustomPhysicalProperties = rec.CurrentPhysical
			end
			if part.Material ~= Enum.Material.ForceField then
				part.Material = Enum.Material.ForceField
			end
			if part.Color ~= HC.color then
				part.Color = HC.color
			end
		elseif rec then
			V.hcRestore(part, rec)
		end
	end

	function V.hatUpdate()
		local HC = V.HC
		local hat = HC.hat
		if not (hat and hat.Parent) then
			return
		end
		local asHighlight = HC.on and HC.affects["China Hat"]
		local mat = asHighlight and Enum.Material.ForceField or Enum.Material.Neon
		local col = asHighlight and HC.color or HC.hatColor
		local tr = asHighlight and 0 or 0.75
		if hat.Material ~= mat then
			hat.Material = mat
		end
		if hat.Color ~= col then
			hat.Color = col
		end
		if hat.Transparency ~= tr then
			hat.Transparency = tr
		end
	end

	function V.hatClear()
		if V.HC.hat then
			V.HC.hat:Destroy()
			V.HC.hat = nil
		end
	end

	function V.hatCreate(character)
		local head = character and character:WaitForChild("Head", 5)
		local cam = Workspace.CurrentCamera
		if V.closed or not V.HC.hatOn or character ~= LocalPlayer.Character or not head or not cam then
			return
		end
		V.hatClear()
		local mesh = Instance.new("MeshPart")
		V.HC.hat = mesh
		mesh.Name = "TesmaChinaHat"
		mesh.MeshId = "rbxassetid://1778999"
		mesh.Size = Vector3.new(3, 0.7, 3)
		mesh.Transparency = 0.75
		mesh.CanCollide = false
		mesh.CanTouch = false
		mesh.CanQuery = false
		mesh.Massless = true
		mesh.CastShadow = false
		mesh.DoubleSided = true
		mesh.CFrame = head.CFrame * CFrame.new(0, 1, 0)
		mesh.Parent = cam
		local weld = Instance.new("WeldConstraint", mesh)
		weld.Part0 = mesh
		weld.Part1 = head
		V.hatUpdate()
	end

	function V.hatSet(on)
		V.HC.hatOn = on
		V.rc("TesmaHatRespawn", LocalPlayer.CharacterAdded, on, function(c)
			task.defer(V.hatCreate, c)
		end)
		V.rc("TesmaHatVisibility", RunService.RenderStepped, on, function()
			local hat = V.HC.hat
			local cam = Workspace.CurrentCamera
			if hat and cam then
				hat.LocalTransparencyModifier = (cam.CFrame.Position - cam.Focus.Position).Magnitude <= 0.6 and 1 or 0
			end
		end)
		if on then
			task.defer(V.hatCreate, LocalPlayer.Character)
		else
			V.hatClear()
		end
	end

	function V.hcClearChar()
		local HC = V.HC
		if HC.charConn then
			HC.charConn:Disconnect()
			HC.charConn = nil
		end
		HC.char = nil
		for part, rec in pairs(HC.parts) do
			if rec.Affect == "Character" then
				V.hcRestore(part, rec)
			end
		end
	end

	function V.hcTrack(character)
		local HC = V.HC
		V.hcClearChar()
		if V.closed or not HC.on or not HC.affects.Character or not character then
			return
		end
		HC.char = character
		HC.charConn = character.DescendantAdded:Connect(function(d)
			if HC.char and d:IsDescendantOf(HC.char) then
				V.hcApply(d, "Character")
			end
		end)
		for _, d in ipairs(character:GetDescendants()) do
			V.hcApply(d, "Character")
		end
	end

	function V.hcUpdateAffects()
		local HC = V.HC
		for part, rec in pairs(HC.parts) do
			if not part.Parent or V.closed or not HC.on or not HC.affects[rec.Affect] then
				V.hcRestore(part, rec)
			end
		end
		V.hatUpdate()
	end

	function V.hcUpdate()
		local HC = V.HC
		if V.closed or not HC.on then
			return
		end
		for part, rec in pairs(HC.parts) do
			if not part.Parent or not HC.affects[rec.Affect] or (rec.Affect == "Character" and (not HC.char or not part:IsDescendantOf(HC.char))) then
				V.hcRestore(part, rec)
			elseif part.Color ~= HC.color then
				part.Color = HC.color
			end
		end
		V.hatUpdate()
	end

	function V.hcSet(on)
		local HC = V.HC
		HC.on = on
		local tracking = on and HC.affects.Character
		V.rc("TesmaHcRespawn", LocalPlayer.CharacterAdded, tracking, function(c)
			task.defer(V.hcTrack, c)
		end)
		V.rc("TesmaHcAppearance", LocalPlayer.CharacterAppearanceLoaded, tracking, function(c)
			if c ~= HC.char then
				return
			end
			V.hcUpdate()
		end)
		if not tracking then
			V.hcClearChar()
		elseif HC.char ~= LocalPlayer.Character then
			V.hcTrack(LocalPlayer.Character)
		end
		V.hcUpdateAffects()
	end

	-- unload
	function F.visualCleanup()
		pcall(V.hcSet, false)
		pcall(V.hatSet, false)
		V.closed = true
		if V.SH.on then
			pcall(V.shToggle, false)
		end
		pcall(V.shClear)
		for name in pairs(V.rcs) do
			V.rc(name, nil, false)
		end
	end

	------------------------------------------------------------ UI
	local SHD = Tabs.Visual:AddLeftGroupbox("Shaders", "sparkles")
	local CHR = Tabs.Visual:AddRightGroupbox("Character", "person-standing")

	SHD:AddToggle("ShadersT", {
		Text = "Shaders",
		Default = false,
		Callback = function(on)
			V.shToggle(on)
		end,
	})

	SHD:AddLabel("Tint Color"):AddColorPicker("ShaderTintColor", {
		Default = V.SH.set.TintColor,
		Title = "Tint Color",
		Callback = function(c)
			V.SH.set.TintColor = c
			local cc = V.SH.fx.ColorCorrectionEffect
			if cc and cc.Parent then
				cc.TintColor = c
			end
		end,
	})

	SHD:AddSlider("ShaderBrightness", {
		Text = "Brightness",
		Default = V.SH.set.Brightness,
		Min = 0,
		Max = 5,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			V.SH.set.Brightness = v
			if V.SH.on then
				Lighting.Brightness = v
			end
		end,
	})

	SHD:AddSlider("ShaderExposure", {
		Text = "Exposure",
		Default = V.SH.set.Exposure,
		Min = -3,
		Max = 3,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			V.SH.set.Exposure = v
			if V.SH.on then
				Lighting.ExposureCompensation = v
			end
		end,
	})

	SHD:AddSlider("ShaderBloomIntensity", {
		Text = "Bloom Intensity",
		Default = V.SH.set.BloomIntensity,
		Min = 0,
		Max = 3,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			V.SH.set.BloomIntensity = v
			local b = V.SH.fx.BloomEffect
			if b and b.Parent then
				b.Intensity = v
			end
		end,
	})

	SHD:AddSlider("ShaderSaturation", {
		Text = "Saturation",
		Default = V.SH.set.Saturation,
		Min = -1,
		Max = 1,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			V.SH.set.Saturation = v
			local cc = V.SH.fx.ColorCorrectionEffect
			if cc and cc.Parent then
				cc.Saturation = v
			end
		end,
	})

	local presetLabel = SHD:AddLabel("Current Preset: Custom", true)

	SHD:AddInput("ShaderPresetName", {
		Text = "Preset Name",
		ClearTextOnFocus = false,
		Callback = function() end,
	})

	SHD:AddDropdown("ShaderSavedPreset", {
		Values = {},
		Default = nil,
		Multi = false,
		AllowNull = true,
		Searchable = true,
		Text = "Saved Preset",
		Callback = function() end,
	})

	SHD:AddButton({
		Text = "Save Current",
		Func = function()
			local name = Options.ShaderPresetName and Options.ShaderPresetName.Value or ""
			if name == "" then
				return
			end
			if not (writefile and makefolder and isfolder) then
				return
			end
			local s = V.SH.set
			local ok = pcall(function()
				if not isfolder("Tesma") then
					makefolder("Tesma")
				end
				if not isfolder(V.SH.dir) then
					makefolder(V.SH.dir)
				end
				writefile(V.SH.dir .. "/" .. name .. ".json", V.http:JSONEncode({
					Brightness = s.Brightness,
					Exposure = s.Exposure,
					BloomIntensity = s.BloomIntensity,
					Saturation = s.Saturation,
					Tint = { s.TintColor.R, s.TintColor.G, s.TintColor.B },
				}))
			end)
			if ok then
				V.shNames()
			end
		end,
	})

	SHD:AddButton({
		Text = "Load",
		Func = function()
			local name = V.shPresetName()
			if name == "" then
				return
			end
			if not (readfile and isfile) then
				return
			end
			local path = V.SH.dir .. "/" .. name .. ".json"
			if not isfile(path) then
				return
			end
			local ok, res = pcall(function()
				return V.http:JSONDecode(readfile(path))
			end)
			if not ok or type(res) ~= "table" then
				return
			end
			local tint = Color3.new(1, 1, 1)
			if type(res.Tint) == "table" then
				tint = Color3.new(res.Tint[1] or 1, res.Tint[2] or 1, res.Tint[3] or 1)
			end
			V.shPreset({
				Brightness = tonumber(res.Brightness) or 2.14,
				Exposure = tonumber(res.Exposure) or 0.24,
				BloomIntensity = tonumber(res.BloomIntensity) or 0.1,
				Saturation = tonumber(res.Saturation) or 0.05,
				TintColor = tint,
			})
			pcall(function()
				presetLabel:SetText("Current Preset: " .. name)
			end)
		end,
	})

	SHD:AddButton({
		Text = "Delete",
		Func = function()
			local name = V.shPresetName()
			if name == "" then
				return
			end
			if not (isfile and delfile) then
				return
			end
			local path = V.SH.dir .. "/" .. name .. ".json"
			if not isfile(path) then
				return
			end
			local ok = pcall(delfile, path)
			if ok then
				V.shNames()
			end
		end,
	})

	SHD:AddButton({
		Text = "Refresh",
		Func = function()
			V.shNames()
		end,
	})

	CHR:AddToggle("ForcefieldChar", {
		Text = "Highlight Your Character",
		Default = false,
		Callback = function(on)
			V.hcSet(on)
		end,
	})

	CHR:AddLabel("Highlight Color"):AddColorPicker("ForcefieldColor", {
		Default = V.HC.color,
		Title = "Highlight Color",
		Callback = function(c)
			V.HC.color = c
			V.hcUpdate()
		end,
	})

	V.rainbow(CHR, "RGBForcefieldChar", "RGB Highlight", "ForcefieldColor")

	CHR:AddDropdown("CharacterHighlightAffect", {
		Text = "Affect",
		Values = { "Character", "China Hat" },
		Default = { "Character", "China Hat" },
		Multi = true,
		AllowNull = true,
		Callback = function(affects)
			V.HC.affects = affects
			V.hcSet(V.HC.on)
		end,
	})

	CHR:AddDivider()

	CHR:AddToggle("ChinaHat", {
		Text = "China Hat",
		Default = false,
		Callback = function(on)
			V.hatSet(on)
		end,
	})

	CHR:AddLabel("Hat Color"):AddColorPicker("ChinaHatColor", {
		Default = V.HC.hatColor,
		Title = "Hat Color",
		Callback = function(c)
			V.HC.hatColor = c
			V.hatUpdate()
		end,
	})

	V.rainbow(CHR, "RGBChinaHat", "RGB China Hat", "ChinaHatColor")

	pcall(V.shNames)
end

-- ESP
local ESPG = Tabs.ESP:AddLeftGroupbox("ESP", "user-search")
local ESPB = Tabs.ESP:AddLeftGroupbox("3D Box", "cuboid")
local ESPC = Tabs.ESP:AddRightGroupbox("Chams", "balloon")
local ESPN = Tabs.ESP:AddRightGroupbox("Name / Distance", "tag")
local ESPH = Tabs.ESP:AddRightGroupbox("Health", "heart")

local function pickerTransparency(idx, fallback)
	local o = Options[idx]
	return (o and o.Transparency) or fallback
end

ESPG:AddToggle("ESPEnable", {
	Text = "Enable ESP",
	Default = false,
	Callback = function(arg)
		F.esp(arg)
	end,
})

ESPG:AddSlider("ESPMaxDist", {
	Text = "Max Distance",
	Default = 1500,
	Min = 100,
	Max = 3000,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		ESP.maxDist = arg
	end,
})

ESPG:AddCheckbox("ESPHidePlot", {
	Text = "Hide Players In Plot",
	Default = true,
	Callback = function(arg)
		ESP.hideInPlot = arg
	end,
})

ESPB:AddToggle("ESPBox", {
	Text = "3D Box",
	Default = false,
	Callback = function(arg)
		ESP.box = arg
	end,
})

ESPB:AddDropdown("ESPBoxMode", {
	Text = "Box Mode",
	Values = { "Filled", "Outline", "Both" },
	Default = "Both",
	Multi = false,
	Callback = function(arg)
		ESP.boxMode = arg
	end,
})

ESPB:AddLabel("Fill Color"):AddColorPicker("ESPBoxFill", {
	Default = ESP.boxColor,
	Transparency = 0.7,
	Callback = function(arg)
		ESP.boxColor = arg
		ESP.boxFillTr = pickerTransparency("ESPBoxFill", ESP.boxFillTr)
	end,
})

ESPB:AddLabel("Outline Color"):AddColorPicker("ESPBoxOutline", {
	Default = ESP.outColor,
	Callback = function(arg)
		ESP.outColor = arg
	end,
})

ESPB:AddSlider("ESPOutThick", {
	Text = "Outline Thickness",
	Default = 0.07,
	Min = 0.02,
	Max = 0.3,
	Rounding = 2,
	Compact = true,
	Callback = function(arg)
		ESP.outThick = arg
	end,
})

ESPB:AddSlider("ESPBoxW", {
	Text = "Box Width",
	Default = 3.4,
	Min = 1,
	Max = 8,
	Rounding = 1,
	Compact = true,
	Callback = function(arg)
		ESP.boxW = arg
	end,
})

ESPB:AddSlider("ESPBoxH", {
	Text = "Box Height",
	Default = 5.4,
	Min = 2,
	Max = 10,
	Rounding = 1,
	Compact = true,
	Callback = function(arg)
		ESP.boxH = arg
	end,
})

ESPB:AddSlider("ESPBoxD", {
	Text = "Box Depth",
	Default = 2,
	Min = 1,
	Max = 8,
	Rounding = 1,
	Compact = true,
	Callback = function(arg)
		ESP.boxD = arg
	end,
})

ESPB:AddSlider("ESPBoxY", {
	Text = "Box Y Offset",
	Default = -0.5,
	Min = -4,
	Max = 4,
	Rounding = 1,
	Compact = true,
	Callback = function(arg)
		ESP.boxY = arg
	end,
})

ESPC:AddToggle("ESPChams", {
	Text = "Chams",
	Default = false,
	Callback = function(arg)
		ESP.chams = arg
	end,
})

ESPC:AddLabel("Fill Color"):AddColorPicker("ESPChamFill", {
	Default = ESP.chamFill,
	Transparency = 0.6,
	Callback = function(arg)
		ESP.chamFill = arg
		ESP.chamFillTr = pickerTransparency("ESPChamFill", ESP.chamFillTr)
	end,
})

ESPC:AddLabel("Outline Color"):AddColorPicker("ESPChamOut", {
	Default = ESP.chamOut,
	Transparency = 0,
	Callback = function(arg)
		ESP.chamOut = arg
		ESP.chamOutTr = pickerTransparency("ESPChamOut", ESP.chamOutTr)
	end,
})

ESPN:AddToggle("ESPName", {
	Text = "Name",
	Default = false,
	Callback = function(arg)
		ESP.name = arg
	end,
}):AddColorPicker("ESPNameColor", {
	Default = ESP.nameColor,
	Callback = function(arg)
		ESP.nameColor = arg
	end,
})

ESPN:AddDropdown("ESPNameMode", {
	Text = "Name Type",
	Values = { "Display Name", "Username", "Display + @Username" },
	Default = "Display Name",
	Multi = false,
	Callback = function(arg)
		ESP.nameMode = arg
	end,
})

ESPN:AddSlider("ESPNameSize", {
	Text = "Name Size",
	Default = 14,
	Min = 8,
	Max = 30,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		ESP.nameSize = arg
	end,
})

ESPN:AddToggle("ESPHideNear", {
	Text = "Hide Name When Roblox Tag Shows",
	Default = true,
	Callback = function(arg)
		ESP.hideNear = arg
	end,
})

ESPN:AddToggle("ESPHideNearAuto", {
	Text = "Auto (Use Roblox Tag Distance)",
	Default = true,
	Callback = function(arg)
		ESP.hideNearAuto = arg
	end,
})

ESPN:AddSlider("ESPHideNearDist", {
	Text = "Manual Hide Distance",
	Default = 100,
	Min = 5,
	Max = 300,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		ESP.hideNearDist = arg
	end,
})

ESPN:AddToggle("ESPHideNearAll", {
	Text = "Also Hide Distance / Health Up Close",
	Default = false,
	Callback = function(arg)
		ESP.hideNearAll = arg
	end,
})

ESPN:AddToggle("ESPDist", {
	Text = "Distance",
	Default = false,
	Callback = function(arg)
		ESP.dist = arg
	end,
}):AddColorPicker("ESPDistColor", {
	Default = ESP.distColor,
	Callback = function(arg)
		ESP.distColor = arg
	end,
})

ESPN:AddSlider("ESPDistSize", {
	Text = "Distance Size",
	Default = 12,
	Min = 8,
	Max = 24,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		ESP.distSize = arg
	end,
})

ESPH:AddToggle("ESPHp", {
	Text = "Health Bar",
	Default = false,
	Callback = function(arg)
		ESP.hp = arg
	end,
})

ESPH:AddToggle("ESPHpText", {
	Text = "Health Text",
	Default = false,
	Callback = function(arg)
		ESP.hpText = arg
	end,
}):AddColorPicker("ESPHpTextColor", {
	Default = ESP.hpTextColor,
	Callback = function(arg)
		ESP.hpTextColor = arg
	end,
})

ESPH:AddDropdown("ESPHpPos", {
	Text = "HP Position",
	Values = { "Above name", "Below name" },
	Default = "Below name",
	Multi = false,
	Callback = function(arg)
		ESP.hpPos = arg
	end,
})

ESPH:AddDropdown("ESPHpMode", {
	Text = "HP Bar Color",
	Values = { "Dynamic", "Custom" },
	Default = "Dynamic",
	Multi = false,
	Callback = function(arg)
		ESP.hpMode = arg
	end,
})

ESPH:AddLabel("HP Custom Color"):AddColorPicker("ESPHpColor", {
	Default = ESP.hpColor,
	Callback = function(arg)
		ESP.hpColor = arg
	end,
})

ESPH:AddSlider("ESPHpSize", {
	Text = "HP Text Size",
	Default = 12,
	Min = 8,
	Max = 24,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		ESP.hpSize = arg
	end,
})

ESPH:AddSlider("ESPHpBarW", {
	Text = "HP Bar Width",
	Default = 70,
	Min = 20,
	Max = 200,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		ESP.hpBarW = arg
	end,
})

ESPH:AddSlider("ESPHpBarH", {
	Text = "HP Bar Height",
	Default = 6,
	Min = 2,
	Max = 20,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		ESP.hpBarH = arg
	end,
})

-- ===== World Color, Sakura particles, ESP Preview =====
-- (everything lives in the X table so this block adds almost no top-level locals)
do
	local X = { rcs = {} }

	function X.rc(name, signal, enabled, fn)
		local old = X.rcs[name]
		if old then
			pcall(function()
				old:Disconnect()
			end)
			X.rcs[name] = nil
		end
		if enabled and fn then
			X.rcs[name] = signal:Connect(fn)
		end
	end

	-- small frame helper (centered, scale-sized, optional circle)
	function X.fr(parent, w, h, color, tr, round)
		local f = Instance.new("Frame")
		f.AnchorPoint = Vector2.new(0.5, 0.5)
		f.Position = UDim2.fromScale(0.5, 0.5)
		f.Size = UDim2.fromScale(w, h)
		f.BackgroundColor3 = color
		f.BackgroundTransparency = tr
		f.BorderSizePixel = 0
		if round then
			Instance.new("UICorner", f).CornerRadius = UDim.new(1, 0)
		end
		f.Parent = parent
		return f
	end

	------------------------------------------------------------ World Color
	-- one full-screen colour correction (tint, covers world AND sky) + the lighting ambient pulled towards the same colour
	X.WC = {
		on = false,
		color = Color3.fromRGB(190, 120, 255),
		strength = 0.75,
		sat = -0.1,
		bright = 0,
		ambient = true,
		ambAmt = 0.6,
		saved = nil,
		cc = nil,
	}

	function X.wcStep()
		local W = X.WC
		if not W.on then
			return
		end
		if not W.cc or not W.cc.Parent then
			W.cc = Instance.new("ColorCorrectionEffect")
			W.cc.Name = "TesmaWorldColor"
			W.cc.Parent = Lighting
		end
		W.cc.Enabled = true
		W.cc.TintColor = Color3.new(1, 1, 1):Lerp(W.color, W.strength)
		W.cc.Saturation = W.sat
		W.cc.Brightness = W.bright
		if W.saved then
			if W.ambient then
				local a = W.strength * W.ambAmt
				Lighting.Ambient = W.saved.Ambient:Lerp(W.color, a)
				Lighting.OutdoorAmbient = W.saved.OutdoorAmbient:Lerp(W.color, a)
			else
				Lighting.Ambient = W.saved.Ambient
				Lighting.OutdoorAmbient = W.saved.OutdoorAmbient
			end
		end
	end

	function X.wcSet(on)
		local W = X.WC
		W.on = on
		if on then
			W.saved = { Ambient = Lighting.Ambient, OutdoorAmbient = Lighting.OutdoorAmbient }
			X.rc("TesmaWorldColor", RunService.RenderStepped, true, X.wcStep)
		else
			X.rc("TesmaWorldColor", nil, false)
			if W.cc then
				pcall(function()
					W.cc:Destroy()
				end)
				W.cc = nil
			end
			if W.saved then
				Lighting.Ambient = W.saved.Ambient
				Lighting.OutdoorAmbient = W.saved.OutdoorAmbient
				W.saved = nil
			end
		end
	end

	------------------------------------------------------------ Sakura particles (flowers drawn with UI, so no texture ids are needed)
	X.SK = {
		on = false,
		count = 40,
		size = 1.2,
		speed = 3,
		radius = 50,
		height = 26,
		spin = 90,
		glow = 0.6,
		style = "Photo",
		c1 = Color3.fromRGB(232, 214, 255),
		c2 = Color3.fromRGB(255, 246, 255),
		rainbow = false,
		pool = {},
		folder = nil,
		ver = 0,
	}

	-- 128x128 blossom PNG (white, soft glow baked in), embedded as base64
	X.SAK = "iVBORw0KGgoAAAANSUhEUgAAAIAAAACACAYAAADDPmHLAAAZp0lEQVR42u1d+ZPbOHb+HgCSktrta2Z2JpvM7qY2+///OanaJFvJJnvMzNoe9yWJJPDyA0EbfgZIgKK6bU+riiWpm+L1Prz7IGbG4+uX+1KPj+ARAI+vX/DL/ILulQr350cAfPlEpgli0y8BHOYLJTidCTic2J8fAfCwRKdCgtJKKzsGCH4EwPmJTgsBQCeIhFxAfFZgoE/cDzBF2JzPS0XCFAG58PMnDYRPFQBzxM0lPq10PVwIglxgPIqADMIvBQCtfF28AojoUwOC+QwIvwQIawNgChAxcEwB5pMCgvmEiF/6nrviaSX2TytzCl6Js3y2AEit6KUAKCFSibynDG1/qTh4cG5gPsFVXwKAtbX+XA8grQiGB+UG5oFX/RwATtX217YCKMPup4Vi4UG4gXngVV+y8k+x9+kMhJ/iBKnPJUoif0kASBG/FAA4wQu4hs9/yttHK4gEqRvwlwCAqRU/BYBTHD6nxgKowNVLM2ycFoLiXkBg7oH4pQC4LxAsUQBLiJ8rDh40N8E8oLynhfJ+iU5QqlxRxLVLBQrcKUCY2o8/h1hArrw/RenL/az8Fj5Q5zckUuRS+5cGgXLjBeE7z3xfHQTmnuR+DgDW9P8TAB1skqBWEHUEi44AwAbbkocfW9GlouBs+oC5B5m/lPingMCIbUx+dQEArACADgAQ7t/7jfx7CYuf+tuUksgzPgf+FAEwRfwcc2+tQJABUAWb8YQNV3QfcAEEq98IjmEjXKEvTApJEX8JV1gdBOaMHr4ltv6poFAB4RsAdcAFKFj946oOAWACACj/gMf9lCCCW+jvxwJgTJmq/CkAYG7VLyX+EnCYgPhNAIKRqCMAugQAqsi+rTin878vDQ6liD0HgjmHFD8kAFKyHYUa/xrvOlj9NYBNAIJKrOrOby7COUJu0QXsX1oEdgUi54BAsntaEwTmTHl7tJD4pwBArv5NsI0rWwJgJKKOAMAKADgBAof1IoA5IEiB4cE4wJzcpxWJPrePCVZ+HRB+67c6AMBI2FYAoA6AQhH274QJ6TIUQmQSthQEq+kD5gxy/1TiL9k/BEC4+neBKNCBZt/5/VMACC0AEv6DcHOZqV+5CSFLQHCSKDArmH1zyt+pxJ/7m1z9owjYBlygCYjpZgCgAk4R+gNC6yEEQL/ADFwCgrOUqxmcp/6OTiR+7r5K2PxS/ociIFTuxv17IUKMUBZjDqFemJGl+sBSEOQQuZgLmDOyfhS4eJd+Hm33Wph+G2EF1IKdj/a+VALDfXTEd9BFuICNmIVLgkQxzyAvyGcsAoE5g9a/JsGnOIFk/XXE/Gsiyh0Hbt8QAFqYfJL9d2LrhR7QL/DkLQEErWkVmBW0/lNSv5YQP7T564j8D99rwdpDjV4FCp8SMQAW+/b+mK1/74QY4EBxzAnp0kJAzHGFYqvArKj4lQZvSogfc/jUCeVPEl8HYqLyx5kyA8P/c3COLiB+CgCYcRDlgAAZIoHWSiAxK9fPl7D8EuKTCNhUE0SXxNfeHPwnAF/5Y70B8AOAO3+uHYBvAbzwD+8VgL8BuAmURnn8PhIipkigqTR9LFckrFKkYs64+nM5QIr4KljxIfFjAEixfe3//h2APwB46Y916z//5M/3jQfIhSfcS//w/td/j5mafSSkPF5nCAIb+BFyEkqnSs9W5wLmxNW/JuGV2LT4LAEggz5NhPgawCWA3wD4ld+HAifRd/46Lry5qAIr4QDgZy8KJOeJsf+Q+NJXID2I0nQ8FQi8lAuYE1d/SUYvRVKvlFjhc+9GmH6h1h9b/Ru/sr/1nymQ+TtP9HD1IgDIt/63t554MQBwJJ+gj3CAnPcQFLk6QY7H8SQOcGpmbYzwWiRfxDaV+JwSA5uI7FeBbN/h4/zHZIs8IqLgt38FsBfKZy+IFSO+FUS2CXeyFUkqNhMIq5S2r2EF5LJ6HUnVMiIRw2QAYkoXCFd/DeA5M54DHL3PEQ9E8u/snw09J8JzANeCCzRi9ecQP0bs0KuoxXdbIBrOagVM2fy5ufo6kqpVRVK3TAYIUgqhXP3NIPf5InbtzICzw3NSmj4CwfAbvgDoVwB+BHAMuICbIL7LIH4vwtKdCD0jSD+jCWcPZbS4W6wDUAEgpkCgRMZNLbTp0KavEiCQSmFKMTQCAC+CGMBHq9zagY6kFOhjBIyBphf+WCHwWPgkbESWx0AgCd/692MiHV0JZTHHIuASMWBWyPjJcfSERKtEzF7a8DFOEObry89SNCh/nJcAnqbukd17AGhNgKLU83nqj3UdmITh6reRZBGOZCCHK7/1W+WJL9PQZX1CrnVQnDFkVnAC5YgASaxQdm8jzpwYByDhH5gyIbfett+klD12APeD046NxkShyMYf60dPtFCncaKAg8XfYhygjWQrhwEnHSF+qQg42QwsYf+lfgOVAYIwn18JoqfiDSow4b72RKuiV+EG+d93w7MxFb9nuB+/Kn+srz3xDgFrnqvycSJ7qBdiCgIYKuP5ccZzzxYDZkHOf+7KzwWCzOWTyhwlCjdU5HyVd/f+dor9OwasZXTt8DyqhuE4aReOYuB3/hyvvNxm8UBdovCEA9HRiSBTF1nxuQ0sc8TASX6A0tVOMxcuHxgngFCJAo0m0BkuvH1eJ/SCxhPreeDkiZp/zjl03SACnHOYKZHcAvi1P/eVl9sxed/6+MKt5xRtQsGzkfAzEs9qrgvZKVxhsR+g9P8UYY2xG5UsfwzifOeJugNQM7P60GfzQYaQFiw2YiSzFwEeAJbB06l3Ksgs+irQzNn7DNhfTAiCnwH83QeV7iL3hgndIWdBrdLq1hQ0Yy4tyw6JEnITTlTesvjtqMn/qwfARpRthU6bD9Aw+2KGsw59OwLAea8QzQ3XUAAqni6pZgDPvPm49Rygj2j7scpjjii3doKwc2bhbP9Cs2IO4JSsVxFzLqUsceA8ehI8SCMJHrPtw1NPwcG69xzAOp7Di3xulDq/B+F4jy/8PbyKgN5NcMDwWblS234tK6BU24/tq4WTJmbfU2JFjOzUjccu62XASbnOYLB17wDA1nkRMAeqHObCCMRSeA8xjkcJp5YV+/UzhF2sB5gV5b88mVTs6pnQLQnO0Hrny52X/xpYr+mbc4Dt2SuBZ2nCYv21XwfZRTKtLfSO2oRfQYIgx/bH2ilhJe3XaCZgsxFbyvQbfeGHFcqwItzhvSdwWOWrI8D5a+8TPhAb4Qg841iyBX2JV88IKtEJUgEbma+/FU6gEAS1l58NADWy4oFWH+o6ROX9NtgxnOcA7HjRrJD30oHfhRWJ3omB0Sx94jlBGEzCRP/BmAcx/H7vdQGlLdem8vhi3CAWyh3dr7/3HrjqfQTPwVmGG4lGAGHw5ZMiKAKUollQDL6AAFQZxHZucBixY8B509Ffg1IEpQlKq1H5rPy1/94f5SfPEWJWg/QWVhEnERXK/kVK4FqtVVN++lj0TiqHNYb0rT9458v2w+siMDs452BbB2udJ+Tw8LUm6IqgtRqIoQia6COvAIPfKX5RBdABlnngFHY4j+0Y1g7fAYZSw3l0rTAseCWfwQ7A94GO8/cgnsAix6ATbmIVIf7qsw/MGbKBkZBlUyZieKNjEueYyfOO/RMNsXvQoA86zeAO6FqH7mgHmc6AMoSqNqhrharRqGoNXSmQUlB+ecYcGewAxwx2DrZz6FqL7mjRtg5d2w8igwCth+PWtQbVHgSVfs953lsDOsgsusaQjdwl7h2Fz3CV7GBzpo7ac3HxlC0s6/3Ux+laQ/hWKTM8eKOhDh2IgP2tw/HQoesc2DKUVqg3Cs2mwmZnUG8r1LUGe50y9BP0vYXtGW1r0e47HO56HA8d2oODsw6kCVWl0Gwr1BuNZmtQbypUlYIyasrnkLofTjwrO5EvyGtPNTEr5gPKNioyDNohXl4lI2S9Xy0HUdb9MRCqgc0bo1A1FepNhcNdi/1Nh/3NEcd9h7srCyagqjS2FxW2Txo0GwVngWZjvCcQuH59wPHgsL85Yn/boessiAFdaTQbje1Fje2TCptdjXpjUFUK2iiQyjIHD/6eeqHk9TPPxkbyBJcQm9aKBZRUwIaEH2V8mAQRk/8KQwLmX7w7tfIBoHQCpwJMPRDD1BqbncHFpcXhrsH+tsPd1RH7uxbHfY/DXYer1wdsLwyePN/g6csdAKBrO7z58YD9bQ9rHYgI9UZju6uxe9pge1Fhs6tQNRrKaBhNOYQfF8IdhsTSv/h7k8Wmx2BrgywhCQS+r1axtKIdHMa6Y3l+JqLpwkfc/tP/73uvCE46gkgBlSLAGJhKo9kZXDyt0b7Y4LDvcLjtsL9u0R56sBtYyOWLBgDw9tUe7IC61qg3DbaXNTYXFTae3ZtaQ6lBwSx4OtYT/P/8vVyJjKCj5wzj+yH4PgIhVWW02vCrczeL7hP5/7KLp4pouv8IQPS9t6d1zi1qQ9DQMFqj2jB2lxX6zqE9WOzvOnSHHrp6r3tVtcazr3eoNgbbnSd6pUBaQxONOmepF/AGQ2XRHwG8DoJCIfH3fguJfwy4QJ/ZhmZVDsArT9zqE2lbOSbOKwD/TkRHAL9h5qfeTMy6PtKAwcAVtAFMZeEYONwccXfTwvbDwrq7btFsNJ5st9hd1oNiqReLvpaIrgD8GcCf8L66qA8yivZeNITvhyCHIATA2qL53ucFsOAElEH80PR541fRDRH9zvsIamYuIhHRYC7evT3i55/2cGBUzXCI2+sj9teEqq7QbAYRUsxbicamUj8C+G8v968F8Y8B0e8C4u8F++9E5dGDzAtY2tA49b9uJrGTJrJiroJEiwOAXxPRO+UwJ2LXHXvcvD3gzU+3OB4sLl82ePJsAwA43HW4fn3Em59uUW00jCHUW5ND9Jiy9ycPggM+TP8e2X5I9Bjx2yDlDCsPuV7NClg6AaMrrC6WSuXfArb4L95CeEeIFBD6zmF/0+LNj7e4vW6x2Rk8//riHQD6zqE7WNxeD/s0jYYyCqZSc4QfX3tP/D96l+9RtKOTMj+28o+ZxL/XJlG5hC7Zr5/J858CyNErVH/BkPvXzCWKuB447nu8fX3A7dsWxig8/3qHpy82aLZDXObpiw26Q49//O0Gt29bvL04wDQGimooMxnzH3WcK39NrwPi9wkAHGaUPl6Z4EWxgLUVwNRK7iZy+mNVQOE2gmC0qdPBHAa6rsfN2yOufj7AMfD0ZYNnX22xuaig/d1vLio8+2qL47HD1esWVz8f0OwqmEqh0Sb6RJjfeRKdv5aR+BwEdkIAHIXpF7P9HXAvOlmRCODCWTq5IBiLILpE4adJxM0dPsriT7D+3uFw2+Hm5z36o8XFsxovv7nE7rL5gL2bSmF32eDlN5ew9hpH/5vN1gwOpqgo+OC21URVUAgEuXWRzuVrsv2z5AOUsPspl7EVIAijYrEmCywydDcAdJL1W6A9WtxcHdHue2wuDF58c4EnzxpUm4+1/Gqj8eRZA2sd3uAG7b7HzdUR1cZAKRU1C4OAzyZoMGEjMf1etJnrIvc5FQRaWyzM18hnHpgnTLipY3FkeINNdNaQma6VdxPvgvTwj87Qdw6Hmw7toYNpFJ6+3OLy2Qb11kQDN0RAvTW4fLbB05dbmEahPXQ43HToO5e8I38Nu8B1jcTMITtxv1zw3E6hzWIAIBOJvMBj5iaihLGeBBWAr5jTDiHbM9pDj+OhHYLylw2evtih2ZlJB4/SQLMzePpih91lAwJwPAzu4zF/MD546129QJVQXlNRP5eR5bOE7fOpHCAXkWvMtnMT07liySWbwQKIN32AA2zn0B46MAPNrsbTFztsLyroal5y6Yqwvag8YGowA+2hg+3chJTmsXxsM+PkimU+r+HRy+W4i3SA0lk2paCYSniQbuMKwDNmfpICr3OMvrdwjlFVGpuLKpv4EgQA43DbvTumcQoqXkaumPkJET0D8Bbvmz2kEj64cMMJz3aVWEBOH7uSEaxTLGvKPByrhZpU1w9rHXprYQxB1wbbXQ1Tq+IlZmqFLWqAANta9NbCWg3SOtFNBI2/tr8HFcSp6mYsUO7m5D8v0RfMStO0lxB+rnI4BgID4AkRGWaOdv1w1ufqbSs0jUl683I8iKZS2O5qHHUPdkMyqnAChVVpxkcsTYL4agUfy1JFcXEsAAXDlOcaGZcmkupE1LAZiScJx27I2TPVQHhtVPLKKfgHgeKJoT7rqCEzWALkzyHEQACIJpEQqyd0gyUigNeQ/yUcgCfaj+SMVM8lvkqs/mj7mQ9AwMN3bYZ+P4nGT+nyVk5HEcdjvlv9wd0GxKeJ0bUxtzeduPJ5Rik8qTIod2DRmgohRaKFsYc1DnuqPgAB4V0K+Fy6lidaWGihiSjpVCKfZMKOPrgaIQrk3ICpe6GFjp9TVvvZrIDcadc5bWcoMfQ5DCS9xVB1+86M9cTTeRVCNBLqFh82i74AqALSeQYhsHz83wam7K2/tj5y3yojBJ5LUL5PVzBndqFC5sBDLqgqiv1ujyHNynq7e0y3fkJET3yiyGSiKhFuvab+A4YoHvyxviXCd8y4iPUhENyjxZDydRO4da/wvqsoZvwZczUAcyIgh/3zqX0CS8TAWlwAE+xxDCD9A0OmzRg82mLoIvJvAAwRqQgIHIAjEf3sAfRnT7w+yD/8EcBbIvqemZ8HvQEl8cfV/l8Y8hP2gTg5iibSnLj/tVf/YtFhCp0JtEAE5HSvmnoATkzwakU4ecy3f+kTROpANjMzOwC3RPQDgP/xK/9W5Nu1Qdj2ioh+y8zfArjwRZ6ye+drD6TXEV9+bEQ9z9w7ZxI9VwRkB5HMCn5oyhyAkNvCVK74cHqXiugK7An6CkMxZthZ4+gTNP/qif82WKWyO0fY6OnK/+7XQeKJCmL/rwIQxQjtItPFSlYozzh2uLAM7+wZQSiYhJFqZMCRqplOTPyUDSPH6z94uf7MB2W0V/DG7KGRYF0k8AQBmlFJ3GNI7/pnz112/n+vAm+fTRDZRcK+NgKEOTbOhUrfyRlBS2L7OX3seYLoKeK3QR1AL2oItGjZ2nvC/IeX5exX+7UnZBvp0G0FAMJkFBeUdL3GMHTimT//W3+uPiB0GyGyFW1hp0BQuuIxcQxeww9QOgK15HNMFLhIGpUSxJcl5k3ABcZuHD94hQ7BUKhYfeIUAKqgI7gNNP5Xgb3fimtuA9Eip4R0kby/VOQzV9sv8QSupgNwZnFoCRBS6VPHwO43wp1aCeKHOsIxUaDaRWruZD9+LdrXy8FTfQS0faTGrxNKYC/O30+0hyklPJ+YQVQkAuiEsahTfexkIakSxJczAmoxOLIXMwARAVQXKbycAkAddOqoIv19EUn1OkbETSwvsItkAmGCrWOhHnCWuYGlXGCOA8hVSsKtqkUksA4mf1Zi2nfYcm4qGbNLTOTQE9NIZTczDrKbO2FGHgIQuEgpeBtRRnNl/qqrf4kIoAzfwNTka/lZysoRFDoi96ugZ2DYYoYik75jK7+NPHwJAD0BgHACaXieYwQAx+A8sZzALpH3OMcBONPmP+vs4DnnDmVMxYZYrST64elIHoATg56rwEQ0C1Z/zAws5QJ95Bxhvn+f6JbSR0A4x/J5gdPoLCKACkQBMkSCFeIgViRig4HOrWD9NjLoOWS1MeXPRhJP5UCLNjKiVuoCLqj4bcUImDYCNhcBRA7LL2H9Zx0fX5IjmOIGsf/ZgL2rSDIFCzl9DH4vdQc7044mlXKe6mQmNx2AjwMxcJwAnEwE5YmVjZn/rVoXYNasNc9QBjljMLIL3kkUhEgfgRXEcIkijD6xGjExzFK2s6vEJBOpsEpbvxMDJucIPUX8HA6AcxSHriEKloBA5gBQYCLqwHffRdi/HNAUa7bEGZNMdGLWoY6IgT6y+q0o+cpZ3XP7rMb61+IAlMkN5kAwta8LbP0+aLxsI93GU5M4bWJ481RzK5XoZ6RFc2tpEvaZxM8heu6qv3cOgAUhXy4EAyJOFxKrTkUcSm6ivVpusgqLc8RmGJK4HitYvy0kci7x1yjGWQ0AORlDpSBIvVvxwFVEd5DmFk4ZrBzEIvpE2br0adgzEX9xxs/ci0oHIhQMmMyZMj73Lv8mVyASs4jWbHvHE3ULFBEfLgGAJcTHOeT+OQCABLFLQJALiNTDL5lkslYdXgqEuQRfQnycqvmfq0sYL5hlQ5k+A4jMHWT2FTpHazU5K7DEf5/zP57x+q063WJNDpDDCZD4jgKugAUTzLCyv6MkdFvyt3sl/rl7BS9taEyF3ARrd9Au5AJ8IjByAACcqWfgOThASobPcYUlq/zcq38tLrAkwJMbDfxkOcCSMae88PM5V39uU4alGT3IID4/RKfQc62cEradS/wls3TW6Lp1CghKAIDPFQBL9YFUlvGpxKcVaup44XcuBAAeulfwuUBwCmumjFoDXmOo8sLuaEuUPjwU8c+pBOZW5ecoizkKX8lgyzVFWWntXk44+N6If58cYImzKJV8ksPy6UwPkgtAcEr4F18qAE7VC5ABBixUAE/pvsUnAuBBiP+QAEBmQsgaTh86U699PgEAD7rqPxUALOUGuUUqa4uBklVfGgj6RQMgVzfgiWzj+2h1fw7/Px4BcJqSuHZp+1qxgCWFnA/yum8z8NQRtfcdE1gjBvBJEv5zAUCu3b+2X2CJ3f9ZEf5TFQGlwSWcqdXtKV26GZ/Ry+Dze/EZXbxruoYfAXDfA5AWAOK+AfQIgAcMP9OJUb8v8mXwy3kxHl84ZWbQ4+sRAI+vL+31/w2SfkHKqkjsAAAAAElFTkSuQmCC"

	function X.b64(str)
		local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
		local lut = {}
		for i = 1, 64 do
			lut[chars:byte(i)] = i - 1
		end
		local out, n, buf, bits = {}, 0, 0, 0
		for i = 1, #str do
			local v = lut[str:byte(i)]
			if v then
				buf = buf * 64 + v
				bits = bits + 6
				if bits >= 8 then
					bits = bits - 8
					local pw = 2 ^ bits
					local b = math.floor(buf / pw)
					buf = buf - b * pw
					n = n + 1
					out[n] = string.char(b)
				end
			end
		end
		return table.concat(out)
	end

	-- writes the PNG once and turns it into an asset id; nil when the executor has no file/asset API
	function X.skTex()
		if X.skImg ~= nil then
			return X.skImg or nil
		end
		X.skImg = false
		pcall(function()
			local gca = getcustomasset or getsynasset
			if not (writefile and gca) then
				return
			end
			writefile("tesma_sakura_v1.png", X.b64(X.SAK))
			local id = gca("tesma_sakura_v1.png")
			if id and id ~= "" then
				X.skImg = id
			end
		end)
		return X.skImg or nil
	end

	function X.skMake()
		local part = Instance.new("Part")
		part.Anchored = true
		part.CanCollide = false
		part.CanQuery = false
		part.CanTouch = false
		part.CastShadow = false
		part.Transparency = 1
		part.Size = Vector3.new(0.2, 0.2, 0.2)

		local bb = Instance.new("BillboardGui")
		bb.AlwaysOnTop = false
		bb.LightInfluence = 0
		bb.MaxDistance = 160
		bb.Size = UDim2.fromScale(1, 1)
		bb.Adornee = part
		bb.Parent = part

		local p = { part = part, bb = bb, petals = {}, ver = -1 }
		local tex = X.SK.style == "Photo" and X.skTex()
		if tex then
			p.photo = true
			p.root = X.fr(bb, 1, 1, Color3.new(1, 1, 1), 1, false)
			local function img(sz, tr)
				local im = Instance.new("ImageLabel")
				im.AnchorPoint = Vector2.new(0.5, 0.5)
				im.Position = UDim2.fromScale(0.5, 0.5)
				im.Size = UDim2.fromScale(sz, sz)
				im.BackgroundTransparency = 1
				im.BorderSizePixel = 0
				im.Image = tex
				im.ImageTransparency = tr
				im.Parent = p.root
				return im
			end
			p.g1 = img(1.9, 0.7)
			p.main = img(1.1, 0)
			return p
		end
		p.g1 = X.fr(bb, 2.2, 2.2, Color3.new(1, 1, 1), 0.85, true)
		p.g2 = X.fr(bb, 1.5, 1.5, Color3.new(1, 1, 1), 0.7, true)
		p.root = X.fr(bb, 1, 1, Color3.new(1, 1, 1), 1, false)
		for i = 0, 4 do
			local arm = X.fr(p.root, 1, 1, Color3.new(1, 1, 1), 1, false)
			arm.Rotation = i * 72
			local petal = Instance.new("Frame")
			petal.AnchorPoint = Vector2.new(0.5, 0)
			petal.Position = UDim2.fromScale(0.5, 0.02)
			petal.Size = UDim2.fromScale(0.36, 0.48)
			petal.BorderSizePixel = 0
			petal.BackgroundColor3 = Color3.new(1, 1, 1)
			Instance.new("UICorner", petal).CornerRadius = UDim.new(1, 0)
			petal.Parent = arm
			p.petals[#p.petals + 1] = petal
		end
		p.center = X.fr(p.root, 0.22, 0.22, Color3.new(1, 1, 1), 0, true)
		return p
	end

	function X.skRespawn(p, origin, initial)
		local S = X.SK
		local a = math.random() * math.pi * 2
		local r = math.sqrt(math.random()) * S.radius
		p.wx = origin.X + math.cos(a) * r
		p.wz = origin.Z + math.sin(a) * r
		p.wy = origin.Y + (initial and math.random() * S.height or S.height) - 2
		p.fall = 0.6 + math.random() * 0.8
		p.phase = math.random() * 6.28
		p.spinDir = (math.random() < 0.5 and -1 or 1) * (0.5 + math.random())
		p.scale = 0.6 + math.random() * 0.8
		p.rot0 = math.random() * 360
		p.mix = math.random()
		p.ver = -1
	end

	function X.skStep(dt)
		local S = X.SK
		local cam = Workspace.CurrentCamera
		if not (S.on and cam) then
			return
		end
		local hrp = char and char:FindFirstChild("HumanoidRootPart")
		local origin = hrp and hrp.Position or cam.CFrame.Position

		if not S.folder or not S.folder.Parent then
			S.folder = Instance.new("Folder")
			S.folder.Name = "TesmaSakura"
			S.folder.Parent = cam
		elseif S.folder.Parent ~= cam then
			S.folder.Parent = cam
		end

		while #S.pool < S.count do
			local p = X.skMake()
			X.skRespawn(p, origin, true)
			p.part.Parent = S.folder
			S.pool[#S.pool + 1] = p
		end
		while #S.pool > S.count do
			local p = table.remove(S.pool)
			p.part:Destroy()
		end

		local t = os.clock()
		local c1, c2 = S.c1, S.c2
		if S.rainbow then
			c1 = Color3.fromHSV((t * 0.1) % 1, 0.55, 1)
			c2 = Color3.fromHSV((t * 0.1 + 0.12) % 1, 0.2, 1)
		end
		local maxR2 = (S.radius * 1.2) * (S.radius * 1.2)

		for _, p in ipairs(S.pool) do
			p.wy = p.wy - S.speed * p.fall * dt
			p.wx = p.wx + math.sin(t * 0.8 + p.phase) * S.speed * 0.25 * dt
			p.wz = p.wz + math.cos(t * 0.6 + p.phase) * S.speed * 0.25 * dt
			local dx, dz = p.wx - origin.X, p.wz - origin.Z
			if p.wy < origin.Y - 4 or dx * dx + dz * dz > maxR2 then
				X.skRespawn(p, origin, false)
			end
			p.part.Position = Vector3.new(p.wx, p.wy, p.wz)
			local sz = S.size * p.scale
			p.bb.Size = UDim2.fromScale(sz, sz)
			p.root.Rotation = p.rot0 + t * S.spin * p.spinDir

			if S.rainbow or p.ver ~= S.ver then
				p.ver = S.ver
				local col = c1:Lerp(c2, p.mix * 0.6)
				if p.photo then
					p.main.ImageColor3 = col
					p.g1.ImageColor3 = col
					p.g1.ImageTransparency = 1 - 0.45 * S.glow
				else
					for _, petal in ipairs(p.petals) do
						petal.BackgroundColor3 = col
					end
					p.center.BackgroundColor3 = c2
					p.g1.BackgroundColor3 = col
					p.g2.BackgroundColor3 = col
					p.g1.BackgroundTransparency = 1 - 0.3 * S.glow
					p.g2.BackgroundTransparency = 1 - 0.5 * S.glow
				end
			end
		end
	end

	function X.skSet(on)
		local S = X.SK
		S.on = on
		X.rc("TesmaSakura", RunService.RenderStepped, on, X.skStep)
		if not on then
			for _, p in ipairs(S.pool) do
				pcall(function()
					p.part:Destroy()
				end)
			end
			S.pool = {}
			if S.folder then
				pcall(function()
					S.folder:Destroy()
				end)
				S.folder = nil
			end
		end
	end

	------------------------------------------------------------ ESP Preview window (mock-up driven by the live ESP settings)
	X.PV = { acc = 0 }

	function X.pvBuild()
		local pv = X.PV
		local gui = Instance.new("ScreenGui")
		gui.Name = "TesmaEspPreview"
		gui.ResetOnSpawn = false
		gui.IgnoreGuiInset = true
		gui.DisplayOrder = 20
		gui.Parent = (hud and hud.Parent) or LocalPlayer:WaitForChild("PlayerGui")
		pv.gui = gui

		local main = Instance.new("Frame")
		main.Size = UDim2.fromOffset(230, 372)
		main.Position = UDim2.new(1, -250, 0, 70)
		main.BackgroundColor3 = Color3.fromRGB(96, 98, 112)
		main.BorderSizePixel = 0
		main.Parent = gui
		Instance.new("UICorner", main).CornerRadius = UDim.new(0, 10)
		local st = Instance.new("UIStroke", main)
		st.Color = Color3.fromRGB(235, 235, 245)
		st.Thickness = 2
		pv.main = main

		local title = Instance.new("TextLabel")
		title.Size = UDim2.new(1, -34, 0, 26)
		title.BackgroundTransparency = 1
		title.Text = "ESP Preview (drag me)"
		title.TextColor3 = Color3.fromRGB(255, 255, 255)
		title.Font = Enum.Font.GothamBold
		title.TextSize = 13
		title.Parent = main

		-- close button (turns the preview toggle off)
		local closeB = Instance.new("TextButton")
		closeB.Size = UDim2.fromOffset(26, 22)
		closeB.Position = UDim2.new(1, -30, 0, 2)
		closeB.BackgroundColor3 = Color3.fromRGB(200, 60, 60)
		closeB.BorderSizePixel = 0
		closeB.Text = "X"
		closeB.TextColor3 = Color3.new(1, 1, 1)
		closeB.Font = Enum.Font.GothamBold
		closeB.TextSize = 14
		closeB.Parent = main
		Instance.new("UICorner", closeB).CornerRadius = UDim.new(0, 6)
		closeB.MouseButton1Click:Connect(function()
			pcall(function()
				Toggles.ESPPreview:SetValue(false)
			end)
			gui.Enabled = false
		end)

		-- drag by the title
		local dragging, dragStart, startPos = false, nil, nil
		title.Active = true
		title.InputBegan:Connect(function(i)
			if i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseButton1 then
				dragging, dragStart, startPos = true, i.Position, main.Position
				i.Changed:Connect(function()
					if i.UserInputState == Enum.UserInputState.End then
						dragging = false
					end
				end)
			end
		end)
		pv.dragConn = UIS.InputChanged:Connect(function(i)
			if dragging and (i.UserInputType == Enum.UserInputType.Touch or i.UserInputType == Enum.UserInputType.MouseMovement) then
				local d = i.Position - dragStart
				main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
			end
		end)

		-- name stack (same order logic as the live billboard)
		local stack = Instance.new("Frame")
		stack.Size = UDim2.new(1, -10, 0, 150)
		stack.Position = UDim2.fromOffset(5, 28)
		stack.BackgroundTransparency = 1
		stack.Parent = main
		local lay = Instance.new("UIListLayout")
		lay.SortOrder = Enum.SortOrder.LayoutOrder
		lay.HorizontalAlignment = Enum.HorizontalAlignment.Center
		lay.VerticalAlignment = Enum.VerticalAlignment.Bottom
		lay.Padding = UDim.new(0, 0)
		lay.Parent = stack
		pv.lay = lay

		local function lbl(font)
			local l = Instance.new("TextLabel")
			l.BackgroundTransparency = 1
			l.Font = font or Enum.Font.GothamBold
			l.TextStrokeTransparency = 0.4
			l.Size = UDim2.new(1, 0, 0, 16)
			l.Text = ""
			l.Visible = false
			l.Parent = stack
			return l
		end

		pv.av = Instance.new("ImageLabel")
		pv.av.BackgroundTransparency = 1
		pv.av.BorderSizePixel = 0
		pv.av.Size = UDim2.fromOffset(40, 40)
		pv.av.Visible = false
		pv.av.Parent = stack

		pv.nameL = lbl()
		pv.nameL.TextYAlignment = Enum.TextYAlignment.Bottom
		pv.userL = lbl(Enum.Font.GothamMedium)
		pv.userL.TextYAlignment = Enum.TextYAlignment.Top
		pv.distL = lbl(Enum.Font.GothamMedium)
		pv.hpBar = Instance.new("Frame")
		pv.hpBar.BackgroundColor3 = Color3.fromRGB(20, 20, 20)
		pv.hpBar.BorderSizePixel = 0
		pv.hpBar.Size = UDim2.fromOffset(70, 6)
		pv.hpBar.Visible = false
		pv.hpBar.Parent = stack
		pv.hpFill = Instance.new("Frame")
		pv.hpFill.BorderSizePixel = 0
		pv.hpFill.Size = UDim2.fromScale(1, 1)
		pv.hpFill.Parent = pv.hpBar
		pv.hpT = lbl(Enum.Font.GothamMedium)

		-- portrait (your own avatar) with the box / chams / outline drawn on top
		local port = Instance.new("Frame")
		port.Size = UDim2.fromOffset(118, 176)
		port.Position = UDim2.new(0.5, -59, 0, 186)
		port.BackgroundTransparency = 1
		port.Parent = main
		pv.port = port

		pv.body = Instance.new("ImageLabel")
		pv.body.BackgroundTransparency = 1
		pv.body.Size = UDim2.fromScale(1, 1)
		pv.body.ScaleType = Enum.ScaleType.Fit
		pv.body.Parent = port

		pv.boxFill = Instance.new("Frame")
		pv.boxFill.Size = UDim2.fromScale(1, 1)
		pv.boxFill.BorderSizePixel = 0
		pv.boxFill.Visible = false
		pv.boxFill.Parent = port

		pv.boxLine = Instance.new("Frame")
		pv.boxLine.Size = UDim2.fromScale(1, 1)
		pv.boxLine.BackgroundTransparency = 1
		pv.boxLine.Visible = false
		pv.boxLine.Parent = port
		pv.boxStroke = Instance.new("UIStroke", pv.boxLine)
		pv.boxStroke.Thickness = 2

		pv.olFrame = Instance.new("Frame")
		pv.olFrame.Size = UDim2.new(1, 6, 1, 6)
		pv.olFrame.Position = UDim2.fromOffset(-3, -3)
		pv.olFrame.BackgroundTransparency = 1
		pv.olFrame.Visible = false
		pv.olFrame.Parent = port
		Instance.new("UICorner", pv.olFrame).CornerRadius = UDim.new(0, 14)
		pv.olStroke = Instance.new("UIStroke", pv.olFrame)
		pv.olStroke.Thickness = 2

		-- thumbnails (async, cached)
		ESP.thumb(LocalPlayer.UserId, function(img)
			pv.avImg = img
		end)
		task.spawn(function()
			local ok, img = pcall(Players.GetUserThumbnailAsync, Players, LocalPlayer.UserId, Enum.ThumbnailType.AvatarThumbnail, Enum.ThumbnailSize.Size180x180)
			if ok and img and pv.body then
				pv.body.Image = img
			end
		end)
	end

	function X.pvStep(dt)
		local pv = X.PV
		pv.acc = pv.acc + dt
		if pv.acc < 0.1 then
			return
		end
		pv.acc = 0

		local want = Toggles.ESPPreview and Toggles.ESPPreview.Value
		local open = true
		pcall(function()
			if Library.Toggled == false then
				open = false
			end
		end)
		if not (want and open) then
			if pv.gui then
				pv.gui.Enabled = false
			end
			return
		end
		if not pv.gui or not pv.gui.Parent then
			X.pvBuild()
		end
		pv.gui.Enabled = true

		local hum = char and char:FindFirstChildOfClass("Humanoid")
		local hp, maxHp = hum and hum.Health or 100, hum and math.max(hum.MaxHealth, 1) or 100
		if hp <= 0 then
			hp = maxHp
		end
		local frac = math.clamp(hp / maxHp, 0, 1)

		-- box
		local fill = ESP.box and (ESP.boxMode == "Filled" or ESP.boxMode == "Both")
		local line = ESP.box and (ESP.boxMode == "Outline" or ESP.boxMode == "Both")
		pv.boxFill.Visible = fill
		if fill then
			pv.boxFill.BackgroundColor3 = ESP.boxColor
			pv.boxFill.BackgroundTransparency = ESP.boxFillTr
		end
		pv.boxLine.Visible = line
		if line then
			pv.boxStroke.Color = ESP.outColor
		end

		-- chams: tint the avatar picture
		pv.body.ImageColor3 = ESP.chams and Color3.new(1, 1, 1):Lerp(ESP.chamFill, 1 - ESP.chamFillTr) or Color3.new(1, 1, 1)

		-- player outline
		pv.olFrame.Visible = ESP.outline
		if ESP.outline then
			pv.olStroke.Color = ESP.outlineColor
		end

		-- avatar
		pv.av.Visible = ESP.avatar
		if ESP.avatar then
			pv.av.Size = UDim2.fromOffset(ESP.avatarSize, ESP.avatarSize)
			if pv.avImg and pv.av.Image ~= pv.avImg then
				pv.av.Image = pv.avImg
			end
		end

		-- name / username
		pv.nameL.Visible = ESP.name
		if ESP.name then
			pv.nameL.Text = (ESP.nameMode == "Username") and LocalPlayer.Name or LocalPlayer.DisplayName
			pv.nameL.TextColor3 = ESP.nameColor
			pv.nameL.TextSize = ESP.nameSize
			pv.nameL.Size = UDim2.new(1, 0, 0, ESP.nameSize)
			pv.lay.Padding = UDim.new(0, ESP.gap)
		end
		local showUser = ESP.name and ESP.nameMode == "Display + @Username"
		pv.userL.Visible = showUser
		if showUser then
			pv.userL.Text = "(@" .. LocalPlayer.Name .. ")"
			pv.userL.TextColor3 = ESP.nameColor
			pv.userL.TextSize = math.max(ESP.nameSize - 2, 8)
			pv.userL.Size = UDim2.new(1, 0, 0, pv.userL.TextSize)
		end

		pv.distL.Visible = ESP.dist
		if ESP.dist then
			pv.distL.Text = "12 studs"
			pv.distL.TextColor3 = ESP.distColor
			pv.distL.TextSize = ESP.distSize
			pv.distL.Size = UDim2.new(1, 0, 0, ESP.distSize + 2)
		end

		pv.hpBar.Visible = ESP.hp
		if ESP.hp then
			pv.hpBar.Size = UDim2.fromOffset(math.min(ESP.hpBarW, 200), ESP.hpBarH)
			pv.hpFill.Size = UDim2.fromScale(frac, 1)
			pv.hpFill.BackgroundColor3 = (ESP.hpMode == "Dynamic") and Color3.fromHSV(frac * 0.33, 1, 1) or ESP.hpColor
		end
		pv.hpT.Visible = ESP.hpText
		if ESP.hpText then
			pv.hpT.Text = math.floor(hp + 0.5) .. " / " .. math.floor(maxHp + 0.5)
			pv.hpT.TextColor3 = ESP.hpTextColor
			pv.hpT.TextSize = ESP.hpSize
			pv.hpT.Size = UDim2.new(1, 0, 0, ESP.hpSize + 2)
		end

		pv.av.LayoutOrder = 0
		if ESP.hpPos == "Above name" then
			pv.hpBar.LayoutOrder, pv.hpT.LayoutOrder, pv.nameL.LayoutOrder, pv.userL.LayoutOrder, pv.distL.LayoutOrder = 1, 2, 3, 4, 5
		else
			pv.nameL.LayoutOrder, pv.userL.LayoutOrder, pv.distL.LayoutOrder, pv.hpBar.LayoutOrder, pv.hpT.LayoutOrder = 1, 2, 3, 4, 5
		end
	end

	X.rc("TesmaEspPreview", RunService.RenderStepped, true, X.pvStep)

	------------------------------------------------------------ cleanup
	function F.extraCleanup()
		pcall(X.wcSet, false)
		pcall(X.skSet, false)
		X.rc("TesmaEspPreview", nil, false)
		if X.PV.dragConn then
			pcall(function()
				X.PV.dragConn:Disconnect()
			end)
		end
		if X.PV.gui then
			pcall(function()
				X.PV.gui:Destroy()
			end)
		end
	end

	------------------------------------------------------------ UI: Visuals
	local WCG = Tabs.Visual:AddLeftGroupbox("World Color", "palette")
	local SKG = Tabs.Visual:AddRightGroupbox("Sakura Particles", "flower")

	WCG:AddToggle("WorldColorOn", {
		Text = "World Color",
		Default = false,
		Callback = function(on)
			X.wcSet(on)
		end,
	})
	WCG:AddLabel("Color"):AddColorPicker("WorldColor", {
		Default = X.WC.color,
		Title = "World Color",
		Callback = function(c)
			X.WC.color = c
		end,
	})
	WCG:AddSlider("WorldColorStrength", {
		Text = "Strength",
		Default = X.WC.strength,
		Min = 0,
		Max = 1,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			X.WC.strength = v
		end,
	})
	WCG:AddSlider("WorldColorSat", {
		Text = "Saturation",
		Default = X.WC.sat,
		Min = -1,
		Max = 1,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			X.WC.sat = v
		end,
	})
	WCG:AddSlider("WorldColorBright", {
		Text = "Brightness",
		Default = X.WC.bright,
		Min = -0.3,
		Max = 0.3,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			X.WC.bright = v
		end,
	})
	WCG:AddCheckbox("WorldColorAmbient", {
		Text = "Tint Lighting Too",
		Default = true,
		Callback = function(v)
			X.WC.ambient = v
		end,
	})
	WCG:AddSlider("WorldColorAmbAmt", {
		Text = "Lighting Tint",
		Default = X.WC.ambAmt,
		Min = 0,
		Max = 1,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			X.WC.ambAmt = v
		end,
	})

	SKG:AddToggle("SakuraOn", {
		Text = "Sakura Particles",
		Default = false,
		Callback = function(on)
			X.skSet(on)
		end,
	})
	SKG:AddDropdown("SakuraStyle", {
		Text = "Style",
		Values = { "Photo", "Drawn" },
		Default = "Photo",
		Multi = false,
		Callback = function(arg)
			X.SK.style = arg
			for _, q in ipairs(X.SK.pool) do
				pcall(function()
					q.part:Destroy()
				end)
			end
			X.SK.pool = {}
		end,
	})
	SKG:AddSlider("SakuraCount", {
		Text = "Amount",
		Default = X.SK.count,
		Min = 5,
		Max = 120,
		Rounding = 0,
		Compact = true,
		Callback = function(v)
			X.SK.count = v
		end,
	})
	SKG:AddSlider("SakuraSize", {
		Text = "Size",
		Default = X.SK.size,
		Min = 0.3,
		Max = 3,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			X.SK.size = v
		end,
	})
	SKG:AddSlider("SakuraSpeed", {
		Text = "Fall Speed",
		Default = X.SK.speed,
		Min = 0,
		Max = 15,
		Rounding = 1,
		Compact = true,
		Callback = function(v)
			X.SK.speed = v
		end,
	})
	SKG:AddSlider("SakuraRadius", {
		Text = "Area Size",
		Default = X.SK.radius,
		Min = 15,
		Max = 120,
		Rounding = 0,
		Compact = true,
		Callback = function(v)
			X.SK.radius = v
		end,
	})
	SKG:AddSlider("SakuraSpin", {
		Text = "Spin",
		Default = X.SK.spin,
		Min = 0,
		Max = 360,
		Rounding = 0,
		Compact = true,
		Callback = function(v)
			X.SK.spin = v
		end,
	})
	SKG:AddSlider("SakuraGlow", {
		Text = "Glow",
		Default = X.SK.glow,
		Min = 0,
		Max = 1,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			X.SK.glow = v
			X.SK.ver = X.SK.ver + 1
		end,
	})
	SKG:AddLabel("Petal Color"):AddColorPicker("SakuraColor1", {
		Default = X.SK.c1,
		Title = "Petal Color",
		Callback = function(c)
			X.SK.c1 = c
			X.SK.ver = X.SK.ver + 1
		end,
	})
	SKG:AddLabel("Center Color"):AddColorPicker("SakuraColor2", {
		Default = X.SK.c2,
		Title = "Center Color",
		Callback = function(c)
			X.SK.c2 = c
			X.SK.ver = X.SK.ver + 1
		end,
	})
	SKG:AddCheckbox("SakuraRainbow", {
		Text = "Rainbow",
		Default = false,
		Callback = function(v)
			X.SK.rainbow = v
			X.SK.ver = X.SK.ver + 1
		end,
	})

	------------------------------------------------------------ UI: ESP Full
	local EF = Tabs.ESP:AddRightGroupbox("ESP Full", "box")
	EF:AddToggle("ESPFull", {
		Text = "ESP Full",
		Default = false,
		Callback = function(v)
			ESP.full = v
		end,
	}):AddColorPicker("ESPFullColor", {
		Default = ESP.fullColor,
		Title = "Fill Color",
		Callback = function(c)
			ESP.fullColor = c
		end,
	})
	EF:AddCheckbox("ESPFullFill", {
		Text = "Fill",
		Default = true,
		Callback = function(v)
			ESP.fullFill = v
		end,
	})
	EF:AddCheckbox("ESPFullLine", {
		Text = "Outline",
		Default = true,
		Callback = function(v)
			ESP.fullLine = v
		end,
	})
	EF:AddLabel("Outline Color"):AddColorPicker("ESPFullLineColor", {
		Default = ESP.fullLineColor,
		Title = "Outline Color",
		Callback = function(c)
			ESP.fullLineColor = c
		end,
	})
	EF:AddCheckbox("ESPFullWalls", {
		Text = "Through Walls",
		Default = true,
		Callback = function(v)
			ESP.fullWalls = v
		end,
	})
	EF:AddSlider("ESPFullW", {
		Text = "Width",
		Default = ESP.fullW,
		Min = 2,
		Max = 10,
		Rounding = 1,
		Compact = true,
		Callback = function(v)
			ESP.fullW = v
		end,
	})
	EF:AddSlider("ESPFullH", {
		Text = "Height",
		Default = ESP.fullH,
		Min = 3,
		Max = 20,
		Rounding = 1,
		Compact = true,
		Callback = function(v)
			ESP.fullH = v
		end,
	})
	EF:AddSlider("ESPFullSink", {
		Text = "Sink Into Ground",
		Default = ESP.fullSink,
		Min = 0,
		Max = 5,
		Rounding = 1,
		Compact = true,
		Callback = function(v)
			ESP.fullSink = v
		end,
	})
	EF:AddSlider("ESPFullTr", {
		Text = "Fill Transparency",
		Default = ESP.fullFillTr,
		Min = 0,
		Max = 1,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			ESP.fullFillTr = v
		end,
	})
	EF:AddSlider("ESPFullThick", {
		Text = "Outline Thickness",
		Default = ESP.fullLineThick,
		Min = 0.02,
		Max = 0.3,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			ESP.fullLineThick = v
		end,
	})

	------------------------------------------------------------ UI: ESP extras
	local ESPO = Tabs.ESP:AddLeftGroupbox("Outline / Avatar / Preview", "user-round")

	ESPO:AddToggle("ESPOutline", {
		Text = "Player Outline",
		Default = false,
		Callback = function(v)
			ESP.outline = v
		end,
	}):AddColorPicker("ESPOutlineColor", {
		Default = ESP.outlineColor,
		Title = "Outline Color",
		Callback = function(c)
			ESP.outlineColor = c
		end,
	})
	ESPO:AddCheckbox("ESPOutlineWalls", {
		Text = "Outline Through Walls",
		Default = true,
		Callback = function(v)
			ESP.outlineWalls = v
		end,
	})
	ESPO:AddToggle("ESPAvatar", {
		Text = "Avatar Above Players",
		Default = false,
		Callback = function(v)
			ESP.avatar = v
		end,
	})
	ESPO:AddSlider("ESPAvatarSize", {
		Text = "Avatar Size",
		Default = ESP.avatarSize,
		Min = 20,
		Max = 80,
		Rounding = 0,
		Compact = true,
		Callback = function(v)
			ESP.avatarSize = v
		end,
	})
	ESPO:AddToggle("ESPSelf", {
		Text = "ESP On Myself",
		Default = false,
		Callback = function(v)
			ESP.self = v
		end,
	})
	ESPO:AddSlider("ESPGap", {
		Text = "Name / Username Gap",
		Default = 0,
		Min = 0,
		Max = 6,
		Rounding = 0,
		Compact = true,
		Callback = function(v)
			ESP.gap = v
		end,
	})
	ESPO:AddToggle("ESPPreview", {
		Text = "ESP Preview Window",
		Default = false,
	})
end

---------------------------------------------------------------- Image Background (Main) + Image Pallet (Visuals)
do
	local imgCache = {}

	local function djb(str)
		local h = 5381
		for i = 1, #str do
			h = (h * 33 + str:byte(i)) % 4294967296
		end
		return h
	end

	-- link -> asset id the client can show (downloads the picture once, PNG / JPG only)
	local function fetchImage(url)
		url = (tostring(url or ""):gsub("^%s+", ""):gsub("%s+$", ""))
		if url == "" then
			return nil, "empty link"
		end
		if imgCache[url] then
			return imgCache[url]
		end
		if tonumber(url) then
			return "rbxassetid://" .. url
		end
		if url:match("^rbxassetid://") or url:match("^rbxasset://") then
			return url
		end
		local gca = getcustomasset or getsynasset
		if not (writefile and gca) then
			return nil, "this executor has no writefile / getcustomasset"
		end
		local data
		local req = request or http_request or (syn and syn.request) or (http and http.request)
		if req then
			pcall(function()
				local r = req({ Url = url, Method = "GET" })
				if r and (r.StatusCode == nil or r.StatusCode == 200) then
					data = r.Body
				end
			end)
		end
		if not data or #data < 64 then
			pcall(function()
				data = game:HttpGet(url)
			end)
		end
		if not data or #data < 64 then
			return nil, "could not download the picture"
		end
		local fname = "tesma_img_" .. djb(url) .. ".png"
		if not pcall(writefile, fname, data) then
			return nil, "writefile failed"
		end
		local ok, id = pcall(gca, fname)
		if ok and id and id ~= "" then
			imgCache[url] = id
			return id
		end
		return nil, "getcustomasset failed"
	end
	F.fetchImage = fetchImage

	------------------------------------------------ Image Background: picture behind the whole menu
	local BG = { url = "", opacity = 0.25, label = nil, applied = "" }
	local function bgSave()
		if F.uiSet then
			F.uiSet("bgUrl", BG.applied ~= "" and BG.applied or nil)
			F.uiSet("bgOpacity", BG.opacity)
		end
	end

	local function findBgLabel()
		if BG.label and BG.label.Parent then
			return BG.label
		end
		local sg = Library.ScreenGui
		if not sg then
			return nil
		end
		for _, d in ipairs(sg:GetDescendants()) do
			if d:IsA("ImageLabel") and d.ZIndex == 999 and d.BackgroundTransparency == 1 and d.Size == UDim2.fromScale(1, 1) then
				BG.label = d
				return d
			end
		end
		return nil
	end

	local function bgApply(id)
		local lb = findBgLabel()
		if not lb then
			return false
		end
		if id then
			lb.Image = id
			lb.ImageRectOffset = Vector2.zero
			lb.ImageRectSize = Vector2.zero
			lb.ScaleType = Enum.ScaleType.Crop
			lb.ImageTransparency = 1 - BG.opacity
			lb.Visible = true
		else
			lb.Image = ""
			lb.Visible = false
		end
		return true
	end

	local IB = Tabs.Main:AddRightGroupbox("Image Background", "image")
	IB:AddInput("ImgBgUrl", {
		Text = "Image link",
		Default = "",
		Placeholder = "https://.../picture.png",
		Callback = function(v)
			BG.url = tostring(v or "")
		end,
	})
	IB:AddButton({
		Text = "Apply Background",
		Func = function()
			task.spawn(function()
				local id, why = fetchImage(BG.url)
				if id then
					if bgApply(id) then
						BG.applied = BG.url
						bgSave()
					end
				else
				end
			end)
		end,
	})
	IB:AddButton({
		Text = "Remove Background",
		Func = function()
			bgApply(nil)
			BG.applied = ""
			bgSave()
		end,
	})
	IB:AddSlider("ImgBgOpacity", {
		Text = "Opacity",
		Default = BG.opacity,
		Min = 0.05,
		Max = 1,
		Rounding = 2,
		Compact = true,
		Callback = function(v)
			BG.opacity = v
			local lb = BG.label
			if lb and lb.Parent and lb.Visible then
				lb.ImageTransparency = 1 - v
			end
			bgSave()
		end,
	})
	IB:AddLabel("PNG or JPG link. The picture is drawn over the whole menu, lower Opacity if it hides the text.", true)

	-- used by the settings loader: put the saved link back and show it
	function F.bgRestore(url, opacity)
		if opacity then
			BG.opacity = opacity
			pcall(function()
				Options.ImgBgOpacity:SetValue(opacity)
			end)
		end
		if url and url ~= "" then
			BG.url = url
			pcall(function()
				Options.ImgBgUrl:SetValue(url)
			end)
			task.spawn(function()
				local id = fetchImage(url)
				if id and bgApply(id) then
					BG.applied = url
				end
			end)
		end
	end

	------------------------------------------------ Image Pallet: your picture on every pallet, applied the moment it appears
	local IP = { on = false, tex = nil, url = "", faces = "Top + Bottom", side = Color3.fromRGB(0, 0, 0), token = 0 }
	local FACES_TB = { Enum.NormalId.Top, Enum.NormalId.Bottom }
	local FACES_ALL = { Enum.NormalId.Top, Enum.NormalId.Bottom, Enum.NormalId.Front, Enum.NormalId.Back, Enum.NormalId.Left, Enum.NormalId.Right }
	local DECAL = "TesmaPalletImg"
	local orig = setmetatable({}, { __mode = "k" }) -- part -> what it looked like before we touched it
	local seen = setmetatable({}, { __mode = "k" }) -- toy models already handled by the per-frame fallback
	local ContentProvider = game:GetService("ContentProvider")

	local function isPallet(part)
		if not part:IsA("BasePart") then
			return false
		end
		local nm = part.Name:lower()
		local pn = part.Parent and part.Parent.Name:lower() or ""
		if not (nm:find("pallet", 1, true) or pn:find("pallet", 1, true)) then
			return false
		end
		local m = part:FindFirstAncestorOfClass("Model")
		if m and Players:GetPlayerFromCharacter(m) then
			return false
		end
		return true
	end

	local function clearDecals(part)
		for _, c in ipairs(part:GetChildren()) do
			if c.Name == DECAL then
				c:Destroy()
			end
		end
	end

	-- the whole pallet in one go: stock look hidden, sides + everything else painted solid, picture on the big faces
	local function paintPart(part)
		if not (IP.on and IP.tex) then
			return
		end
		local rec = orig[part]
		if not rec then
			rec = { color = part.Color, material = part.Material, hidden = {} }
			if part:IsA("MeshPart") then
				rec.texId = part.TextureID
			end
			orig[part] = rec
			for _, c in ipairs(part:GetChildren()) do
				if (c:IsA("Decal") or c:IsA("Texture")) and c.Name ~= DECAL then
					rec.hidden[#rec.hidden + 1] = { c, c.Transparency }
					c.Transparency = 1
				elseif c:IsA("SurfaceAppearance") then
					rec.hidden[#rec.hidden + 1] = { c, "sa" }
					c.Parent = nil
				end
			end
		end
		part.Color = IP.side
		part.Material = Enum.Material.SmoothPlastic
		if rec.texId then
			part.TextureID = ""
		end
		clearDecals(part)
		for _, face in ipairs(IP.faces == "All sides" and FACES_ALL or FACES_TB) do
			local d = Instance.new("Decal")
			d.Name = DECAL
			d.Texture = IP.tex
			d.Face = face
			d.Transparency = 0
			d.ZIndex = 10
			d.Parent = part
		end
	end

	local function restorePart(part, rec)
		clearDecals(part)
		part.Color = rec.color
		part.Material = rec.material
		if rec.texId then
			part.TextureID = rec.texId
		end
		for _, h in ipairs(rec.hidden) do
			local inst, v = h[1], h[2]
			if v == "sa" then
				inst.Parent = part
			else
				inst.Transparency = v
			end
		end
	end

	local function paintAll()
		for _, d in ipairs(Workspace:GetDescendants()) do
			if isPallet(d) then
				paintPart(d)
			end
		end
	end

	local function unpaintAll()
		for part, rec in pairs(orig) do
			if part.Parent then
				pcall(restorePart, part, rec)
			end
			orig[part] = nil
		end
		for _, d in ipairs(Workspace:GetDescendants()) do
			if d.Name == DECAL and d:IsA("Decal") then
				d:Destroy()
			end
		end
	end

	-- 1) a pallet that shows up is painted in the same frame it appears
	track(Workspace.DescendantAdded:Connect(function(d)
		if IP.on and IP.tex and d:IsA("BasePart") and isPallet(d) then
			paintPart(d)
		end
	end))

	-- 2) safety net every frame: toy folders only (a few models), so a pallet that slipped past (1) is painted before the next frame
	track(RunService.RenderStepped:Connect(function()
		if not (IP.on and IP.tex) then
			return
		end
		for _, folder in ipairs(Workspace:GetChildren()) do
			if folder:IsA("Folder") and folder.Name:sub(-13) == "SpawnedInToys" then
				for _, toy in ipairs(folder:GetChildren()) do
					if not seen[toy] and toy.Name:lower():find("pallet", 1, true) then
						seen[toy] = true
						for _, d in ipairs(toy:GetDescendants()) do
							if d:IsA("BasePart") and not orig[d] then
								paintPart(d)
							end
						end
						if toy:IsA("BasePart") and not orig[toy] then
							paintPart(toy)
						end
					end
				end
			end
		end
	end))

	-- keep the picture in the client's image cache so decals show it with no loading gap
	local keep
	local function preload(id)
		pcall(function()
			if keep then
				keep:Destroy()
			end
			keep = Instance.new("Decal")
			keep.Texture = id
			keep.Parent = espFolder
			ContentProvider:PreloadAsync({ keep })
		end)
	end

	local function ipLoad(thenPaint)
		task.spawn(function()
			local id, why = fetchImage(IP.url)
			if id then
				IP.tex = id
				preload(id)
				if thenPaint and IP.on then
					paintAll()
				end
			else
			end
		end)
	end

	local IPG = Tabs.Visual:AddRightGroupbox("Image Pallet", "image")
	IPG:AddToggle("ImgPalletOn", {
		Text = "Image Pallet",
		Default = false,
		Callback = function(v)
			IP.on = v
			if v then
				if IP.tex then
					paintAll()
				elseif IP.url ~= "" then
					ipLoad(true)
				end
			else
				unpaintAll()
			end
		end,
	})
	IPG:AddInput("ImgPalletUrl", {
		Text = "Image link",
		Default = "",
		Placeholder = "https://.../picture.png",
		Callback = function(v)
			v = tostring(v or "")
			if v == IP.url then
				return
			end
			IP.url = v
			-- debounced: typing and config loading both end up here, only the last value is fetched
			IP.token = IP.token + 1
			local t = IP.token
			task.delay(0.6, function()
				if t == IP.token and IP.url ~= "" then
					IP.tex = nil
					ipLoad(true)
				end
			end)
		end,
	})
	IPG:AddButton({
		Text = "Apply Image",
		Func = function()
			IP.tex = nil
			ipLoad(true)
		end,
	})
	IPG:AddLabel("Side Color"):AddColorPicker("ImgPalletSide", {
		Default = IP.side,
		Title = "Pallet Side Color",
		Callback = function(c)
			IP.side = c
			if IP.on and IP.tex then
				for part in pairs(orig) do
					if part.Parent then
						part.Color = c
					end
				end
			end
		end,
	})
	IPG:AddDropdown("ImgPalletFaces", {
		Text = "Picture Faces",
		Values = { "Top + Bottom", "All sides" },
		Default = 1,
		Multi = false,
		Callback = function(v)
			IP.faces = v
			if IP.on and IP.tex then
				paintAll()
			end
		end,
	})
	IPG:AddLabel("PNG or JPG link. The picture is on the two big faces, everything else on the pallet is painted Side Color. It is saved in your configs.", true)

	function F.imgCleanup()
		pcall(unpaintAll)
		pcall(bgApply, nil)
	end
end

-- Ported from Fosfor-Visuals (MIT License) https://github.com/qwett943/Fosfor-Visuals
-- ================================================================
-- Ported modules (from Tesma-Visuals, MIT): crosshair, grab line skins, coin style, item target, ocean + ocean walk, 5 shaders
-- Only the features are ported; no Tesma window, no Tesma branding.
-- ================================================================
do
local tNotify = notify
local function portedMain()
	local TweenService = game:GetService("TweenService")
	local UserInputService = game:GetService("UserInputService")
	local RunService = game:GetService("RunService")
	local Players = game:GetService("Players")
	local Lighting = game:GetService("Lighting")

	local player = Players.LocalPlayer
	local playerGui = player:WaitForChild("PlayerGui")
	pcall(function()
		for _, n in ipairs({ "TesmaGui", "TesmaConfirmGui" }) do
			local o = playerGui:FindFirstChild(n)
			if o then
				o:Destroy()
			end
		end
	end)
	local savedLighting = nil
	pcall(function()
		savedLighting = {
			ClockTime = Lighting.ClockTime,
			Ambient = Lighting.Ambient,
			OutdoorAmbient = Lighting.OutdoorAmbient,
		}
	end)
	-- full-screen holder for the HUD pieces of the modules (crosshair, PVP hud, target frames ...)
	local gui = Instance.new("ScreenGui")
	gui.Name = "TesmaGui"
	gui.ResetOnSpawn = false
	gui.IgnoreGuiInset = true
	gui.DisplayOrder = 10
	gui.Parent = playerGui

	-- УТИЛИТЫ
	-- ============================================================
	local function clamp(value, minValue, maxValue)
		return math.min(maxValue, math.max(minValue, value))
	end

	local function trim(text)
		return (string.gsub(tostring(text or ""), "^%s*(.-)%s*$", "%1"))
	end

	local function formatTime(sec)
		sec = math.floor(sec or 0)
		local h = math.floor(sec / 3600)
		local m = math.floor((sec % 3600) / 60)
		local s = sec % 60
		return string.format("%d:%02d:%02d", h, m, s)
	end


	-- ============================================================
	-- МОДУЛЬ: ОКРУЖЕНИЕ ФУНКЦИЙ
	-- ============================================================
	local function getFeatureEnvironment()
		local ok, env = pcall(function()
			if typeof(getgenv) == "function" then
				return getgenv()
			end
			return nil
		end)
		if ok and type(env) == "table" then
			return env
		end
		if type(shared) == "table" then
			return shared
		end
		return _G
	end

	local FeatureEnv = getFeatureEnvironment()

	local defaultFeatures = {
		ESP_FOV = 70,
		Fullbright = false,
		AntiAFK = false,
		FPSUnlocker = false,
	}

	for key, value in pairs(defaultFeatures) do
		pcall(function()
			if FeatureEnv["Tesma_" .. key] == nil then
				FeatureEnv["Tesma_" .. key] = value
			end
		end)
	end

	local function getFeature(key)
		local value
		pcall(function()
			value = FeatureEnv["Tesma_" .. key]
		end)
		return value
	end

	local function setFeature(key, value)
		pcall(function()
			FeatureEnv["Tesma_" .. key] = value
		end)
	end

	local featureOrder = {
		"ESP_FOV",
		"Fullbright", "AntiAFK", "FPSUnlocker",
	}

	-- ============================================================
	-- МОДУЛЬ: ЛОКАЛЬНЫЕ НАСТРОЙКИ UI
	-- ============================================================
	local settings = {
		Theme = "Тёмная",
		WindowTransparency = 0.25,
		Sounds = true,
		Animations = true,
	}

	-- ============================================================
	-- МЕНЕДЖЕР ЗВУКОВ
	-- ============================================================
	local SoundService = game:GetService("SoundService")

	local SOUNDS = {
		-- ПИСКАЩИЙ НАЙДЕН: success пищал на каждом уведомлении. Не включать
		-- (или заменить id на другой, если звук успеха всё же нужен)
		-- success  = "rbxassetid://138081500",
		notify   = "rbxassetid://5273899897",
		click    = "rbxassetid://6895079853",
		toggle   = "rbxassetid://3398620867",
		error    = "rbxassetid://7128958209",
	}

	local bootClock = os.clock()

	local function playSound(kind, volume)
		if not settings.Sounds then return end
		-- тишина при загрузке: первые секунды после запуска скрипта ничего не пищит
		if os.clock() - bootClock < 3 then return end
		local id = SOUNDS[kind]
		if not id then return end
		task.spawn(function()
			local s = Instance.new("Sound")
			s.SoundId = id
			s.Volume = volume or 0.5
			s:SetAttribute("TesmaSFX", true)
			s.Parent = SoundService
			s.PlaybackSpeed = 1
			s:Play()
			s.Ended:Connect(function() s:Destroy() end)
			task.delay(3, function() if s then s:Destroy() end end)
		end)
	end


	-- ============================================================
	-- МОДУЛЬ: АНИМАЦИИ
	-- ============================================================
	local Animations = {}

	function Animations.tween(object, properties, duration)
		if not object then
			return nil
		end
		local actualDuration = duration or 0.25
		if not settings.Animations then
			actualDuration = 0
		end
		if actualDuration <= 0 then
			pcall(function()
				for propertyName, value in pairs(properties) do
					object[propertyName] = value
				end
			end)
			return nil
		end
		local ok, tweenObject = pcall(function()
			return TweenService:Create(
				object,
				TweenInfo.new(actualDuration, Enum.EasingStyle.Quart, Enum.EasingDirection.Out),
				properties
			)
		end)
		if ok and tweenObject then
			tweenObject:Play()
			return tweenObject
		end
		pcall(function()
			for propertyName, value in pairs(properties) do
				object[propertyName] = value
			end
		end)
		return nil
	end

	function Animations.tweenCompleted(object, properties, duration, callback)
		local tweenObject = Animations.tween(object, properties, duration)
		if tweenObject then
			tweenObject.Completed:Connect(function()
				if callback then callback() end
			end)
		else
			if callback then callback() end
		end
		return tweenObject
	end

	-- ============================================================
	-- МОДУЛЬ: ТЕМА ОФОРМЛЕНИЯ
	-- ============================================================
	local themed = {
		bg = {}, panel = {}, element = {}, text = {}, sub = {},
		stroke = {}, star = {}, consoleBg = {}, accent = {},
		scrollbar = {}, gradient = {}, particle = {},
		logoStar = {}, logoStarGlow = {}, closeCross = {},
	}

	local function addThemed(kind, object)
		if themed[kind] and object then
			table.insert(themed[kind], object)
		end
	end


	local function buildPalette(isLight)
		if isLight then
			return {
				bg = Color3.fromRGB(232, 232, 238),
				panel = Color3.fromRGB(251, 251, 253),
				element = Color3.fromRGB(228, 228, 235),
				text = Color3.fromRGB(10, 10, 14),
				sub = Color3.fromRGB(78, 78, 90),
				dim = Color3.fromRGB(132, 132, 142),
				stroke = Color3.fromRGB(22, 22, 28),
				star = Color3.fromRGB(70, 70, 80),
				consoleBG = Color3.fromRGB(18, 18, 24),
				consoleText = Color3.fromRGB(240, 240, 246),
				gradientTop = Color3.fromRGB(255, 255, 255),
				gradientBottom = Color3.fromRGB(226, 226, 234),
				particle = Color3.fromRGB(40, 40, 50),
				logoStar = Color3.fromRGB(40, 40, 55),
				closeCross = Color3.fromRGB(10, 10, 14),
				closeCrossHover = Color3.fromRGB(255, 59, 48),
				accent = Color3.fromRGB(175, 82, 222),
			}
		else
			return {
				bg = Color3.fromRGB(10, 10, 14),
				panel = Color3.fromRGB(28, 28, 34),
				element = Color3.fromRGB(46, 46, 56),
				text = Color3.fromRGB(255, 255, 255),
				sub = Color3.fromRGB(220, 220, 230),
				dim = Color3.fromRGB(150, 150, 162),
				stroke = Color3.fromRGB(255, 255, 255),
				star = Color3.fromRGB(255, 255, 255),
				consoleBG = Color3.fromRGB(12, 12, 17),
				consoleText = Color3.fromRGB(240, 240, 248),
				gradientTop = Color3.fromRGB(48, 48, 60),
				gradientBottom = Color3.fromRGB(17, 17, 23),
				particle = Color3.fromRGB(255, 255, 255),
				logoStar = Color3.fromRGB(255, 255, 255),
				closeCross = Color3.fromRGB(255, 255, 255),
				closeCrossHover = Color3.fromRGB(255, 69, 58),
				accent = Color3.fromRGB(191, 90, 242),
			}
		end
	end

	local function getPalette(themeName)
		return buildPalette(themeName == "Светлая")
	end

	local currentPalette = getPalette(settings.Theme)

	-- ============================================================
	-- МОДУЛЬ: UI-ФАБРИКА
	-- ============================================================
	local UI = {}


	function UI.corner(parent, radius)
		local corner = Instance.new("UICorner")
		corner.CornerRadius = UDim.new(0, radius or 20)
		corner.Parent = parent
		return corner
	end

	function UI.stroke(parent, transparency, thickness)
		local stroke = Instance.new("UIStroke")
		stroke.Color = currentPalette.stroke
		stroke.Thickness = thickness or 1
		stroke.Transparency = transparency or 0.72
		stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
		stroke.Parent = parent
		addThemed("stroke", stroke)
		return stroke
	end

	function UI.gradient(parent, rotation)
		local gradient = Instance.new("UIGradient")
		gradient.Rotation = rotation or 90
		gradient.Color = ColorSequence.new(currentPalette.gradientTop, currentPalette.gradientBottom)
		gradient.Parent = parent
		addThemed("gradient", gradient)
		return gradient
	end

	-- жидкое стекло: тонкий белый блик сверху, ползет вниз и растворяется.
	-- ложится ПОД контент (ZIndex 1), поверх фона; input не перехватывает
	function UI.sheen(parent, strength)
		local sheen = Instance.new("Frame")
		sheen.Name = "GlassSheen"
		sheen.Size = UDim2.fromScale(1, 1)
		sheen.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
		sheen.BackgroundTransparency = 0
		sheen.BorderSizePixel = 0
		sheen.Active = false
		sheen.ZIndex = 1
		sheen.Parent = parent
		local s = strength or 0.1
		local glassGradient = Instance.new("UIGradient")
		glassGradient.Rotation = 90
		glassGradient.Color = ColorSequence.new(Color3.fromRGB(255, 255, 255), Color3.fromRGB(255, 255, 255))
		glassGradient.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, math.clamp(1 - (s + 0.06), 0, 1)),
			NumberSequenceKeypoint.new(0.22, math.clamp(1 - s * 0.45, 0, 1)),
			NumberSequenceKeypoint.new(0.55, math.clamp(1 - s * 0.12, 0, 1)),
			NumberSequenceKeypoint.new(1, 1),
		})
		glassGradient.Parent = sheen
		return sheen
	end

	function UI.padding(parent, left, right, top, bottom)
		local padding = Instance.new("UIPadding")
		padding.PaddingLeft = UDim.new(0, left or 0)
		padding.PaddingRight = UDim.new(0, right or 0)
		padding.PaddingTop = UDim.new(0, top or 0)
		padding.PaddingBottom = UDim.new(0, bottom or 0)
		padding.Parent = parent
		return padding
	end

	function UI.button(props)
		props = props or {}
		local button = Instance.new("TextButton")
		button.Name = props.Name or "Button"
		button.Size = props.Size or UDim2.fromOffset(100, 30)
		button.Position = props.Position or UDim2.new()
		button.BackgroundColor3 = props.BackgroundColor3 or currentPalette.element
		button.BackgroundTransparency = props.BackgroundTransparency or 0.28
		button.BorderSizePixel = 0
		button.Text = props.Text or ""
		button.Font = props.Font or Enum.Font.Gotham
		button.TextSize = props.TextSize or 14
		button.TextColor3 = props.TextColor3 or currentPalette.text
		button.TextXAlignment = props.TextXAlignment or Enum.TextXAlignment.Center
		button.TextYAlignment = props.TextYAlignment or Enum.TextYAlignment.Center
		button.TextWrapped = props.TextWrapped == true
		button.AutoButtonColor = false
		button.Active = props.Active == nil and true or props.Active
		button.ZIndex = props.ZIndex or 1
		if props.Parent then
			button.Parent = props.Parent
		end
		UI.corner(button, props.Corner or 16)
		if props.Stroke ~= false then
			UI.stroke(button, props.StrokeTransparency or 0.6, props.StrokeThickness or 1)
		end
		if props.PaddingLeft or props.PaddingRight or props.PaddingTop or props.PaddingBottom then
			UI.padding(button, props.PaddingLeft or 0, props.PaddingRight or 0, props.PaddingTop or 0, props.PaddingBottom or 0)
		end
		if props.ThemeBackground and themed[props.ThemeBackground] then
			addThemed(props.ThemeBackground, button)
		end
		if props.ThemeText and themed[props.ThemeText] then
			addThemed(props.ThemeText, button)
		end
		return button
	end

	function UI.basicHover(object, baseTransparency, hoverTransparency, baseStrokeTransparency, hoverStrokeTransparency)
		local stroke = object:FindFirstChildOfClass("UIStroke")
		local padding = object:FindFirstChildOfClass("UIPadding")
		local baseBg = baseTransparency or object.BackgroundTransparency
		local hoverBg = hoverTransparency or math.max(0, baseBg - 0.1)
		local baseStroke = stroke and stroke.Transparency or (baseStrokeTransparency or 0.6)
		local hoverStroke = hoverStrokeTransparency or 0.1
		local basePaddingLeft = padding and padding.PaddingLeft.Offset or 0
		object.MouseEnter:Connect(function()
			Animations.tween(object, {BackgroundTransparency = hoverBg}, 0.18)
			if stroke then Animations.tween(stroke, {Transparency = hoverStroke}, 0.18) end
			if padding then Animations.tween(padding, {PaddingLeft = UDim.new(0, basePaddingLeft + 3)}, 0.18) end
		end)
		object.MouseLeave:Connect(function()
			Animations.tween(object, {BackgroundTransparency = baseBg}, 0.22)
			if stroke then Animations.tween(stroke, {Transparency = baseStroke}, 0.22) end
			if padding then Animations.tween(padding, {PaddingLeft = UDim.new(0, basePaddingLeft)}, 0.22) end
		end)
	end

	-- бегущая строка: если название не влезает — плавно прокручивается туда-обратно
	function UI.scrollingLabel(button, themeKind)
		if not button then return end
		local text = button.Text
		button.Text = ""
		button.ClipsDescendants = true
		local label = Instance.new("TextLabel")
		label.Name = "ScrollText"
		label.BackgroundTransparency = 1
		label.Font = button.Font
		label.TextSize = button.TextSize
		label.TextColor3 = button.TextColor3
		label.TextXAlignment = Enum.TextXAlignment.Left
		label.TextYAlignment = Enum.TextYAlignment.Center
		label.Text = text
		label.Size = UDim2.new(1, 0, 1, 0)
		label.Active = false
		label.Parent = button
		if themeKind and themed[themeKind] then
			addThemed(themeKind, label)
		end
		task.spawn(function()
			task.wait()
			if not button.Parent then return end
			local avail = button.AbsoluteSize.X
			local textW = label.TextBounds.X
			if textW <= avail then return end
			local overflow = textW - avail + 10
			label.Size = UDim2.new(0, textW, 1, 0)
			local forward = true
			while button and button.Parent do
				local duration = math.clamp(overflow / 28, 0.6, 5)
				local target = forward and -overflow or 0
				local tween = Animations.tween(label, {Position = UDim2.new(0, target, 0, 0)}, duration)
				if tween and tween.Completed then
					tween.Completed:Wait()
				else
					task.wait(duration)
				end
				if not button.Parent then break end
				task.wait(0.8)
				forward = not forward
			end
		end)
		return label
	end

	function UI.invertHover(button, mode, baseTransparency)
		local stroke = button:FindFirstChildOfClass("UIStroke")
		local padding = button:FindFirstChildOfClass("UIPadding")
		local baseBg = baseTransparency or button.BackgroundTransparency
		local basePaddingLeft = padding and padding.PaddingLeft.Offset or 0
		button.MouseEnter:Connect(function()
			local backgroundColor, textColor
			if mode == "accent" then
				backgroundColor = currentPalette.bg
				textColor = currentPalette.text
			else
				backgroundColor = currentPalette.text
				textColor = currentPalette.bg
			end
			Animations.tween(button, {BackgroundColor3 = backgroundColor, TextColor3 = textColor, BackgroundTransparency = 0}, 0.18)
			if stroke then Animations.tween(stroke, {Transparency = 0}, 0.18) end
			if padding then Animations.tween(padding, {PaddingLeft = UDim.new(0, basePaddingLeft + 3)}, 0.18) end
		end)
		button.MouseLeave:Connect(function()
			local backgroundColor, textColor
			if mode == "accent" then
				backgroundColor = currentPalette.text
				textColor = currentPalette.bg
			else
				backgroundColor = currentPalette.element
				textColor = currentPalette.text
			end
			Animations.tween(button, {BackgroundColor3 = backgroundColor, TextColor3 = textColor, BackgroundTransparency = baseBg}, 0.22)
			if stroke then Animations.tween(stroke, {Transparency = 0.35}, 0.22) end
			if padding then Animations.tween(padding, {PaddingLeft = UDim.new(0, basePaddingLeft)}, 0.22) end
		end)
	end

	function UI.focusFX(textBox)
		local stroke = textBox:FindFirstChildOfClass("UIStroke")
		textBox.Focused:Connect(function()
			if stroke then Animations.tween(stroke, {Transparency = 0}, 0.18) end
		end)
		textBox.FocusLost:Connect(function()
			if stroke then Animations.tween(stroke, {Transparency = 0.65}, 0.2) end
		end)
	end

	function UI.row(parent, order, height)
		local row = Instance.new("Frame")
		row.Name = "Row"
		row.Size = UDim2.new(1, 0, 0, height or 38)
		row.BackgroundColor3 = currentPalette.element
		row.BackgroundTransparency = 0.3
		row.BorderSizePixel = 0
		row.LayoutOrder = order or 1
		row.Parent = parent
		addThemed("element", row)
		UI.corner(row, 16)
		UI.stroke(row, 0.82, 1)
		return row
	end

	local toggles = {}
	local themeButtons = {}
	local updateThemeButtons

	function UI.createScrollArea(page)
		local scroll = Instance.new("ScrollingFrame")
		scroll.Name = "ScrollArea"
		scroll.Size = UDim2.fromScale(1, 1)
		scroll.BackgroundTransparency = 1
		scroll.BorderSizePixel = 0
		scroll.ScrollBarThickness = 2
		scroll.ScrollBarImageColor3 = currentPalette.stroke
		scroll.ScrollBarImageTransparency = 0.45
		scroll.CanvasSize = UDim2.new(0, 0, 0, 0)
		scroll.Parent = page
		addThemed("scrollbar", scroll)
		local container = Instance.new("Frame")
		container.Name = "Container"
		container.Size = UDim2.new(1, 0, 0, 0)
		container.AutomaticSize = Enum.AutomaticSize.Y
		container.BackgroundTransparency = 1
		container.Parent = scroll
		local layout = Instance.new("UIListLayout")
		layout.Padding = UDim.new(0, 8)
		layout.SortOrder = Enum.SortOrder.LayoutOrder
		layout.Parent = container
		UI.padding(container, 12, 12, 12, 10)
		local function updateCanvas()
			scroll.CanvasSize = UDim2.new(0, 0, 0, layout.AbsoluteContentSize.Y + 10)
		end
		layout:GetPropertyChangedSignal("AbsoluteContentSize"):Connect(updateCanvas)
		updateCanvas()
		return container
	end

	function UI.createToggle(parent, labelText, defaultValue, callback, order)
		local row = UI.row(parent, order, 38)
		UI.basicHover(row, 0.1, 0.08, 0.75, 0.25)
		UI.scrollingLabel(UI.button({
			Name = "Label", Parent = row,
			Size = UDim2.new(1, -96, 1, 0), Position = UDim2.new(0, 14, 0, 0),
			BackgroundTransparency = 1, Stroke = false, Text = labelText,
			TextXAlignment = Enum.TextXAlignment.Left, TextSize = 14,
			Active = false, ThemeText = "text", Font = Enum.Font.Gotham,
		}), "text")
		local toggleButton = UI.button({
			Name = "Toggle", Parent = row,
			Size = UDim2.fromOffset(54, 24), Position = UDim2.new(1, -68, 0.5, -12),
			BackgroundColor3 = currentPalette.element, BackgroundTransparency = 0.1,
			Text = "", Corner = 12, StrokeTransparency = 0.35,
		})
		local knob = Instance.new("Frame")
		knob.Name = "Knob"
		knob.Size = UDim2.fromOffset(18, 18)
		knob.AnchorPoint = Vector2.new(0.5, 0.5)
		knob.Position = UDim2.new(0, 14, 0.5, 0)
		knob.BackgroundColor3 = currentPalette.sub
		knob.BorderSizePixel = 0
		knob.Parent = toggleButton
		UI.corner(knob, 9)
		local data = { state = defaultValue }
		data.row = row
		local function updateVisual()
			if data.state then
				Animations.tween(toggleButton, {BackgroundColor3 = currentPalette.text, BackgroundTransparency = 0}, 0.2)
				Animations.tween(knob, {Position = UDim2.new(1, -14, 0.5, 0), BackgroundColor3 = currentPalette.bg}, 0.2)
			else
				Animations.tween(toggleButton, {BackgroundColor3 = currentPalette.element, BackgroundTransparency = 0.1}, 0.2)
				Animations.tween(knob, {Position = UDim2.new(0, 14, 0.5, 0), BackgroundColor3 = currentPalette.sub}, 0.2)
			end
		end
		data.update = updateVisual
		toggleButton.MouseButton1Click:Connect(function()
			data.state = not data.state
			updateVisual()
			playSound("toggle")
			if callback then callback(data.state) end
		end)
		updateVisual()
		table.insert(toggles, data)
		return data
	end

	function UI.createBWToggle(parent, labelText, defaultValue, callback, order)
		local row = UI.row(parent, order, 38)
		UI.basicHover(row, 0.1, 0.08, 0.75, 0.25)
		UI.scrollingLabel(UI.button({
			Name = "Label", Parent = row,
			Size = UDim2.new(1, -96, 1, 0), Position = UDim2.new(0, 14, 0, 0),
			BackgroundTransparency = 1, Stroke = false, Text = labelText,
			TextXAlignment = Enum.TextXAlignment.Left, TextSize = 14,
			Active = false, ThemeText = "text", Font = Enum.Font.Gotham,
		}), "text")
		local toggleButton = UI.button({
			Name = "Toggle", Parent = row,
			Size = UDim2.fromOffset(54, 24), Position = UDim2.new(1, -68, 0.5, -12),
			BackgroundColor3 = Color3.fromRGB(40, 40, 40), BackgroundTransparency = 0,
			Text = "", Corner = 12, StrokeTransparency = 0.3,
		})
		local knob = Instance.new("Frame")
		knob.Name = "Knob"
		knob.Size = UDim2.fromOffset(18, 18)
		knob.AnchorPoint = Vector2.new(0.5, 0.5)
		knob.Position = UDim2.new(0, 14, 0.5, 0)
		knob.BackgroundColor3 = Color3.fromRGB(200, 200, 200)
		knob.BorderSizePixel = 0
		knob.Parent = toggleButton
		UI.corner(knob, 9)
		local data = { state = defaultValue }
		local function updateVisual()
			if data.state then
				Animations.tween(toggleButton, {BackgroundColor3 = Color3.fromRGB(255, 255, 255), BackgroundTransparency = 0}, 0.2)
				Animations.tween(knob, {Position = UDim2.new(1, -14, 0.5, 0), BackgroundColor3 = Color3.fromRGB(20, 20, 20)}, 0.2)
			else
				Animations.tween(toggleButton, {BackgroundColor3 = Color3.fromRGB(40, 40, 40), BackgroundTransparency = 0}, 0.2)
				Animations.tween(knob, {Position = UDim2.new(0, 14, 0.5, 0), BackgroundColor3 = Color3.fromRGB(200, 200, 200)}, 0.2)
			end
		end
		data.update = updateVisual
		toggleButton.MouseButton1Click:Connect(function()
			data.state = not data.state
			updateVisual()
			playSound("toggle")
			if callback then callback(data.state) end
		end)
		updateVisual()
		table.insert(toggles, data)
		return data
	end

	function UI.createSlider(parent, props)
		props = props or {}
		local minValue = props.Min or 0
		local maxValue = props.Max or 100
		local value = clamp(props.Value or minValue, minValue, maxValue)
		local row = UI.row(parent, props.Order, 52)
		UI.basicHover(row, 0.1, 0.08, 0.75, 0.3)
		local label = UI.button({
			Name = "SliderLabel", Parent = row,
			Size = UDim2.new(1, -28, 0, 18), Position = UDim2.new(0, 14, 0, 6),
			BackgroundTransparency = 1, Stroke = false,
			Text = props.Label .. ": " .. math.floor(value + 0.5),
			TextXAlignment = Enum.TextXAlignment.Left, TextSize = 13,
			Active = false, ThemeText = "text", Font = Enum.Font.Gotham,
		})
		local track = UI.button({
			Name = "SliderTrack", Parent = row,
			Size = UDim2.new(1, -28, 0, 8), Position = UDim2.new(0, 14, 1, -22),
			BackgroundColor3 = currentPalette.element, BackgroundTransparency = 0.05,
			Text = "", Corner = 8, StrokeTransparency = 0.55, ThemeBackground = "element",
		})
		local fill = Instance.new("Frame")
		fill.Name = "Fill"
		fill.Size = UDim2.new(0, 0, 1, 0)
		fill.BackgroundColor3 = currentPalette.text
		fill.BorderSizePixel = 0
		fill.Parent = track
		addThemed("accent", fill)
		UI.corner(fill, 8)
		local knob = Instance.new("Frame")
		knob.Name = "Knob"
		knob.Size = UDim2.fromOffset(14, 14)
		knob.AnchorPoint = Vector2.new(0.5, 0.5)
		knob.Position = UDim2.new(0, 0, 0.5, 0)
		knob.BackgroundColor3 = currentPalette.text
		knob.BorderSizePixel = 0
		knob.Parent = track
		addThemed("accent", knob)
		UI.corner(knob, 7)
		local function updateVisual(newValue)
			value = clamp(newValue, minValue, maxValue)
			local ratio = 0
			if maxValue > minValue then
				ratio = (value - minValue) / (maxValue - minValue)
			end
			fill.Size = UDim2.new(ratio, 0, 1, 0)
			knob.Position = UDim2.new(ratio, 0, 0.5, 0)
			label.Text = props.Label .. ": " .. math.floor(value + 0.5)
		end
		local dragging = false
		local function setFromX(x)
			if not track or not track.Parent then return end
			local trackX = track.AbsolutePosition.X
			local trackWidth = track.AbsoluteSize.X
			if trackWidth <= 0 then return end
			local ratio = clamp((x - trackX) / trackWidth, 0, 1)
			local newValue = minValue + ratio * (maxValue - minValue)
			updateVisual(newValue)
			if props.Callback then props.Callback(newValue) end
		end
		track.InputBegan:Connect(function(input)
			if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
				dragging = true
				setFromX(input.Position.X)
			end
		end)
		UserInputService.InputChanged:Connect(function(input)
			if dragging then
				if input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch then
					setFromX(input.Position.X)
				end
			end
		end)
		UserInputService.InputEnded:Connect(function(input)
			if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
				dragging = false
			end
		end)
		updateVisual(value)
		local ret = { row = row }
		ret.set = function(newValue)
			updateVisual(newValue)
			if props.Callback then props.Callback(newValue) end
		end
		return ret
	end

	-- ============================================================
	-- ===== forward state (same names the modules expect) =====
	local main = nil
	local island = nil
	local islandLabel = nil
	local pages = {}
	local uiOpen = false
	local switchTab, updateNavStyles, updateAllToggles, applyTheme, setTheme
	local addConsoleLine, clearConsole, setWindowTransparency, addRecent, updateRecent, showIsland, hideIsland
	-- the ported modules stay quiet: no toasts for grabs, toggles and the like (errors still go to the console)
	local function notify(msg) end
	local function log(text, kind) end

	-- Lib: общие хелперы (IIFE, 1 локал)
	-- ============================================================
	local Lib = (function()
		local lib = {}
		function lib.cam() return workspace.CurrentCamera end
		function lib.rootOf(c) return c and c:FindFirstChild("HumanoidRootPart") end
		function lib.headOf(c) return c and c:FindFirstChild("Head") end
		function lib.charsSet()
			local set = {}
			for _, plr in ipairs(Players:GetPlayers()) do
				if plr.Character then set[plr.Character] = true end
			end
			return set
		end
		function lib.inAnyCharacter(inst, chars)
			local node = inst
			while node and node ~= workspace do
				if chars[node] then return true end
				node = node.Parent
			end
			return false
		end
		function lib.cheapRootOf(inst, chars)
			local node = inst.Parent
			local best = nil
			local depth = 0
			while node and node ~= workspace and depth < 10 do
				if chars[node] then return nil end
				best = node
				if node:IsA("Model") then
					local parent = node.Parent
					if parent == workspace or (parent and parent.Parent == workspace) then break end
				end
				node = node.Parent
				depth = depth + 1
			end
			if best and chars[best] then return nil end
			return best
		end
		lib.TOY_IDS = {
			"PalletLightBrown","BallSnowball","BombBalloon","BombDarkMatter","BombMissile",
			"ArmChairBlue","ArmChairBrownGray","ArmChairDarkGray","ArmChairLightBrownGray","ArmChairPink","ArmChairWhite",
			"BathroomShower","BathroomSink","BedBlanketBlue","BedFramedOrange","BedFuton",
			"ChildrensChair","ChildrensCouch","ChildrensDesk","ChildrensShelf","ChildrensTable","ChildrensTableBench","ChildrensTableBenchSmall",
			"ClockAlarm","ComputerLaptopOld","CouchBlue","CouchBrownGray","CouchDarkGray","CouchLightBrownGray","CouchPink","CouchWhite",
			"CounterCorner","CounterSink","CounterStraight",
			"FactoryBench","FactoryCabinet","FactoryChair","FactoryCouch","FactoryDesk","FactoryDeskMini","FactoryLight","FactoryShelf","FactoryTable",
			"FanElectricLittle","FanPaper","FridgeBlack","FutureAngularDesk","JukeboxBlue","JukeboxOrange",
			"JapaneseBanner","JapaneseBench","JapaneseChair","JapaneseCouch","JapaneseDeskMini","JapaneseDresser","JapaneseLantern","JapaneseShelf","JapaneseTable",
			"LadderLightBrown","LightLampGray","MachineWasher","NormalBench","NormalDesk","NormalCabinet","NormalShelves",
			"OvenBlack","OvenDarkGray","OvenLightGray","OvenMicrowaveWhite","OvenRusty",
			"PlantPottedBonsai","PlantPottedCactus","PlantPottedTree","PlantPottedTreeChristmas","RedGateGong",
			"SpookyBench","SpookyCabinet","SpookyChair","SpookyCouch","SpookyDesk","SpookyStool","SpookyShelf","SpookyTable",
			"TableLunchTable","TableSmallLabTable","TableWoodFourLegsBrown","TableWoodTwoLegs",
			"TelevisionFlatscreen","TelevisionGray","ToiletGold","ToiletWhite",
			"Airhorn","Boombox","BubbleBlower","BucketPaint","Campfire","CreatureBlobman","CreatureRobot","DiscoColorBall",
			"FireExtinguisher","FireworkSmokeBomb","FireworkMissile","FireworkSparkler","FloatingIsland",
			"FlyingToyHelicopter","FlyingToyPlane","FlyingToyUfo","FoodHotSauce",
			"InstrumentBrassBugle","InstrumentBrassTrumpet","InstrumentBrassVuvuzela","InstrumentDrumBongos","InstrumentDrumSnare",
			"InstrumentGuitarAcoustic","InstrumentGuitarBanjo","InstrumentGuitarLyre","InstrumentGuitarUkulele","InstrumentGuitarViolin",
			"InstrumentPianoKeyboard","InstrumentPianoMelodica","InstrumentVoiceMicrophone","InstrumentWoodwindOcarina","InstrumentWoodwindSaxophone",
			"MidiMaker","MusicKeyboard","NinjaKatana","NinjaKunai","NinjaShuriken","NpcRobloxianMascot","PaperPlane",
			"PetSnowman","PetTurkeyLeg","PlayhouseGingerbread","PresentBig","PresentSmall","SantaSleigh","SoundWaveMaker","SprayCanWD",
			"ToolCleaver","ToolDiggingForkRusty","ToolPencil","ToolPickaxe","TractorGreen","TractorOrange","TractorRed","YouDecoy","YouLittle",
			"AnvilGray","BallBasketball","BellBig","BellSmall","BookNormal","BookManyPages","BoxCrateWood","DiceBig","DiceSmall",
			"DrawerLightBrown","FlagUnitedStatesOfAmerica","FoodPlate","GlassBoxGray","HayBale",
			"MineralDiamond","MineralCrystalPink","MineralIngotGold","PoopPile","PoopPileSparkle","RollerGrayPurple","Snowflake","TeapotUtah",
			"TetracubeI","TetracubeJ","TetracubeL","TetracubeO","TetracubeS","TetracubeT","TetracubeZ",
			"ToyAnimalBear","ToyAnimalDuck","ToyAnimalFrog","ToyAnimalTiger","ToyAnimalUnicorn","YouFigurine",
			"BallMagicLight","LightLampDeskLampBent","SpotlightBlue","SpotlightCyan","SpotlightCyanBlue","SpotlightCyanGreen",
			"SpotlightGreen","SpotlightMagenta","SpotlightRed","SpotlightWhite","SpotlightYellow","SpotlightYellowGreen","SpotlightYellowRed",
			"SpookyCandle1","SpookyCandle3","SpookyCandle5",
			"CupMugBrown","CupMugWhite","FoodBanana","FoodBread","FoodBroccoli","FoodCakePink","FoodCoconut","FoodDippyEgg",
			"FoodDonut","FoodFrenchFries","FoodHamburger","FoodHotdog","FoodMayonnaise","FoodMeatStick","FoodMushroomPoison",
			"FoodPizzaCheese","FoodPizzaPepperoni",
		}
		lib.TOY_SET = {}
		lib.TOY_LOWER = {}
		for _, id in ipairs(lib.TOY_IDS) do
			lib.TOY_SET[id] = true
			lib.TOY_LOWER[string.lower(id)] = true
		end
		function lib.collectPalletPartsTop()
			local result = {}
			pcall(function()
				local chars = lib.charsSet()
				for _, d in ipairs(workspace:GetDescendants()) do
					if d:IsA("BasePart") and d.Transparency < 1 then
						local nm = (d.Name or ""):lower()
						local pn = (d.Parent and d.Parent.Name or ""):lower()
						if nm:find("pallet", 1, true) or pn:find("pallet", 1, true) then
							if not lib.inAnyCharacter(d, chars) then
								local root = d.Parent or d
								local entry = result[root]
								if not entry then entry = {}; result[root] = entry end
								table.insert(entry, d)
							end
						end
					end
				end
			end)
			return result
		end
		return lib
	end)()

	-- ============================================================
	-- ============================================================
	-- Mods: module shell. Same contract as in Tesma (Register / Enable / Disable / OnRender ...),
	-- but the module UI (u.Section / u.Toggle / u.Slider / u.Button / u.Row) is built with Tesma's widgets
	-- ============================================================
	local Mods = (function()
		local list = {}
		local byId = {}
		local api = {}
		api.Colors = {
			accent = Color3.fromRGB(168, 85, 247),
			soft = Color3.fromRGB(168, 85, 247):Lerp(Color3.fromRGB(255, 255, 255), 0.35),
			accent2 = Color3.fromRGB(168, 85, 247):Lerp(Color3.fromRGB(255, 255, 255), 0.5),
		}
		api._colorHooks = {}
		api.OnColorChange = function(fn)
			table.insert(api._colorHooks, fn)
		end
		api.SyncColors = function(palette)
			local acc = palette and (palette.accent or palette.particle or palette.star)
			if typeof(acc) == "Color3" then
				api.Colors.accent = acc
				api.Colors.soft = acc:Lerp(Color3.fromRGB(255, 255, 255), 0.35)
				api.Colors.accent2 = acc:Lerp(Color3.fromRGB(255, 255, 255), 0.5)
			end
			for _, fn in ipairs(api._colorHooks) do
				pcall(fn)
			end
		end

		local function persist(mod)
			pcall(function()
				setFeature("TesmaMod_" .. mod.Id, { enabled = mod.Enabled, state = mod.State })
			end)
		end
		local function restore(mod)
			pcall(function()
				local data = getFeature("TesmaMod_" .. mod.Id)
				if type(data) == "table" then
					if type(data.state) == "table" then
						for k, v in pairs(data.state) do
							mod.State[k] = v
						end
					end
					mod._wantEnabled = (data.enabled == true)
				end
			end)
		end

		local function Cleanup(mod)
			for _, c in ipairs(mod.Conns) do
				pcall(function()
					c:Disconnect()
				end)
			end
			mod.Conns = {}
			for _, i in ipairs(mod.Instances) do
				pcall(function()
					i:Destroy()
				end)
			end
			mod.Instances = {}
		end
		api.Cleanup = Cleanup

		local function syncMaster(mod, on)
			local mt = mod._masterToggle
			if mt and mt.update then
				if mt.state ~= on then
					mt.state = on
				end
				mt.update()
			end
		end

		local function Enable(mod)
			if mod.Enabled then
				return
			end
			mod.Enabled = true
			if mod.OnEnable then
				local ok, err = pcall(mod.OnEnable, mod)
				if not ok then
					warn("[Tesma Mods] " .. tostring(mod.Id) .. " OnEnable: " .. tostring(err))
					mod.Enabled = false
					Cleanup(mod)
					pcall(function()
						notify("Модуль " .. mod.Name .. ": " .. tostring(err))
					end)
					syncMaster(mod, false)
					persist(mod)
					return
				end
			end
			syncMaster(mod, true)
			persist(mod)
		end
		local function Disable(mod)
			if not mod.Enabled then
				return
			end
			mod.Enabled = false
			if mod.OnDisable then
				pcall(mod.OnDisable, mod)
			end
			Cleanup(mod)
			syncMaster(mod, false)
			persist(mod)
		end
		api.Enable = Enable
		api.Disable = Disable
		api.Toggle = function(mod)
			if mod.Enabled then
				Disable(mod)
			else
				Enable(mod)
			end
		end
		api.Get = function(id)
			return byId[id]
		end
		api.All = function()
			return list
		end
		api.Track = function(mod, inst)
			table.insert(mod.Instances, inst)
			return inst
		end
		api.Connect = function(mod, conn)
			table.insert(mod.Conns, conn)
			return conn
		end

		api.Register = function(def)
			def.State = {}
			for k, v in pairs(def.Defaults or {}) do
				def.State[k] = v
			end
			def.Enabled = false
			def.Instances = {}
			def.Conns = {}
			def.UI = nil
			restore(def)
			table.insert(list, def)
			byId[def.Id] = def
			return def
		end

		-- ---------------------------------------------------------- Tesma widgets
		local function tabFor(mod)
			if tostring(mod.Id):sub(1, 6) == "Shader" then
				return Tabs.Shaders
			elseif mod.Id == "Crosshair" or mod.Id == "ItemTarget" then
				return Tabs.Aim
			end
			return Tabs.Visual
		end
		local sideCount = {}
		local rowMap = {} -- real Frame (u.Row) -> its Obsidian passthrough, so sub-rows can be hidden without leaving a gap
		api.rowMap = rowMap
		local idCounts = {}
		local function newId(modId)
			idCounts[modId] = (idCounts[modId] or 0) + 1
			return "Port_" .. modId .. "_" .. idCounts[modId]
		end
		-- stand-in for the "row" field Tesma's widgets returned (subAdd keeps it, subShow flips it)
		local function proxyRow(elem)
			return setmetatable({ Parent = true, ClipsDescendants = false }, {
				__newindex = function(_, k, v)
					if k == "Visible" then
						pcall(function()
							elem:SetVisible(v)
						end)
					end
				end,
			})
		end

		local function makeUiApi(mod, gb)
			local u = {}
			local function sliderRounding(min, max, cur)
				if (max - min) < 5 then
					return 2
				end
				if cur ~= nil and cur % 1 ~= 0 then
					return 1
				end
				return 0
			end
			u.Row = function(height)
				local f = Instance.new("Frame")
				f.BackgroundTransparency = 1
				f.BorderSizePixel = 0
				f.Size = UDim2.new(1, 0, 1, 0)
				local pt = gb:AddUIPassthrough(newId(mod.Id), { Instance = f, Height = height or 38 })
				rowMap[f] = pt
				return f
			end
			u.Color = function(label, default, cb)
				local cur = mod.State[label]
				if typeof(cur) ~= "Color3" then
					cur = default
				end
				local obj = { value = cur }
				local ready = false
				local lbl = gb:AddLabel(label)
				lbl:AddColorPicker(newId(mod.Id), {
					Default = cur,
					Title = label,
					Callback = function(c)
						if not ready then
							return
						end
						obj.value = c
						mod.State[label] = c
						persist(mod)
						if cb then
							cb(c)
						end
					end,
				})
				ready = true
				obj.row = proxyRow(lbl)
				return obj
			end
			u.Dropdown = function(label, values, default, cb)
				local cur = mod.State[label]
				if cur == nil then
					cur = default
				end
				local obj = { value = cur }
				local ready = false
				local dd = gb:AddDropdown(newId(mod.Id), {
					Text = label,
					Values = values,
					Default = cur,
					Multi = false,
					Callback = function(v)
						if not ready then
							return
						end
						obj.value = v
						mod.State[label] = v
						persist(mod)
						if cb then
							cb(v)
						end
					end,
				})
				ready = true
				obj.dd = dd
				obj.row = proxyRow(dd)
				obj.set = function(v)
					pcall(function()
						dd:SetValue(v)
					end)
				end
				return obj
			end
			u.Input = function(label, default, placeholder, cb)
				local cur = mod.State[label]
				if cur == nil then
					cur = default or ""
				end
				local obj = { value = cur }
				local ready = false
				local inp = gb:AddInput(newId(mod.Id), {
					Text = label,
					Default = cur,
					Placeholder = placeholder or "",
					Callback = function(v)
						if not ready then
							return
						end
						obj.value = v
						mod.State[label] = v
						persist(mod)
						if cb then
							cb(v)
						end
					end,
				})
				ready = true
				obj.row = proxyRow(inp)
				return obj
			end
			u.Section = function(title)
				local lbl = gb:AddLabel(newId(mod.Id), { Text = tostring(title), DoesWrap = true })
				return proxyRow(lbl)
			end
			u.Toggle = function(label, default, cb)
				local cur = mod.State[label]
				if cur == nil then
					cur = default
				end
				cur = cur and true or false
				local obj = { state = cur }
				local ready = false
				local tg = gb:AddToggle(newId(mod.Id), {
					Text = label,
					Default = cur,
					Callback = function(v)
						if not ready or obj.silent then
							return
						end
						obj.state = v
						mod.State[label] = v
						persist(mod)
						if cb then
							cb(v)
						end
					end,
				})
				ready = true
				obj.tg = tg
				obj.row = proxyRow(tg)
				obj.update = function()
					obj.silent = true
					pcall(function()
						tg:SetValue(obj.state)
					end)
					obj.silent = false
				end
				mod._toggles = mod._toggles or {}
				mod._toggles[label] = obj
				return obj
			end
			u.Slider = function(label, min, max, default, cb)
				local cur = mod.State[label]
				if cur == nil then
					cur = default
				end
				cur = math.clamp(cur or min, min, max)
				local obj = { value = cur }
				local ready = false
				local sl = gb:AddSlider(newId(mod.Id), {
					Text = label,
					Default = cur,
					Min = min,
					Max = max,
					Rounding = sliderRounding(min, max, cur),
					Callback = function(v)
						if not ready then
							return
						end
						obj.value = v
						mod.State[label] = v
						persist(mod)
						if cb then
							cb(v)
						end
					end,
				})
				ready = true
				obj.sl = sl
				obj.row = proxyRow(sl)
				return obj
			end
			u.Button = function(label, cb, btnText)
				local text = label
				if btnText and btnText ~= "" and btnText ~= "Нажать" then
					text = label .. " [" .. btnText .. "]"
				end
				local b = gb:AddButton({
					Text = text,
					Func = function()
						if cb then
							cb()
						end
					end,
				})
				local obj = { btn = b }
				obj.row = proxyRow(b)
				return obj
			end
			return u
		end

		local TAB_ORDER = { "Visual", "Shaders", "ESP", "Target", "PVP", "Defence", "Maps", "Misc", "Settings", "Themes" }
		local TAB_RANK = {}
		for i, n in ipairs(TAB_ORDER) do
			TAB_RANK[n] = i
		end

		api.AttachAll = function()
			local ordered = {}
			for i, mod in ipairs(list) do
				if mod.Tab then
					ordered[#ordered + 1] = { mod = mod, i = i }
				end
			end
			table.sort(ordered, function(a, b)
				local ra, rb = TAB_RANK[a.mod.Tab] or 99, TAB_RANK[b.mod.Tab] or 99
				if ra ~= rb then
					return ra < rb
				end
				return a.i < b.i
			end)
			for _, e in ipairs(ordered) do
				local mod = e.mod
				local tab = tabFor(mod)
				sideCount[tab] = (sideCount[tab] or 0) + 1
				local title = tostring(mod.Name)
				-- Aim has Silent Aim on the left and Target Frame on the right, so new groups go below on the left first
				local gb = (sideCount[tab] % 2 == 1) and tab:AddLeftGroupbox(title, "sparkles") or tab:AddRightGroupbox(title, "sparkles")
				mod._gb = gb
				mod.UI = makeUiApi(mod, gb)
				if mod.Build then
					local okB, errB = pcall(mod.Build, mod, mod.UI)
					if not okB then
						warn("[Tesma Mods] " .. tostring(mod.Id) .. " Build: " .. tostring(errB))
						pcall(function()
							notify("Модуль " .. tostring(mod.Name) .. ": ошибка UI - " .. tostring(errB))
						end)
					end
				end
				local vis = (mod.Enabled or mod._wantEnabled == true)
				for _, r in ipairs(mod._subRows or {}) do
					if r then
						pcall(function()
							if rowMap[r] then
								rowMap[r]:SetVisible(vis)
							else
								r.Visible = vis
							end
						end)
					end
				end
				if mod._wantEnabled then
					Enable(mod)
				end
			end
			for _, mod in ipairs(list) do
				if mod.Auto and not mod.Enabled then
					Enable(mod)
				end
			end
			for _, mod in ipairs(list) do
				if mod._masterToggle then
					if mod._masterToggle.state ~= mod.Enabled then
						mod._masterToggle.state = mod.Enabled
					end
					mod._masterToggle.update()
				end
				if mod._subRows then
					for _, r in ipairs(mod._subRows) do
						pcall(function()
							if rowMap[r] then
								rowMap[r]:SetVisible(mod.Enabled)
							else
								r.Visible = mod.Enabled
							end
						end)
					end
				end
			end
		end

		local function fail(mod, err)
			warn("[Tesma Mods] " .. tostring(mod.Id) .. ": " .. tostring(err))
			pcall(function()
				Disable(mod)
			end)
			pcall(function()
				notify(mod.Name .. ": " .. tostring(err))
			end)
		end
		api.conns = {
			RunService.RenderStepped:Connect(function(dt)
				for _, mod in ipairs(list) do
					if mod.Enabled and mod.OnRender then
						local ok, err = pcall(mod.OnRender, mod, dt)
						if not ok then
							fail(mod, err)
						end
					end
				end
			end),
			RunService.Heartbeat:Connect(function(dt)
				for _, mod in ipairs(list) do
					if mod.Enabled and mod.OnHeartbeat then
						local ok, err = pcall(mod.OnHeartbeat, mod, dt)
						if not ok then
							fail(mod, err)
						end
					end
				end
			end),
		}

		api.SyncColors(currentPalette)
		return api
	end)()

	local function subAdd(mod, data)
		mod._subRows = mod._subRows or {}
		if data and data.row then
			table.insert(mod._subRows, data.row)
		end
		return data
	end

	-- show / hide the sub settings of a module (same call signature as in Tesma)
	local function subShow(mod, on)
		for _, r in ipairs(mod._subRows or {}) do
			pcall(function()
				local pt = Mods.rowMap[r]
				if pt then
					pt:SetVisible(on)
				else
					r.Visible = on
				end
			end)
		end
	end

	-- МОДУЛЬ: СТАТИСТИКА ПРОФИЛЯ (фоновый)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: УЧЁТ ГРАБОВ (фоновый, тумблер в Misc)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: FULLBRIGHT
	-- ============================================================

	do
		local m = Mods.Get("Fullbright")
		if m and getFeature("TesmaMod_Fullbright") == nil and getFeature("Fullbright") == true then
			m._wantEnabled = true
		end
	end

	-- ============================================================
	-- МОДУЛЬ: ANTI-AFK
	-- ============================================================

	do
		local m = Mods.Get("AntiAFK")
		if m and getFeature("TesmaMod_AntiAFK") == nil and getFeature("AntiAFK") == true then
			m._wantEnabled = true
		end
	end

	-- ============================================================
	-- МОДУЛЬ: FPS UNLOCKER
	-- ============================================================

	do
		local m = Mods.Get("FPSUnlocker")
		if m and getFeature("TesmaMod_FPSUnlocker") == nil and getFeature("FPSUnlocker") == true then
			m._wantEnabled = true
		end
	end

	-- ============================================================
	-- МОДУЛЬ: МОТИВАЦИЯ ПРИ СМЕРТИ
	-- ============================================================

	do
		local m = Mods.Get("DeathMotivation")
		if m and getFeature("TesmaMod_DeathMotivation") == nil and getFeature("DeathMotivation") == true then
			m._wantEnabled = true
		end
	end

	-- ============================================================
	-- МОДУЛЬ: АВТО-СПАВН ПАЛЕТКИ ПО БИНДУ (фикс: бинд обновляет Key сразу)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: HUD-ПЛАШКИ (время ИРЛ / время сервера)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ВРЕМЯ В ИГРЕ (Settings, фоновый)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: РЕЖИМ СЪЁМКИ (Misc; не прячет прицел)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ВИД ОТ 3 ЛИЦА (новый, Misc)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ПРИЦЕЛ (Target; мастер + под-настройки)
	-- ============================================================
	Mods.Register({
		Id = "Crosshair",
		Tab = "Target",
		Name = "Прицел",
		Defaults = {Dot = true, Circle = false, Size = 26, Transparency = 15},
		Build = function(self, u)
			if self.State.Enabled == nil then self.State.Enabled = getFeature("Crosshair") == true end
			if self.State.Dot == nil then self.State.Dot = getFeature("CrosshairDot") ~= false end
			if self.State.Circle == nil then self.State.Circle = getFeature("CrosshairCircle") == true end
			if self.State.Size == nil then self.State.Size = getFeature("CrosshairSize") or 26 end
			if self.State.Transparency == nil then self.State.Transparency = getFeature("CrosshairTransparency") or 15 end
			u.Section("Прицел")
			self._subRows = {}
			self._masterToggle = u.Toggle("Прицел (центр экрана)", self.State.Enabled == true, function(v)
				self.State.Enabled = v
				if v then Mods.Enable(self) else Mods.Disable(self) end
				subShow(self, v)
			end)
			subAdd(self, u.Toggle("Точка в центре", self.State.Dot ~= false, function(v)
				self.State.Dot = v
				if self.Enabled then self:Apply() end
			end))
			subAdd(self, u.Toggle("Круг вокруг", self.State.Circle == true, function(v)
				self.State.Circle = v
				if self.Enabled then self:Apply() end
			end))
			subAdd(self, u.Slider("Размер прицела", 12, 64, self.State.Size or 26, function(v)
				self.State.Size = math.floor(v + 0.5)
				if self.Enabled then self:Apply() end
			end))
			subAdd(self, u.Slider("Прозрачность прицела %", 0, 90, self.State.Transparency or 15, function(v)
				self.State.Transparency = math.floor(v + 0.5)
				if self.Enabled then self:Apply() end
			end))
			subShow(self, self.State.Enabled == true)
		end,
		Apply = function(self)
			if not self.Gui then return end
			self.Gui.Enabled = true
			local s = self.State.Size or 26
			local tr = (self.State.Transparency or 15) / 100
			local thick = 2
			local len = math.max(4, math.floor(s * 0.38))
			local gap = math.max(3, math.floor(s * 0.16))
			local off = gap + len / 2
			local parts = self.Parts
			parts.Dot.frame.Size = UDim2.fromOffset(4, 4)
			parts.Dot.frame.Visible = self.State.Dot ~= false
			parts.Dot.frame.BackgroundTransparency = tr
			parts.LineTop.frame.Size = UDim2.fromOffset(thick, len)
			parts.LineTop.frame.Position = UDim2.new(0.5, 0, 0.5, -off)
			parts.LineTop.frame.BackgroundTransparency = tr
			parts.LineBottom.frame.Size = UDim2.fromOffset(thick, len)
			parts.LineBottom.frame.Position = UDim2.new(0.5, 0, 0.5, off)
			parts.LineBottom.frame.BackgroundTransparency = tr
			parts.LineLeft.frame.Size = UDim2.fromOffset(len, thick)
			parts.LineLeft.frame.Position = UDim2.new(0.5, -off, 0.5, 0)
			parts.LineLeft.frame.BackgroundTransparency = tr
			parts.LineRight.frame.Size = UDim2.fromOffset(len, thick)
			parts.LineRight.frame.Position = UDim2.new(0.5, off, 0.5, 0)
			parts.LineRight.frame.BackgroundTransparency = tr
			parts.Circle.frame.Size = UDim2.fromOffset(s, s)
			parts.Circle.frame.Visible = self.State.Circle == true
			parts.Circle.stroke.Transparency = tr
		end,
		OnEnable = function(self)
			if not self.Gui then
				local g = Instance.new("ScreenGui")
				g.Name = "TesmaCrosshairGui"
				g.ResetOnSpawn = false
				g.IgnoreGuiInset = true
				g.DisplayOrder = 997
				g.Enabled = false
				g.Parent = playerGui
				self.Gui = g
				self.Parts = {}
				local function newPart(name, isCircle)
					local f = Instance.new("Frame")
					f.Name = name
					f.AnchorPoint = Vector2.new(0.5, 0.5)
					f.Position = UDim2.new(0.5, 0, 0.5, 0)
					f.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
					f.BorderSizePixel = 0
					f.ZIndex = 1
					f.Parent = g
					if isCircle then
						f.BackgroundTransparency = 1
						local c = Instance.new("UICorner")
						c.CornerRadius = UDim.new(1, 0)
						c.Parent = f
						local st = Instance.new("UIStroke")
						st.Thickness = 1.5
						st.Color = Color3.fromRGB(255, 255, 255)
						st.Parent = f
						self.Parts[name] = {frame = f, stroke = st}
					else
						local c = Instance.new("UICorner")
						c.CornerRadius = UDim.new(0, 2)
						c.Parent = f
						self.Parts[name] = {frame = f}
					end
					return f
				end
				newPart("Dot", false)
				newPart("LineTop", false)
				newPart("LineBottom", false)
				newPart("LineLeft", false)
				newPart("LineRight", false)
				newPart("Circle", true)
				if not self._destroyHook then
					self._destroyHook = true
					gui.Destroying:Connect(function()
						pcall(function() if self.Gui then self.Gui:Destroy() end end)
					end)
				end
			end
			-- в OnEnable, перед self:Apply():
			self.HiddenCross = {}
			pcall(function()
				for _, g in ipairs(playerGui:GetDescendants()) do
					local ln = string.lower(g.Name)
					if g:IsA("GuiObject") and (ln:find("crosshair") or ln:find("cross") or ln:find("reticle")) then
						if g.Visible then
							g.Visible = false
							table.insert(self.HiddenCross, g)
						end
					end
				end
			end)
			self:Apply()
		end,
		OnDisable = function(self)
			if self.Gui then
				self.Gui.Enabled = false
			end
		end,
	})

-- ===== ЧАСТЬ 4 ===== (PVP, ESP, Target, Trail, Палетки, Шейдеры, Океан)

	-- ============================================================
	-- МОДУЛЬ: PVP (матч + засчитывание + HUD)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ESP ХАЙЛАЙТЫ ИГРОКОВ
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ESP ПАНЕЛИ
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ПОДСВЕТКА ПРЕДМЕТОВ (тойсы)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: СТРЕЛКИ У НОГ (две части: задняя непрозрачная чуть шире, передняя полупрозрачная)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: TARGET РАМКА (новая, на торсе)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ТАРГЕТ НА ПРЕДМЕТ (в руке)
	-- ============================================================
	Mods.Register({
		Id = "ItemTarget",
		Tab = "Target",
		Name = "Таргет на предмет",
		Icon = "",
		Desc = "",
		FADE_IN = 0.18,
		FADE_OUT = 0.22,
		Defaults = {Size = 110, FadeStart = 70, FadeEnd = 100, RotSpeed = 30},
		Build = function(self, u)
			self._masterToggle = u.Toggle("Target рамка на предмет", self.Enabled or self._wantEnabled == true, function(v)
				if v then Mods.Enable(self) else Mods.Disable(self) end
				subShow(self, v)
			end)
			subAdd(self, u.Color("Цвет", Mods.Colors.soft, function(c) self.State.Color = c end))
			subAdd(self, u.Slider("Скорость вращения", 0, 120, self.State.RotSpeed or 30, function(v) self.State.RotSpeed = v end))
			subAdd(self, u.Slider("Размер", 40, 300, self.State.Size or 110, function(v) self.State.Size = v end))
			subShow(self, self.Enabled or self._wantEnabled == true)
		end,
		OnEnable = function(self)
			self.Held = nil
			local bg = Instance.new("BillboardGui")
			bg.Name = "TesmaItemTarget"
			bg.Size = UDim2.fromOffset(400, 400)
			bg.AlwaysOnTop = true
			bg.Enabled = false
			bg.LightInfluence = 0
			bg.Brightness = 1
			bg.Parent = gui
			Mods.Track(self, bg)
			local spinner = Instance.new("Frame")
			spinner.AnchorPoint = Vector2.new(0.5, 0.5)
			spinner.Position = UDim2.new(0.5, 0, 0.5, 0)
			spinner.Size = UDim2.fromOffset(140, 140)
			spinner.BackgroundTransparency = 1
			spinner.Parent = bg
			local scaleU = Instance.new("UIScale")
			scaleU.Scale = 0.8
			scaleU.Parent = spinner
			local pieces = {}
			local CORNER, THICK = 52, 12
			local function addBar(cf, bSize, bPos)
				local b = Instance.new("Frame")
				b.Size = bSize
				b.Position = bPos
				b.BackgroundColor3 = Mods.Colors.soft
				b.BorderSizePixel = 0
				b.Parent = cf
				UI.corner(b, 5)
				local s = Instance.new("UIStroke")
				s.Color = Mods.Colors.soft
				s.Thickness = 1.5
				s.Transparency = 0.45
				s.Parent = b
				table.insert(pieces, {bar = b, stroke = s})
			end
			local function mk(kind)
				local c = Instance.new("Frame")
				c.Size = UDim2.fromOffset(CORNER, CORNER)
				c.BackgroundTransparency = 1
				local isTop = (kind == "TL" or kind == "TR")
				local isLeft = (kind == "TL" or kind == "BL")
				if kind == "TL" then c.Position = UDim2.new(0, 0, 0, 0)
				elseif kind == "TR" then c.Position = UDim2.new(1, -CORNER, 0, 0)
				elseif kind == "BL" then c.Position = UDim2.new(0, 0, 1, -CORNER)
				else c.Position = UDim2.new(1, -CORNER, 1, -CORNER) end
				c.Parent = spinner
				addBar(c, UDim2.fromOffset(CORNER, THICK), isTop and UDim2.new(0, 0, 0, 0) or UDim2.new(0, 0, 1, -THICK))
				addBar(c, UDim2.fromOffset(THICK, CORNER), isLeft and UDim2.new(0, 0, 0, 0) or UDim2.new(1, -THICK, 0, 0))
			end
			mk("TL") mk("TR") mk("BL") mk("BR")
			self.Frame = {gui = bg, spinner = spinner, scaleU = scaleU, pieces = pieces, rot = 0, alpha = 0}
		end,
		FindHeld = function(self)
			local chars = Lib.charsSet()
			local c = workspace.CurrentCamera
			if not c then return nil end
			local held = nil
			pcall(function()
				for _, child in ipairs(workspace:GetChildren()) do
					if child.Name == "GrabParts" then
						local drag = child:FindFirstChild("DragPart")
						if drag and drag:IsA("BasePart") and (drag.Position - c.CFrame.Position).Magnitude < 32 then
							local gp = child:FindFirstChild("GrabPart")
							local weld = gp and gp:FindFirstChildOfClass("WeldConstraint")
							if weld then
								local candidates = {weld.Part1, weld.Part0}
								for _, part in ipairs(candidates) do
									if part and part ~= drag and not Lib.inAnyCharacter(part, chars) then
										held = Lib.cheapRootOf(part, chars) or part
										break
									end
								end
							end
							if held then break end
						end
					end
				end
			end)
			return held
		end,
		OnRender = function(self, dt)
			local f = self.Frame
			if not f then return end
			dt = dt or 0.016
			local held = self:FindHeld()
			local targetAlpha = 0
			if held and held.Parent then
				targetAlpha = 1
				if self.Held ~= held then
					self.Held = held
					f.gui.Adornee = held
				end
			end
			local dur = (targetAlpha > f.alpha) and self.FADE_IN or self.FADE_OUT
			dur = math.max(0.01, dur)
			local step = dt / dur
			local diff = targetAlpha - f.alpha
			if math.abs(diff) <= step then f.alpha = targetAlpha
			else f.alpha = f.alpha + math.sign(diff) * step end
			if f.alpha <= 0.01 then
				f.gui.Enabled = false
				self.Held = nil
				return
			end
			f.gui.Enabled = true
			f.rot = f.rot + (tonumber(self.State.RotSpeed) or 30) * dt
			f.spinner.Rotation = f.rot
			f.scaleU.Scale = (tonumber(self.State.Size) or 110) / 140
			local t = tick()
			local k = ((math.sin(t * 1.6) + 1) / 2) ^ 3
			local base = typeof(self.State.Color) == "Color3" and self.State.Color or Mods.Colors.soft
			local col = base:Lerp(Color3.fromRGB(255, 255, 255), k * 0.9)
			local a = f.alpha
			for _, piece in ipairs(f.pieces) do
				piece.bar.BackgroundColor3 = col
				piece.bar.BackgroundTransparency = 1 - a
				piece.stroke.Color = col
				piece.stroke.Transparency = 1 - a * 0.55
			end
		end,
		OnDisable = function(self)
			self.Frame = nil
			self.Held = nil
		end,
	})

	-- ============================================================
	-- МОДУЛЬ: КАСТОМНЫЙ ТРЕЙЛ (Player)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: RGB ПАЛЕТКА (Misc)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ТЕКСТУРА ПАЛЕТКИ (Misc)
	-- ============================================================


	-- ============================================================
	-- ПОГОДА: общие точки по карте
	-- ============================================================
	local WEATHER_POINTS = (function()
		local pts = {}
		local base = {
			Vector3.new(1, 0, 0),
			Vector3.new(-182, 0, -271),
			Vector3.new(494, 0, -351),
			Vector3.new(82, 0, 355),
			Vector3.new(-273, 0, 307),
			Vector3.new(271, 0, 444),
		}
		for _, b in ipairs(base) do
			table.insert(pts, Vector3.new(b.X, 70, b.Z))
		end
		return pts
	end)()
	local WEATHER_GRAVITY = Vector3.new(0, -workspace.Gravity, 0)

	-- ============================================================
	-- МОДУЛЬ: ДОЖДЬ (Shaders)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: СНЕГ (Shaders)
	-- ============================================================


	-- ============================================================
	-- ШЕЙДЕРЫ: фабрика пресетов (взаимное исключение)
	-- ============================================================
	local SHADER_IDS = {"ShaderRainy", "ShaderSunset", "ShaderDreamy", "ShaderPurple", "ShaderAdaptive"}
	local function registerShader(id, label, applyFn)
		Mods.Register({
			Id = id,
			Tab = "Shaders",
			Name = label,
			Icon = "",
			Desc = "",
			Defaults = {},
			Build = function(self, u)
				u.Section(label)
				self._masterToggle = u.Toggle(label, self.Enabled or self._wantEnabled == true, function(v)
					if v then
						for _, otherId in ipairs(SHADER_IDS) do
							if otherId ~= id then
								local m = Mods.Get(otherId)
								if m and m.Enabled then Mods.Disable(m) end
							end
						end
						Mods.Enable(self)
					else
						Mods.Disable(self)
					end
				end)
			end,
			SaveLighting = function(self)
				if self.SavedLighting then return end
				self.SavedLighting = {
					ClockTime = Lighting.ClockTime,
					Ambient = Lighting.Ambient,
					OutdoorAmbient = Lighting.OutdoorAmbient,
					Brightness = Lighting.Brightness,
					FogColor = Lighting.FogColor,
					FogStart = Lighting.FogStart,
					FogEnd = Lighting.FogEnd,
					ExposureCompensation = Lighting.ExposureCompensation,
					ColorShift_Top = Lighting.ColorShift_Top,
					ColorShift_Bottom = Lighting.ColorShift_Bottom,
					EnvironmentDiffuseScale = Lighting.EnvironmentDiffuseScale,
					EnvironmentSpecularScale = Lighting.EnvironmentSpecularScale,
					GeographicLatitude = Lighting.GeographicLatitude,
					GlobalShadows = Lighting.GlobalShadows,
					ShadowSoftness = Lighting.ShadowSoftness,
				}
			end,
			RestoreLighting = function(self)
				if not self.SavedLighting then return end
				for prop, value in pairs(self.SavedLighting) do
					pcall(function() Lighting[prop] = value end)
				end
				self.SavedLighting = nil
			end,
			FindToyWindow = function(self, menu)
			local best, bestA = nil, 0
			pcall(function()
				for _, d in ipairs(menu:GetDescendants()) do
					if d:IsA("Frame") and d.Visible then
						local a = d.AbsoluteSize.X * d.AbsoluteSize.Y
						if a > bestA then bestA = a best = d end
					end
				end
			end)
			return best
		end,
			OnEnable = function(self)
				self:SaveLighting()
				applyFn(self)
				log("Шейдер " .. label .. " активирован")
			end,
			OnDisable = function(self)
				self:RestoreLighting()
				log("Шейдер " .. label .. " сброшен")
			end,
		})
	end

	local function addEffect(self, instance)
		instance.Parent = Lighting
		Mods.Track(self, instance)
		return instance
	end



	registerShader("ShaderRainy","Rainy Shader", function(self)
		Lighting.ClockTime = 10
		Lighting.ColorShift_Bottom = Color3.new(0, 0, 0)
		Lighting.FogColor = Color3.new(1, 1, 1)
		Lighting.FogEnd = 100000
		Lighting.EnvironmentDiffuseScale = 0.403
		Lighting.GlobalShadows = true
		Lighting.EnvironmentSpecularScale = 0.25
		Lighting.FogStart = 0
		Lighting.GeographicLatitude = -45
		Lighting.Ambient = Color3.new(0.949, 0.953, 0.953)
		Lighting.OutdoorAmbient = Color3.new(0, 0, 0)
		Lighting.ExposureCompensation = 0.2
		Lighting.Brightness = -0.1
		Lighting.ColorShift_Top = Color3.new(0, 0, 0)
		Lighting.ShadowSoftness = 0.2
		local sky = Instance.new("Sky")
		sky.Name = "TesmaShader_Sky"
		sky.StarCount = 3000
		sky.SkyboxUp = "rbxassetid://8995814929"
		sky.MoonTextureId = "rbxasset://sky/moon.jpg"
		sky.SkyboxDn = "rbxassetid://8995686153"
		sky.SkyboxBk = "rbxassetid://8995816670"
		sky.SkyboxFt = "rbxassetid://8995816670"
		sky.SunTextureId = "rbxassetid://8923082571"
		sky.SunAngularSize = 30
		sky.SkyboxLf = "rbxassetid://8995816670"
		sky.SkyboxRt = "rbxassetid://8995816670"
		sky.MoonAngularSize = 0
		addEffect(self, sky)
		local cc = Instance.new("ColorCorrectionEffect")
		cc.Name = "TesmaShader_CC"
		cc.Enabled = true
		cc.Saturation = -0.3
		cc.Contrast = 0.2
		cc.TintColor = Color3.new(0.784314, 0.784314, 1)
		cc.Brightness = -0.1
		addEffect(self, cc)
		local atm = Instance.new("Atmosphere")
		atm.Name = "TesmaShader_Atmo"
		atm.Density = 0.564
		atm.Haze = 1.72
		atm.Color = Color3.new(0.631373, 0.647059, 0.635294)
		atm.Decay = Color3.new(0.949, 0.953, 0.953)
		atm.Glare = 0.36
		atm.Offset = 0.556
		addEffect(self, atm)
		local bloom = Instance.new("BloomEffect")
		bloom.Name = "TesmaShader_Bloom"
		bloom.Enabled = true
		bloom.Threshold = 0.8
		bloom.Intensity = 0.3
		bloom.Size = 10
		addEffect(self, bloom)
		local dof = Instance.new("DepthOfFieldEffect")
		dof.Name = "TesmaShader_DOF"
		dof.Enabled = true
		dof.FarIntensity = 0.217
		dof.FocusDistance = 11.54
		dof.InFocusRadius = 16.77
		dof.NearIntensity = 0.277
		addEffect(self, dof)
	end)

	registerShader("ShaderSunset","Sunset Shader", function(self)
		Lighting.ClockTime = 6.7
		Lighting.ColorShift_Bottom = Color3.new(0.043137, 0, 0.078431)
		Lighting.FogColor = Color3.new(0.368627, 0.298039, 0.415686)
		Lighting.FogEnd = 1000
		Lighting.EnvironmentDiffuseScale = 0
		Lighting.GlobalShadows = true
		Lighting.EnvironmentSpecularScale = 0.25
		Lighting.FogStart = 0
		Lighting.GeographicLatitude = 41.735
		Lighting.Ambient = Color3.new(0.231373, 0.129412, 0.105882)
		Lighting.OutdoorAmbient = Color3.new(0.133333, 0, 0.192157)
		Lighting.ExposureCompensation = 0.24
		Lighting.Brightness = 3.5
		Lighting.ColorShift_Top = Color3.new(0.941176, 0.498039, 0.054902)
		Lighting.ShadowSoftness = 0
		local bloom = Instance.new("BloomEffect")
		bloom.Name = "TesmaShader_Bloom"
		bloom.Enabled = true
		bloom.Threshold = 0
		bloom.Intensity = 0.1
		bloom.Size = 100
		addEffect(self, bloom)
		local blur = Instance.new("BlurEffect")
		blur.Name = "TesmaShader_Blur"
		blur.Enabled = true
		blur.Size = 2
		addEffect(self, blur)
		local cc = Instance.new("ColorCorrectionEffect")
		cc.Name = "TesmaShader_CC"
		cc.Enabled = true
		cc.Saturation = 0.05
		cc.Contrast = 0
		cc.TintColor = Color3.new(1, 0.878431, 0.858824)
		cc.Brightness = 0
		addEffect(self, cc)
		local sunRays = Instance.new("SunRaysEffect")
		sunRays.Name = "TesmaShader_SunRays"
		sunRays.Enabled = true
		sunRays.Intensity = 0.05
		sunRays.Spread = 1
		addEffect(self, sunRays)
		local sky = Instance.new("Sky")
		sky.Name = "TesmaShader_Sky"
		sky.StarCount = 3000
		sky.SkyboxUp = "rbxassetid://323493360"
		sky.MoonTextureId = "rbxasset://sky/moon.jpg"
		sky.SkyboxDn = "rbxassetid://323494368"
		sky.SkyboxBk = "rbxassetid://323494035"
		sky.SkyboxFt = "rbxassetid://323494130"
		sky.SunTextureId = "rbxasset://sky/sun.jpg"
		sky.SunAngularSize = 14
		sky.SkyboxLf = "rbxassetid://323494252"
		sky.SkyboxRt = "rbxassetid://323494067"
		sky.MoonAngularSize = 11
		addEffect(self, sky)
	end)

	registerShader("ShaderDreamy","Dreamy Shader", function(self)
		Lighting.ClockTime = 14
		Lighting.ColorShift_Bottom = Color3.new(0, 0, 0)
		Lighting.FogColor = Color3.new(0.752941, 0.752941, 0.752941)
		Lighting.FogEnd = 100000
		Lighting.EnvironmentDiffuseScale = 0
		Lighting.GlobalShadows = true
		Lighting.EnvironmentSpecularScale = 0.25
		Lighting.FogStart = 0
		Lighting.GeographicLatitude = 41.735
		Lighting.Ambient = Color3.new(0.470588, 0.470588, 0.470588)
		Lighting.OutdoorAmbient = Color3.new(0.784314, 0.784314, 0.784314)
		Lighting.ExposureCompensation = 0
		Lighting.Brightness = 2
		Lighting.ColorShift_Top = Color3.new(0, 0, 0)
		Lighting.ShadowSoftness = 0.2
		local sky = Instance.new("Sky")
		sky.Name = "TesmaShader_Sky"
		sky.StarCount = 3000
		sky.SkyboxUp = "rbxassetid://8995814929"
		sky.MoonTextureId = "rbxasset://sky/moon.jpg"
		sky.SkyboxDn = "rbxassetid://8995686153"
		sky.SkyboxBk = "rbxassetid://8995816670"
		sky.SkyboxFt = "rbxassetid://8995816670"
		sky.SunTextureId = "rbxassetid://8923082571"
		sky.SunAngularSize = 30
		sky.SkyboxLf = "rbxassetid://8995816670"
		sky.SkyboxRt = "rbxassetid://8995816670"
		sky.MoonAngularSize = 0
		addEffect(self, sky)
		local cc = Instance.new("ColorCorrectionEffect")
		cc.Name = "TesmaShader_CC"
		cc.Enabled = true
		cc.Saturation = 0.5
		cc.Contrast = 0.3
		cc.TintColor = Color3.new(0.941176, 0.862745, 1)
		cc.Brightness = 0
		addEffect(self, cc)
		local atm = Instance.new("Atmosphere")
		atm.Name = "TesmaShader_Atmo"
		atm.Density = 0.3
		atm.Haze = 0
		atm.Color = Color3.new(0.678, 0.847, 0.902)
		atm.Decay = Color3.new(0.678, 0.847, 0.902)
		atm.Glare = 0
		atm.Offset = 0
		addEffect(self, atm)
	end)

	registerShader("ShaderPurple","Purple Map", function(self)
		Lighting.ClockTime = 18.5
		Lighting.Brightness = 2.8
		Lighting.FogColor = Color3.fromRGB(138, 43, 226)
		Lighting.Ambient = Color3.fromRGB(138, 43, 226)
		Lighting.OutdoorAmbient = Color3.fromRGB(100, 90, 110)
		Lighting.FogStart = 50
		Lighting.FogEnd = 500
		local cc = Instance.new("ColorCorrectionEffect")
		cc.Name = "TesmaShader_CC"
		cc.Enabled = true
		cc.TintColor = Color3.fromRGB(230, 210, 255)
		cc.Saturation = 0.2
		cc.Contrast = 0.05
		cc.Brightness = 0
		addEffect(self, cc)
	end)

	registerShader("ShaderAdaptive","Adaptive Map", function(self)
		local function colorChanged(a, b)
			if not a or not b then return true end
			local dr = a.R - b.R
			local dg = a.G - b.G
			local db = a.B - b.B
			return (dr * dr + dg * dg + db * db) > 0.0008
		end
		local function applyAdaptive()
			local accent = Mods.Colors and Mods.Colors.accent or Color3.fromRGB(168, 85, 247)
			if self._lastAccent and not colorChanged(accent, self._lastAccent) then
				return
			end
			self._lastAccent = accent
			local tint = accent:Lerp(Color3.fromRGB(255, 255, 255), 0.45)
			local ambient = accent:Lerp(Color3.fromRGB(255, 255, 255), 0.5)
			local outdoor = accent:Lerp(Color3.fromRGB(0, 0, 0), 0.45)
			pcall(function()
				Lighting.ClockTime = 18
				Lighting.Brightness = 2.5
				Lighting.FogColor = accent
				Lighting.Ambient = ambient
				Lighting.OutdoorAmbient = outdoor
				Lighting.FogStart = 50
				Lighting.FogEnd = 500
			end)
			local cc = self._cc
			if cc and cc.Parent then
				pcall(function()
					cc.TintColor = tint
					cc.Saturation = 0.15
					cc.Contrast = 0.05
					cc.Brightness = 0
				end)
			end
		end
		self._cc = self._cc or (function()
			local c = Instance.new("ColorCorrectionEffect")
			c.Name = "TesmaShader_CC"
			c.Enabled = true
			return c
		end)()
		pcall(function() self._cc.Parent = Lighting end)
		Mods.Track(self, self._cc)
		applyAdaptive()
		Mods.OnColorChange(function()
			if self.Enabled then
				applyAdaptive()
			end
		end)
	end)

	-- ============================================================
	-- МОДУЛЬ: ДЕНЬ / НОЧЬ (Shaders)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ОКЕАН (Shaders)
	-- ============================================================
	Mods.Register({
		Id = "Ocean",
		Tab = "Shaders",
		Name = "Океан",
		Icon = "",
		Desc = "",
		Defaults = {Hide = false, Transparency = nil, PhysWater = false, CustomColor = nil},
		FindOcean = function(self)
			local ocean = nil
			pcall(function()
				local map = workspace:FindFirstChild("Map")
				if map then
					local tweened = map:FindFirstChild("AlwaysHereTweenedObjects")
					if tweened then
						ocean = tweened:FindFirstChild("Ocean")
					end
				end
				if not ocean then
					for _, d in ipairs(workspace:GetDescendants()) do
						if d and d.Parent and d:IsA("BasePart") then
							local ln = string.lower(d.Name or "")
							if (ln == "ocean" or ln == "water" or ln == "sea") and d.Size.X > 200 and d.Size.Z > 200 then
								ocean = d
								break
							end
						end
					end
				end
			end)
			return ocean
		end,
		OceanParts = function(self)
			if not self.OceanPart then return {} end
			local list = {}
			if self.OceanPart:IsA("BasePart") then
				list[#list + 1] = self.OceanPart
			elseif self.OceanPart:IsA("Model") or self.OceanPart:IsA("Folder") then
				for _, child in ipairs(self.OceanPart:GetDescendants()) do
					if child:IsA("BasePart") then list[#list + 1] = child end
				end
				if #list == 0 then list[#list + 1] = self.OceanPart end
			else
				list[#list + 1] = self.OceanPart
			end
			return list
		end,
		ApplyToOcean = function(self, fn)
			local parts = self:OceanParts()
			for _, part in ipairs(parts) do
				if part and part.Parent then
					pcall(fn, part)
				end
			end
		end,
		ApplyState = function(self)
			local st = self.State
			self:ApplyToOcean(function(part)
				if st.Hide then
					part.Transparency = 1
				else
					local tr = st.Transparency
					part.Transparency = (tr ~= nil) and (math.clamp(tr, 0, 95) / 100) or (self.Original and self.Original.Transparency) or 0
				end
				if st.PhysWater then
					part.Material = Enum.Material.Water
					part.Reflectance = 0.2
				end
				if st.CustomColor then
					part.Color = st.CustomColor
				end
			end)
		end,
		Reset = function(self)
			if not self.Original then
				pcall(function()
					for _, d in ipairs(workspace:GetDescendants()) do
						if d.Name == "TesmaOceanTexture" then d:Destroy() end
					end
				end)
				return
			end
			self:ApplyToOcean(function(part)
				pcall(function()
					part.Color = self.Original.Color
					part.Material = self.Original.Material
					part.Transparency = self.Original.Transparency
					part.Reflectance = self.Original.Reflectance or 0
					for _, child in ipairs(part:GetChildren()) do
						if child.Name == "TesmaOceanTexture" then child:Destroy() end
					end
				end)
			end)
		end,
		Build = function(self, u)
			u.Section("Океан")
			self._masterToggle = u.Toggle("Океан (управление)", self.Enabled or self._wantEnabled == true, function(v)
				if v then Mods.Enable(self) else Mods.Disable(self) end
				subShow(self, v)
			end)
			subAdd(self, u.Toggle("Скрыть океан", self.State.Hide == true, function(v)
				self.State.Hide = v
				if self.Enabled then self:ApplyState() end
				log("Океан: " .. (v and "скрыт" or "показан"))
			end))
			subAdd(self, u.Toggle("Физическая вода (Water + блики)", self.State.PhysWater == true, function(v)
				self.State.PhysWater = v
				if self.Enabled then self:ApplyState() end
			end))
			u.Slider("Прозрачность океана %", 0, 95, self.State.Transparency or 20, function(v)
				self.State.Transparency = math.floor(v + 0.5)
				self.State.Hide = false
				if self.Enabled then self:ApplyState() end
			end)
			-- preview swatch
			local previewRow = u.Row(36)
			local previewSwatch = Instance.new("Frame")
			previewSwatch.Name = "OceanPreview"
			previewSwatch.Size = UDim2.new(1, -28, 1, -16)
			previewSwatch.Position = UDim2.new(0, 14, 0, 8)
			previewSwatch.BackgroundColor3 = self.State.CustomColor or (self.Original and self.Original.Color) or Color3.fromRGB(0, 100, 200)
			previewSwatch.BorderSizePixel = 0
			previewSwatch.Parent = previewRow
			UI.corner(previewSwatch, 8)
			UI.stroke(previewSwatch, 0.4, 1)
			local function refreshPreview()
				if previewSwatch and previewSwatch.Parent then
					previewSwatch.BackgroundColor3 = self.State.CustomColor or (self.Original and self.Original.Color) or Color3.fromRGB(0, 100, 200)
				end
			end

			local colorRow = u.Row(52)
			UI.button({
				Name = "ColorLabel", Parent = colorRow,
				Size = UDim2.new(1, -20, 0, 16), Position = UDim2.new(0, 14, 0, 4),
				BackgroundTransparency = 1, Stroke = false,
				Text = "Цвет океана",
				TextXAlignment = Enum.TextXAlignment.Left, TextSize = 12,
				Active = false, ThemeText = "sub", Font = Enum.Font.Gotham,
			})
			local oceanColors = {
				{Name = "Синий", Color = Color3.fromRGB(0, 100, 200)},
				{Name = "Бирюза", Color = Color3.fromRGB(0, 180, 200)},
				{Name = "Изумруд", Color = Color3.fromRGB(0, 180, 120)},
				{Name = "Фиолет", Color = Color3.fromRGB(120, 60, 200)},
				{Name = "Розовый", Color = Color3.fromRGB(200, 100, 150)},
				{Name = "Красный", Color = Color3.fromRGB(180, 40, 40)},
				{Name = "Ночь", Color = Color3.fromRGB(10, 10, 30)},
				{Name = "Луна", Color = Color3.fromRGB(200, 210, 230)},
			}
			for i, colorData in ipairs(oceanColors) do
				local btn = UI.button({
					Name = "Color_" .. colorData.Name, Parent = colorRow,
					Size = UDim2.fromOffset(26, 26),
					Position = UDim2.new(0, 14 + (i - 1) * 32, 1, -32),
					BackgroundColor3 = colorData.Color,
					BackgroundTransparency = 0,
					Text = "", Corner = 7,
					StrokeTransparency = 0.5,
				})
				btn.MouseButton1Click:Connect(function()
					self.State.CustomColor = colorData.Color
					if self.Enabled then self:ApplyState() end
					refreshPreview()
					playSound("silent")
					log("Цвет океана: " .. colorData.Name)
				end)
			end
			local matRow = u.Row(56)
			UI.button({
				Name = "MatLabel", Parent = matRow,
				Size = UDim2.new(1, -20, 0, 16), Position = UDim2.new(0, 14, 0, 4),
				BackgroundTransparency = 1, Stroke = false,
				Text = "Материал океана",
				TextXAlignment = Enum.TextXAlignment.Left, TextSize = 12,
				Active = false, ThemeText = "sub", Font = Enum.Font.Gotham,
			})
			local oceanMaterials = {
				{Name = "Вода", Mat = Enum.Material.Water},
				{Name = "Стекло", Mat = Enum.Material.Glass},
				{Name = "Неон", Mat = Enum.Material.Neon},
				{Name = "Лёд", Mat = Enum.Material.Ice},
				{Name = "Мрамор", Mat = Enum.Material.Marble},
				{Name = "Пластик", Mat = Enum.Material.SmoothPlastic},
				{Name = "Фольга", Mat = Enum.Material.Foil},
				{Name = "Металл", Mat = Enum.Material.Metal},
			}
			for i, matData in ipairs(oceanMaterials) do
				local row = math.floor((i - 1) / 4)
				local col = (i - 1) % 4
				local btn = UI.button({
					Name = "Mat_" .. matData.Name, Parent = matRow,
					Size = UDim2.fromOffset(90, 20),
					Position = UDim2.new(0, 14 + col * 96, 1, -26 - row * 22),
					BackgroundTransparency = 0.1, Text = matData.Name, TextSize = 11,
					ThemeBackground = "element", ThemeText = "text",
					Font = Enum.Font.Gotham, Corner = 6,
					StrokeTransparency = 0.6,
				})
				btn.MouseButton1Click:Connect(function()
					self:ApplyToOcean(function(part) part.Material = matData.Mat end)
					playSound("silent")
					log("Материал океана: " .. matData.Name)
				end)
			end
			local texRow = u.Row(48)
			local texInput = Instance.new("TextBox")
			texInput.Name = "OceanTexInput"
			texInput.Size = UDim2.new(1, -130, 1, -12)
			texInput.Position = UDim2.new(0, 12, 0, 6)
			texInput.BackgroundColor3 = currentPalette.element
			texInput.BackgroundTransparency = 0.1
			texInput.BorderSizePixel = 0
			texInput.Text = ""
			texInput.PlaceholderText = "rbxassetid своей текстуры (число)"
			texInput.PlaceholderColor3 = currentPalette.sub
			texInput.TextColor3 = currentPalette.text
			texInput.Font = Enum.Font.Code
			texInput.TextSize = 12
			texInput.TextXAlignment = Enum.TextXAlignment.Left
			texInput.ClearTextOnFocus = false
			texInput.Parent = texRow
			addThemed("element", texInput)
			addThemed("text", texInput)
			UI.corner(texInput, 10)
			UI.stroke(texInput, 0.6, 1)
			UI.padding(texInput, 10, 8, 0, 0)
			UI.focusFX(texInput)
			local applyTexBtn = UI.button({
				Name = "ApplyOceanTexBtn", Parent = texRow,
				Size = UDim2.fromOffset(100, 28), Position = UDim2.new(1, -114, 0.5, -14),
				BackgroundTransparency = 0.1, Text = "Применить", TextSize = 12,
				ThemeBackground = "element", ThemeText = "text", Font = Enum.Font.Gotham, Corner = 10,
			})
			UI.basicHover(applyTexBtn, 0.1, 0.03, 0.6, 0.08)
			applyTexBtn.MouseButton1Click:Connect(function()
				local assetId = trim(texInput.Text)
				if assetId == "" or not tonumber(assetId) then
					log("Вставь rbxassetid текстуры")
					playSound("silent")
					return
				end
				self:ApplyToOcean(function(part)
					for _, child in ipairs(part:GetChildren()) do
						if child.Name == "TesmaOceanTexture" then child:Destroy() end
					end
					local tex = Instance.new("Texture")
					tex.Name = "TesmaOceanTexture"
					tex.Texture = "rbxassetid://" .. assetId
					tex.Face = Enum.NormalId.Top
					tex.StudsPerTileU = 8
					tex.StudsPerTileV = 8
					tex.Transparency = 0
					tex.Parent = part
					Mods.Track(self, tex)
				end)
				log("Текстура океана применена")
				playSound("silent")
			end)
			local resetRow = u.Row(42)
			local resetBtn = UI.button({
				Name = "ResetOceanBtn", Parent = resetRow,
				Size = UDim2.new(1, -24, 1, -10), Position = UDim2.new(0, 12, 0.5, -14),
				BackgroundTransparency = 0.1, Text ="Сбросить океан", TextSize = 13,
				ThemeBackground = "element", ThemeText = "text", Font = Enum.Font.Gotham, Corner = 10,
			})
			UI.basicHover(resetBtn, 0.1, 0.03, 0.6, 0.08)
			resetBtn.MouseButton1Click:Connect(function()
				self.State.Hide = false
				self.State.Transparency = nil
				self.State.PhysWater = false
				self.State.CustomColor = nil
				self:Reset()
				refreshPreview()
				log("Океан сброшен к оригиналу")
				playSound("silent")
			end)
		end,
		OnEnable = function(self)
			self.OceanPart = self:FindOcean()
			if not self.OceanPart then
				log("Океан не найден на карте")
				return
			end
			if not self.Original then
				local sample = nil
				local parts = self:OceanParts()
				if #parts > 0 then sample = parts[1] end
				if not sample and self.OceanPart:IsA("BasePart") then sample = self.OceanPart end
				if sample then
					self.Original = {
						Color = sample.Color,
						Material = sample.Material,
						Transparency = sample.Transparency,
						Reflectance = sample.Reflectance or 0,
					}
				end
			end
			self:ApplyState()
		end,
		OnHeartbeat = function(self, dt)
			if not self.Enabled then return end
			if self.OceanPart and self.OceanPart.Parent then return end
			-- ocean was destroyed or never existed; try refind
			local newOcean = self:FindOcean()
			if newOcean and newOcean ~= self.OceanPart then
				self.OceanPart = newOcean
				self.Original = nil
				local parts = self:OceanParts()
				local sample = parts[1] or (newOcean:IsA("BasePart") and newOcean)
				if sample then
					self.Original = {
						Color = sample.Color,
						Material = sample.Material,
						Transparency = sample.Transparency,
						Reflectance = sample.Reflectance or 0,
					}
				end
				self:ApplyState()
				log("Океан перенайден")
			end
		end,
		OnDisable = function(self)
			if self.OceanPart and self.Original then
				self:ApplyToOcean(function(part)
					pcall(function()
						part.Color = self.Original.Color
						part.Material = self.Original.Material
						part.Transparency = self.Original.Transparency
						part.Reflectance = self.Original.Reflectance or 0
						for _, child in ipairs(part:GetChildren()) do
							if child.Name == "TesmaOceanTexture" then child:Destroy() end
						end
					end)
				end)
			end
			self.OceanPart = nil
			self.Original = nil
			self.State.Hide = false
			self.State.PhysWater = false
			self.State.Transparency = nil
			self.State.CustomColor = nil
		end,
	})

	-- ============================================================
	-- МОДУЛЬ: СПЕКТАТОР (свободная камера)
	-- ============================================================


-- ===== КОНЕЦ ЧАСТИ 4 ===== (следующая Часть 5: Вкладки (TabBuilders), Навигация, Старт)
	-- ============================================================
	-- ЧАСТЬ 6: ЗАЩИТА (только самозащита: без атак и без обхода античита)
	-- ============================================================
	-- ============================================================
	-- МОДУЛЬ: AEGIS-2 (единая сессия-FSM самозащиты)
	-- FSM: IDLE -> ENGAGED -> ESCAPE -> SAFE -> IDLE. Одно окно на сессию.
	-- Инварианты: якорь только при опоре; жёсткий TP <= 1/3 c; заморозки
	-- off при probe-окне; ресет только после unfreeze; struggle без КД;
	-- свипы каждый кадр; anti-void внутри held без вертикального TP.
	-- ============================================================



	-- ============================================================
	-- МОДУЛЬ: ANTI BLOB (защита от похищения блобменом / чужого сида)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ANTI FIRE (тушение себя)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ANTI BOOM (якорь при взрыве рядом)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ANTI LAG (чистка линий граба + детектор пакет-лага)
	-- ============================================================


	-- ============================================================
	-- ПОРТ ИЗ 1.3.0.txt: WaterWalk, AutoLeave, GrabLineFX, CustomSounds,
	-- MenuRestyle, KillStreaks, CoinStyle (AntiLag уже есть во вкладке Защита)
	-- ============================================================

	-- ============================================================
	-- МОДУЛЬ: ХОДЬБА ПО ОКЕАНУ
	-- ============================================================
	Mods.Register({
		Id = "WaterWalk",
		Tab = "Misc",
		Name = "Ходьба по океану",
		Icon = "",
		Desc = "",
		Defaults = {},
		Build = function(self, u)
			u.Section("Ходьба по океану")
			self._masterToggle = u.Toggle("Ходьба по океану", self.Enabled or self._wantEnabled == true, function(v)
				if v then Mods.Enable(self) else Mods.Disable(self) end
			end)
		end,
		FindOcean = function(self)
			local obj = nil
			pcall(function()
				local map = workspace:FindFirstChild("Map")
				local ah = map and map:FindFirstChild("AlwaysHereTweenedObjects")
				local oc = ah and ah:FindFirstChild("Ocean")
				obj = oc and (oc:FindFirstChild("Object") or oc:FindFirstChildWhichIsA("BasePart"))
			end)
			if not obj then
				pcall(function()
					for _, d in ipairs(workspace:GetDescendants()) do
						local ln = string.lower(d.Name)
						if d:IsA("BasePart") and (ln:find("ocean") or ln:find("water")) then obj = d break end
					end
				end)
			end
			return obj
		end,
		Apply = function(self, on)
			local o = self:FindOcean()
			if not o then log("Океан не найден") return end
			local targets = {}
			if o:IsA("BasePart") then table.insert(targets, o) end
			pcall(function()
				for _, c in ipairs(o:GetDescendants()) do
					if c:IsA("BasePart") then table.insert(targets, c) end
				end
			end)
			for _, p in ipairs(targets) do
				pcall(function() p.CanCollide = on end)
			end
			log("Ходьба по океану: " .. (on and "вкл" or "выкл"))
		end,
		OnEnable = function(self) self:Apply(true) end,
		OnDisable = function(self) self:Apply(false) end,
	})

	-- ============================================================
	-- МОДУЛЬ: АВТО-ЛИВ (пакет-лаг, спам линий, попытка кика, FPS)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: СКИНЫ ЛИНИИ ГРАБА (Beam.Texture) + иконки-превью
	-- ============================================================
	Mods.Register({
		Id = "GrabLineFX",
		Tab = "Visual",
		Name = "Скины линии",
		Icon = "",
		Desc = "",
		Defaults = {SkinIndex = 0, OnlyMine = false, Width = 0.5, Speed = 1},
		SKINS = {
			{Name = "Выкл", Tex = ""},
			{Name = "Цепь 1", Tex = "1284666395060514", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Цепь 2", Tex = "73368670987191", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Пульс", Tex = "82163767314193", Mode = Enum.TextureMode.Wrap, Speed = 2},
			{Name = "Канат", Tex = "78999022056924", Mode = Enum.TextureMode.Wrap, Speed = 0.5},
			{Name = "Змей", Tex = "81358145120405", Mode = Enum.TextureMode.Wrap, Speed = 1.5},
			{Name = "Лазер", Tex = "86522958725", Mode = Enum.TextureMode.Stretch, Speed = 0},
			{Name = "Пузырьки", Tex = "1249690853", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Соус", Tex = "18837732116", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Чайник", Tex = "9142429571", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Донат", Tex = "8933355899", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Солнце", Tex = "852912429527166", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Sparkles (встр.)", Tex = "rbxasset://textures/particles/sparkles_main.dds", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Beam (moongui)", Tex = "12781852245", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Lightning", Tex = "446111271", Mode = Enum.TextureMode.Wrap, Speed = 2.5},
			{Name = "Heartrate", Tex = "5830549480", Mode = Enum.TextureMode.Wrap, Speed = 1.5},
			{Name = "Chain (моон)", Tex = "9632168658", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Glitch", Tex = "8089467613", Mode = Enum.TextureMode.Static, Speed = 0},
			{Name = "Swirl", Tex = "5638168605", Mode = Enum.TextureMode.Wrap, Speed = 1.5},
			{Name = "Синий лазер", Tex = "6060542021", Mode = Enum.TextureMode.Wrap, Speed = 2},
			{Name = "Тайкун стрелка", Tex = "7791559535", Mode = Enum.TextureMode.Static, Speed = -1},
			{Name = "NextBot свечение", Tex = "10362146767", Mode = Enum.TextureMode.Stretch, Speed = 0},
			{Name = "Деко-балка", Tex = "4768994854", Mode = Enum.TextureMode.Static, Speed = 0},
			{Name = "Вода (поток)", Tex = "16808804567", Mode = Enum.TextureMode.Wrap, Speed = 0.4},
			{Name = "Пена водопад", Tex = "4787437624", Mode = Enum.TextureMode.Wrap, Speed = 0.4},
			{Name = "Густая пена", Tex = "16829556885", Mode = Enum.TextureMode.Wrap, Speed = 0.5},
			{Name = "Сетчатая пена", Tex = "16808075391", Mode = Enum.TextureMode.Wrap, Speed = 0.5},
			{Name = "Радужный нимб", Tex = "16828911033", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Туман", Tex = "16830667309", Mode = Enum.TextureMode.Wrap, Speed = 0.3},
			{Name = "Полосатый", Tex = "91049678", Mode = Enum.TextureMode.Wrap, Speed = 1},
			{Name = "Белое кольцо", Tex = "1266170131", Mode = Enum.TextureMode.Stretch, Speed = 0},
		},
		Build = function(self, u)
			u.Section("Скины линии граба")
			self._subRows = self._subRows or {}
			local function trackRow(row)
				if row then table.insert(self._subRows, row) end
				return row
			end
			self._masterToggle = u.Toggle("Скины линии граба", self.Enabled or self._wantEnabled == true, function(v)
				if v then Mods.Enable(self) else Mods.Disable(self) end
				subShow(self, v)
			end)
			do
				local names = {}
				for _, sk in ipairs(self.SKINS) do
					names[#names + 1] = sk.Name
				end
				local startSkin = (self.SKINS[(self.State.SkinIndex or 0) + 1] or self.SKINS[1]).Name
				self._skinDD = u.Dropdown("Скин", names, startSkin, function(name)
					for i, sk in ipairs(self.SKINS) do
						if sk.Name == name then
							if (self.State.SkinIndex or 0) ~= i - 1 or self.CustomTex then
								self.State.SkinIndex = i - 1
								self.CustomTex = nil
								if self._skinLabel then
									self._skinLabel.Text = "Скин: " .. name
								end
								if self.Enabled then
									self:Rescan()
								end
							end
							break
						end
					end
				end)
				subAdd(self, self._skinDD)
			end
			self.IconButtons = {}
			local iconRows = {}
			for i, skin in ipairs(self.SKINS) do
				local colIdx = (i - 1) % 6
				if colIdx == 0 then
					self._iconRow = trackRow(u.Row(50))
					iconRows[#iconRows + 1] = self._iconRow
				end
				local b = UI.button({
					Name = "SkinIcon" .. i, Parent = self._iconRow,
					Size = UDim2.fromOffset(42, 42),
					Position = UDim2.new(0, 12 + colIdx * 46, 0.5, -21),
					BackgroundTransparency = 0.25, Text = "", Corner = 9, StrokeTransparency = 0.6,
				})
				if skin.Tex ~= "" then
					local img = Instance.new("ImageLabel")
					img.Name = "Prev"
					img.Size = UDim2.fromScale(0.86, 0.86)
					img.Position = UDim2.new(0.07, 0, 0.07, 0)
					img.BackgroundTransparency = 1
					img.Image = self:FullTex(skin.Tex)
					img.ScaleType = Enum.ScaleType.Tile
					img.TileSize = UDim2.new(0, 30, 0, 30)
					img.Parent = b
				else
					b.Text =""
					b.TextSize = 16
				end
				b.MouseButton1Click:Connect(function()
					self.State.SkinIndex = i - 1
					self.CustomTex = nil
					if self._skinLabel then self._skinLabel.Text = "Скин: " .. skin.Name end
					if self.Enabled then self:Rescan() end
					if self._skinDD then self._skinDD.set(skin.Name) end
					playSound("silent")
				end)
				table.insert(self.IconButtons, b)
			end
			local nameRow = trackRow(u.Row(36))
			self._skinLabel = UI.button({Name = "SkinNameLabel", Parent = nameRow,
				Size = UDim2.new(1, -24, 1, 0), Position = UDim2.new(0, 12, 0, 0),
				BackgroundTransparency = 1, Stroke = false,
				Text = "Скин: " .. (self.SKINS[(self.State.SkinIndex or 0) + 1] or self.SKINS[1]).Name,
				TextXAlignment = Enum.TextXAlignment.Left, TextSize = 14,
				Active = false, ThemeText = "text", Font = Enum.Font.Gotham})
			subAdd(self, u.Slider("Толщина линии", 0.1, 2, self.State.Width or 0.5, function(v) self.State.Width = v end))
			subAdd(self, u.Slider("Скорость текстуры", 0, 5, self.State.Speed or 1, function(v) self.State.Speed = v end))
			subAdd(self, u.Toggle("Только мои линии", self.State.OnlyMine == true, function(v) self.State.OnlyMine = v end))
			subAdd(self, u.Input("Свой rbxassetid", "", "число, свой скин линии", function(v)
				local id = trim(tostring(v or ""))
				if id == "" or not tonumber(id) then
					return
				end
				self.CustomTex = id
				if self._skinLabel then self._skinLabel.Text = "Скин: свой #" .. id end
				if self.Enabled then self:Rescan() end
			end))
			subShow(self, self.Enabled or self._wantEnabled == true)
		end,
		FullTex = function(self, raw)
			if not raw or raw == "" then return "" end
			if raw:sub(1, 8) == "rbxasset" or raw:sub(1, 4) == "http" then return raw end
			return "rbxassetid://" .. raw
		end,
		IsLine = function(self, v)
			return v:IsA("Beam") or (typeof(v.Name) == "string" and v.Name:lower():find("line") ~= nil)
		end,
		Mine = function(self, v)
			local ch = player.Character
			if not ch then return false end
			if v:IsA("Beam") and v.Attachment0 and v.Attachment0:IsDescendantOf(ch) then return true end
			local node = v
			for i = 1, 6 do
				node = node.Parent
				if not node then return false end
				if node == ch then return true end
			end
			return false
		end,
		Apply = function(self, b)
			if not b or not b.Parent then return end
			if not self.Saved then self.Saved = setmetatable({}, {__mode = "k"}) end
			if not self.Saved[b] then
				self.Saved[b] = {Tex = b.Texture, Mode = b.TextureMode, Sp = b.TextureSpeed, W0 = b.Width0, W1 = b.Width1, Em = b.LightEmission}
			end
			local skin = self.SKINS[(self.State.SkinIndex or 0) + 1] or self.SKINS[1]
			pcall(function()
				if self.CustomTex then
					b.Texture = self:FullTex(self.CustomTex)
				elseif skin.Tex ~= "" then
					b.Texture = self:FullTex(skin.Tex)
				else
					b.Texture = self.Saved[b].Tex
				end
				b.TextureMode = skin.Mode or Enum.TextureMode.Wrap
				b.TextureSpeed = self.State.Speed or skin.Speed or 1
				local w = self.State.Width or 0.5
				b.Width0 = w
				b.Width1 = w
				b.LightEmission = 0.6
			end)
		end,
		Restore = function(self, b)
			local s = self.Saved and self.Saved[b]
			if not s or not b.Parent then return end
			pcall(function()
				b.Texture = s.Texture
				b.TextureMode = s.Mode
				b.TextureSpeed = s.Sp
				b.Width0 = s.W0
				b.Width1 = s.W1
				b.LightEmission = s.Em
			end)
		end,
		Rescan = function(self)
			if not self.Saved then return end
			for beam, _ in pairs(self.Saved) do
				if beam and beam.Parent then
					if self.State.OnlyMine == true and not self:Mine(beam) then continue end
					self:Apply(beam)
				end
			end
		end,
		FullScan = function(self)
			pcall(function()
				for _, v in ipairs(workspace:GetDescendants()) do
					if self:IsLine(v) then
						if self.State.OnlyMine == true and not self:Mine(v) then continue end
						self:Apply(v)
					end
				end
			end)
		end,
		OnEnable = function(self)
			self.Saved = setmetatable({}, {__mode = "k"})
			Mods.Connect(self, workspace.DescendantAdded:Connect(function(v)
				if self.Enabled and self:IsLine(v) then
					if self.State.OnlyMine == true and not self:Mine(v) then return end
					task.defer(function() self:Apply(v) end)
				end
			end))
			Mods.Connect(self, RunService.Heartbeat:Connect(function()
				if not self.Enabled then return end
				self._acc = (self._acc or 0) + 1
				if self._acc < 180 then return end
				self._acc = 0
				self:Rescan()
			end))
			self:FullScan()
		end,
		OnDisable = function(self)
			if self.Saved then
				for b in pairs(self.Saved) do self:Restore(b) end
			end
			self.Saved = nil
		end,
	})

	-- ============================================================
	-- МОДУЛЬ: СВОИ ЗВУКИ (подмена SoundId по имени звука)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: РЕСТАЙЛ МЕНЮ ИГРЫ (MenuGui → стиль Tesma)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: КИЛЛ-СТРИКИ В СТИЛЕ DOTA 2 (баннер, фразы, таймеры)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: ИКОНКА МОНЕТ → КРИСТАЛЛ ФОСФОРА (подмена в game-балансе)
	-- ============================================================
	Mods.Register({
		Id = "CoinStyle",
		Tab = "Visual",
		Name = "Стиль монет",
		Icon = "",
		Desc = "",
		Defaults = {},
		Build = function(self, u)
			u.Section("Стиль монет")
			self._masterToggle = u.Toggle("Иконка кристалла + новый шрифт у баланса", self.Enabled or self._wantEnabled == true, function(v)
				if v then Mods.Enable(self) else Mods.Disable(self) end
			end)
		end,
		CRYSTAL_ID = "rbxassetid://117047005144143", -- изображение-логотип Tesma
		NEW_FONT    = Enum.Font.GothamBold, -- жирный шрифт цифр баланса (Font-объекты движок не принимает)
		-- это иконка монеты? (квадратная, маленькая, не пустая)
		IsCoinIcon = function(self, img)
			if not img or (not img:IsA("ImageLabel") and not img:IsA("ImageButton")) then return false end
			if img.Image == "" then return false end
			if img.Image == self.CRYSTAL_ID then return false end
			local n = (img.Name or ""):lower()
			if n:find("coin") or n:find("money") or n:find("cash") or n:find("dollar") or n:find("gem") or n:find("icon") or n:find("валюта") or n:find("монет") then
				return true
			end
			local sz = img.AbsoluteSize
			-- маленькая и более-менее квадратная — типичная иконка
			if sz.X > 0 and sz.Y > 0 and sz.X <= 80 and sz.Y <= 80 and math.abs(sz.X - sz.Y) <= 24 then
				return true
			end
			return false
		end,
		-- это текст баланса? (содержит число, не слишком короткое/длинное)
		IsBalanceText = function(self, lbl)
			if not lbl or not (lbl:IsA("TextLabel") or lbl:IsA("TextButton")) then return false end
			local t = lbl.Text or ""
			local cleaned = t:gsub("[%s,%.%-%+%_%$%a]", "")
			if cleaned:match("^%d+$") and #cleaned >= 1 and #cleaned <= 16 then
				return true
			end
			return false
		end,
		-- ищем ближайшую иконку к балансовому TextLabel (в parent и в parent.parent, и в children)
		FindIconForBalance = function(self, balanceLabel)
			if not balanceLabel then return nil end
			-- 1) известный путь игры: MenuGui.TopRight.CoinsFrame.CoinsDisplay (замочек сидит там)
			local ok, known = pcall(function()
				local pg = player:FindFirstChild("PlayerGui")
				local menu = pg and (pg:FindFirstChild("MenuGui") or pg:FindFirstChild("Menu"))
				local top = menu and (menu:FindFirstChild("TopRight") or menu:FindFirstChild("TopBar"))
				local cf = top and (top:FindFirstChild("CoinsFrame") or top)
				local cd = cf and cf:FindFirstChild("CoinsDisplay")
				if not cd then return nil end
				local ci = cd:FindFirstChild("CoinImage")
				if ci and ci.Image ~= "" and ci.Image ~= self.CRYSTAL_ID then return ci end
				for _, c in ipairs(cd:GetChildren()) do
					if (c:IsA("ImageLabel") or c:IsA("ImageButton")) and c.Image ~= "" and c.Image ~= self.CRYSTAL_ID then
						return c
					end
				end
				return nil
			end)
			if ok and known then return known end
			local sources = {}
			local p1 = balanceLabel.Parent
			if p1 then table.insert(sources, p1) end
			if p1 and p1.Parent then table.insert(sources, p1.Parent) end
			-- ищем ImageLabel рядом (siblings + parent's children)
			for _, src in ipairs(sources) do
				for _, c in ipairs(src:GetChildren()) do
					if c ~= balanceLabel and self:IsCoinIcon(c) then
						return c
					end
				end
			end
			-- рекурсивно в parent.parent (1 уровень)
			if p1 and p1.Parent then
				for _, c in ipairs(p1.Parent:GetChildren()) do
					if c:IsA("Frame") or c:IsA("TextButton") then
						for _, gc in ipairs(c:GetChildren()) do
							if self:IsCoinIcon(gc) then return gc end
						end
					end
				end
			end
			return nil
		end,
		-- ищем первый подходящий TextLabel баланса в PlayerGui
		FindBalance = function(self)
			local pg = player:FindFirstChild("PlayerGui")
			if not pg then return nil end
			-- приоритет: TopRight / TopBar / HUD в MenuGui
			local found
			pcall(function()
				local menu = pg:FindFirstChild("MenuGui") or pg:FindFirstChild("Menu")
				if not menu then return end
				local top = menu:FindFirstChild("TopRight") or menu:FindFirstChild("TopBar") or menu:FindFirstChild("HUD") or menu
				for _, d in ipairs(top:GetDescendants()) do
					if self:IsBalanceText(d) then found = d; return end
				end
			end)
			if found then return found end
			-- fallback: по всему PlayerGui
			pcall(function()
				for _, d in ipairs(pg:GetDescendants()) do
					if self:IsBalanceText(d) then found = d; return end
				end
			end)
			return found
		end,
		-- находим контейнер дисплея монет
		FindCoinDisplay = function(self)
			local ok, cd = pcall(function()
				local pg = player:FindFirstChild("PlayerGui")
				if not pg then return nil end
				local menu = pg:FindFirstChild("MenuGui")
				local top = menu and menu:FindFirstChild("TopRight")
				local cf = top and top:FindFirstChild("CoinsFrame")
				if cf and cf:FindFirstChild("CoinsDisplay") then return cf:FindFirstChild("CoinsDisplay") end
				for _, d in ipairs(pg:GetDescendants()) do
					if d.Name == "CoinsDisplay" then return d end
				end
				return nil
			end)
			if ok then return cd end
			return nil
		end,
		-- есть ли в тексте эмодзи-иконка (замочек и т.п.)
		HasEmojiIcon = function(self, text)
			if typeof(text) ~= "string" or text == "" then return false end
			local hit = false
			pcall(function()
				for _, cp in utf8.codes(text) do
					if (cp >= 0x1F000 and cp <= 0x1FAFF) or (cp >= 0x2600 and cp <= 0x27BF) then
						hit = true
						break
					end
				end
			end)
			return hit
		end,
		-- держим замену: игра любит перерисовывать свой HUD
		WatchCoin = function(self, obj, prop, desired)
			self._coinConns = self._coinConns or {}
			if self._coinConns[obj] then return end
			self._coinConns[obj] = true
			Mods.Connect(self, obj:GetPropertyChangedSignal(prop):Connect(function()
				if self.Enabled and obj.Parent and obj[prop] ~= desired then
					obj[prop] = desired
				end
			end))
		end,
		-- главная замена: картинка ИЛИ эмодзи-текст на кристалл
		ReplaceCoinIcons = function(self)
			local DIAMOND = utf8.char(0x1F48E)
			local done = 0
			local cd = self:FindCoinDisplay()
			local scopes = {}
			if cd then
				table.insert(scopes, cd)
				if cd.Parent then table.insert(scopes, cd.Parent) end
			end
			for _, scope in ipairs(scopes) do
				for _, c in ipairs(scope:GetDescendants()) do
					if (c:IsA("ImageLabel") or c:IsA("ImageButton")) and c.Image ~= "" and c.Image ~= self.CRYSTAL_ID then
						self.Saved[c] = {image = c.Image}
						c.Image = self.CRYSTAL_ID
						self:WatchCoin(c, "Image", self.CRYSTAL_ID)
						done = done + 1
					elseif c:IsA("TextLabel") and self:HasEmojiIcon(c.Text) then
						self.Saved[c] = {text = c.Text}
						c.Text = ""
						if not c:FindFirstChild("TesmaCoinDecal") then
							local img = Instance.new("ImageLabel")
							img.Name = "TesmaCoinDecal"
							img.Size = UDim2.fromScale(1, 1)
							img.Position = UDim2.fromScale(0, 0)
							img.BackgroundTransparency = 1
							img.Image = self.CRYSTAL_ID
							img.Parent = c
						end
						self:WatchCoin(c, "Text", "")
						done = done + 1
					end
				end
				if done > 0 then break end
			end
			return done
		end,
		Apply = function(self)
			local balanceLabel = self:FindBalance()
			if not balanceLabel then
				if not self._warnedNoBalance then
					self._warnedNoBalance = true
					log("CoinStyle: HUD баланса ещё не загрузился — применю при появлении")
				end
				return
			end
			self.Saved = self.Saved or {}
			-- подменяем шрифт + белый цвет
			if balanceLabel.Font ~= self.NEW_FONT or balanceLabel.TextColor3 ~= Color3.fromRGB(255, 255, 255) then
				self.Saved[balanceLabel] = self.Saved[balanceLabel] or {}
				self.Saved[balanceLabel].Font = balanceLabel.Font
				self.Saved[balanceLabel].color = balanceLabel.TextColor3
				balanceLabel.Font = self.NEW_FONT
				balanceLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
			end
			-- иконка: сначала дисплей монет, потом эвристика рядом с балансом
			local n = self:ReplaceCoinIcons()
			if n == 0 then
				local icon = self:FindIconForBalance(balanceLabel)
				if icon then
					self.Saved[icon] = {image = icon.Image}
					icon.Image = self.CRYSTAL_ID
					self:WatchCoin(icon, "Image", self.CRYSTAL_ID)
					n = 1
				end
			end
			if not self._loggedApply then
				self._loggedApply = true
				log(n > 0 and "CoinStyle применён: логотип + жирный белый шрифт" or "CoinStyle применён: жирный белый шрифт")
			end
		end,
		OnEnable = function(self)
			self.Saved = {}
			self._loggedApply = false
			self._warnedNoBalance = false
			self:Apply()
			-- следим за появлением нового TextLabel баланса
			local pg = player:FindFirstChild("PlayerGui")
			if pg then
				Mods.Connect(self, pg.DescendantAdded:Connect(function(d)
					task.defer(function()
						if not self.Enabled then return end
						if self:IsBalanceText(d) then
							self.Saved = self.Saved or {}
							if d.Font ~= self.NEW_FONT or d.TextColor3 ~= Color3.fromRGB(255, 255, 255) then
								self.Saved[d] = self.Saved[d] or {}
								self.Saved[d].Font = d.Font
								self.Saved[d].color = d.TextColor3
								d.Font = self.NEW_FONT
								d.TextColor3 = Color3.fromRGB(255, 255, 255)
							end
							self:ReplaceCoinIcons()
						end
					end)
				end))
			end
		end,
		OnDisable = function(self)
			if self.Saved then
				for obj, val in pairs(self.Saved) do
														if obj and obj.Parent then
						pcall(function()
							local fcd = obj:FindFirstChild("TesmaCoinDecal")
							if fcd then fcd:Destroy() end
							if typeof(val) == "table" then
								if val.image then obj.Image = val.image end
								if val.text then obj.Text = val.text end
								if val.Font then obj.Font = val.Font end
									if val.color then obj.TextColor3 = val.color end
							elseif typeof(val) == "string" then
								obj.Image = val
							end
						end)
					end
				end
			end
			self.Saved = nil
			log("CoinStyle: оригинальный шрифт и иконка возвращены")
		end,
	})

	-- ============================================================
	-- МОДУЛЬ: КОСМЕТИКА ПЕРСОНАЖА (Visual; Korblox + Headless)
	-- Чисто клиентский визуал: другие игроки видят обычного персонажа.
	-- Headless: с головы сносится лицо/меш, ставится пень-меш; опция — полностью невидимая голова.
	-- Korblox: правая нога скрывается, вместо неё клиентская культя на вельде.
	-- Респавн: повторное применение по флагу, иначе косметика слетает.
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: РАСКРАСКА ДОСОК (Visual; цвет + текст на своих паллетах)
	-- Клиентский визуал: колёсико цвета доски (с затемнением к центру),
	-- колёсико цвета текста, надпись через SurfaceGui на верхней грани.
	-- По умолчанию: чёрная доска, белый текст "Tesma".
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: BOOST FPS MAP (Maps; блокаут-арена в стиле dust2)
	-- ============================================================


	-- ============================================================
	-- МОДУЛЬ: РЕСТАЙЛ КАРТЫ (Maps; перекраска острова в стиль dust2)
	-- ============================================================

	-- ============================================================

	-- build every module's UI, then enable the ones that were on last time
	Mods.AttachAll()

	-- cleanup hook used by Tesma's unload
	F.portedCleanup = function()
		for _, c in ipairs(Mods.conns or {}) do
			pcall(function()
				c:Disconnect()
			end)
		end
		for _, mod in ipairs(Mods.All()) do
			pcall(Mods.Disable, mod)
		end
		pcall(function()
			gui:Destroy()
		end)
	end
end

local okF, errF = pcall(portedMain)
if not okF then
	warn("[Tesma] ported modules error: " .. tostring(errF))
end
end

-- Misc: spawn pallet
local SP = Tabs.Misc:AddLeftGroupbox("Spawn Pallet", "blocks")

SP:AddToggle("PalletBtnToggle", {
	Text = "Spawn Pallet Button",
	Default = false,
	Callback = function(arg)
		palletBtn.Visible = arg
	end,
})

SP:AddToggle("PalletLock", {
	Text = "Lock Button Position",
	Default = false,
	Callback = function(arg)
		PB.locked = arg
	end,
})

SP:AddSlider("PalletBtnSize", {
	Text = "Button Size",
	Default = 46,
	Min = 30,
	Max = 90,
	Rounding = 0,
	Compact = true,
	Callback = function(arg)
		PB.size = arg
		palletBtn.Size = UDim2.fromOffset(arg, arg)
	end,
})

SP:AddInput("PalletToy", {
	Finished = false,
	ClearTextOnFocus = false,
	Text = "Toy Name",
	Placeholder = "PalletLightBrown",
	Default = PB.toy,
	Callback = function(arg)
		if arg and arg ~= "" then
			PB.toy = arg
		end
	end,
})

SP:AddButton({
	Text = "Spawn Pallet Now",
	Func = function()
		spawnPallet()
	end,
})

-- button position lives in two sliders (percent of the screen) so the config saves and restores it; dragging the P square updates them
local function applyPalletBtnPos()
	palletBtn.Position = UDim2.fromScale(PB.px / 100, PB.py / 100)
end

SP:AddSlider("PalletBtnX", {
	Text = "Button X (%)",
	Default = PB.px,
	Min = 0,
	Max = 100,
	Rounding = 2,
	Compact = true,
	Callback = function(arg)
		PB.px = arg
		applyPalletBtnPos()
	end,
})

SP:AddSlider("PalletBtnY", {
	Text = "Button Y (%)",
	Default = PB.py,
	Min = 0,
	Max = 100,
	Rounding = 2,
	Compact = true,
	Callback = function(arg)
		PB.py = arg
		applyPalletBtnPos()
	end,
})

F.palletBtnMoved = function()
	local vp = hud.AbsoluteSize
	if vp.X <= 0 or vp.Y <= 0 then
		return
	end
	local p = palletBtn.Position
	local x = math.floor(math.clamp((p.X.Scale + p.X.Offset / vp.X) * 100, 0, 100) * 100 + 0.5) / 100
	local y = math.floor(math.clamp((p.Y.Scale + p.Y.Offset / vp.Y) * 100, 0, 100) * 100 + 0.5) / 100
	PB.px, PB.py = x, y
	pcall(function()
		Options.PalletBtnX:SetValue(x)
	end)
	pcall(function()
		Options.PalletBtnY:SetValue(y)
	end)
	applyPalletBtnPos()
end

SP:AddLabel("Spawns the pallet the Resonance way: at your camera, rotated like the game placement. Tap the P square to spawn, drag to move it, Lock freezes its position. The position is saved in configs.", true)

---------------------------------------------------------------- Pallet Lock
-- While a pallet is in your hand you are pinned on top of it and only steer the line; let go and the lock stops (you keep standing/riding it, free) until you grab a pallet again.
-- The snap runs before AND after every physics step and your velocity is copied from the pallet, so a sharp camera flick
-- (the pallet shoots up or sideways) cannot throw you off it.
local PLG = Tabs.Misc:AddRightGroupbox("Pallet Lock", "lock")
do
	local plOn = false
	local plHeld = nil

	local function plIsPallet(part)
		if not (part and part:IsA("BasePart")) then
			return false
		end
		local m = part:FindFirstAncestorOfClass("Model")
		if m and Players:GetPlayerFromCharacter(m) then
			return false
		end
		if part.Name:lower():find("pallet", 1, true) then
			return true
		end
		local p = part.Parent
		while p and p ~= Workspace and not p.Name:find("SpawnedInToys", 1, true) do
			if p.Name:lower():find("pallet", 1, true) then
				return true
			end
			p = p.Parent
		end
		return false
	end

	-- highest point of the whole pallet (works when it is tilted too)
	local function plTop(part)
		local cf, size
		local m = part:FindFirstAncestorOfClass("Model")
		if m and m.Parent and m ~= char then
			local ok, bcf, bsize = pcall(m.GetBoundingBox, m)
			if ok then
				cf, size = bcf, bsize
			end
		end
		cf = cf or part.CFrame
		size = size or part.Size
		local halfH = (math.abs(cf.RightVector.Y) * size.X + math.abs(cf.UpVector.Y) * size.Y + math.abs(cf.LookVector.Y) * size.Z) / 2
		return cf.Position + Vector3.new(0, halfH, 0)
	end

	-- let go: you are not tied any more, you keep the pallet's speed and simply stand/ride on it like without the lock
	local function plRelease()
		local held = plHeld
		plHeld = nil
		local _, hrp = getHRH(char)
		if hrp then
			pcall(function()
				hrp.AssemblyLinearVelocity = (held and held.Parent) and held.AssemblyLinearVelocity or hrp.AssemblyLinearVelocity
				hrp.AssemblyAngularVelocity = Vector3.zero
			end)
		end
	end

	local function plSnap(held)
		local _, hrp, hum = getHRH(char)
		if not (hrp and hum and hum.Health > 0) then
			return
		end
		local stand = (hum.RigType == Enum.HumanoidRigType.R6) and 3 or (hum.HipHeight + hrp.Size.Y / 2)
		local pos = plTop(held) + Vector3.new(0, stand + 0.1, 0)
		local look = hrp.CFrame.LookVector
		local flat = Vector3.new(look.X, 0, look.Z)
		if flat.Magnitude < 0.001 then
			flat = Vector3.new(0, 0, -1)
		end
		hrp.CFrame = CFrame.lookAt(pos, pos + flat.Unit)
		hrp.AssemblyLinearVelocity = held.AssemblyLinearVelocity
		hrp.AssemblyAngularVelocity = Vector3.zero
	end

	local plMissTicks = 0
	local plMissLimit = 6 -- ~0.1s at 60fps grace, so one unreplicated frame doesn't drop the lock

	local function plTick()
		if not plOn then
			plMissTicks = 0
			return
		end
		local held = getGrabbed()
		if held and held.Parent and plIsPallet(held) then
			plMissTicks = 0
			plHeld = held
			pcall(plSnap, held)
		elseif plHeld and plHeld.Parent then
			plMissTicks = plMissTicks + 1
			if plMissTicks >= plMissLimit then
				plMissTicks = 0
				plRelease()
			else
				-- still hold position for a few ticks in case GrabPart/WeldConstraint
				-- just hasn't replicated back yet (grab line briefly re-attaching)
				pcall(plSnap, plHeld)
			end
		elseif plHeld then
			plMissTicks = 0
			plRelease()
		end
	end

	track(RunService.Heartbeat:Connect(plTick))

	PLG:AddToggle("PalletLockOn", {
		Text = "Pallet Lock",
		Default = false,
		Tooltip = "Grab a pallet and you stand on top of it; let go and the lock stops",
		Callback = function(arg)
			plOn = arg
			if not arg and plHeld then
				plRelease()
			end
		end,
	})
	PLG:AddLabel("Nothing changes until you grab a pallet. While it is in your hand you are pinned on it and still control the line. Letting go turns the lock off until the next grab.", true)
end


-- Toys FX / World FX tabs
do
local PFX, AMB, POST, TIME, RING, SELF, FLG, LFX = FX.PFX, FX.AMB, FX.POST, FX.TIME, FX.RING, FX.SELF, FX.FLG, FX.LFX
local function tog(box, id, text, tbl, key, cb)
	box:AddToggle(id, {
		Text = text,
		Default = tbl[key],
		Callback = function(v)
			tbl[key] = v
			if cb then
				cb(v)
			end
		end,
	})
end

local function sld(box, id, text, tbl, key, mn, mx, rnd)
	box:AddSlider(id, {
		Text = text,
		Default = tbl[key],
		Min = mn,
		Max = mx,
		Rounding = rnd or 0,
		Compact = true,
		Callback = function(v)
			tbl[key] = v
		end,
	})
end

local function col(box, id, text, tbl, key)
	box:AddLabel(text):AddColorPicker(id, {
		Default = tbl[key],
		Callback = function(v)
			tbl[key] = v
		end,
	})
end

local function dd(box, id, text, tbl, key, values, cb)
	box:AddDropdown(id, {
		Text = text,
		Values = values,
		Default = tbl[key],
		Multi = false,
		Callback = function(v)
			tbl[key] = v
			if cb then
				cb(v)
			end
		end,
	})
end

-- ===== Toys FX =====
local G1 = Tabs.ToysFX:AddLeftGroupbox("Pallet Trails", "sparkles")
local G2 = Tabs.ToysFX:AddLeftGroupbox("Pallet Particles", "sparkle")
local G3 = Tabs.ToysFX:AddLeftGroupbox("Pallet Glow", "sun")
local G4 = Tabs.ToysFX:AddRightGroupbox("Line FX", "wrench")
local G5 = Tabs.ToysFX:AddRightGroupbox("Fling FX", "rocket")

dd(G1, "FxPalScope", "Pallets Of", PFX, "scope", { "Mine", "Everyone" })
tog(G1, "FxPalTrail", "Trails", PFX, "trail")
sld(G1, "FxPalCount", "Trail Count", PFX, "count", 1, 16, 0)
sld(G1, "FxPalLife", "Trail Length (sec)", PFX, "life", 0.2, 4, 1)
sld(G1, "FxPalWidth", "Trail Width (thin = small)", PFX, "width", 0.02, 3, 2)
sld(G1, "FxPalTr", "Trail Transparency", PFX, "trTr", 0, 0.9, 2)
sld(G1, "FxPalEm", "Trail Glow", PFX, "emission", 0, 1, 2)
col(G1, "FxPalC1", "Trail Color Start", PFX, "c1")
col(G1, "FxPalC2", "Trail Color End", PFX, "c2")
tog(G1, "FxPalRain", "Rainbow Trails", PFX, "rainbow")

tog(G2, "FxPalPart", "Particles", PFX, "particles")
sld(G2, "FxPalPRate", "Rate", PFX, "pRate", 1, 200, 0)
sld(G2, "FxPalPSize", "Size", PFX, "pSize", 0.1, 3, 1)
sld(G2, "FxPalPSpeed", "Speed", PFX, "pSpeed", 0, 20, 1)
sld(G2, "FxPalPLife", "Lifetime", PFX, "pLife", 0.3, 5, 1)
col(G2, "FxPalPColor", "Particle Color", PFX, "pColor")

tog(G3, "FxPalGlow", "Outline Glow", PFX, "glow")
col(G3, "FxPalGFill", "Fill Color", PFX, "gFill")
col(G3, "FxPalGOut", "Outline Color", PFX, "gOut")
sld(G3, "FxPalGTr", "Fill Transparency", PFX, "gFillTr", 0, 1, 2)
tog(G3, "FxPalGTop", "Visible Through Walls", PFX, "gTop")
tog(G3, "FxPalLight", "Point Light", PFX, "light")
col(G3, "FxPalLColor", "Light Color", PFX, "lColor")
sld(G3, "FxPalLRange", "Light Range", PFX, "lRange", 4, 60, 0)
sld(G3, "FxPalLBright", "Light Brightness", PFX, "lBright", 0.5, 10, 1)
tog(G3, "FxPalNeon", "Neon Material", PFX, "neon")

tog(G4, "FxLnWidth", "Custom Width", LFX, "width")
sld(G4, "FxLnW", "Width", LFX, "wVal", 0.1, 3, 2)
tog(G4, "FxLnPulse", "Pulse Width", LFX, "pulse")
sld(G4, "FxLnPSpeed", "Pulse Speed", LFX, "pSpeed", 1, 20, 1)
sld(G4, "FxLnPAmt", "Pulse Amount", LFX, "pAmt", 0.1, 0.9, 2)
tog(G4, "FxLnGlow", "Glow", LFX, "glow")
sld(G4, "FxLnEm", "Glow Amount", LFX, "emission", 0, 1, 2)
tog(G4, "FxLnTrans", "Custom Transparency", LFX, "trans")
sld(G4, "FxLnT", "Transparency", LFX, "tVal", 0, 0.95, 2)
tog(G4, "FxLnCurve", "Wavy Line", LFX, "curve")
sld(G4, "FxLnCurveV", "Wave Size", LFX, "cVal", -10, 10, 1)
sld(G4, "FxLnSegs", "Smoothness", LFX, "segs", 1, 60, 0)
tog(G4, "FxLnRain", "Rainbow Line", LFX, "rainbow")
sld(G4, "FxLnRSpeed", "Rainbow Speed", LFX, "rSpeed", 0.05, 2, 2)
tog(G4, "FxLnSparks", "Sparks At Grab", LFX, "sparks")
sld(G4, "FxLnSRate", "Spark Rate", LFX, "sRate", 1, 200, 0)
sld(G4, "FxLnSSize", "Spark Size", LFX, "sSize", 0.1, 2, 2)
col(G4, "FxLnSColor", "Spark Color", LFX, "sColor")
tog(G4, "FxLnLight", "Grab Light", LFX, "light")
col(G4, "FxLnLColor", "Light Color", LFX, "lColor")
sld(G4, "FxLnLRange", "Light Range", LFX, "lRange", 4, 40, 0)
sld(G4, "FxLnLBright", "Light Brightness", LFX, "lBright", 0.5, 10, 1)
G4:AddLabel("Line FX apply to the next grab line you create.", true)

tog(G5, "FxFlTrail", "Trail On Grabbed Target", FLG, "trail")
sld(G5, "FxFlKeep", "Keep After Release (sec)", FLG, "keep", 1, 10, 0)
sld(G5, "FxFlLife", "Trail Length (sec)", FLG, "life", 0.2, 4, 1)
sld(G5, "FxFlWidth", "Trail Width", FLG, "width", 0.2, 5, 1)
col(G5, "FxFlC1", "Trail Color Start", FLG, "c1")
col(G5, "FxFlC2", "Trail Color End", FLG, "c2")
tog(G5, "FxFlRain", "Rainbow Trail", FLG, "rainbow")
tog(G5, "FxFlHl", "Outline Grabbed Target", FLG, "hl")
col(G5, "FxFlGFill", "Outline Fill", FLG, "gFill")
col(G5, "FxFlGOut", "Outline Color", FLG, "gOut")
sld(G5, "FxFlGTr", "Fill Transparency", FLG, "gTr", 0, 1, 2)

-- ===== World FX =====
local W2 = Tabs.WorldFX:AddLeftGroupbox("Ambient Particles", "snowflake")
local W3 = Tabs.WorldFX:AddLeftGroupbox("Time", "clock")
local W4 = Tabs.WorldFX:AddRightGroupbox("Jump Rings", "circle-dot")
local W5 = Tabs.WorldFX:AddRightGroupbox("Post Effects", "aperture")
local W6 = Tabs.WorldFX:AddRightGroupbox("Self FX", "user")

tog(W2, "FxAmb", "Particles Around You", AMB, "on")
dd(W2, "FxAmbPreset", "Preset", AMB, "preset", { "Snow", "Sparkles", "Embers", "Dust", "Fireflies" })
sld(W2, "FxAmbRate", "Amount", AMB, "rate", 5, 300, 0)
sld(W2, "FxAmbSize", "Size", AMB, "size", 0.05, 2, 2)
sld(W2, "FxAmbSpeed", "Drift Speed", AMB, "speed", 0, 20, 1)
sld(W2, "FxAmbLife", "Lifetime", AMB, "life", 2, 15, 0)
sld(W2, "FxAmbRadius", "Area Size", AMB, "radius", 20, 150, 0)
sld(W2, "FxAmbGlow", "Glow", AMB, "glow", 0, 1, 2)
sld(W2, "FxAmbSpin", "Spin", AMB, "spin", 0, 180, 0)
col(W2, "FxAmbC1", "Color 1", AMB, "c1")
col(W2, "FxAmbC2", "Color 2", AMB, "c2")
tog(W2, "FxAmbRain", "Rainbow", AMB, "rainbow")

tog(W3, "FxClock", "Lock Time Of Day", TIME, "clock")
sld(W3, "FxClockV", "Clock Time", TIME, "clockVal", 0, 24, 1)
tog(W3, "FxExpo", "Custom Exposure", TIME, "expo")
sld(W3, "FxExpoV", "Exposure", TIME, "expoVal", -3, 3, 1)

tog(W4, "FxRingJump", "Ring On Jump", RING, "jump")
tog(W4, "FxRingLand", "Ring On Landing", RING, "land")
col(W4, "FxRingColor", "Ring Color", RING, "color")
tog(W4, "FxRingRain", "Rainbow Rings", RING, "rainbow")
tog(W4, "FxRingFill", "Filled Circle", RING, "fill")
sld(W4, "FxRingSize", "Final Size", RING, "size", 4, 50, 0)
sld(W4, "FxRingStart", "Start Size", RING, "startSize", 0.5, 10, 1)
sld(W4, "FxRingThick", "Thickness", RING, "thick", 1, 24, 0)
sld(W4, "FxRingDur", "Duration", RING, "dur", 0.2, 2.5, 1)
sld(W4, "FxRingCount", "Rings Per Jump", RING, "count", 1, 5, 0)
W4:AddButton({ Text = "Test Ring", Func = function()
	FX.ringSpawn()
end })

tog(W5, "FxBloom", "Bloom", POST, "bloom")
sld(W5, "FxBloomI", "Bloom Intensity", POST, "bInt", 0, 5, 2)
sld(W5, "FxBloomS", "Bloom Size", POST, "bSize", 0, 56, 0)
sld(W5, "FxBloomT", "Bloom Threshold", POST, "bThr", 0, 4, 2)
tog(W5, "FxCC", "Color Correction", POST, "cc")
sld(W5, "FxCCBri", "Brightness", POST, "ccBri", -0.5, 0.5, 2)
sld(W5, "FxCCCon", "Contrast", POST, "ccCon", -0.5, 1, 2)
sld(W5, "FxCCSat", "Saturation", POST, "ccSat", -1, 2, 2)
col(W5, "FxCCTint", "Tint", POST, "ccTint")
tog(W5, "FxRays", "Sun Rays", POST, "rays")
sld(W5, "FxRaysI", "Rays Intensity", POST, "rInt", 0, 1, 2)
sld(W5, "FxRaysS", "Rays Spread", POST, "rSpread", 0, 1, 2)
tog(W5, "FxDoF", "Depth Of Field", POST, "dof")
sld(W5, "FxDoFFar", "DoF Blur", POST, "dofFar", 0, 1, 2)
sld(W5, "FxDoFFocus", "DoF Focus Distance", POST, "dofFocus", 5, 300, 0)
sld(W5, "FxDoFRad", "DoF In-Focus Radius", POST, "dofRadius", 5, 300, 0)

tog(W6, "FxSelfTrail", "Player Trail", SELF, "trail")
sld(W6, "FxSelfLife", "Trail Length (sec)", SELF, "life", 0.2, 4, 1)
sld(W6, "FxSelfWidth", "Trail Width", SELF, "width", 0.2, 5, 1)
col(W6, "FxSelfC1", "Trail Color Start", SELF, "c1")
col(W6, "FxSelfC2", "Trail Color End", SELF, "c2")
tog(W6, "FxSelfRain", "Rainbow Trail", SELF, "rainbow")
tog(W6, "FxSelfGlow", "Body Glow", SELF, "glow")
col(W6, "FxSelfGFill", "Glow Fill", SELF, "gFill")
col(W6, "FxSelfGOut", "Glow Outline", SELF, "gOut")
sld(W6, "FxSelfGTr", "Glow Transparency", SELF, "gTr", 0, 1, 2)
tog(W6, "FxSelfAura", "Aura Particles", SELF, "aura")
sld(W6, "FxSelfARate", "Aura Amount", SELF, "aRate", 1, 150, 0)
sld(W6, "FxSelfASize", "Aura Size", SELF, "aSize", 0.1, 2, 2)
col(W6, "FxSelfAColor", "Aura Color", SELF, "aColor")
end

-- Settings
local UI = Tabs.Settings:AddLeftGroupbox("Menu", "app-window")

UI:AddLabel("Toggle UI"):AddKeyPicker("MenuKeybind", { Default = "Q", NoUI = true })

local function unloadAll()
	pcall(F.ragdollGrab, false)
	pcall(F.reach, false)
	pcall(F.invisUnload)
	pcall(F.silent, false)
	pcall(F.unpatch)
	pcall(F.third, false)
	pcall(F.blur, false)
	pcall(F.fov, false)
	pcall(F.sky, false)
	pcall(F.visualCleanup)
	pcall(F.extraCleanup)
	pcall(F.portedCleanup)
	pcall(F.imgCleanup)
	pcall(F.themeShaderCleanup)
	pcall(F.soundsCleanup)
	pcall(F.autoGrabCleanup)
	pcall(F.bloodmanCleanup)
	pcall(F.mainPortCleanup)
	pcall(F.gtMuteCleanup)
	pcall(F.gtCrosshairCleanup)
	pcall(F.presetsCleanup)
	pcall(F.mobileButtonsCleanup)
	pcall(TG.cleanup)
	pcall(CUBE.cleanup)
	pcall(FX.cleanup)
	ESP.on = false
	pcall(espClear)
	pcall(function()
		espFolder:Destroy()
	end)
	for _, c in ipairs(conns) do
		pcall(function()
			c:Disconnect()
		end)
	end
	table.clear(conns)
	pcall(function()
		hud:Destroy()
	end)
	pcall(function()
		Library:Unload()
	end)
	env.TesmaCleanup = nil
end

UI:AddButton({
	Text = "Unload Tesma",
	Func = function()
		task.spawn(unloadAll)
	end,
})

Library.ToggleKeybind = Options.MenuKeybind
---------------------------------------------------------------- Invisibility tab (engine and UI taken from Resonance; built before the config autoload so every option is saved)
do
	local ORIG_FALLEN = workspace.FallenPartsDestroyHeight
	local okInv, errInv = pcall(function()
do
local unloaded, uiLib, options, toggles, Players
local ReplicatedStorage, RunService, PhysicsService, HttpService, terrain, map, alwaysHereTweenedObjects, localPlayer, currentCamera
local toysFolder, value18, part3
local noticeSoundId, noticeVolume, sharedState, notify, featureState, configValues, remotes
local api, waitAtLeast, charRegistry, window, tabPages
do
local placeId, fallenPartsDestroyHeight, ContextActionService
local playerGui, isHeld, inPlot, inOwnedPlot
do
local train, value22
do
do
do
do
do
placeId = game.PlaceId
unloaded = false
	F.invisUnload = function()
		unloaded = true
		pcall(function() workspace.FallenPartsDestroyHeight = ORIG_FALLEN end)
		pcall(function() part3:Destroy() end)
	end
fallenPartsDestroyHeight = (0/0)
end
uiLib = Library
end
do
	local function proxy(src)
		return setmetatable({}, { __index = function(_, k)
			local o = src[k]
			if o ~= nil then return o end
			return { Value = false, SetValue = function() end, OnChanged = function() end, SetValues = function() end, SetVisible = function() end }
		end })
	end
	options = proxy(uiLib.Options)
end
do
	local function proxy(src)
		return setmetatable({}, { __index = function(_, k)
			local o = src[k]
			if o ~= nil then return o end
			return { Value = false, SetValue = function() end, OnChanged = function() end, SetValues = function() end, SetVisible = function() end }
		end })
	end
	toggles = proxy(uiLib.Toggles)
end
Players = game:GetService("Players")
ReplicatedStorage = game:GetService("ReplicatedStorage")
RunService = game:GetService("RunService")
PhysicsService = game:GetService("PhysicsService")
ContextActionService = game:GetService("ContextActionService")
do
HttpService = game:GetService("HttpService")
terrain = workspace.Terrain
map = workspace:WaitForChild("Map", 20)
alwaysHereTweenedObjects = map:WaitForChild("AlwaysHereTweenedObjects", 20)
train = alwaysHereTweenedObjects:WaitForChild("Train", 20)
localPlayer = Players.LocalPlayer
currentCamera = workspace.CurrentCamera
toysFolder = workspace:WaitForChild(localPlayer.Name .. "SpawnedInToys", 20)
playerGui = localPlayer:WaitForChild("PlayerGui", 20)
isHeld = localPlayer:WaitForChild("IsHeld", 20)
inPlot = localPlayer:WaitForChild("InPlot", 20)
inOwnedPlot = localPlayer:WaitForChild("InOwnedPlot", 20)
end
end
local remoteEvent
do
do
value18 = nil
remoteEvent = nil
value22 = nil
part3 = Instance.new("Part")
part3.Name = "Safe Platform"
part3.Size = Vector3.new(250, 5, 250)
do
local random = math.random
part3.Position = Vector3.new(math.random(-25000, 25000), -500, random(-25000, 25000))
end
end
part3.Anchored = true
part3.CanCollide = true
part3.Material = Enum.Material.Neon
part3.Parent = workspace
sharedState = nil
notify = function() end
featureState = {
							WalkSpeed = false,
							JumpPower = false,
							InfJump = false,
							Noclip = false,
							Flight = false,
							MoreLineExtend = false,
							SuperStrength = false,
							Desync = false,
							JerkOff = false,
							LoopTpLocation = false,
							AutoSeatBlobman = false,
							FreezeBlobman = false,
							NetworkOwnerInKick = false,
							DeleteShurInBlobK = true,
							AntiGrab = false,
							GucciAntiGrab = false,
							AntiBurn = false,
							AntiExplosion = false,
							AntiKick = false,
							AntiKick2 = false,
							AntiPaint = false,
							AntiBlobman = false,
							AutoAntiLag = true,
							AntiInputLag = false,
							AntiSticky = false,
							AntiStickyExploit = false,
							AntiShurikenLag = false,
							AntiBanana = false,
							AntiSnowball = false,
							AntiVoid = false,
							AutoReset = true,
							AutoLeave = true,
							LoopTP = false,
							CounterAttack = false,
							DestroyVoid = false,
							LoopApplyMethod = false,
							LoopApplyMethodServer = false,
							LoopApplyMethodT = false,
							LoopApplyMethodTServer = false,
							RagdollInNK = true,
							RagdollInRG = false,
							DeleteShurInNK = true,
							EKI = false,
							AutoHouse = false,
							Invisibility = false,
							GradientLine = false,
							AutoSlot = false,
							ControllingSomeone = false,
							AutoClicker = false,
							RagdollInAC = true,
							IndependentACPoses = false,
							CustomACPoseCenter = false,
							PlayerESP = false,
							PCLDESP = false,
							SmoothPCLD = true,
							StickyESP = false,
							BlackholeESP = false,
							Shaders = false,
							ChinaHat = false,
							Zoom = false,
							SmoothClickTP = true,
							CustomLine = false,
							CustomCrosshair = false,
							CameraNoclip = false,
							ForcefieldChar = false,
							CustomBlackHole = false,
							CustomBlackholeSound = false,
							BlackholeStaying = false,
							GOI = false,
							NonSwimmableWater = false,
							Grab = false,
							Aura = false,
							ExcludeTarget = true,
							ToyAuras = false,
							AuraVisualizer = false,
							ToyAuraVisualizer = false,
							SilentAim = false,
							SilentAimFOV = false,
							SilentAimIgnoreWhitelist = true,
							SilentAimTargetsOnly = false,
							PositionPrediction = false,
							DirectGrab = false,
							LagServer = false,
							PacketLagServer = false,
							AutoExplodeTarget = false,
							CoconutForms = false,
							BreakAllHoldables = false,
							HighlightBrokenParts = false,
							LoopApplyMethodEFServer = false,
							LoopApplyMethodEF = false,
							AutoClaimPlot = false,
							SoundSpam = false,
							FasterEscape = false,
							AutoServerHop = false,
							ServerHopIncludeFull = false,
							AutoRejoin = false,
							RejoinWithAntiLag = true,
							RejoinWithScript = false,
							OnlyAssignedKeybinds = false,
							WhitelistedBypass = false,
							AutoWhitelistFriends = false,
							ImmunityAntiGrab = false,
							ImmunityAntiKick = false,
							ImmunityAntiExplosion = false,
						}
configValues = {
							WalkSpeed = 16,
							JumpPower = 24,
							FlightSpeed = 1,
							SpinSpeed = 15,
							LineDistance = 0,
							IncreaseLineDistance = 1,
							SuperStrength = 400,
							CounterMethod = "Kill",
							ExplosionMethod = "BombMissile",
							MissilesToFire = 1,
							TargetedLimbAura = "All",
							TargetedLimbCA = "All",
							TargetedLimbTE = "All",
							SAIMHitbox = 10,
							SAIMRadius = 250,
							AutoClickerOffset = CFrame.new(0, 0, -5),
							AutoClickerTransparency = 0,
							SelectedACPose = "Default",
							CustomACPresetName = "",
							AntiLagSens = 3,
							AntiLagMode = "Default",
							InputLgDelay = 0.05,
							GucciType = "CreatureBlobman",
							AKType = "Shuriken",
							AKOffsetX = 0,
							AKOffsetY = -0.3,
							AKOffsetZ = 0,
							AKRotX = 90,
							AKRotY = 0,
							AKRotZ = 0,
							AntiInputType = "FoodHamburger",
							FasterEscape = 3,
							AGType = "Normal",
							AILTransparency = 1,
							UnstickGrab = "All Toys Near",
							BlobMethod = "Kick",
							BKMethod = 1,
							NKOffset = 15,
							NKDelayMode = "Normal",
							KickServerMethod = "Void",
							KickFlags = 0,
							AuraDistance = 25,
							MagneticAuraSpeed = 40,
							BlobFollowWalkSpeed = 16,
							BlobFollowJumpPower = 50,
							BlobFollowHipHeight = 0,
							WatermarkUpdateSpeed = 1,
							WatermarkSmoothing = 0.2,
							StreamerScope = "only You",
							StreamerNickname = "redacted",
							JerkOffStyle = "Default",
							WaterWaveSize = 0.35,
							WaterWaveSpeed = 18,
							WaterReflectance = 0.45,
							WaterTransparency = 0.65,
							WaterColor = Color3.fromRGB(15, 85, 120),
							SpawnToyName = "PalletLightBrown",
							ACLimbDamping = 500,
							ACBodyDamping = 850,
							ToyAuraDistance = 31,
							CustomLine = "Chain 2",
							CustomCrosshairSize = 32,
							CustomCrosshairColor = Color3.new(1, 1, 1),
							CustomBlackhole = "rbxassetid://9920612764",
							CustomBHColor = Color3.new(1, 1, 1),
							CursorIconSize = 20,
							CursorIconColor = Color3.new(1, 1, 1),
							ChinaHatColor = Color3.fromRGB(255, 170, 70),
							ForcefieldColor = Color3.new(1, 1, 1),
							ZoomFOV = 20,
							ZoomMinFOV = 10,
							ZoomMaxFOV = 120,
							ZoomStep = 5,
							ZoomCameraSmoothness = 9,
							WaterYOffset = -4,
							AspectRatio = 1,
							TeleportLocation = workspace.Waypoints.BlueHouse,
							SoundsExternalDelay = 0.1,
							CustomNotificationSound = "97643101798871",
							ShiftLockKey = "LeftAlt",
							IsBarrierBroken = false,
							LagLines = 11,
							BlackHoles = 0,
							Packets = 0.35,
							PacketPrefix = "RSC | ",
							PacketDelay = 0.1,
							LoboStrength = 166.6,
							AutoServerHopTime = 30,
							ServerHopMinPlayers = 0,
							ServerHopMaxPlayers = Players.MaxPlayers,
							ServerHopSort = "Closest Datacenter",
							ServerHopRegion = "Automatic",
						}
sharedState = {
							Whitelisted = {},
							SelectedPlayers = {},
							SelectedPlayersBlob = {},
							SelectedPlayersExp = {},
							SelectedPlayersAC = {},
							SelectedPlayersEffect = {},
							SelectedTeleportPlayers = {},
							SelectedToysAuraPlayers = {},
							SelectedSilentAimPlayers = {},
							AdminImmune = {},
							PlayerDropdowns = {},
							PlayerList = Players:GetPlayers(),
							LineTypes = {
								Laser = "rbxassetid://8922958725",
								Chain = "rbxassetid://81358145120405",
								["Chain 2"] = "rbxassetid://132910145874066",
								["Chain 3"] = "rbxassetid://128466395060514",
								["Chain 4"] = "rbxassetid://73368670987191",
								Pulse = "rbxassetid://82163767314193",
								Rope = "rbxassetid://78999022056924",
								Dots = "rbxassetid://9169659357",
								Bubbles = "rbxassetid://1249690853",
								Spring = "rbxassetid://18837732116",
								Gamepass = "rbxassetid://8933355899",
								["Non-Gamepass"] = "rbxassetid://8933346550",
							},
							AutoClicker = {},
							AutoClickerTargetPoses = {},
							SelectedACPoseCenters = {},
							CustomACPresets = {},
							ACOffset = {
								["Right Leg"] = Vector3.new(0, 1, 0),
								["Left Leg"] = Vector3.new(0, 1, 0),
								["Right Arm"] = Vector3.new(1, 0.5, 0),
								["Left Arm"] = Vector3.new(-1, 0.5, 0),
								Head = Vector3.new(0, 1, 0),
							},
							ACRotation = {
								["Right Arm"] = Vector3.zero,
								["Left Arm"] = Vector3.zero,
								["Right Leg"] = Vector3.zero,
								["Left Leg"] = Vector3.zero,
								Head = Vector3.zero,
								Torso = Vector3.zero,
							},
							AutoClickerPoses = {
								Default = {
									["Right Arm"] = { 0, 0, 0 },
									["Left Arm"] = { 0, 0, 0 },
									["Right Leg"] = { 0, 0, 0 },
									["Left Leg"] = { 0, 0, 0 },
									Head = { 0, 0, 0 },
									Torso = { 0, 0, 0 },
									BodyPos = { 0, 0, -5 },
								},
								["Shoulder-Sitting"] = {
									["Right Arm"] = { 30, 0, -40 },
									["Left Arm"] = { 30, 0, 40 },
									["Right Leg"] = { 76, 7, 29 },
									["Left Leg"] = { 76, 7, -29 },
									Head = { -20, 0, 0 },
									Torso = { 8, 0, 0 },
									BodyPos = { 0, 2.3, 1 },
								},
								["JoJo Stand"] = {
									["Right Arm"] = { -16, 0.3, -6.7 },
									["Left Arm"] = { -2, 0, 0 },
									["Right Leg"] = { -16, 22.5, -1 },
									["Left Leg"] = { -18.4, 40, -2 },
									Head = { -21.9, 17.8, 0 },
									Torso = { 9.6, 27.1, 0 },
									BodyPos = { -2.8, 1.3, 2.75 },
								},
								Blowjob = {
									["Right Arm"] = { 90, 0, 0 },
									["Left Arm"] = { 90, 0, 0 },
									["Right Leg"] = { -95, 0, 15 },
									["Left Leg"] = { -95, 0, -15 },
									Head = { -25, 0, 0 },
									Torso = { 0, 0, 0 },
									BodyPos = { 0, -2.1, -1.4 },
								},
								["Standing Sex"] = {
									["Right Arm"] = { 110, 0, -30 },
									["Left Arm"] = { 110, 0, 30 },
									["Right Leg"] = { 75, 0, 20 },
									["Left Leg"] = { 75, 0, -20 },
									Head = { -10, 0, 0 },
									Torso = { 0, 0, 0 },
									BodyPos = { 0, 0, -1.2 },
								},
								["Doggy-Pose Sex"] = {
									["Right Arm"] = { 100, 0, 0 },
									["Left Arm"] = { 100, 0, 0 },
									["Right Leg"] = { 90, 0, 40 },
									["Left Leg"] = { 90, 0, -40 },
									Head = { 90, 0, 0 },
									Torso = { 100, -180, 0 },
									BodyPos = { 0, -1.4, -1.4 },
								},
								["Missionary Sex"] = {
									["Right Arm"] = { 0, 0, 0 },
									["Left Arm"] = { 0, 0, 0 },
									["Right Leg"] = { 0, 0, 45 },
									["Left Leg"] = { 0, 0, -45 },
									Head = { -45, 0, 0 },
									Torso = { 90, 0, 0 },
									BodyPos = { 0, -1.4, -1.4 },
								},
							},
							KickLogs = {},
							KickServerCooldowns = setmetatable({}, { __mode = "k" }),
							KickServerState = { Running = false },
							Anchored = {},
							ObjectGroups = {},
							ObjectStates = {},
							AnchorSettings = {
								FillColor = Color3.fromRGB(182, 38, 186),
								OutlineColor = Color3.new(1, 1, 1),
								Physics = PhysicalProperties.new(100, 2, 0, 100, 100),
							},
							TeleportLocations = {},
							Inventories = {},
							TargetMethods = {},
							PCLD = {},
							PCLDParts = {},
							PCLDTracker = {
								PartStates = {},
								Players = {},
								Positions = {},
								Confirmations = 3,
								MaxDistance = 6,
								MinMargin = 0.75,
							},
							ParticleSettings = {
								Enabled = false,
								BoxSize = 500,
								Texture = "rbxassetid://242109931",
								Color = Color3.fromRGB(255, 255, 255),
								Transparency = 0,
								ParticleSize = 1,
								Count = 2500,
								SpeedMin = 0.5,
								SpeedMax = 2,
								LifeTime = 10,
							},
							ToysAuraSettings = {
								Enabled = false,
								LimitEnabled = false,
								Limit = 100,
								OwnInventoryOnly = false,
								AutoRotate = false,
								AutoMove = false,
								Bob = false,
								RotationSpeed = 1.5,
								MoveSpeed = 5,
								BobSpeed = 2,
								BobHeight = 3,
								Rotation = Vector3.zero,
								Offset = CFrame.new(0, 10, 0),
								Collisions = false,
								Models = {},
								Shape = "Circle",
								Center = CFrame.new(0, 50, 0),
								CustomPos = CFrame.new(0, 50, 0),
								Spacing = 1,
								Radius = 20,
								Height = 20,
								Rows = 5,
								Rotations = 3,
								Responsiveness = 55,
								FaceCenter = true,
								OwnType = "Aura",
								PosType = "You",
							},
							ToyAuras = {},
							ToyAuraReserved = setmetatable({}, { __mode = "k" }),
							ToyAuraRoots = setmetatable({}, { __mode = "k" }),
							AuraVisualSettings = {
								AuraColor = Color3.fromRGB(255, 80, 80),
								ToyAuraColor = Color3.fromRGB(80, 180, 255),
							},
							AimSettings = {
								AimbotEnabled = false,
								AlwaysOn = uiLib.IsMobile,
								TriggerbotEnabled = false,
								TriggerbotHitchance = 100,
								AimDebounce = false,
								TriggerBotDebounce = false,
								AimKey = Enum.KeyCode.X,
								Smoothness = 0.15,
								SADist = 40,
								TriggerDist = 20,
								TargetPart = "Head",
								TriggerDelay = 0.05,
								TriggerCooldown = 0.4,
								TriggerVersion = 0,
								TriggerTricks = false,
								TriggerTrick = "360 Spin",
								TriggerTrickSpeed = 1,
								FOVEnabled = false,
								FOVRadius = 150,
							},
							AimRaycastFilter = {},
							Gradients = {
								Color1 = Color3.fromRGB(0, 0, 0),
								Color2 = Color3.fromRGB(0, 0, 0),
								Color3 = Color3.fromRGB(0, 0, 0),
								Color4 = Color3.fromRGB(0, 0, 0),
								Color5 = Color3.fromRGB(0, 0, 0),
								Color6 = Color3.fromRGB(0, 0, 0),
								Color7 = Color3.fromRGB(0, 0, 0),
								Color8 = Color3.fromRGB(0, 0, 0),
								DotColor = Color3.fromRGB(0, 0, 0),
							},
							BreakParts = {
								InnerUFO = function()
									local object = alwaysHereTweenedObjects.InnerUFO.Object
									return object and object.ObjectModel
								end,
								OuterUFO = function()
									local object = alwaysHereTweenedObjects.OuterUFO.Object
									return object and object.ObjectModel
								end,
								CaveCart = function()
									local object = alwaysHereTweenedObjects.CaveCart.Object
									return object and object.ObjectModel
								end,
								Train = function()
									local object = alwaysHereTweenedObjects.Train.Object
									return object and object.ObjectModel
								end,
								["Flying Rock 1"] = function()
									local object = alwaysHereTweenedObjects.SmlDebris.Object
									return object and object.ObjectModel
								end,
								["Flying Rock 2"] = function()
									local object = alwaysHereTweenedObjects.SmlDebris2.Object
									return object and object.ObjectModel
								end,
								["Flying Rock 3"] = function()
									local object = alwaysHereTweenedObjects.LrgDebris.Object
									return object and object.ObjectModel
								end,
								["Flying Rock 4"] = function()
									local object = alwaysHereTweenedObjects.LrgDebris2.Object
									return object and object.ObjectModel
								end,
							},
							ESPFonts = {
								"Gotham",
								"Arial",
								"SourceSans",
								"Code",
								"Highway",
								"SciFi",
								"Arcade",
								"Fantasy",
								"Cartoon",
								"Antique",
								"Garamond",
								"Bodoni",
								"Roboto",
								"RobotoMono",
								"Ubuntu",
							},
							ESPConfig = {
								Player = {
									Objects = {},
									HighlightEnabled = true,
									FillColor = Color3.new(1, 0, 0),
									OutlineColor = Color3.new(1, 1, 1),
									FillTransparency = 0,
									OutlineTransparency = 0,
									NameEnabled = true,
									NameFont = "Arial|Bold",
									NameSize = 11,
									NameTransparency = 0,
									NameOutlineTransparency = 0,
									NameColor = Color3.new(1, 1, 1),
									NameOutlineColor = Color3.new(0, 0, 0),
									NameShowIcon = true,
									NameIconSize = 32,
									NameYOffset = 2.5,
								},
								Server = {
									Objects = {},
									FillColor = Color3.fromRGB(197, 0, 204),
									OutlineColor = Color3.new(0, 0, 0),
									OutlineThickness = 0.04,
									FillTransparency = 0.5,
									OutlineTransparency = 0,
									NameEnabled = true,
									NameDistance = 25,
									NameYOffset = 0,
									NameSize = 12,
									NameFont = "Arial",
									NameColor = Color3.new(1, 1, 1),
									NameOutlineColor = Color3.new(0, 0, 0),
									NameTransparency = 0,
									NameOutlineTransparency = 0,
								},
								Sticky = {
									Objects = {},
									FillColor = Color3.new(1, 0, 0),
									OutlineColor = Color3.new(0, 0, 0),
									FillTransparency = 0,
									OutlineTransparency = 0,
									OutlineThickness = 2,
								},
								Blackhole = {
									Objects = {},
									FillColor = Color3.new(0, 1, 1),
									OutlineColor = Color3.new(1, 1, 1),
									FillTransparency = 0,
									OutlineTransparency = 0,
									NameEnabled = true,
									NameFont = "Arial",
									NameYOffset = 5,
									NameSize = 13,
									NameColor = Color3.new(0, 0, 0),
									NameOutlineColor = Color3.new(1, 1, 1),
									NameTransparency = 0,
									NameOutlineTransparency = 0,
								},
							},
							Sounds = {},
							Auras = {},
							Grabs = {},
							GrabbableParts = {},
							ToyEffects = {},
							FailedToys = {},
							BrokenPlots = {},
							BrokenParts = setmetatable({}, { __mode = "k" }),
							BrokenPartHighlight = {
								FillColor = Color3.fromRGB(0, 170, 255),
								OutlineColor = Color3.new(1, 1, 1),
								FillTransparency = 0.7,
								OutlineTransparency = 0.3,
							},
							BreakPartWelds = setmetatable({}, { __mode = "k" }),
							ShurikenLagWelds = setmetatable({}, { __mode = "k" }),
							PartOwnerCache = setmetatable({}, { __mode = "k" }),
							CharacterHighlightAffects = {
								Character = true,
								["Coconut Forms"] = true,
								["China Hat"] = true,
								["Anti Kick"] = true,
							},
							CharacterHighlightParts = setmetatable({}, { __mode = "k" }),
							CoconutForms = {
								Selected = {},
								Order = {},
								Offsets = {},
								Models = {},
								Parts = {},
								WingRipple = {},
								Acquiring = {},
								Names = { "Boobs", "Ass", "Penis", "Wings", "Cape", "67" },
								Counts = {
									Boobs = 2,
									Ass = 2,
									Penis = 7,
									Wings = 12,
									Cape = 12,
									["67"] = 13,
								},
								Points67 = {
									Vector2.new(-1.75, 1.6499999761581421),
									Vector2.new(-0.64999997615814209, 1.6499999761581421),
									Vector2.new(-1.75, 0.55000001192092896),
									Vector2.new(-1.75, -0.55000001192092896),
									Vector2.new(-0.64999997615814209, -0.55000001192092896),
									Vector2.new(-1.75, -1.6499999761581421),
									Vector2.new(-0.64999997615814209, -1.6499999761581421),
									Vector2.new(0.5, 1.6499999761581421),
									Vector2.new(1.6000000238418579, 1.6499999761581421),
									Vector2.new(2.7000000476837158, 1.6499999761581421),
									Vector2.new(2.1500000953674316, 0.55000001192092896),
									Vector2.new(1.6000000238418579, -0.55000001192092896),
									Vector2.new(1.0499999523162842, -1.6499999761581421),
								},
								Limit = 13,
								ShaftLength = 5,
								ShaftSpacing = 0.9,
								WingSpacing = 1.1,
								Transparency = 0.5,
								Spacing67 = 0.4,
								Display67 = "Show to Back",
								CapeMode = "4x3",
								WingPhase = 0,
								WingSpeed = 1.4,
								CapePhase = 0,
								CapeSpeed = 0,
								CapeWind = Vector3.zero,
								Spawning = false,
								Generation = 0,
							},
							AnimationWhitelist = { ["180426354"] = true, ["168268306"] = true, ["72042024"] = true, ["698251653"] = true },
							States = {},
							SpawnQueue = {},
							SpawnOrder = 0,
							RuntimeGates = {},
							RuntimeConnections = {},
							AutoRejoinBusy = false,
							CustomAssets = { Files = {}, Requests = {} },
							RegisteredKeybinds = {},
							KeybindNames = {},
							KeybindMenuDefaults = setmetatable({}, { __mode = "k" }),
							ToggleStates = {},
							ActiveDraggableButtons = {},
							CustomCrosshair = { Hidden = {} },
							NotificationSettings = {
								Enabled = true,
								Events = {
									["Kicked Player"] = true,
									["Player Left"] = true,
									["Player Rejoined"] = true,
								},
								Templates = {
									["Kicked Player"] = "%kickedPlayer% has been kicked.",
									["Player Left"] = "%leftPlayer% left and was removed from %listCount% list(s).",
									["Player Rejoined"] = "%rejoinedPlayer% rejoined and was restored to %listCount% list(s).",
								},
							},
							ImmunePlayers = {},
							ImmuneShurikens = {},
							AntiKickSettings = {
								Highlight = false,
								HighlightFill = Color3.new(1, 0, 0),
								HighlightOutl = Color3.new(1, 1, 1),
								HighlightFT = 0.5,
								HighlightOT = 0,
								Transparency = 0.9,
							},
							WaterPartStates = {},
							WaterParts = {},
							WaterRegions = {},
							WaterSettings = {
								WaterColor = terrain.WaterColor,
								WaterWaveSize = terrain.WaterWaveSize,
								WaterWaveSpeed = terrain.WaterWaveSpeed,
								WaterTransparency = terrain.WaterTransparency,
								WaterReflectance = terrain.WaterReflectance,
							},
							ServerHop = {
								CachePath = "TesmaServerHop_" .. tostring(placeId) .. ".json",
								Busy = false,
								Token = 0,
								AutoToken = 0,
								LastFetchError = nil,
								LastCacheError = nil,
								Rejected = {},
								CachedRegions = {},
								Regions = {},
								RegionNames = {
									"Automatic",
									"EU",
									"North America",
									"South America",
									"Asia",
									"Oceania",
								},
								AutomaticCountry = nil,
								PlayerCoordinates = nil,
								ResolvedRegions = {},
								ContinentCountries = {
									EU = " AD AL AT AX BA BE BG BY CH CY CZ DE DK EE ES FI FO FR GB GG GI GR HR HU IE IM IS IT JE LI LT LU LV MC MD ME MK MT NL NO PL PT RO RS RU SE SI SJ SK SM TR UA VA XK ",
									["North America"] = " AG AI AW BB BL BM BQ BS BZ CA CR CU CW DM DO GD GL GP GT HN HT JM KN KY LC MF MQ MS MX NI PA PM PR SV SX TC TT US VC VG VI ",
									["South America"] = " AR BO BR CL CO EC FK GF GY PE PY SR UY VE ",
									Asia = " AE AF AM AZ BD BH BN BT CN GE HK ID IL IN IQ IR JO JP KG KH KP KR KW KZ LA LB LK MM MN MO MV MY NP OM PH PK PS QA SA SG SY TH TJ TL TM TW UZ VN YE ",
									Oceania = " AS AU CC CK CX FJ FM GU KI MH MP NC NF NR NU NZ PF PG PN PW SB TK TO TV UM VU WF WS ",
								},
								CountryCoordinates = {
									AX = Vector2.new(60.180000305175781, 19.920000076293945),
									BQ = Vector2.new(12.180000305175781, -68.239997863769531),
									CW = Vector2.new(12.170000076293945, -68.989997863769531),
									BL = Vector2.new(17.899999618530273, -62.830001831054688),
									MF = Vector2.new(18.069999694824219, -63.049999237060547),
									SX = Vector2.new(18.040000915527344, -63.049999237060547),
									SS = Vector2.new(6.880000114440918, 31.309999465942383),
								},
							},
							LimbOffsetsRL = {
								Head = CFrame.new(0, 1.5, 0),
								["Left Arm"] = CFrame.new(-1.5, 0, 0),
								["Right Arm"] = CFrame.new(1.5, 0, 0),
								["Left Leg"] = CFrame.new(-0.5, -2, 0),
								["Right Leg"] = CFrame.new(0.5, -2, 0),
								Torso = CFrame.new(),
							},
							PacketData = {},
							LineData = {},
							FlingState = { Method = "PalletLightBrown" },
						}
end
do
do
local weakCache = setmetatable({}, { __mode = "k" })
Players.PlayerAdded:Connect(function(player)
								sharedState.PlayerList[#sharedState.PlayerList + 1] = player
							end)
Players.PlayerRemoving:Connect(function(player)
								local value24 = table.find(sharedState.PlayerList, player)

								if value24 then
									table.remove(sharedState.PlayerList, value24)
								end

								sharedState.AdminImmune[player] = nil
							end)
local function func21(arg, arg2, arg3)
								local value24 = ReplicatedStorage
								local waitForChild = value24.WaitForChild
								local text6

								if arg3 then
									text6 = ""
								else
									text6 = "Events"
								end

								local value25 = waitForChild(value24, arg .. text6, 0.5)
								return value25 and value25:WaitForChild(arg2, 0.5)
							end
remotes = {
								SetNetworkOwner = func21("Grab", "SetNetworkOwner"),
								CreateGrabLine = func21("Grab", "CreateGrabLine"),
								DestroyGrabLine = func21("Grab", "DestroyGrabLine"),
								StickyPartEvent = func21("Player", "StickyPartEvent"),
								SpawnToy = func21("MenuToys", "SpawnToyRemoteFunction", true),
								DestroyToy = func21("MenuToys", "DestroyToy", true),
								Struggle = func21("Character", "Struggle"),
								RagdollRemote = func21("Character", "RagdollRemote"),
								UseFood = func21("Hold", "Use"),
								Explode = func21("Bomb", "BombExplode"),
								Packet = func21("Grab", "ExtendGrabLine"),
							}
api = {}
waitAtLeast = function(arg)
								local num36 = arg or 0
								local heartbeat2 = RunService.Heartbeat
								local now3 = tick()

								repeat
									heartbeat2:Wait()
								until num36 <= tick() - now3

								return true
							end
api.GetRuntimeGate = function(arg)
								local value24 = sharedState.RuntimeGates[arg]
								if value24 then
									return value24
								end
								local bindableEvent = Instance.new("BindableEvent")
								sharedState.RuntimeGates[arg] = bindableEvent
								return bindableEvent
							end
api.SetRuntimeToggle = function(arg, arg2)
								featureState[arg] = arg2
								local value24 = sharedState.RuntimeGates[arg]

								if value24 then
									value24:Fire()
								end
							end
api.WaitForRuntimeToggle = function(arg)
								if featureState[arg] then
									return true
								end
								local value24 = api.GetRuntimeGate(arg)

								while true do
									value24.Event:Wait()
									if not (unloaded or featureState[arg]) then
										continue
									end
									break
								end

								return not unloaded
							end
api.WakeRuntimeGate = function(arg)
								local value24 = sharedState.RuntimeGates[arg]

								if value24 then
									value24:Fire()
								end
							end
api.SetRuntimeConnection = function(arg, arg2, arg3, arg4)
								local value24 = sharedState.RuntimeConnections[arg]

								if not arg3 then
									if value24 then
										value24:Disconnect()
									end

									sharedState.RuntimeConnections[arg] = nil
									return
								end

								if value24 and value24.Connected then
									return
								end
								sharedState.RuntimeConnections[arg] = arg2:Connect(arg4)
							end
api.Char = function(arg)
								if arg == nil then
									arg = localPlayer
								end

								if arg then
									if weakCache[arg] then
										local character = weakCache[arg].Character
										local rootPart = weakCache[arg].RootPart
										local humanoid = weakCache[arg].Humanoid
										if character and character.Parent and rootPart and rootPart.Parent and humanoid and humanoid.Parent then
											return character, rootPart, humanoid
										end
										weakCache[arg] = nil
									end

									local character = arg.Character

									if character then
										local realHrp = character:FindFirstChild("realHrp") or character:FindFirstChild("HumanoidRootPart")
										local humanoid = character:FindFirstChild("Humanoid")
										weakCache[arg] = { Character = character, RootPart = realHrp, Humanoid = humanoid }
										return character, realHrp, humanoid
									end
								end
							end
end
end
do
api.RepositionLimbs = function(arg, arg2)
							local humanoidRootPart = arg:FindFirstChild("HumanoidRootPart")
							local torso = arg:FindFirstChild("Torso")
							if not humanoidRootPart or not torso then
								return
							end
							local neck = torso:FindFirstChild("Neck")
							if neck and neck.Enabled then
								return
							end
							local lookVector = humanoidRootPart.CFrame.LookVector
							local vector = Vector3.new(lookVector.X, 0, lookVector.Z)
							if vector.Magnitude < 0.001 then
								return
							end
							local cframe = CFrame.lookAt(humanoidRootPart.Position, humanoidRootPart.Position + vector.Unit)

							for k, value24 in pairs(sharedState.LimbOffsetsRL) do
								local value25 = arg:FindFirstChild(k)

								if value25 and value25:IsA("BasePart") then
									local cFrame2 = cframe * value24

									if value25.CFrame ~= cFrame2 then
										value25.CFrame = cFrame2
									end

									if arg2 then
										api.ResetVelocity(value25)
									end
								end
							end
						end
api.LightPhysicalProperties = PhysicalProperties.new(0.01, 0.01, 0.01, 0.01, 0.01)
api.ToggleCollisions = function(arg, canCollide, arg2, arg3)
							if canCollide == nil then
								canCollide = false
							end

							local lightPhysicalProperties

							if arg3 then
								lightPhysicalProperties = api.LightPhysicalProperties
							else
								lightPhysicalProperties = nil
							end

							for _, child in pairs(arg:GetChildren()) do
								if child:IsA("BasePart") then
									local state12

									if canCollide then
										state12 = child.Name == "Torso" or child.Name == "Head"
									else
										state12 = canCollide
									end

									if state12 then
										if child.CanCollide ~= canCollide then
											child.CanCollide = canCollide
										end
									elseif not canCollide then
										if child.CanCollide ~= canCollide then
											child.CanCollide = canCollide
										end

										if not arg2 then
											local ragdollLimbPart = child:FindFirstChild("RagdollLimbPart")

											if ragdollLimbPart and ragdollLimbPart.CanCollide then
												ragdollLimbPart.CanCollide = false
											end
										end
									end

									if child.Name ~= "HumanoidRootPart" and child.CustomPhysicalProperties ~= lightPhysicalProperties then
										child.CustomPhysicalProperties = lightPhysicalProperties
									end
								end
							end
						end
api.ResetVelocity = function(arg)
							if not arg or not arg:IsA("BasePart") then
								return false
							end

							if arg.AssemblyAngularVelocity ~= Vector3.zero then
								arg.AssemblyAngularVelocity = Vector3.zero
							end

							if arg.AssemblyLinearVelocity ~= Vector3.zero then
								arg.AssemblyLinearVelocity = Vector3.zero
							end

							return true
						end
api.Teleport = function(arg, cFrame2, arg2, arg3)
							if not arg or not arg:IsA("BasePart") or not cFrame2 then
								return false
							end
							local value24 = api.Char()
							local value25 = value24 and arg:IsDescendantOf(value24)

							if typeof(cFrame2) == "CFrame" then
								if arg2 then
									cFrame2 *= arg2
								end
							elseif typeof(cFrame2) == "Vector3" then
								local cframe = CFrame.new

								if arg2 then
									cFrame2 += arg2.Position
								end

								cFrame2 = cframe(cFrame2)
							else
								if not (typeof(cFrame2) == "Instance" and cFrame2:IsA("BasePart")) then
									return false
								end

								if arg2 then
									cFrame2 = cFrame2.CFrame * arg2
								else
									cFrame2 = cFrame2.CFrame
								end
							end

							if value25 and (arg.Name == "HumanoidRootPart" or arg.Name == "Torso") and sharedState.States["Anti Grab"] then
								value22 = cFrame2
							end

if value25 and featureState.InvisibleTeleportation and (arg.Name == "HumanoidRootPart" or arg.Name == "Torso") and not sharedState.States.InvisibleTeleporting then
							local teleportDelta = cFrame2.Position - arg.Position

							if teleportDelta.Magnitude > 30 then
								if sharedState.States["Anti Grab"] then
									value22 = cFrame2
								end

								sharedState.States.InvisibleTeleporting = true

								task.spawn(function()
									local targetCFrame = cFrame2

									while arg.Parent and not unloaded do
										local remaining = targetCFrame.Position - arg.Position

										if remaining.Magnitude <= 30 then
											break
										end

										arg.CFrame = CFrame.new(arg.Position + remaining.Unit * 30) * (targetCFrame - targetCFrame.Position)
										RunService.Heartbeat:Wait()
									end

									if arg.Parent then
										arg.CFrame = targetCFrame
									end

									api.ResetVelocity(arg)
									sharedState.States.InvisibleTeleporting = nil
								end)

								return true
							end
						end

													if arg.CFrame ~= cFrame2 then
								arg.CFrame = cFrame2
							end

							if arg3 ~= false then
								api.ResetVelocity(arg)
							end

							return true
						end
api.PivotTo = function(arg, arg2, arg3, arg4)
							if not arg or not arg:IsA("Model") or typeof(arg2) ~= "CFrame" then
								return false
							end
							local num36 = arg2 * arg:GetPivot():Inverse()
							arg3 = arg3 or arg:QueryDescendants("BasePart")
							arg4 = arg4 or {}
							table.clear(arg4)

							for i, value24 in ipairs(arg3) do
								local assemblyRootPart = value24:IsDescendantOf(arg) and value24.AssemblyRootPart

								if assemblyRootPart and not value24.Anchored and not assemblyRootPart.Anchored then
									arg4[i] = num36 * value24.CFrame
								end
							end

							for k, value24 in pairs(arg4) do
								arg3[k].CFrame = value24
							end

							return true
						end
api.GetMagnitude = function(arg, arg2)
							if not arg or not arg2 then
								return
							end
							return (arg.Position - arg2.Position).Magnitude
						end
api.WhichPlot = function(arg)
							local plots = workspace:FindFirstChild("Plots")
							if not plots then
								return
							end

							for _, child in pairs(plots:GetChildren()) do
								local plotArea = child:FindFirstChild("PlotArea")
								if not plotArea then
									continue
								end
								local partsInPart = workspace:GetPartsInPart(plotArea)

								for _, value24 in pairs(partsInPart) do
									if Players:GetPlayerFromCharacter(value24.Parent) == arg then
										local inOwnedPlot2 = arg:FindFirstChild("InOwnedPlot")
										return child, inOwnedPlot2 and inOwnedPlot2.Value
									end
								end
							end
						end
api.BreakPlot = function(arg)
							local inPlot2 = nil

							if arg:IsA("Player") then
								inPlot2 = arg:FindFirstChild("InPlot")
								if not inPlot2 then
									return
								end
								arg = api.WhichPlot(arg)
								if not arg then
									return
								end
							end

							if sharedState.BrokenPlots[arg.Name] then
								return true
							end
							local plotArea = arg:FindFirstChild("PlotArea")
							if not plotArea then
								return
							end
							local NinjaShuriken = api.SpawnToy("NinjaShuriken")
							if not NinjaShuriken then
								return
							end
							local stickyPart = NinjaShuriken and NinjaShuriken:WaitForChild("StickyPart", 0.4)
							local stickyWeld = stickyPart and stickyPart:WaitForChild("StickyWeld", 0.4)
							local cframe = CFrame.new(1099511627776, 1099511627776, 1099511627776)

							if arg.Name == "Plot5" then
								cframe = CFrame.new(2147483648, 2147483648, 2147483648)
							end

							if not stickyWeld or not api.SNO(stickyPart) then
								return
							end
							remotes.StickyPartEvent:FireServer(stickyPart, plotArea, cframe)
							local now3 = tick()

							while true do
								task.wait()
								if not (stickyWeld.Part1 == plotArea and (not inPlot2 or not inPlot2.Value) or not stickyWeld.Parent or tick() - now3 > 0.8) then
									continue
								end
								break
							end

							if not stickyWeld.Parent or stickyWeld.Part1 ~= plotArea or inPlot2 and inPlot2.Value == true then
								if NinjaShuriken then
									api.DestroyToy(NinjaShuriken)
								end

								return false
							end

							sharedState.BrokenPlots[arg.Name] = NinjaShuriken

							NinjaShuriken.Destroying:Once(function()
								sharedState.BrokenPlots[arg.Name] = nil
							end)

							return NinjaShuriken
						end
api.IsNetworkOwner = function(arg)
							if not (arg and arg:IsA("BasePart")) then
								return
							end
							local assemblyRootPart = arg.AssemblyRootPart or arg
							return not assemblyRootPart.Anchored and assemblyRootPart.ReceiveAge == 0
						end
api.IsPartOwner = function(arg)
							if not (arg and arg:IsA("BasePart")) then
								return
							end
							local value24 = sharedState.PartOwnerCache[arg]
							if value24 and value24.Parent then
								return value24.Value == localPlayer.Name
							end
							local parent2 = arg.Parent
							local head = arg.Name == "HumanoidRootPart" and parent2 and parent2:FindFirstChild("Head")
							head = head and head:FindFirstChild("PartOwner")
							if head and head.Value == localPlayer.Name then
								sharedState.PartOwnerCache[arg] = head
								return true
							end
							local partOwner = arg:FindFirstChild("PartOwner")
							if partOwner and partOwner.Value == localPlayer.Name then
								sharedState.PartOwnerCache[arg] = partOwner
								return true
							end
							parent2 = parent2 and parent2:FindFirstChild("PartOwner", true)
							if parent2 then
								sharedState.PartOwnerCache[arg] = parent2
								return parent2.Value == localPlayer.Name
							end
							return false
						end
api.IsProtectedPlayer = function(arg, arg2)
							local state12 = sharedState.AdminImmune[arg] == true

							if not state12 then
								state12 = arg2 == true and featureState.WhitelistedBypass and sharedState.Whitelisted[arg] == true
							end

							return state12
						end
do
local weakCache = setmetatable({}, { __mode = "k" })
api.GetCustomVelocity = function(arg)
								local now3 = os.clock()
								local position = arg.Position
								local value24 = weakCache[arg]
								if not value24 then
									weakCache[arg] = { Position = position, Time = now3, Linear = Vector3.zero }
									return Vector3.zero
								end
								local num36 = now3 - value24.Time
								if num36 < 0.001 then
									return value24.Linear
								end
								local num37 = (position - value24.Position) / num36

								if num36 > 0.25 or num37.Magnitude > 300 then
									value24.Linear = Vector3.zero
								else
									value24.Linear = value24.Linear:Lerp(num37, 1 - math.exp(-num36 * 40))

									if value24.Linear.Magnitude < 0.05 then
										value24.Linear = Vector3.zero
									end
								end

								value24.Position = position
								value24.Time = now3
								return value24.Linear
							end
end
end
api.PredictCFrame = function(arg, arg2)
						local cFrame2 = arg2 or arg.CFrame
						if not featureState.PositionPrediction then
							return cFrame2
						end
						local num36 = math.clamp(localPlayer:GetNetworkPing(), 0, 0.35)
						return cFrame2 + api.GetCustomVelocity(arg) * num36
					end
api.Grab = function(arg, arg2)
						local value24, value25, value26 = api.Char()
						if not value25 or not value26 or value26.Health == 0 or not arg or not arg.Parent or not arg:IsA("BasePart") then
							return
						end
						local num36 = (arg2 or value25.CFrame) * CFrame.new(0, 1.593, 0)
						local cframe = api.PredictCFrame(arg)

						if not featureState.DirectGrab then
							cframe = CFrame.new(num36.Position, cframe.Position)
						end

						remotes.SetNetworkOwner:FireServer(arg, cframe)
					end
api.SNO = function(arg, arg2, arg3)
						local value24, value25, value26 = api.Char()
						local head = value24 and value24:FindFirstChild("Head")
						local ragdolled = value26 and value26:FindFirstChild("Ragdolled")
						if not (head and ragdolled and value25 and value26 and value26.Health > 0) then
							return false
						end

						if not arg or not arg:IsA("BasePart") or not arg.Parent or api.GetMagnitude(arg, workspace.SpawnLocation) > 10000000 then
							return false
						end

						if api.IsPartOwner(arg) then
							return true
						end

						if sharedState.States.Owning or arg3 and not arg3() then
							return false
						end
						local state12 = false
						local cframe = CFrame.new()
						local cframe2 = CFrame.new()
						local cframe3 = CFrame.new()
						local connection = nil

						if (value25.Position - arg.Position).Magnitude >= 31 then
							state12 = true
						end

						local state13 = arg.Name == "HumanoidRootPart" or arg.Name == "Torso"
						local value27 = nil

						if state13 then
							local value28 = Players:FindFirstChild(arg.Parent.Name)
							value27 = nil

							if value28 then
								local value29, value30, value31 = api.Char(value28)
								if not value31 or value31.Health == 0 then
									return false
								end
								local inPlot2 = value28:FindFirstChild("InPlot")
								inPlot2 = inPlot2 and inPlot2.Value == true
								value27 = nil

								if inPlot2 then
									value27 = api.BreakPlot(value28)
									if not value27 then
										return false
									end
								end
							end
						end

						sharedState.States.Owning = true

						local function func21()
							cframe2 = value25.CFrame
							cframe = head.CFrame
							cframe3 = value25.CFrame

							RunService:BindToRenderStep("RSCClient", Enum.RenderPriority.Camera.Value - 1, function()
								value25.CFrame = cframe2
								head.CFrame = cframe
							end)

							connection = RunService.Heartbeat:Connect(function()
								cframe2 = value25.CFrame
								cframe = head.CFrame
								value25.CFrame = cframe3
								head.CFrame = cframe3
							end)
						end

						local function func22()
							RunService:UnbindFromRenderStep("RSCClient")

							if connection then
								connection:Disconnect()
								connection = nil
							end

							head.CFrame = cframe
							value25.CFrame = cframe2
						end

						local ok, result = pcall(function()
							if state12 then
								func21()
							end

							arg2 = arg2 or 0.65
							local now3 = tick()

							while not unloaded and arg.Parent and not api.IsPartOwner(arg) and value26.Health ~= 0 and value25.Parent and (not arg3 or arg3()) and tick() - now3 < arg2 do
								if state12 then
									cframe3 = api.PredictCFrame(arg) - Vector3.new(0, 22, 0)
								end

								RunService.Heartbeat:Wait()
								local grab = api.Grab
								local value28

								if state12 then
									value28 = cframe3
								else
									value28 = nil
								end

								grab(arg, value28)
							end
						end)

						if state12 then
							pcall(func22)
						end

						if value27 then
							task.delay(1, api.DestroyToy, value27)
						end

						sharedState.States.Owning = false
						if not ok then
							return warn(result)
						end
						return api.IsPartOwner(arg)
					end
api.RNO = function(arg)
						remotes.DestroyGrabLine:FireServer(arg)
					end
api.DisableEndGrabEarly = function()
						local grabEvents = ReplicatedStorage:FindFirstChild("GrabEvents")
						if not grabEvents then
							return
						end
						local endGrabEarly = grabEvents:FindFirstChild("EndGrabEarly")
						if endGrabEarly == remoteEvent then
							return endGrabEarly
						end

						if endGrabEarly then
							endGrabEarly:Destroy()
						end

						remoteEvent = Instance.new("RemoteEvent")
						remoteEvent.Name = "EndGrabEarly"
						remoteEvent.Parent = grabEvents
						return remoteEvent
					end
do
api.FormatPlayer = function(arg, arg2, arg3)
							local value24

							if type(arg) ~= "string" then
								value24 = arg
							else
								value24 = Players:FindFirstChild(arg)
							end

							if value24 == nil then
								return "???"
							end

							if value24 == localPlayer and arg3 then
								return "You"
							end
							local text6 = "%*%* (@%*)"
							local format = text6.format
							local displayName = value24.DisplayName
							local text7

							if arg2 then
								text7 = "\n"
							else
								text7 = ""
							end

							return (format(text6, displayName, text7, value24.Name))
						end
local baseFormatPlayer = api.FormatPlayer
local streamerNameCache = setmetatable({}, { __mode = "k" })
local streamerNameCount = 0
local function streamerTargetActive(value24)
							if not value24 or not toggles.StreamerMode or not toggles.StreamerMode.Value then
								return false
							end

							local streamerScope = configValues.StreamerScope

							if streamerScope == "only You" then
								return value24 == localPlayer
							end

							return true
						end
api.FormatPlayer = function(arg, arg2, arg3)
							local value24

							if type(arg) ~= "string" then
								value24 = arg
							else
								value24 = Players:FindFirstChild(arg)
							end

							if streamerTargetActive(value24) then
								local streamerName = streamerNameCache[value24]

								if not streamerName then
									streamerNameCount += 1
									local streamerNick = configValues.StreamerNickname
								if streamerNick == nil or streamerNick == "" then
									streamerNick = "redacted"
								end
								streamerName = streamerNick .. streamerNameCount
									streamerNameCache[value24] = streamerName
								end

								return ("%s%s (@%s)"):format(streamerName, arg2 and "\n" or "", streamerName)
							end

							return baseFormatPlayer(arg, arg2, arg3)
						end
end
end
api.Ragdoll = function(arg)
					if not arg or not arg.Parent or sharedState.States.Ragdolling then
						return
					end
					local head = arg:FindFirstChild("Head")
					local torso = head and arg:FindFirstChild("Torso")
					local humanoid = torso and arg:FindFirstChild("Humanoid")
					humanoid = humanoid and humanoid:FindFirstChild("Ragdolled")

					if humanoid and humanoid.Value == false then
						sharedState.States.Ragdolling = true
						local ragdollRSC = toysFolder:FindFirstChild("RagdollRSC") or api.SpawnToy("PalletLightBrown")
						local soundPart = ragdollRSC and ragdollRSC:WaitForChild("SoundPart", 0.5)
						local main = soundPart and ragdollRSC:WaitForChild("Main", 0.5)
						if not main or not api.SNO(soundPart) then
							sharedState.States.Ragdolling = false
							return api.DestroyToy(ragdollRSC)
						end
						ragdollRSC.Name = "RagdollRSC"

						for _, child in pairs(ragdollRSC:GetChildren()) do
							if child:IsA("BasePart") then
								child.CanCollide = false
							end
						end

						if not main:FindFirstChild("RagdollBP") then
							local bodyPosition = Instance.new("BodyPosition")
							bodyPosition.Name = "RagdollBP"
							bodyPosition.D = 1500
							bodyPosition.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
							bodyPosition.Position = Vector3.new(0, 100000, 0)
							bodyPosition.Parent = main
						end

						local now3 = tick()

						while true do
							soundPart.Position = torso.Position
							soundPart.Velocity = Vector3.new(0, -10, 0)
							task.wait(0.1)
							if not (humanoid.Value or not main.Parent or not arg.Parent or not head:FindFirstChild("PartOwner") or tick() - now3 > 0.5) then
								continue
							end
							break
						end

						sharedState.States.Ragdolling = false
						return humanoid.Value
					end
				end
api.BreakLimb = function(arg, arg2)
					local state12 = arg == localPlayer
					if state12 and featureState.GucciAntiGrab then
						return notify("Can't break limbs while in Gucci!")
					end
					local value24, value25, value26 = api.Char(arg)
					local ragdolled = value26 and value26:FindFirstChild("Ragdolled")
					if not (value25 and value26 and value26.Health ~= 0 and ragdolled) then
						return
					end
					local children = value24:GetChildren()
					local state13 = false

					for _, child in ipairs(children) do
						if child:IsA("BasePart") then
							if child.Name:find("Arm") and (arg2 == "Arms" or arg2 == "All") or child.Name:find("Leg") and (arg2 == "Legs" or arg2 == "All") then
								state13 = true
								break
							end
						end
					end

					if not state13 then
						return
					end

					if state12 then
						remotes.RagdollRemote:FireServer(value25, 0.35)
						local now3 = tick()

						while true do
							task.wait()
							if not (ragdolled.Value or tick() - now3 > 0.5) then
								continue
							end
							break
						end
					elseif not (api.SNO(value25) and api.Ragdoll(value24)) then
						return
					end

					if not ragdolled.Value then
						return
					end
					local cFrame2 = value25.CFrame

					for _, child in ipairs(children) do
						if child:IsA("BasePart") then
							if child.Name:find("Arm") and (arg2 == "Arms" or arg2 == "All") then
								api.Teleport(child, CFrame.new(0, -100000, 0))
							elseif child.Name:find("Leg") and (arg2 == "Legs" or arg2 == "All") then
								api.Teleport(child, CFrame.new(0, -100000, 0))
							end
						end
					end

					task.wait(0.15)
					if not value25.Parent then
						return
					end

					if state12 then
						api.Grab(value25)
						task.wait()

						for _, value27 in children, nil, nil do
							if value27.Parent then
								api.ResetVelocity(value27)
							end
						end

						remotes.RagdollRemote:FireServer(value25, 0)
					else
						workspace.FallenPartsDestroyHeight = -10000
						api.Teleport(value25, CFrame.new(0, -11000, 0))
						task.wait()
						local value27 = workspace
						local fallenPartsDestroyHeight2

						if featureState.DestroyVoid then
							fallenPartsDestroyHeight2 = (0/0)
						else
							fallenPartsDestroyHeight2 = -100
						end

						value27.FallenPartsDestroyHeight = fallenPartsDestroyHeight2

						if value25.Parent then
							api.Teleport(value25, cFrame2)

							for _, value28 in children, nil, nil do
								if value28.Parent then
									api.ResetVelocity(value28)
								end
							end

							RunService.Heartbeat:Wait()

							for _, value28 in children, nil, nil do
								if value28.Parent then
									api.ResetVelocity(value28)
								end
							end

							if value25.Parent then
								api.RNO(value25)
							end
						end
					end
				end
end
do
do
do
local lookFigures = {
							Enabled = false,
							Preview = true,
							Figure = "Sideways",
							Clock = 0,
							Cycle = 0,
						}
sharedState.LookFigures = lookFigures
end
api.AntiGrab = function()
						if unloaded then
							return
						end

						if isHeld.Value and featureState.AntiGrab and not sharedState.States["Anti Grab"] then
							remotes.Struggle:FireServer()
							local value23, value24, value25 = api.Char()
							local torso = value23 and value23:FindFirstChild("Torso")
							local neck = torso and torso:FindFirstChild("Neck")
							if not (value25 and torso) then
								return
							end
							value25.RequiresNeck = false
							value25.AutoRotate = false
							api.ResetVelocity(value24 or torso)
							local position = torso.Position
							local lookVector = torso.CFrame.LookVector
							local unit = Vector3.new(lookVector.X, 0, lookVector.Z).Unit
							sharedState.States["Anti Grab"] = true
							local state12 = configValues.AGType == "Escapes Anything, but buggy"
							local sit = configValues.AGType == "Anti-Kill"
							local state13 = configValues.AGType == "No Ragdoll"

							if state12 then
								task.spawn(api.ExtraEscape)
							end

							local now3 = tick()
							local connection = nil
							local num36 = tick() + 0.033333333333333333
							local num37 = 0

							connection = RunService.RenderStepped:Connect(function(deltaTime)
								local now4 = tick()

								if now4 >= num36 then
									remotes.Struggle:FireServer()
									num36 = now4 + 0.033333333333333333
								end

								if value24 and not state12 and not state13 and now4 >= num37 then
									local ragdollRemote = remotes.RagdollRemote
									local fireServer = ragdollRemote.FireServer
									local num38

									if sit then
										num38 = 0.11
									else
										num38 = 0
									end

									fireServer(ragdollRemote, value24, num38)
									num37 = now4 + 0.033333333333333333
								end

								if state12 and tick() - now3 > 2 then
									task.spawn(api.ExtraEscape)
									now3 = tick()
								end

								local moveDirection = value25.MoveDirection
								local walkSpeed

								if featureState.WalkSpeed and configValues.WalkSpeed > 16 then
									walkSpeed = configValues.WalkSpeed
								else
									walkSpeed = 16
								end

								if moveDirection.Magnitude > 0 then
									position += moveDirection * walkSpeed * deltaTime
								end

								if (currentCamera.CFrame.Position - currentCamera.Focus.Position).Magnitude < 1 then
									moveDirection = currentCamera.CFrame.LookVector
								end

								local vector = Vector3.new(moveDirection.X, 0, moveDirection.Z)

								if vector.Magnitude > 0 then
									unit = unit:Lerp(vector.Unit, math.min(deltaTime * 12, 1)).Unit
								end

								api.ResetVelocity(value24 or torso)

								if value22 then
									local value26 = torso
									local value27 = value22
									position = value22.Position
									value26.CFrame = value27
									value22 = nil
								else
									torso.CFrame = CFrame.lookAt(position, position + unit)
								end

								value25.Sit = sit

								if not neck or not neck.Enabled then
									api.ToggleCollisions(value23, false)
									api.RepositionLimbs(value23, true)
								end

								for _, value26 in ipairs(value25:GetPlayingAnimationTracks()) do
									if value26.Animation.AnimationId == "rbxassetid://7047322890" then
										value26:Stop()
									end
								end

								if value24 and value24:FindFirstChild("Scream") then
									value24.Scream.Playing = false
								end

								if not isHeld.Value or not featureState.AntiGrab then
									sharedState.States["Anti Grab"] = false

									if sit then
										task.delay(0.1, function()
											if not value25.SeatPart then
												value25.Sit = false
												value25:ChangeState(Enum.HumanoidStateType.Running)
											end
										end)
									end

									value25.AutoRotate = true
									connection:Disconnect()
								end
							end)
						end
					end
do
local table16 = nil
local state12 = nil
local function func21(arg)
							if not arg.Parent or arg.Health <= 0 then
								return
							end
							arg.Sit = true
							task.wait(0.05)

							if arg.Parent then
								arg.Sit = false
							end

							task.wait(0.05)
						end
local function func22()
							if not table16 then
								return
							end

							for _, value23 in table16.Connections, nil, nil do
								value23:Disconnect()
							end

							table.clear(table16.Connections)

							if table16.BP then
								table16.BP:Destroy()
								table16.BP = nil
							end

							local hum = table16.Hum
							local hrp = table16.HRP

							if hum and hum.Parent then
								hum:SetStateEnabled(Enum.HumanoidStateType.Jumping, table16.Jumping)

								if hum.SeatPart == table16.Seat or not hum.SeatPart then
									hum.Sit = false
								end
							end

							if table16.Ragdoll and hrp and hrp.Parent then
								remotes.RagdollRemote:FireServer(hrp, 0.15)
							end

							local value23 = table16
							local value24 = table16
							table16.Hum = nil
							value23.HRP = nil
							value24.Ragdoll = nil
						end
local function func23()
							if not table16 then
								return
							end
							func22()

							if table16.InvConn then
								table16.InvConn:Disconnect()
							end

							local vehicle = table16.Vehicle
							local seat = table16.Seat

							if vehicle then
								sharedState.ToyAuraReserved[vehicle] = table16.Reserved

								if table16.Type == "Train" then
									if seat and seat.Parent then
										seat.Transparency = table16.Transparency
										seat.CanCollide = table16.CanCollide
									end
								else
									api.DestroyToy(vehicle)
								end
							end

							table16 = nil
						end
local function func24()
							local character = localPlayer.Character
							local num36 = 0
							local value23 = nil
							local value24, value25, value26, gucciType, ragdolled, object, value27, seat

							while featureState.GucciAntiGrab do
								local exitTo = nil
								local vehicle, root, state13, func25, state14, now3, cFrame2, num37, connection, state15, state16, now4, state17, parent2, value28, bodyPosition, random, parent3, seatPart, state18, occupant, playerFromCharacter

								while true do
									task.wait()
									value24, value25, value26 = api.Char()
									gucciType = configValues.GucciType

									if value24 ~= character then
										character = value24
										num36 = os.clock() + 1
									end

									if table16 and (table16.Type ~= gucciType or not table16.Vehicle.Parent or not table16.Seat.Parent or table16.Char ~= value24) then
										func23()
									end

									if featureState.GucciAntiGrab then
										ragdolled = value26 and value26:FindFirstChild("Ragdolled")

										if not (value25 and value26 and value26.Health > 0 and ragdolled) or isHeld.Value or ragdolled.Value then
											exitTo = 1
											break
										elseif not table16 then
											local seat2, value29, value30, state19, state20, parent4, parent5, func26

											if gucciType == "Train" then
												object = train:FindFirstChild("Object")
												object = object and object:FindFirstChild("ObjectModel")
												seat2 = object and object:FindFirstChildWhichIsA("Seat")

												if not seat2 then
													exitTo = 25
													break
												else
													value29 = sharedState.ToyAuraReserved[object]
													value30 = nil
													state19 = not featureState.GucciAntiGrab or configValues.GucciType ~= gucciType or localPlayer.Character ~= value24

													if state19 then
														state20 = state19
													else
														parent4 = object and object.Parent
														parent5 = parent4 and seat2 and seat2.Parent
														state20 = not parent5
													end

													if state20 then
														exitTo = 26
														break
													else
														table16 = {
															Vehicle = object,
															Seat = seat2,
															Root = value30,
															Char = value24,
															Type = gucciType,
															Reserved = value29,
															Connections = {},
															Transparency = seat2.Transparency,
															CanCollide = seat2.CanCollide,
														}

														sharedState.ToyAuraReserved[object] = true
														value23 = nil

														if gucciType == "Train" then
															value27 = table16
															vehicle = value27.Vehicle
															seat = value27.Seat
															root = value27.Root
															state13 = seat.Occupant and seat.Occupant ~= value26

															if state13 then
																exitTo = 32
																break
															else
																func25 = function()
																	local state21 = table16 == value27 and featureState.GucciAntiGrab and configValues.GucciType == gucciType and localPlayer.Character == value24 and vehicle.Parent and seat.Parent and value25.Parent and value26.Parent and value26.Health > 0 and not isHeld.Value and not ragdolled.Value

																	if state21 then
																		state21 = not (seat.Occupant and seat.Occupant ~= value26)
																	end

																	return state21
																end

																value27.Hum = value26
																value27.HRP = value25
																value27.Jumping = value26:GetStateEnabled(Enum.HumanoidStateType.Jumping)
																seat.Transparency = 1
																seat.CanCollide = false
																value26.Sit = false
																state14 = false

																table.insert(value27.Connections, seat.ChildAdded:Connect(function(child)
																	if table16 == value27 and child.Name == "SeatWeld" then
																		child.Enabled = false
																		child:Destroy()
																		state14 = true
																	end
																end))

																table.insert(value27.Connections, value24.ChildAdded:Connect(function(child)
																	if table16 == value27 and child:IsA("LocalScript") and child.Name:lower():find("control") then
																		child.Enabled = false
																		child:Destroy()
																	end
																end))

																now3 = os.clock()
																cFrame2 = value25.CFrame
																num37 = nil
																value27.Ragdoll = true
																connection = nil

																connection = RunService.Heartbeat:Connect(function()
																	if not func25() then
																		connection:Disconnect()
																	elseif num37 and os.clock() >= num37 then
																		value27.Ragdoll = false
																		remotes.RagdollRemote:FireServer(value25, 0.15)
																		connection:Disconnect()
																	else
																		remotes.RagdollRemote:FireServer(value25, 0)
																	end
																end)

																table.insert(value27.Connections, connection)
																remotes.RagdollRemote:FireServer(value25, 0)
																task.wait()

																if not func25() then
																	exitTo = 33
																	break
																else
																	seat:Sit(value26)

																	while true do
																		task.wait()

																		if not func25() then
																			break
																		else
																			state15 = state14 or os.clock() - now3 > 0.75
																			if not state15 then
																				continue
																			end
																			break
																		end
																	end

																	state16 = not func25() or not state14

																	if state16 then
																		exitTo = 34
																		break
																	else
																		value26.Sit = false
																		now4 = os.clock()
																		num37 = now4 + 0.15

																		if now4 < num36 then
																			api.Teleport(value25, cFrame2)
																		end

																		state17 = gucciType ~= "Train" and root
																		parent2 = state17 and root.Parent

																		if parent2 then
																			value28 = root:IsDescendantOf(workspace.PlotItems)
																			parent2 = value28 or api.IsNetworkOwner(root) or api.SNO(root)
																		end

																		if parent2 then
																			if not func25() then
																				exitTo = 36
																				break
																			else
																				bodyPosition = Instance.new("BodyPosition")
																				bodyPosition.Name = "GucciBP"
																				bodyPosition.D = 200
																				bodyPosition.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
																				random = math.random
																				bodyPosition.Position = Vector3.new(math.random(-100000, 100000), 100000, random(-100000, 100000))
																				value27.BP = bodyPosition
																				vehicle.Name = "GucciRSC"
																				bodyPosition.Parent = root
																				value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

																				while func25() do
																					task.wait()
																				end

																				parent3 = value26.Parent
																				seatPart = parent3 and value26.Health > 0 and value26.SeatPart
																				state18 = seatPart and value26.SeatPart ~= seat

																				if state18 then
																					notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
																				end

																				if table16 == value27 then
																					occupant = seat.Occupant
																					playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

																					if playerFromCharacter then
																						notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
																					end

																					func22()

																					if playerFromCharacter then
																						func23()
																					end
																				end

																				func21(value26)
																				if featureState.GucciAntiGrab then
																					continue
																				end
																			end
																		else
																			exitTo = 35
																			break
																		end
																	end
																end
															end
														else
															func26 = function(descendant)
																if descendant:IsA("BasePart") then
																	descendant.Transparency = 1
																	descendant.CanCollide = false
																elseif descendant:IsA("Decal") or descendant:IsA("Texture") then
																	descendant.Transparency = 1
																elseif descendant.Name == "ItemSpawnSound" then
																	descendant:Destroy()
																end
															end

															for _, value31 in object:GetDescendants() do
																func26(value31)
															end

															table16.InvConn = object.DescendantAdded:Connect(func26)
															value23 = nil
															value27 = table16
															vehicle = value27.Vehicle
															seat = value27.Seat
															root = value27.Root
															state13 = seat.Occupant and seat.Occupant ~= value26

															if state13 then
																exitTo = 27
																break
															else
																func25 = function()
																	local state21 = table16 == value27 and featureState.GucciAntiGrab and configValues.GucciType == gucciType and localPlayer.Character == value24 and vehicle.Parent and seat.Parent and value25.Parent and value26.Parent and value26.Health > 0 and not isHeld.Value and not ragdolled.Value

																	if state21 then
																		state21 = not (seat.Occupant and seat.Occupant ~= value26)
																	end

																	return state21
																end

																value27.Hum = value26
																value27.HRP = value25
																value27.Jumping = value26:GetStateEnabled(Enum.HumanoidStateType.Jumping)
																seat.Transparency = 1
																seat.CanCollide = false
																value26.Sit = false
																state14 = false

																table.insert(value27.Connections, seat.ChildAdded:Connect(function(child)
																	if table16 == value27 and child.Name == "SeatWeld" then
																		child.Enabled = false
																		child:Destroy()
																		state14 = true
																	end
																end))

																table.insert(value27.Connections, value24.ChildAdded:Connect(function(child)
																	if table16 == value27 and child:IsA("LocalScript") and child.Name:lower():find("control") then
																		child.Enabled = false
																		child:Destroy()
																	end
																end))

																now3 = os.clock()
																cFrame2 = value25.CFrame
																num37 = nil
																value27.Ragdoll = true
																connection = nil

																connection = RunService.Heartbeat:Connect(function()
																	if not func25() then
																		connection:Disconnect()
																	elseif num37 and os.clock() >= num37 then
																		value27.Ragdoll = false
																		remotes.RagdollRemote:FireServer(value25, 0.15)
																		connection:Disconnect()
																	else
																		remotes.RagdollRemote:FireServer(value25, 0)
																	end
																end)

																table.insert(value27.Connections, connection)
																remotes.RagdollRemote:FireServer(value25, 0)
																task.wait()

																if not func25() then
																	exitTo = 28
																	break
																else
																	seat:Sit(value26)

																	while true do
																		task.wait()

																		if not func25() then
																			break
																		else
																			state15 = state14 or os.clock() - now3 > 0.75
																			if not state15 then
																				continue
																			end
																			break
																		end
																	end

																	state16 = not func25() or not state14

																	if state16 then
																		exitTo = 29
																		break
																	else
																		value26.Sit = false
																		now4 = os.clock()
																		num37 = now4 + 0.15

																		if now4 < num36 then
																			api.Teleport(value25, cFrame2)
																		end

																		state17 = gucciType ~= "Train" and root
																		parent2 = state17 and root.Parent

																		if parent2 then
																			value28 = root:IsDescendantOf(workspace.PlotItems)
																			parent2 = value28 or api.IsNetworkOwner(root) or api.SNO(root)
																		end

																		if parent2 then
																			if not func25() then
																				exitTo = 31
																				break
																			else
																				bodyPosition = Instance.new("BodyPosition")
																				bodyPosition.Name = "GucciBP"
																				bodyPosition.D = 200
																				bodyPosition.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
																				random = math.random
																				bodyPosition.Position = Vector3.new(math.random(-100000, 100000), 100000, random(-100000, 100000))
																				value27.BP = bodyPosition
																				vehicle.Name = "GucciRSC"
																				bodyPosition.Parent = root
																				value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

																				while func25() do
																					task.wait()
																				end

																				parent3 = value26.Parent
																				seatPart = parent3 and value26.Health > 0 and value26.SeatPart
																				state18 = seatPart and value26.SeatPart ~= seat

																				if state18 then
																					notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
																				end

																				if table16 == value27 then
																					occupant = seat.Occupant
																					playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

																					if playerFromCharacter then
																						notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
																					end

																					func22()

																					if playerFromCharacter then
																						func23()
																					end
																				end

																				func21(value26)
																				if featureState.GucciAntiGrab then
																					continue
																				end
																			end
																		else
																			exitTo = 30
																			break
																		end
																	end
																end
															end
														end
													end
												end
											else
												object = api.SpawnToy(gucciType, CFrame.new(100000, 500000, 0), 2, true)
												seat2 = object and object:WaitForChild("VehicleSeat", 1.25)
												value29 = nil

												if seat2 then
													value30 = api.FindNicePart(object)
													value29 = nil
													state19 = not featureState.GucciAntiGrab or configValues.GucciType ~= gucciType or localPlayer.Character ~= value24

													if state19 then
														state20 = state19
													else
														parent4 = object and object.Parent
														parent5 = parent4 and seat2 and seat2.Parent
														state20 = not parent5
													end

													if state20 then
														exitTo = 14
														break
													else
														table16 = {
															Vehicle = object,
															Seat = seat2,
															Root = value30,
															Char = value24,
															Type = gucciType,
															Reserved = value29,
															Connections = {},
															Transparency = seat2.Transparency,
															CanCollide = seat2.CanCollide,
														}

														sharedState.ToyAuraReserved[object] = true
														value23 = nil

														if gucciType == "Train" then
															value27 = table16
															vehicle = value27.Vehicle
															seat = value27.Seat
															root = value27.Root
															state13 = seat.Occupant and seat.Occupant ~= value26

															if state13 then
																exitTo = 20
																break
															else
																func25 = function()
																	local state21 = table16 == value27 and featureState.GucciAntiGrab and configValues.GucciType == gucciType and localPlayer.Character == value24 and vehicle.Parent and seat.Parent and value25.Parent and value26.Parent and value26.Health > 0 and not isHeld.Value and not ragdolled.Value

																	if state21 then
																		state21 = not (seat.Occupant and seat.Occupant ~= value26)
																	end

																	return state21
																end

																value27.Hum = value26
																value27.HRP = value25
																value27.Jumping = value26:GetStateEnabled(Enum.HumanoidStateType.Jumping)
																seat.Transparency = 1
																seat.CanCollide = false
																value26.Sit = false
																state14 = false

																table.insert(value27.Connections, seat.ChildAdded:Connect(function(child)
																	if table16 == value27 and child.Name == "SeatWeld" then
																		child.Enabled = false
																		child:Destroy()
																		state14 = true
																	end
																end))

																table.insert(value27.Connections, value24.ChildAdded:Connect(function(child)
																	if table16 == value27 and child:IsA("LocalScript") and child.Name:lower():find("control") then
																		child.Enabled = false
																		child:Destroy()
																	end
																end))

																now3 = os.clock()
																cFrame2 = value25.CFrame
																num37 = nil
																value27.Ragdoll = true
																connection = nil

																connection = RunService.Heartbeat:Connect(function()
																	if not func25() then
																		connection:Disconnect()
																	elseif num37 and os.clock() >= num37 then
																		value27.Ragdoll = false
																		remotes.RagdollRemote:FireServer(value25, 0.15)
																		connection:Disconnect()
																	else
																		remotes.RagdollRemote:FireServer(value25, 0)
																	end
																end)

																table.insert(value27.Connections, connection)
																remotes.RagdollRemote:FireServer(value25, 0)
																task.wait()

																if not func25() then
																	exitTo = 21
																	break
																else
																	seat:Sit(value26)

																	while true do
																		task.wait()

																		if not func25() then
																			break
																		else
																			state15 = state14 or os.clock() - now3 > 0.75
																			if not state15 then
																				continue
																			end
																			break
																		end
																	end

																	state16 = not func25() or not state14

																	if state16 then
																		exitTo = 22
																		break
																	else
																		value26.Sit = false
																		now4 = os.clock()
																		num37 = now4 + 0.15

																		if now4 < num36 then
																			api.Teleport(value25, cFrame2)
																		end

																		state17 = gucciType ~= "Train" and root
																		parent2 = state17 and root.Parent

																		if parent2 then
																			value28 = root:IsDescendantOf(workspace.PlotItems)
																			parent2 = value28 or api.IsNetworkOwner(root) or api.SNO(root)
																		end

																		if parent2 then
																			if not func25() then
																				exitTo = 24
																				break
																			else
																				bodyPosition = Instance.new("BodyPosition")
																				bodyPosition.Name = "GucciBP"
																				bodyPosition.D = 200
																				bodyPosition.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
																				random = math.random
																				bodyPosition.Position = Vector3.new(math.random(-100000, 100000), 100000, random(-100000, 100000))
																				value27.BP = bodyPosition
																				vehicle.Name = "GucciRSC"
																				bodyPosition.Parent = root
																				value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

																				while func25() do
																					task.wait()
																				end

																				parent3 = value26.Parent
																				seatPart = parent3 and value26.Health > 0 and value26.SeatPart
																				state18 = seatPart and value26.SeatPart ~= seat

																				if state18 then
																					notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
																				end

																				if table16 == value27 then
																					occupant = seat.Occupant
																					playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

																					if playerFromCharacter then
																						notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
																					end

																					func22()

																					if playerFromCharacter then
																						func23()
																					end
																				end

																				func21(value26)
																				if featureState.GucciAntiGrab then
																					continue
																				end
																			end
																		else
																			exitTo = 23
																			break
																		end
																	end
																end
															end
														else
															func26 = function(arg)
																if arg:IsA("BasePart") then
																	arg.Transparency = 1
																	arg.CanCollide = false
																elseif arg:IsA("Decal") or arg:IsA("Texture") then
																	arg.Transparency = 1
																elseif arg.Name == "ItemSpawnSound" then
																	arg:Destroy()
																end
															end

															for _, value31 in object:GetDescendants() do
																func26(value31)
															end

															table16.InvConn = object.DescendantAdded:Connect(func26)
															value23 = nil
															value27 = table16
															vehicle = value27.Vehicle
															seat = value27.Seat
															root = value27.Root
															state13 = seat.Occupant and seat.Occupant ~= value26

															if state13 then
																exitTo = 15
																break
															else
																func25 = function()
																	local state21 = table16 == value27 and featureState.GucciAntiGrab and configValues.GucciType == gucciType and localPlayer.Character == value24 and vehicle.Parent and seat.Parent and value25.Parent and value26.Parent and value26.Health > 0 and not isHeld.Value and not ragdolled.Value

																	if state21 then
																		state21 = not (seat.Occupant and seat.Occupant ~= value26)
																	end

																	return state21
																end

																value27.Hum = value26
																value27.HRP = value25
																value27.Jumping = value26:GetStateEnabled(Enum.HumanoidStateType.Jumping)
																seat.Transparency = 1
																seat.CanCollide = false
																value26.Sit = false
																state14 = false

																table.insert(value27.Connections, seat.ChildAdded:Connect(function(child)
																	if table16 == value27 and child.Name == "SeatWeld" then
																		child.Enabled = false
																		child:Destroy()
																		state14 = true
																	end
																end))

																table.insert(value27.Connections, value24.ChildAdded:Connect(function(child)
																	if table16 == value27 and child:IsA("LocalScript") and child.Name:lower():find("control") then
																		child.Enabled = false
																		child:Destroy()
																	end
																end))

																now3 = os.clock()
																cFrame2 = value25.CFrame
																num37 = nil
																value27.Ragdoll = true
																connection = nil

																connection = RunService.Heartbeat:Connect(function()
																	if not func25() then
																		connection:Disconnect()
																	elseif num37 and os.clock() >= num37 then
																		value27.Ragdoll = false
																		remotes.RagdollRemote:FireServer(value25, 0.15)
																		connection:Disconnect()
																	else
																		remotes.RagdollRemote:FireServer(value25, 0)
																	end
																end)

																table.insert(value27.Connections, connection)
																remotes.RagdollRemote:FireServer(value25, 0)
																task.wait()

																if not func25() then
																	exitTo = 16
																	break
																else
																	seat:Sit(value26)

																	while true do
																		task.wait()

																		if not func25() then
																			break
																		else
																			state15 = state14 or os.clock() - now3 > 0.75
																			if not state15 then
																				continue
																			end
																			break
																		end
																	end

																	state16 = not func25() or not state14

																	if state16 then
																		exitTo = 17
																		break
																	else
																		value26.Sit = false
																		now4 = os.clock()
																		num37 = now4 + 0.15

																		if now4 < num36 then
																			api.Teleport(value25, cFrame2)
																		end

																		state17 = gucciType ~= "Train" and root
																		parent2 = state17 and root.Parent

																		if parent2 then
																			value28 = root:IsDescendantOf(workspace.PlotItems)
																			parent2 = value28 or api.IsNetworkOwner(root) or api.SNO(root)
																		end

																		if parent2 then
																			if not func25() then
																				exitTo = 19
																				break
																			else
																				bodyPosition = Instance.new("BodyPosition")
																				bodyPosition.Name = "GucciBP"
																				bodyPosition.D = 200
																				bodyPosition.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
																				random = math.random
																				bodyPosition.Position = Vector3.new(math.random(-100000, 100000), 100000, random(-100000, 100000))
																				value27.BP = bodyPosition
																				vehicle.Name = "GucciRSC"
																				bodyPosition.Parent = root
																				value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

																				while func25() do
																					task.wait()
																				end

																				parent3 = value26.Parent
																				seatPart = parent3 and value26.Health > 0 and value26.SeatPart
																				state18 = seatPart and value26.SeatPart ~= seat

																				if state18 then
																					notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
																				end

																				if table16 == value27 then
																					occupant = seat.Occupant
																					playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

																					if playerFromCharacter then
																						notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
																					end

																					func22()

																					if playerFromCharacter then
																						func23()
																					end
																				end

																				func21(value26)
																				if featureState.GucciAntiGrab then
																					continue
																				end
																			end
																		else
																			exitTo = 18
																			break
																		end
																	end
																end
															end
														end
													end
												else
													value30 = seat2
													state19 = not featureState.GucciAntiGrab or configValues.GucciType ~= gucciType or localPlayer.Character ~= value24

													if state19 then
														state20 = state19
													else
														parent4 = object and object.Parent
														parent5 = parent4 and seat2 and seat2.Parent
														state20 = not parent5
													end

													if state20 then
														exitTo = 3
														break
													else
														table16 = {
															Vehicle = object,
															Seat = seat2,
															Root = value30,
															Char = value24,
															Type = gucciType,
															Reserved = value29,
															Connections = {},
															Transparency = seat2.Transparency,
															CanCollide = seat2.CanCollide,
														}

														sharedState.ToyAuraReserved[object] = true
														value23 = nil

														if gucciType == "Train" then
															value27 = table16
															vehicle = value27.Vehicle
															seat = value27.Seat
															root = value27.Root
															state13 = seat.Occupant and seat.Occupant ~= value26

															if state13 then
																exitTo = 9
																break
															else
																func25 = function()
																	local state21 = table16 == value27 and featureState.GucciAntiGrab and configValues.GucciType == gucciType and localPlayer.Character == value24 and vehicle.Parent and seat.Parent and value25.Parent and value26.Parent and value26.Health > 0 and not isHeld.Value and not ragdolled.Value

																	if state21 then
																		state21 = not (seat.Occupant and seat.Occupant ~= value26)
																	end

																	return state21
																end

																value27.Hum = value26
																value27.HRP = value25
																value27.Jumping = value26:GetStateEnabled(Enum.HumanoidStateType.Jumping)
																seat.Transparency = 1
																seat.CanCollide = false
																value26.Sit = false
																state14 = false

																table.insert(value27.Connections, seat.ChildAdded:Connect(function(child)
																	if table16 == value27 and child.Name == "SeatWeld" then
																		child.Enabled = false
																		child:Destroy()
																		state14 = true
																	end
																end))

																table.insert(value27.Connections, value24.ChildAdded:Connect(function(child)
																	if table16 == value27 and child:IsA("LocalScript") and child.Name:lower():find("control") then
																		child.Enabled = false
																		child:Destroy()
																	end
																end))

																now3 = os.clock()
																cFrame2 = value25.CFrame
																num37 = nil
																value27.Ragdoll = true
																connection = nil

																connection = RunService.Heartbeat:Connect(function()
																	if not func25() then
																		connection:Disconnect()
																	elseif num37 and os.clock() >= num37 then
																		value27.Ragdoll = false
																		remotes.RagdollRemote:FireServer(value25, 0.15)
																		connection:Disconnect()
																	else
																		remotes.RagdollRemote:FireServer(value25, 0)
																	end
																end)

																table.insert(value27.Connections, connection)
																remotes.RagdollRemote:FireServer(value25, 0)
																task.wait()

																if not func25() then
																	exitTo = 10
																	break
																else
																	seat:Sit(value26)

																	while true do
																		task.wait()

																		if not func25() then
																			break
																		else
																			state15 = state14 or os.clock() - now3 > 0.75
																			if not state15 then
																				continue
																			end
																			break
																		end
																	end

																	state16 = not func25() or not state14

																	if state16 then
																		exitTo = 11
																		break
																	else
																		value26.Sit = false
																		now4 = os.clock()
																		num37 = now4 + 0.15

																		if now4 < num36 then
																			api.Teleport(value25, cFrame2)
																		end

																		state17 = gucciType ~= "Train" and root
																		parent2 = state17 and root.Parent

																		if parent2 then
																			value28 = root:IsDescendantOf(workspace.PlotItems)
																			parent2 = value28 or api.IsNetworkOwner(root) or api.SNO(root)
																		end

																		if parent2 then
																			if not func25() then
																				exitTo = 13
																				break
																			else
																				bodyPosition = Instance.new("BodyPosition")
																				bodyPosition.Name = "GucciBP"
																				bodyPosition.D = 200
																				bodyPosition.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
																				random = math.random
																				bodyPosition.Position = Vector3.new(math.random(-100000, 100000), 100000, random(-100000, 100000))
																				value27.BP = bodyPosition
																				vehicle.Name = "GucciRSC"
																				bodyPosition.Parent = root
																				value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

																				while func25() do
																					task.wait()
																				end

																				parent3 = value26.Parent
																				seatPart = parent3 and value26.Health > 0 and value26.SeatPart
																				state18 = seatPart and value26.SeatPart ~= seat

																				if state18 then
																					notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
																				end

																				if table16 == value27 then
																					occupant = seat.Occupant
																					playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

																					if playerFromCharacter then
																						notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
																					end

																					func22()

																					if playerFromCharacter then
																						func23()
																					end
																				end

																				func21(value26)
																				if featureState.GucciAntiGrab then
																					continue
																				end
																			end
																		else
																			exitTo = 12
																			break
																		end
																	end
																end
															end
														else
															func26 = function(arg)
																if arg:IsA("BasePart") then
																	arg.Transparency = 1
																	arg.CanCollide = false
																elseif arg:IsA("Decal") or arg:IsA("Texture") then
																	arg.Transparency = 1
																elseif arg.Name == "ItemSpawnSound" then
																	arg:Destroy()
																end
															end

															for _, value31 in object:GetDescendants() do
																func26(value31)
															end

															table16.InvConn = object.DescendantAdded:Connect(func26)
															value23 = nil
															value27 = table16
															vehicle = value27.Vehicle
															seat = value27.Seat
															root = value27.Root
															state13 = seat.Occupant and seat.Occupant ~= value26

															if state13 then
																exitTo = 4
																break
															else
																func25 = function()
																	local state21 = table16 == value27 and featureState.GucciAntiGrab and configValues.GucciType == gucciType and localPlayer.Character == value24 and vehicle.Parent and seat.Parent and value25.Parent and value26.Parent and value26.Health > 0 and not isHeld.Value and not ragdolled.Value

																	if state21 then
																		state21 = not (seat.Occupant and seat.Occupant ~= value26)
																	end

																	return state21
																end

																value27.Hum = value26
																value27.HRP = value25
																value27.Jumping = value26:GetStateEnabled(Enum.HumanoidStateType.Jumping)
																seat.Transparency = 1
																seat.CanCollide = false
																value26.Sit = false
																state14 = false

																table.insert(value27.Connections, seat.ChildAdded:Connect(function(child)
																	if table16 == value27 and child.Name == "SeatWeld" then
																		child.Enabled = false
																		child:Destroy()
																		state14 = true
																	end
																end))

																table.insert(value27.Connections, value24.ChildAdded:Connect(function(child)
																	if table16 == value27 and child:IsA("LocalScript") and child.Name:lower():find("control") then
																		child.Enabled = false
																		child:Destroy()
																	end
																end))

																now3 = os.clock()
																cFrame2 = value25.CFrame
																num37 = nil
																value27.Ragdoll = true
																connection = nil

																connection = RunService.Heartbeat:Connect(function()
																	if not func25() then
																		connection:Disconnect()
																	elseif num37 and os.clock() >= num37 then
																		value27.Ragdoll = false
																		remotes.RagdollRemote:FireServer(value25, 0.15)
																		connection:Disconnect()
																	else
																		remotes.RagdollRemote:FireServer(value25, 0)
																	end
																end)

																table.insert(value27.Connections, connection)
																remotes.RagdollRemote:FireServer(value25, 0)
																task.wait()

																if not func25() then
																	exitTo = 5
																	break
																else
																	seat:Sit(value26)

																	while true do
																		task.wait()

																		if not func25() then
																			break
																		else
																			state15 = state14 or os.clock() - now3 > 0.75
																			if not state15 then
																				continue
																			end
																			break
																		end
																	end

																	state16 = not func25() or not state14

																	if state16 then
																		exitTo = 6
																		break
																	else
																		value26.Sit = false
																		now4 = os.clock()
																		num37 = now4 + 0.15

																		if now4 < num36 then
																			api.Teleport(value25, cFrame2)
																		end

																		state17 = gucciType ~= "Train" and root
																		parent2 = state17 and root.Parent

																		if parent2 then
																			value28 = root:IsDescendantOf(workspace.PlotItems)
																			parent2 = value28 or api.IsNetworkOwner(root) or api.SNO(root)
																		end

																		if parent2 then
																			if not func25() then
																				exitTo = 8
																				break
																			else
																				bodyPosition = Instance.new("BodyPosition")
																				bodyPosition.Name = "GucciBP"
																				bodyPosition.D = 200
																				bodyPosition.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
																				random = math.random
																				bodyPosition.Position = Vector3.new(math.random(-100000, 100000), 100000, random(-100000, 100000))
																				value27.BP = bodyPosition
																				vehicle.Name = "GucciRSC"
																				bodyPosition.Parent = root
																				value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

																				while func25() do
																					task.wait()
																				end

																				parent3 = value26.Parent
																				seatPart = parent3 and value26.Health > 0 and value26.SeatPart
																				state18 = seatPart and value26.SeatPart ~= seat

																				if state18 then
																					notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
																				end

																				if table16 == value27 then
																					occupant = seat.Occupant
																					playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

																					if playerFromCharacter then
																						notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
																					end

																					func22()

																					if playerFromCharacter then
																						func23()
																					end
																				end

																				func21(value26)
																				if featureState.GucciAntiGrab then
																					continue
																				end
																			end
																		else
																			exitTo = 7
																			break
																		end
																	end
																end
															end
														end
													end
												end
											end
										else
											exitTo = 2
											break
										end
									end

									break
								end

								if exitTo == 1 then
									continue
								else
									local state19, state20

									if exitTo == 2 then
										value27 = table16
										vehicle = value27.Vehicle
										seat = value27.Seat
										root = value27.Root
										state13 = seat.Occupant and seat.Occupant ~= value26

										if state13 then
											func23()
										else
											func25 = function()
												local state21 = table16 == value27 and featureState.GucciAntiGrab and configValues.GucciType == gucciType and localPlayer.Character == value24 and vehicle.Parent and seat.Parent and value25.Parent and value26.Parent and value26.Health > 0 and not isHeld.Value and not ragdolled.Value

												if state21 then
													state21 = not (seat.Occupant and seat.Occupant ~= value26)
												end

												return state21
											end

											value27.Hum = value26
											value27.HRP = value25
											value27.Jumping = value26:GetStateEnabled(Enum.HumanoidStateType.Jumping)
											seat.Transparency = 1
											seat.CanCollide = false
											value26.Sit = false
											state14 = false

											table.insert(value27.Connections, seat.ChildAdded:Connect(function(child)
												if table16 == value27 and child.Name == "SeatWeld" then
													child.Enabled = false
													child:Destroy()
													state14 = true
												end
											end))

											table.insert(value27.Connections, value24.ChildAdded:Connect(function(child)
												if table16 == value27 and child:IsA("LocalScript") and child.Name:lower():find("control") then
													child.Enabled = false
													child:Destroy()
												end
											end))

											now3 = os.clock()
											cFrame2 = value25.CFrame
											num37 = nil
											value27.Ragdoll = true
											connection = nil

											connection = RunService.Heartbeat:Connect(function()
												if not func25() then
													connection:Disconnect()
												elseif num37 and os.clock() >= num37 then
													value27.Ragdoll = false
													remotes.RagdollRemote:FireServer(value25, 0.15)
													connection:Disconnect()
												else
													remotes.RagdollRemote:FireServer(value25, 0)
												end
											end)

											table.insert(value27.Connections, connection)
											remotes.RagdollRemote:FireServer(value25, 0)
											task.wait()

											if not func25() then
												if table16 == value27 then
													func22()
												end

												func21(value26)
											else
												seat:Sit(value26)

												while true do
													task.wait()

													if not func25() then
														break
													else
														state15 = state14 or os.clock() - now3 > 0.75
														if not state15 then
															continue
														end
														break
													end
												end

												state16 = not func25() or not state14

												if state16 then
													state19 = value26.Sit and seat.Occupant == value26
													state20 = not state19

													if table16 == value27 then
														func23()
													end

													if state20 then
														func21(value26)
													end
												else
													value26.Sit = false
													now4 = os.clock()
													num37 = now4 + 0.15

													if now4 < num36 then
														api.Teleport(value25, cFrame2)
													end

													state17 = gucciType ~= "Train" and root
													parent2 = state17 and root.Parent

													if parent2 then
														value28 = root:IsDescendantOf(workspace.PlotItems)
														parent2 = value28 or api.IsNetworkOwner(root) or api.SNO(root)
													end

													if parent2 then
														if not func25() then
															if table16 == value27 then
																func23()
															end

															func21(value26)
														else
															bodyPosition = Instance.new("BodyPosition")
															bodyPosition.Name = "GucciBP"
															bodyPosition.D = 200
															bodyPosition.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
															random = math.random
															bodyPosition.Position = Vector3.new(math.random(-100000, 100000), 100000, random(-100000, 100000))
															value27.BP = bodyPosition
															vehicle.Name = "GucciRSC"
															bodyPosition.Parent = root
															value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

															while func25() do
																task.wait()
															end

															parent3 = value26.Parent
															seatPart = parent3 and value26.Health > 0 and value26.SeatPart
															state18 = seatPart and value26.SeatPart ~= seat

															if state18 then
																notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
															end

															if table16 == value27 then
																occupant = seat.Occupant
																playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

																if playerFromCharacter then
																	notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
																end

																func22()

																if playerFromCharacter then
																	func23()
																end
															end

															func21(value26)
														end
													else
														value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

														while func25() do
															task.wait()
														end

														parent3 = value26.Parent
														seatPart = parent3 and value26.Health > 0 and value26.SeatPart
														state18 = seatPart and value26.SeatPart ~= seat

														if state18 then
															notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
														end

														if table16 == value27 then
															occupant = seat.Occupant
															playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

															if playerFromCharacter then
																notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
															end

															func22()

															if playerFromCharacter then
																func23()
															end
														end

														func21(value26)
													end
												end
											end
										end

										continue
									else
										local state21

										if exitTo == 3 then
											state21 = object and gucciType ~= "Train"

											if state21 then
												sharedState.ToyAuraReserved[object] = nil
												api.DestroyToy(object)
											end

											continue
										elseif exitTo == 4 then
											func23()
											continue
										elseif exitTo == 5 then
											if table16 == value27 then
												func22()
											end

											func21(value26)
											continue
										elseif exitTo == 6 then
											state19 = value26.Sit and seat.Occupant == value26
											state20 = not state19

											if table16 == value27 then
												func23()
											end

											if state20 then
												func21(value26)
											end

											continue
										elseif exitTo == 7 then
											value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

											while func25() do
												task.wait()
											end

											parent3 = value26.Parent
											seatPart = parent3 and value26.Health > 0 and value26.SeatPart
											state18 = seatPart and value26.SeatPart ~= seat

											if state18 then
												notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
											end

											if table16 == value27 then
												occupant = seat.Occupant
												playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

												if playerFromCharacter then
													notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
												end

												func22()

												if playerFromCharacter then
													func23()
												end
											end

											func21(value26)
											continue
										elseif exitTo == 8 then
											if table16 == value27 then
												func23()
											end

											func21(value26)
											continue
										elseif exitTo == 9 then
											func23()
											continue
										elseif exitTo == 10 then
											if table16 == value27 then
												func22()
											end

											func21(value26)
											continue
										elseif exitTo == 11 then
											state19 = value26.Sit and seat.Occupant == value26
											state20 = not state19

											if table16 == value27 then
												func23()
											end

											if state20 then
												func21(value26)
											end

											continue
										elseif exitTo == 12 then
											value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

											while func25() do
												task.wait()
											end

											parent3 = value26.Parent
											seatPart = parent3 and value26.Health > 0 and value26.SeatPart
											state18 = seatPart and value26.SeatPart ~= seat

											if state18 then
												notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
											end

											if table16 == value27 then
												occupant = seat.Occupant
												playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

												if playerFromCharacter then
													notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
												end

												func22()

												if playerFromCharacter then
													func23()
												end
											end

											func21(value26)
											continue
										elseif exitTo == 13 then
											if table16 == value27 then
												func23()
											end

											func21(value26)
											continue
										elseif exitTo == 14 then
											state21 = object and gucciType ~= "Train"

											if state21 then
												sharedState.ToyAuraReserved[object] = nil
												api.DestroyToy(object)
											end

											continue
										elseif exitTo == 15 then
											func23()
											continue
										elseif exitTo == 16 then
											if table16 == value27 then
												func22()
											end

											func21(value26)
											continue
										elseif exitTo == 17 then
											state19 = value26.Sit and seat.Occupant == value26
											state20 = not state19

											if table16 == value27 then
												func23()
											end

											if state20 then
												func21(value26)
											end

											continue
										elseif exitTo == 18 then
											value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

											while func25() do
												task.wait()
											end

											parent3 = value26.Parent
											seatPart = parent3 and value26.Health > 0 and value26.SeatPart
											state18 = seatPart and value26.SeatPart ~= seat

											if state18 then
												notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
											end

											if table16 == value27 then
												occupant = seat.Occupant
												playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

												if playerFromCharacter then
													notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
												end

												func22()

												if playerFromCharacter then
													func23()
												end
											end

											func21(value26)
											continue
										elseif exitTo == 19 then
											if table16 == value27 then
												func23()
											end

											func21(value26)
											continue
										elseif exitTo == 20 then
											func23()
											continue
										elseif exitTo == 21 then
											if table16 == value27 then
												func22()
											end

											func21(value26)
											continue
										elseif exitTo == 22 then
											state19 = value26.Sit and seat.Occupant == value26
											state20 = not state19

											if table16 == value27 then
												func23()
											end

											if state20 then
												func21(value26)
											end

											continue
										elseif exitTo == 23 then
											value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

											while func25() do
												task.wait()
											end

											parent3 = value26.Parent
											seatPart = parent3 and value26.Health > 0 and value26.SeatPart
											state18 = seatPart and value26.SeatPart ~= seat

											if state18 then
												notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
											end

											if table16 == value27 then
												occupant = seat.Occupant
												playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

												if playerFromCharacter then
													notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
												end

												func22()

												if playerFromCharacter then
													func23()
												end
											end

											func21(value26)
											continue
										elseif exitTo == 24 then
											if table16 == value27 then
												func23()
											end

											func21(value26)
											continue
										elseif exitTo == 25 then
											if value23 ~= gucciType then
												local value29 = notify
												local text5

												if object then
													text5 = "Train doesn't have seats!"
												else
													text5 = "Train doesn't exist!"
												end

												value29(text5)
												value23 = gucciType
											end

											continue
										elseif exitTo == 26 then
											state21 = object and gucciType ~= "Train"

											if state21 then
												sharedState.ToyAuraReserved[object] = nil
												api.DestroyToy(object)
											end

											continue
										elseif exitTo == 27 then
											func23()
											continue
										elseif exitTo == 28 then
											if table16 == value27 then
												func22()
											end

											func21(value26)
											continue
										elseif exitTo == 29 then
											state19 = value26.Sit and seat.Occupant == value26
											state20 = not state19

											if table16 == value27 then
												func23()
											end

											if state20 then
												func21(value26)
											end

											continue
										elseif exitTo == 30 then
											value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

											while func25() do
												task.wait()
											end

											parent3 = value26.Parent
											seatPart = parent3 and value26.Health > 0 and value26.SeatPart
											state18 = seatPart and value26.SeatPart ~= seat

											if state18 then
												notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
											end

											if table16 == value27 then
												occupant = seat.Occupant
												playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

												if playerFromCharacter then
													notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
												end

												func22()

												if playerFromCharacter then
													func23()
												end
											end

											func21(value26)
											continue
										elseif exitTo == 31 then
											if table16 == value27 then
												func23()
											end

											func21(value26)
											continue
										elseif exitTo == 32 then
											func23()
											continue
										elseif exitTo == 33 then
											if table16 == value27 then
												func22()
											end

											func21(value26)
											continue
										elseif exitTo == 34 then
											state19 = value26.Sit and seat.Occupant == value26
											state20 = not state19

											if table16 == value27 then
												func23()
											end

											if state20 then
												func21(value26)
											end

											continue
										elseif exitTo == 35 then
											value26:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)

											while func25() do
												task.wait()
											end

											parent3 = value26.Parent
											seatPart = parent3 and value26.Health > 0 and value26.SeatPart
											state18 = seatPart and value26.SeatPart ~= seat

											if state18 then
												notify("You can't sit on other Vehicles while in Gucci!", "Invincibility")
											end

											if table16 == value27 then
												occupant = seat.Occupant
												playerFromCharacter = occupant and occupant ~= value26 and Players:GetPlayerFromCharacter(occupant.Parent)

												if playerFromCharacter then
													notify(playerFromCharacter.DisplayName .. " sat on your gucci!")
												end

												func22()

												if playerFromCharacter then
													func23()
												end
											end

											func21(value26)
											continue
										elseif exitTo == 36 then
											if table16 == value27 then
												func23()
											end

											func21(value26)
											continue
										end
									end
								end

								break
							end
						end
api.SetGucciAntiGrab = function(arg)
							featureState.GucciAntiGrab = arg and not unloaded
							if not featureState.GucciAntiGrab then
								func23()
								return
							end

							if state12 then
								return
							end
							state12 = true

							task.spawn(function()
								local ok, result = pcall(func24)
								func23()
								state12 = nil

								if not ok then
									warn("[GUCCI Anti Grab] " .. tostring(result))

									if not unloaded then
										toggles.GucciAntiGrab:SetValue(false)
									end
								end
							end)
						end
end
end
do
do
api.IsWaitingPCLD = function(arg)
							return arg and arg.Position == Vector3.zero
						end
api.DetectPCLD = function(arg)
							return sharedState.PCLD[arg]
						end
end
end
end
do
local table16 = {}
local function func21(arg, arg2)
					sharedState.CharacterHighlightParts[arg] = nil
					arg2.MaterialConnection:Disconnect()
					arg2.ColorConnection:Disconnect()

					if arg.Parent then
						local color = arg2.Color
						local physical = arg2.Physical
						arg.Material = arg2.Material
						arg.Color = color
						arg.CustomPhysicalProperties = physical
					end
				end
api.ApplyCharacterHighlightPart = function(arg, affect)
					if not (arg and arg:IsA("BasePart")) then
						return
					end
					local table17 = sharedState.CharacterHighlightParts[arg]

					if arg.Parent and not unloaded and featureState.ForcefieldChar and sharedState.CharacterHighlightAffects[affect] then
						if not table17 then
							table17 = {
								Material = arg.Material,
								Color = arg.Color,
								Affect = affect,
								Physical = arg.CustomPhysicalProperties,
								CurrentPhysical = arg.CurrentPhysicalProperties,
							}

							sharedState.CharacterHighlightParts[arg] = table17

							table17.MaterialConnection = arg:GetPropertyChangedSignal("Material"):Connect(function()
								if arg.Material ~= Enum.Material.ForceField and sharedState.CharacterHighlightParts[arg] == table17 and not unloaded and featureState.ForcefieldChar and sharedState.CharacterHighlightAffects[table17.Affect] then
									arg.Material = Enum.Material.ForceField
								end
							end)

							table17.ColorConnection = arg:GetPropertyChangedSignal("Color"):Connect(function()
								if arg.Color ~= configValues.ForcefieldColor and sharedState.CharacterHighlightParts[arg] == table17 and not unloaded and featureState.ForcefieldChar and sharedState.CharacterHighlightAffects[table17.Affect] then
									arg.Color = configValues.ForcefieldColor
								end
							end)
						end

						table17.Affect = affect

						if affect == "Character" and arg.CustomPhysicalProperties ~= table17.CurrentPhysical then
							arg.CustomPhysicalProperties = table17.CurrentPhysical
						end

						if arg.Material ~= Enum.Material.ForceField then
							arg.Material = Enum.Material.ForceField
						end

						if arg.Color ~= configValues.ForcefieldColor then
							arg.Color = configValues.ForcefieldColor
						end
					elseif table17 then
						func21(arg, table17)
					end
				end
api.UpdateCharacterHighlightAffects = function()
					for k, characterHighlightPart in pairs(sharedState.CharacterHighlightParts) do
						if not k.Parent or unloaded or not featureState.ForcefieldChar or not sharedState.CharacterHighlightAffects[characterHighlightPart.Affect] then
							func21(k, characterHighlightPart)
						end
					end

					if not unloaded and featureState.ForcefieldChar and sharedState.CharacterHighlightAffects["Coconut Forms"] then
						for _, value23 in sharedState.CoconutForms.Models, nil, nil do
							for _, value24 in value23:QueryDescendants("BasePart") do
								api.ApplyCharacterHighlightPart(value24, "Coconut Forms")
							end
						end
					end

					if not unloaded and featureState.ForcefieldChar and sharedState.CharacterHighlightAffects["Anti Kick"] and value18 then
						for _, value23 in value18:GetChildren() do
							api.ApplyCharacterHighlightPart(value23, "Anti Kick")
						end
					end

					api.UpdateChinaHat()
				end
api.UpdateChinaHat = function()
					local hat = table16.Hat
					if not (hat and hat.Parent) then
						return
					end
					local chinaHat = featureState.ForcefieldChar and sharedState.CharacterHighlightAffects["China Hat"]
					local forceField

					if chinaHat then
						forceField = Enum.Material.ForceField
					else
						forceField = Enum.Material.Neon
					end

					local forcefieldColor

					if chinaHat then
						forcefieldColor = configValues.ForcefieldColor
					else
						forcefieldColor = configValues.ChinaHatColor
					end

					local transparency

					if chinaHat then
						transparency = 0
					else
						transparency = 0.75
					end

					if hat.Material ~= forceField then
						hat.Material = forceField
					end

					if hat.Color ~= forcefieldColor then
						hat.Color = forcefieldColor
					end

					if hat.Transparency ~= transparency then
						hat.Transparency = transparency
					end
				end
local function func22()
					if table16.Connection then
						table16.Connection:Disconnect()
						table16.Connection = nil
					end

					table16.Character = nil

					for k, characterHighlightPart in pairs(sharedState.CharacterHighlightParts) do
						if characterHighlightPart.Affect == "Character" then
							func21(k, characterHighlightPart)
						end
					end
				end
local function func23(descendant)
					if not table16.Character or not descendant:IsDescendantOf(table16.Character) then
						return
					end
					api.ApplyCharacterHighlightPart(descendant, "Character")
				end
local function func24(character)
					func22()
					if unloaded or not featureState.ForcefieldChar or not sharedState.CharacterHighlightAffects.Character or not character then
						return
					end
					table16.Character = character
					table16.Connection = character.DescendantAdded:Connect(func23)

					for _, value23 in ipairs(character:QueryDescendants("BasePart")) do
						func23(value23)
					end
				end
api.UpdateCharacterHighlight = function()
					if unloaded or not featureState.ForcefieldChar then
						return
					end
					local character = table16.Character
					local forcefieldColor = configValues.ForcefieldColor

					for k, characterHighlightPart in pairs(sharedState.CharacterHighlightParts) do
						if not k.Parent or not sharedState.CharacterHighlightAffects[characterHighlightPart.Affect] or characterHighlightPart.Affect == "Character" and (not character or not k:IsDescendantOf(character)) then
							func21(k, characterHighlightPart)
						elseif k.Color ~= forcefieldColor then
							k.Color = forcefieldColor
						end
					end

					api.UpdateChinaHat()
				end
api.SetCharacterHighlight = function(forcefieldChar)
					featureState.ForcefieldChar = forcefieldChar
					local character = forcefieldChar and sharedState.CharacterHighlightAffects.Character

					api.SetRuntimeConnection("CharacterHighlightRespawn", localPlayer.CharacterAdded, character, function(arg)
						task.defer(func24, arg)
					end)

					api.SetRuntimeConnection("CharacterHighlightAppearance", localPlayer.CharacterAppearanceLoaded, character, function(arg)
						if arg ~= table16.Character then
							return
						end
						api.UpdateCharacterHighlight()
					end)

					if not character then
						func22()
					elseif table16.Character ~= localPlayer.Character then
						func24(localPlayer.Character)
					end

					api.UpdateCharacterHighlightAffects()
				end
end
end
do
do
local anchorSettings, objectStates, objectGroups, table16, num36, vector, vector2, func21, func22, func23
local func24, func25, func26, func27, func28, func29
do
do
local func30
do
local func31
do
do
local num37 = 2147483648
local num38 = 1e9
func31 = function(arg)
										local function func32(arg2)
											if not arg2 or not arg2:IsA("BasePart") then
												return false
											end
											local position = arg2.Position
											return math.abs(math.abs(position.X) - num37) > num38 and math.abs(math.abs(position.Z) - num37) > num38
										end

										return func32(arg.Part0) and func32(arg.Part1)
									end
end
end
func30 = function(arg, arg2)
								local value22 = sharedState.ShurikenLagWelds[arg]
								if not value22 then
									return
								end

								for _, value23 in value22.Connections, nil, nil do
									value23:Disconnect()
								end

								sharedState.ShurikenLagWelds[arg] = nil

								if arg2 and not arg.Parent and value22.Parent and value22.Parent.Parent then
									arg.Parent = value22.Parent
								end
							end
do
local function func32(arg)
									if not featureState.AntiShurikenLag or not arg:IsA("WeldConstraint") or arg.Name ~= "StickyWeld" or sharedState.BreakPartWelds[arg] or sharedState.ShurikenLagWelds[arg] then
										return
									end
									local table17 = { Parent = arg.Parent, Connections = {} }
									sharedState.ShurikenLagWelds[arg] = table17

									local function func33()
										if sharedState.BreakPartWelds[arg] then
											if not arg.Parent and table17.Parent and table17.Parent.Parent then
												arg.Parent = table17.Parent
											end

											return
										end

										if arg.Part0 and arg.Part1 and not func31(arg) then
											if arg.Parent then
												local value22 = arg
												table17.Parent = arg.Parent
												value22.Parent = nil
											end
										elseif not arg.Parent and table17.Parent and table17.Parent.Parent then
											arg.Parent = table17.Parent
										end
									end

									local connections = {}
									local connection = arg:GetPropertyChangedSignal("Enabled"):Connect(func33)
									local connection2 = arg:GetPropertyChangedSignal("Part0"):Connect(func33)
									local connection3 = arg:GetPropertyChangedSignal("Part1"):Connect(func33)
									local destroying = arg.Destroying
									local connect = destroying.Connect

									local function func34()
										func30(arg, false)
									end

									connections[1] = connection
									connections[2] = connection2
									connections[3] = connection3

									do
										local values = table.pack(connect(destroying, func34))
										table.move(values, 1, values.n, 4, connections)
									end

									table17.Connections = connections
									func33()
								end
api.SetAntiShurikenLag = function(antiShurikenLag)
									featureState.AntiShurikenLag = antiShurikenLag
									api.SetRuntimeConnection("AntiShurikenLag", workspace.DescendantAdded, antiShurikenLag, func32)

									if antiShurikenLag then
										for _, value22 in workspace:QueryDescendants("WeldConstraint#StickyWeld") do
											func32(value22)
										end
									else
										for k in table.clone(sharedState.ShurikenLagWelds), nil, nil do
											func30(k, true)
										end
									end
								end
end
end
end
api.SpawnToy = function(arg, arg2, arg3, arg4)
						if type(arg) ~= "string" or arg == "" then
							return
						end

						if sharedState.FailedToys[arg] then
							return
						end
						local num37 = tonumber(arg3) or 0

						if sharedState.States.Spawning or #sharedState.SpawnQueue > 0 then
							if num37 <= 0 then
								return
							end
							sharedState.SpawnOrder = sharedState.SpawnOrder + 1
							local table17 = { Priority = num37, Order = sharedState.SpawnOrder }
							table.insert(sharedState.SpawnQueue, table17)

							table.sort(sharedState.SpawnQueue, function(arg5, arg6)
								local state12

								if arg5.Priority == arg6.Priority then
									state12 = arg5.Order < arg6.Order
								else
									state12 = arg5.Priority > arg6.Priority
								end

								return state12
							end)

							while true do
								task.wait()
								if not (unloaded or not sharedState.States.Spawning and sharedState.SpawnQueue[1] == table17) then
									continue
								end
								break
							end

							table.remove(sharedState.SpawnQueue, table.find(sharedState.SpawnQueue, table17))
							if unloaded then
								return
							end
						end

						local value22, value23 = api.Char()
						if not value23 then
							return
						end
						local state12 = inPlot.Value and not inOwnedPlot.Value
						if state12 and sharedState.States.Owning then
							return
						end
						sharedState.States.Spawning = true

						if state12 then
							sharedState.States.Owning = true
						end

						if localPlayer.CanSpawnToy.Value == false then
							repeat
								task.wait()
							until localPlayer.CanSpawnToy.Value
						end

						local cframe

						if state12 then
							cframe = CFrame.new(0, 25, 0)
						else
							cframe = value23.CFrame + Vector3.new(0, 15, 0)
						end

						local num38 = CFrame.new((arg2 or cframe).Position) + Vector3.new(0, 0, 20)
						local rotation

						if workspace:FindFirstChild("RotateOrientPart") then
							rotation = workspace.RotateOrientPart.Rotation
						else
							rotation = Vector3.zero
						end

						local value24 = rotation
						local value25 = nil
						local connection = nil

						connection = toysFolder.ChildAdded:Connect(function(child)
							if child.Name == arg then
								value25 = child

								if arg4 then
									sharedState.ToyAuraReserved[child] = true
								end

								if connection then
									connection:Disconnect()
								end
							end
						end)

						local cFrame2 = value23.CFrame
						local cframe2 = CFrame.new(0, 10, 0)
						local connection2 = nil

						if state12 then
							RunService:BindToRenderStep("STClient", Enum.RenderPriority.Camera.Value - 1, function()
								value23.CFrame = cFrame2
							end)

							connection2 = RunService.Heartbeat:Connect(function()
								cFrame2 = value23.CFrame
								value23.CFrame = cframe2
							end)
						end

						local now3 = tick()

						task.spawn(function()
							remotes.SpawnToy:InvokeServer(arg, num38, value24)
						end)

						while true do
							RunService.Heartbeat:Wait()

							if state12 then
								task.spawn(function()
									remotes.SpawnToy:InvokeServer(arg, num38, value24)
								end)
							end

							if not (value25 or tick() - now3 > 1.3) then
								continue
							end
							break
						end

						if state12 then
							RunService:UnbindFromRenderStep("STClient")

							if connection2 then
								connection2:Disconnect()
							end

							if value23 then
								value23.CFrame = cFrame2
							end
						end

						if connection then
							connection:Disconnect()
						end

						if not value25 then
							sharedState.FailedToys[arg] = true

							task.delay(2, function()
								sharedState.FailedToys[arg] = nil
							end)
						end

						sharedState.States.Spawning = false

						if state12 then
							sharedState.States.Owning = false
						end

						return value25
					end
api.DestroyToy = function(arg)
						if arg and arg:IsA("Model") then
							remotes.DestroyToy:FireServer(arg)
						end
					end
api.FindNicePart = function(arg)
						if not arg or not arg:IsA("Model") then
							return
						end
						local value22 = sharedState.GrabbableParts[arg]
						if value22 and value22:IsDescendantOf(arg) and value22.CanQuery and not value22.Anchored then
							return value22
						end
						sharedState.GrabbableParts[arg] = nil
						local value23 = nil

						for _, value24 in ipairs(arg:QueryDescendants("BasePart")) do
							if value24.CanQuery and not value24.Anchored and value24.Name ~= "Button" then
								value23 = value23 or value24
								if (value24.AssemblyRootPart or value24) == value24 then
									sharedState.GrabbableParts[arg] = value24
									return value24
								end
							end
						end

						sharedState.GrabbableParts[arg] = value23
						return value23
					end
api.ExtraEscape = function()
						local value22, value23, value24 = api.Char()
						if not value23 or not value24 or value24.Health == 0 or sharedState.States.Escaping or localPlayer.InPlot.Value then
							return
						end
						sharedState.States.Escaping = true
						local TractorGreen = api.SpawnToy("TractorGreen", workspace.Waypoints.TudorHouse.CFrame)
						if not TractorGreen then
							sharedState.States.Escaping = false
							return
						end
						local vehicleSeat = TractorGreen:WaitForChild("VehicleSeat", 1)
						if not vehicleSeat then
							sharedState.States.Escaping = false
							return api.DestroyToy(TractorGreen)
						end
						local now3 = tick()
						local state12 = false
						value24.Sit = false
						vehicleSeat:Sit(value24)

						local connection = vehicleSeat.ChildAdded:Connect(function(child)
							if child.Name == "SeatWeld" then
								child.Enabled = false
								state12 = true
								child:Destroy()
							end
						end)

						while true do
							waitAtLeast()
							if not (state12 or tick() - now3 > 0.7) then
								continue
							end
							break
						end

						connection:Disconnect()
						value24.Sit = false
						sharedState.States.Escaping = false
						return api.DestroyToy(TractorGreen)
					end
api.DestroyObject = function(arg, arg2)
						if not arg or not arg:IsA("Model") then
							return
						end
						arg2 = arg2 or api.FindNicePart(arg)
						if not arg2 or arg2.Anchored or not api.SNO(arg2) then
							return
						end
						api.ReleaseObject(arg)
						api.ClearObjectAura(arg)

						if toggles.DisblVoid then
							toggles.DisblVoid:SetDisabled(true)
						end

						workspace.FallenPartsDestroyHeight = fallenPartsDestroyHeight
						api.PivotTo(arg, CFrame.new(0, -11111, 0))

						if configValues.DestroyThread then
							task.cancel(configValues.DestroyThread)
						end

						configValues.DestroyThread = task.delay(math.clamp(localPlayer:GetNetworkPing() + 0.05, 0.08, 0.25), function()
							workspace.FallenPartsDestroyHeight = -10000
							task.wait()
							local value22 = workspace
							local fallenPartsDestroyHeight2

							if featureState.DestroyVoid then
								fallenPartsDestroyHeight2 = (0/0)
							else
								fallenPartsDestroyHeight2 = -100
							end

							value22.FallenPartsDestroyHeight = fallenPartsDestroyHeight2

							if toggles.DisblVoid then
								toggles.DisblVoid:SetDisabled(false)
							end

							configValues.DestroyThread = nil
						end)

						task.delay(0.5, api.RNO, arg2)
						return true
					end
api.ClearDestroyObjects = function()
						if configValues.DestroyThread then
							task.cancel(configValues.DestroyThread)
							configValues.DestroyThread = nil
						end

						local value22 = workspace
						local fallenPartsDestroyHeight2

						if featureState.DestroyVoid then
							fallenPartsDestroyHeight2 = (0/0)
						else
							fallenPartsDestroyHeight2 = -100
						end

						value22.FallenPartsDestroyHeight = fallenPartsDestroyHeight2
					end
anchorSettings = sharedState.AnchorSettings
objectStates = sharedState.ObjectStates
objectGroups = sharedState.ObjectGroups
table16 = {}
num36 = 0
vector = Vector3.new(0, 0.002, 0)
vector2 = Vector3.new(0, 0.05, 0)
func21 = function(arg)
						return api.IsPartOwner(arg) or api.IsNetworkOwner(arg)
					end
func22 = function(arg)
						if not (arg and arg.Parent) then
							return
						end

						if arg:IsA("Player") then
							return arg
						end
						local model

						if arg:IsA("Model") then
							model = arg
						else
							model = arg:FindFirstAncestorOfClass("Model")
						end

						local value22 = objectStates[arg]
						local parent2

						if value22 then
							parent2 = model
							value22 = arg
						else
							parent2 = model
						end

						while parent2 and parent2 ~= workspace do
							if parent2:IsA("Model") then
								local playerFromCharacter = Players:GetPlayerFromCharacter(parent2)
								if playerFromCharacter then
									return playerFromCharacter
								end

								if objectStates[parent2] then
									value22 = parent2
								end
							end

							parent2 = parent2.Parent
						end

						if arg == map or arg:IsDescendantOf(map) then
							return
						end
						value22 = value22 or model

						if value22 then
							arg = value22
						elseif not arg:IsA("BasePart") then
							arg = nil
						end

						return arg
					end
func23 = function(arg)
						if not (arg and arg.Parent) then
							return
						end

						if arg:IsA("Player") then
							local value22, value23 = api.Char(arg)
							if value22 == arg.Character then
								return value22, value23
							end
							return
						end

						if arg:IsA("BasePart") then
							return arg, arg
						end
						local primaryPart = arg.PrimaryPart

						if not (primaryPart and primaryPart:IsDescendantOf(arg) and primaryPart.CanQuery and not primaryPart.Anchored) then
							primaryPart = api.FindNicePart(arg)
						end

						if not (primaryPart and primaryPart:IsDescendantOf(arg)) then
							sharedState.GrabbableParts[arg] = nil
							primaryPart = arg:FindFirstChildWhichIsA("BasePart", true)
						end

						return arg, primaryPart
					end
do
local function func30(arg)
							local value22 = pairs
							local collisions = arg.Collisions or {}

							for k, collision in value22(collisions) do
								collision.Connection:Disconnect()

								if k.Parent then
									k.CanCollide = collision.Value
								end
							end

							arg.Collisions = nil
						end
func24 = function(arg)
							local group = arg.Group

							if group and group.Noclip then
								arg.Collisions = arg.Collisions or {}
								local value22 = ipairs
								local parts = arg.Parts or {}

								for _, part4 in value22(parts) do
									if not (not part4.Parent or arg.Collisions[part4]) then
										arg.Collisions[part4] = {
											Value = part4.CanCollide,
											Connection = part4:GetPropertyChangedSignal("CanCollide"):Connect(function()
												if part4.CanCollide then
													part4.CanCollide = false
												end
											end),
										}

										part4.CanCollide = false
									end
								end
							else
								func30(arg)
							end

							if not (group and group.Highlight) then
								if arg.Anchored then
									group = anchorSettings
								else
									group = nil
								end
							end

							if group and arg.Model and arg.Model.Parent then
								if not (arg.Highlight and arg.Highlight.Parent) then
									arg.Highlight = Instance.new("Highlight", arg.Model)
									arg.Highlight.Name = "AnchorHighlight"
									arg.Highlight.Adornee = arg.Model
								end

								arg.Highlight.FillColor = group.FillColor
								arg.Highlight.OutlineColor = group.OutlineColor
							elseif arg.Highlight then
								arg.Highlight:Destroy()
								arg.Highlight = nil
							end
						end
local function func31(arg)
							arg.Position:Destroy()
							arg.Orientation:Destroy()
							arg.Attachment:Destroy()

							if arg.Target then
								arg.Target:Destroy()
							end

							if arg.Part.Parent then
								arg.Part.CustomPhysicalProperties = arg.Physics
								arg.Part.Massless = arg.Massless
								api.ResetVelocity(arg.Part)
							end
						end
func25 = function(arg, parent2, cFrame2)
							if parent2 then
								local target = arg.Target

								if not target then
									target = Instance.new("Attachment")
									target.Name = "GroupAttachment"
									arg.Target = target
								end

								target.Parent = parent2
								target.CFrame = cFrame2
								arg.Position.Attachment1 = target
								arg.Position.Mode = Enum.PositionAlignmentMode.TwoAttachment
								arg.Orientation.Attachment1 = target
								arg.Orientation.Mode = Enum.OrientationAlignmentMode.TwoAttachment
							elseif arg.Target then
								arg.Position.Attachment1 = nil
								arg.Position.Mode = Enum.PositionAlignmentMode.OneAttachment
								arg.Orientation.Attachment1 = nil
								arg.Orientation.Mode = Enum.OrientationAlignmentMode.OneAttachment
								arg.Target:Destroy()
								arg.Target = nil
							end
						end
local function func32(arg)
							local assemblyRootPart = arg.Root.AssemblyRootPart or arg.Root
							local value22 = ipairs
							local parts = arg.Parts or {}
							local num37 = nil

							for _, part4 in value22(parts) do
								local canCollide = part4.Parent and part4.CanCollide

								if canCollide then
									canCollide = (part4.AssemblyRootPart or part4) == assemblyRootPart
								end

								if canCollide then
									local num38 = part4.Size * 0.5
									local cFrame2 = part4.CFrame
									local x = num38.X
									local y = num38.Y
									local z = num38.Z
									num37 = math.min(num37 or math.huge, cFrame2.Position.Y - math.abs(cFrame2.RightVector.Y) * x + math.abs(cFrame2.UpVector.Y) * y + math.abs(cFrame2.LookVector.Y) * z)
								end
							end

							return num37
						end
func26 = function(arg, arg2)
							local value22 = nil
							local value23 = nil

							for k in pairs(arg.Members) do
								if k.Root and k.Root.Parent then
									local value24 = func32(k)

									if value24 and (not value22 or value24 < value22) then
										value22 = value24
										value23 = k
									end
								end
							end

							return value23 or arg2
						end
func27 = function(arg)
							local assemblyLinearVelocity = arg.AssemblyLinearVelocity
							local assemblyAngularVelocity = arg.AssemblyAngularVelocity

							if assemblyLinearVelocity.Magnitude > 50 then
								arg.AssemblyLinearVelocity = assemblyLinearVelocity.Unit * 50
							end

							if assemblyAngularVelocity.Magnitude > 15 then
								arg.AssemblyAngularVelocity = assemblyAngularVelocity.Unit * 15
							end
						end
func28 = function(arg)
							local value22 = ipairs
							local grabConnections = arg.GrabConnections or {}

							for _, grabConnection in value22(grabConnections) do
								grabConnection:Disconnect()
							end

							arg.GrabConnections = nil
							arg.Held = nil
							arg.HeldRoot = nil
							func30(arg)

							for _, connection in ipairs(arg.Connections) do
								connection:Disconnect()
							end

							for _, node in pairs(arg.Nodes) do
								func31(node)
							end

							table.clear(arg.Connections)
							table.clear(arg.Nodes)

							if arg.Highlight then
								arg.Highlight:Destroy()
								arg.Highlight = nil
							end

							arg.Root = nil
							arg.Model = nil
							arg.Parts = nil
						end
func29 = function(arg, model, root)
							if arg.Model ~= model then
								func28(arg)
								arg.Model = model

								local function func33(descendant)
									if descendant:IsA("BasePart") then
										arg.Dirty = true
									end
								end

								arg.Connections[1] = model.DescendantAdded:Connect(func33)
								arg.Connections[2] = model.DescendantRemoving:Connect(func33)
							end

							arg.Root = root
							arg.Dirty = false
							local parts

							if model:IsA("BasePart") then
								parts = { model }
							else
								parts = model:QueryDescendants("BasePart")
							end

							arg.Parts = parts
							local value22 = pairs
							local collisions = arg.Collisions or {}

							for k, collision in value22(collisions) do
								if k ~= model and not k:IsDescendantOf(model) then
									collision.Connection:Disconnect()

									if k.Parent then
										k.CanCollide = collision.Value
									end

									arg.Collisions[k] = nil
								end
							end

							local table17 = {}
							local grabParts = workspace:FindFirstChild("GrabParts")
							grabParts = grabParts and grabParts:FindFirstChild("GrabPart")
							grabParts = grabParts and grabParts:FindFirstChild("WeldConstraint")
							grabParts = grabParts and grabParts.Part1
							local assemblyRootPart

							if grabParts and (grabParts == model or grabParts:IsDescendantOf(model)) then
								assemblyRootPart = grabParts.AssemblyRootPart
							else
								assemblyRootPart = nil
							end

							for _, part4 in ipairs(parts) do
								local assemblyRootPart2 = part4.AssemblyRootPart or part4

								if not assemblyRootPart2.Anchored then
									if assemblyRootPart2 == model or assemblyRootPart2:IsDescendantOf(model) then
										table17[assemblyRootPart2] = true
									elseif assemblyRootPart2 == assemblyRootPart then
										table17[root] = true
									end
								end
							end

							for k, node in pairs(arg.Nodes) do
								if not table17[k] then
									func31(node)
									arg.Nodes[k] = nil
								end
							end

							for k in pairs(table17) do
								if not arg.Nodes[k] then
									local attachment = Instance.new("Attachment", k)
									attachment.Name = "AnchorAttachment"
									local alignPosition = Instance.new("AlignPosition", k)
									alignPosition.Name = "AnchorPosition"
									alignPosition.Attachment0 = attachment
									alignPosition.Mode = Enum.PositionAlignmentMode.OneAttachment
									alignPosition.ApplyAtCenterOfMass = true
									alignPosition.RigidityEnabled = true
									alignPosition.MaxForce = math.huge
									alignPosition.MaxVelocity = math.huge
									alignPosition.Enabled = false
									local alignOrientation = Instance.new("AlignOrientation", k)
									alignOrientation.Name = "AnchorOrientation"
									alignOrientation.Attachment0 = attachment
									alignOrientation.Mode = Enum.OrientationAlignmentMode.OneAttachment
									alignOrientation.RigidityEnabled = true
									alignOrientation.MaxTorque = math.huge
									alignOrientation.MaxAngularVelocity = math.huge
									alignOrientation.Enabled = false

									arg.Nodes[k] = {
										Part = k,
										Attachment = attachment,
										Position = alignPosition,
										Orientation = alignOrientation,
										Offset = root.CFrame:ToObjectSpace(k.CFrame),
										Physics = k.CustomPhysicalProperties,
										Massless = k.Massless,
									}
								end
							end

							if arg.Group then
								local group = arg.Group
								group.CollisionDirty = true

								if not arg.Held and (not group.Driver or group.Driver == arg) then
									local value23 = func26(group, arg)
									group.Leader = value23
									group.Driver = value23
								end
							end

							func24(arg)
						end
end
end
do
local func30, func31, func32
do
do
local function func33()
								api.SetRuntimeConnection("Anchors", RunService.Heartbeat, not unloaded and next(objectStates) ~= nil, api.UpdateAnchors)
							end
func30 = function(arg)
								local value22 = objectStates[arg]

								if value22 then
									if not (value22.Root and value22.Root.Parent) then
										value22 = nil
									end

									return value22
								end

								if arg:IsA("Player") and table16[arg.UserId] then
									return
								end
								local value23, value24 = func23(arg)
								if not (value23 and value24 and value24.Parent) or value24.Anchored then
									return
								end
								local table17 = { Target = arg, CFrame = value24.CFrame, Nodes = {}, Connections = {}, RetryAt = 0 }

								if api.ClearObjectAura then
									api.ClearObjectAura(value23)
								end

								objectStates[arg] = table17
								func29(table17, value23, value24)

								if not next(table17.Nodes) then
									objectStates[arg] = nil
									func28(table17)
									return
								end

								local grabParts = workspace:FindFirstChild("GrabParts")
								local grabPart = grabParts and grabParts:FindFirstChild("GrabPart")
								local weldConstraint = grabPart and grabPart:FindFirstChild("WeldConstraint")

								if weldConstraint and func22(weldConstraint.Part1) == arg then
									api.HandleAnchorGrab(weldConstraint.Part1, grabParts)
								end

								func33()
								return table17
							end
func31 = function(arg, anchored)
								if arg.Anchored == anchored then
									return
								end
								arg.Anchored = anchored
								local anchored2 = sharedState.Anchored
								local target = arg.Target
								local value22

								if anchored then
									value22 = arg
								else
									value22 = nil
								end

								anchored2[target] = value22

								if arg.Target:IsA("Player") then
									local value23 = table16
									local userId = arg.Target.UserId
									local value24

									if anchored then
										value24 = arg
									else
										value24 = nil
									end

									value23[userId] = value24
								end

								if anchored and arg.Root and arg.Root.Parent then
									arg.CFrame = arg.Root.CFrame
								end

								if not anchored then
									for _, node in pairs(arg.Nodes) do
										node.Position.Enabled = false
										node.Orientation.Enabled = false

										if node.Part.Parent then
											node.Part.CustomPhysicalProperties = node.Physics
											node.Part.Massless = node.Massless
											api.ResetVelocity(node.Part)
										end
									end
								end

								func24(arg)
							end
func32 = function(arg)
								objectStates[arg.Target] = nil
								sharedState.Anchored[arg.Target] = nil

								if arg.Target:IsA("Player") then
									table16[arg.Target.UserId] = nil
								end

								func28(arg)
								func33()
							end
end
end
api.SetAnchored = function(arg, anchored)
						local value22

						if objectStates[arg] then
							value22 = arg
						else
							value22 = func22(arg)
						end

						if not value22 or anchored and unloaded then
							return false
						end
						local value23 = objectStates[value22]
						local value24

						if value23 then
							value24 = value23
						elseif anchored then
							value24 = func30(value22)
						else
							value24 = nil
						end

						if not value24 then
							return false
						end
						local group = value24.Group

						if group then
							group.Anchored = anchored

							for k in pairs(group.Members) do
								func31(k, anchored)
							end
						else
							func31(value24, anchored)

							if not anchored then
								func32(value24)
							end
						end

						return true
					end
do
local function func33(arg, arg2, arg3)
							if objectStates[arg.Target] ~= arg or arg.Held ~= arg2 then
								return
							end

							if arg.HeldRoot and arg.HeldRoot.Parent then
								arg.CFrame = arg.HeldRoot.CFrame * arg.HeldOffset:Inverse()
							end

							if arg.Group then
								local group = arg.Group
								local num37 = arg.CFrame * group.Members[arg]:Inverse()

								for k, member in pairs(group.Members) do
									k.CFrame = num37 * member
								end

								local value22 = func26(group, arg)
								group.Leader = value22
								group.Driver = value22
							end

							arg.Held = nil
							arg.HeldRoot = nil
							arg.Dirty = true
							arg.RetryAt = 0
							local value22 = ipairs
							local grabConnections = arg.GrabConnections or {}

							for _, grabConnection in value22(grabConnections) do
								grabConnection:Disconnect()
							end

							arg.GrabConnections = nil

							if not unloaded and not arg3 then
								api.UpdateAnchors()
							end
						end
api.HandleAnchorGrab = function(heldRoot, held)
							local value22 = objectStates[func22(heldRoot)]
							if not value22 or value22.Held == held then
								return
							end
							api.DisableEndGrabEarly()
							local value23 = ipairs
							local grabConnections = value22.GrabConnections or {}

							for _, grabConnection in value23(grabConnections) do
								grabConnection:Disconnect()
							end

							value22.Held = held
							value22.HeldRoot = heldRoot
							value22.HeldOffset = value22.Root.CFrame:ToObjectSpace(heldRoot.CFrame)

							if value22.Group then
								value22.Group.Leader = value22
								value22.Group.Driver = value22
							end

							for _, node in pairs(value22.Nodes) do
								node.Position.Enabled = false
								node.Orientation.Enabled = false

								if node.Part.Parent then
									node.Part.CustomPhysicalProperties = node.Physics
									node.Part.Massless = node.Massless
								end
							end

							value22.GrabConnections = {
								held.Destroying:Connect(function()
									func33(value22, held)
								end),
							}

							local grabPart = held:FindFirstChild("GrabPart")
							local weldConstraint = grabPart and grabPart:FindFirstChild("WeldConstraint")

							if weldConstraint then
								value22.GrabConnections[2] = weldConstraint:GetPropertyChangedSignal("Part1"):Connect(function()
									local target = value22.Target

									if func22(weldConstraint.Part1) ~= target then
										func33(value22, held)
									end
								end)
							end
						end
local function func34(arg, arg2, arg3, arg4)
							local state12 = arg.HeldRoot and arg4.AssemblyRootPart == arg.HeldRoot.AssemblyRootPart

							if arg.Held then
								arg2 = not state12
							else
								arg2 = arg.Anchored or arg2 and arg2.Driver ~= arg

								if not arg2 then
									arg2 = arg4 ~= (arg3.AssemblyRootPart or arg3)
								end
							end

							return state12, arg2 and not arg4.Anchored
						end
api.UpdateAnchors = function()
							local now3 = os.clock()

							for k, value22 in pairs(table16) do
								if not value22.Target.Parent then
									local playerByUserId = Players:GetPlayerByUserId(k)

									if playerByUserId then
										objectStates[value22.Target] = nil
										sharedState.Anchored[value22.Target] = nil
										func28(value22)
										value22.Target = playerByUserId
										value22.RetryAt = 0
										objectStates[playerByUserId] = value22
										sharedState.Anchored[playerByUserId] = value22
									end
								end
							end

							for k, objectState in pairs(objectStates) do
								local value22, value23 = func23(k)

								if not (value22 and value23 and value23.Parent) then
									if k:IsA("Player") and (k.Parent or objectState.Anchored) then
										if objectState.Root then
											func28(objectState)
										end
									else
										api.RemoveObjectFromGroup(k)

										if objectStates[k] then
											func32(objectState)
										end
									end
								else
									if value22 ~= objectState.Model or value23 ~= objectState.Root or objectState.Dirty and not objectState.Held then
										func29(objectState, value22, value23)
									end

									if objectState.Held then
										local grabPart = objectState.Held:FindFirstChild("GrabPart")
										grabPart = grabPart and grabPart:FindFirstChild("WeldConstraint")

										if objectState.HeldRoot and objectState.HeldRoot.Parent then
											objectState.CFrame = objectState.HeldRoot.CFrame * objectState.HeldOffset:Inverse()
										end

										if not objectState.Held.Parent or not grabPart or func22(grabPart.Part1) ~= k then
											func33(objectState, objectState.Held, true)
										end
									end
								end
							end

							for _, objectGroup in pairs(objectGroups) do
								if objectGroup.CollisionDirty then
									api.UpdateGroupCollisions(objectGroup)
								end

								local leader = objectGroup.Leader

								for k in pairs(objectGroup.Members) do
									if k.Held and k.Root and k.Root.Parent then
										leader = k
										break
									end
								end

								if leader and leader.Root and leader.Root.Parent and (not objectGroup.Anchored or leader.Held) then
									local cFrame2

									if leader.Held then
										cFrame2 = leader.CFrame
									else
										cFrame2 = leader.Root.CFrame
									end

									local num37 = cFrame2 * objectGroup.Members[leader]:Inverse()

									for k, member in pairs(objectGroup.Members) do
										k.CFrame = num37 * member
									end
								end

								if leader and not leader.Held and not objectGroup.Anchored then
									for k in pairs(objectGroup.Members) do
										for k2 in pairs(k.Nodes) do
											if k2.Parent then
												func27(k2)
											end
										end
									end
								end

								objectGroup.Driver = leader
							end

							for k, objectState in pairs(objectStates) do
								local root = objectState.Root

								if root and root.Parent then
									local group = objectState.Group

									if group and group.Driver == objectState and not objectState.Anchored and not objectState.Held then
										objectState.CFrame = root.CFrame
									end

									local anchored = objectState.Anchored or group and group.Highlight

									if anchored then
										anchored = not (objectState.Highlight and objectState.Highlight.Parent)
									end

									if anchored then
										func24(objectState)
									end

									local table17 = nil

									for k2 in pairs(objectState.Nodes) do
										if k2.Parent then
											local value22, state12 = func34(objectState, group, root, k2)
											local state13 = (k2.AssemblyRootPart or k2) == k2 or value22

											if state13 then
												state12 = group ~= nil or state12
											else
												state12 = state13
											end

											if state12 and not func21(k2) then
												table17 = table17 or {}
												table17[#table17 + 1] = k2
											end
										end
									end

									if table17 then
										for _, node in pairs(objectState.Nodes) do
											node.Position.Enabled = false
											node.Orientation.Enabled = false
										end

										if not objectState.Acquiring and now3 >= objectState.RetryAt then
											objectState.Acquiring = true

											task.spawn(function()
												local model = objectState.Model

												local function func35(arg)
													return objectStates[k] == objectState and objectState.Model == model and (not arg or objectState.Nodes[arg] ~= nil)
												end

												for _, value22 in ipairs(table17) do
													if func35() then
														if value22.Parent and func35(value22) and not func21(value22) then
															if pcall(api.SNO, value22, 0.75, function()
																return func35(value22)
															end) then
																continue
															end
														else
															continue
														end
													end

													break
												end

												objectState.Acquiring = false
												objectState.RetryAt = os.clock() + 0.25
											end)
										end
									else
										for k2, node in pairs(objectState.Nodes) do
											if not k2.Parent then
												objectState.Dirty = true
											else
												local value22, value23 = func34(objectState, group, root, k2)

												if (k2.AssemblyRootPart or k2) ~= k2 and not value22 then
													objectState.Dirty = true
												elseif not value23 then
													node.Position.Enabled = false
													node.Orientation.Enabled = false
													func25(node)

													if k2.CustomPhysicalProperties ~= node.Physics then
														k2.CustomPhysicalProperties = node.Physics
													end

													if k2.Massless ~= node.Massless then
														k2.Massless = node.Massless
													end
												else
													local physics = node.Physics
													local massless = node.Massless

													if k2.CustomPhysicalProperties ~= physics then
														k2.CustomPhysicalProperties = physics
													end

													if k2.Massless ~= massless then
														k2.Massless = massless
													end

													local num37 = objectState.CFrame * node.Offset
													local state12 = objectState.Anchored == true

													if state12 then
														state12 = not (group and group.Driver and group.Driver.Held)
													end

													local driver = not state12 and group and group.Driver
													local heldRoot

													if not driver then
														heldRoot = nil
													elseif driver.HeldRoot and driver.HeldRoot.Parent then
														heldRoot = driver.HeldRoot
													else
														heldRoot = driver.Root
													end

													if heldRoot and heldRoot.Parent then
														local value24 = group.Members[objectState]
														local num38 = group.Members[driver]:Inverse() * value24 * node.Offset

														if heldRoot == driver.HeldRoot then
															num38 = driver.HeldOffset:Inverse() * num38
														end

														func25(node, heldRoot, num38)
													else
														func25(node)
														node.Position.Position = num37.Position
														node.Orientation.CFrame = num37.Rotation
													end

													node.Position.Enabled = value23
													node.Orientation.Enabled = value23

													if state12 then
														local state13 = math.floor(now3 * 15) % 2 == 0
														local vector3

														if state13 then
															vector3 = Vector3.new(0, 0.002, 0)
														else
															vector3 = -vector
														end

														k2.CFrame = num37 + vector3
														local vector4

														if state13 then
															vector4 = Vector3.new(0, 0.05, 0)
														else
															vector4 = -vector2
														end

														k2.AssemblyLinearVelocity = vector4
														k2.AssemblyAngularVelocity = Vector3.zero
													end
												end
											end
										end
									end
								end
							end
						end
end
api.UpdateGroupCollisions = function(arg)
						if arg.CollisionFolder then
							arg.CollisionFolder:Destroy()
						end

						arg.CollisionFolder = nil
						arg.CollisionDirty = false
						if arg.Deleting or not next(arg.Members) then
							return
						end
						local folder2 = Instance.new("Folder", workspace)
						local table17 = {}
						folder2.Name = "ObjectGroupCollisions"
						arg.CollisionFolder = folder2

						for k in pairs(arg.Members) do
							local value22 = ipairs
							local parts = k.Parts or {}

							for _, part4 in value22(parts) do
								if part4.Parent then
									for _, value23 in ipairs(table17) do
										if value23.State ~= k then
											local noCollisionConstraint = Instance.new("NoCollisionConstraint")
											noCollisionConstraint.Part0 = part4
											noCollisionConstraint.Part1 = value23.Part
											noCollisionConstraint.Parent = folder2
										end
									end

									table17[#table17 + 1] = { Part = part4, State = k }
								end
							end
						end
					end
api.RefreshObjectGroups = function()
						if unloaded then
							return
						end
						local table17 = {}

						for k in pairs(objectGroups) do
							table17[#table17 + 1] = k
						end

						table.sort(table17, function(arg, arg2)
							return objectGroups[arg].Index < objectGroups[arg2].Index
						end)

						local objectGroup = options.ObjectGroup
						local objectGroup2 = configValues.ObjectGroup

						if objectGroup then
							objectGroup:SetValues(table17)
							local value22 = objectGroup
							local setValue = value22.SetValue

							if not objectGroups[objectGroup2] then
								objectGroup2 = nil
							end

							setValue(value22, objectGroup2)
						end

						local value22 = objectGroups[configValues.ObjectGroup]
						local objects = 0

						if value22 then
							for k in pairs(value22.Members) do
								objects += 1
							end
						end

						if configValues.ObjectGroupLabel then
							configValues.ObjectGroupLabel:SetText("Objects: " .. objects)
						end
					end
api.CreateObjectGroup = function()
						num36 += 1
						local objectGroup = "Group " .. num36

						objectGroups[objectGroup] = {
							Name = objectGroup,
							Index = num36,
							Members = {},
							Anchored = false,
							Noclip = false,
							Highlight = false,
							FillColor = anchorSettings.FillColor,
							OutlineColor = anchorSettings.OutlineColor,
						}

						configValues.ObjectGroup = objectGroup
						api.RefreshObjectGroups()
					end
api.RemoveObjectFromGroup = function(arg)
						if not objectStates[arg] then
							arg = func22(arg) or arg
						end

						local value22 = objectStates[arg]
						local group = value22 and value22.Group
						if not group then
							return false
						end
						group.Members[value22] = nil
						value22.Group = nil
						api.UpdateGroupCollisions(group)
						func24(value22)

						if group.Leader == value22 then
							group.Leader = next(group.Members)
						end

						if group.Driver == value22 then
							group.Driver = group.Leader
						end

						if not value22.Anchored then
							func32(value22)
						end

						api.RefreshObjectGroups()
						return true
					end
api.ReleaseObject = function(arg)
						if not objectStates[arg] then
							arg = func22(arg) or arg
						end

						api.RemoveObjectFromGroup(arg)
						local value22 = objectStates[arg]

						if value22 then
							func32(value22)
						end
					end
end
do
do
do
charRegistry = {
								Shapes = {},
								ShapeNames = {},
								ShapeCache = {},
								Models = {},
								Movers = {},
								Candidates = {},
								Inventories = {},
								ActiveInventories = {},
								CharacterParts = {},
								CharacterRoots = {},
							}
api.ClearObjectAura = function(arg)
								if arg then
									charRegistry.ClearMovers(arg)
								end
							end
end
end
end
end
do
do
local table16 = {}
api.Kill = function(arg)
						local value22, value23, value24 = api.Char(arg)

						if value24 and value24.Health ~= 0 and value23 and api.GetMagnitude(workspace.SpawnLocation, value23) < 15000 and not table16[value22] then
							value24.BreakJointsOnDeath = false
							value24:ChangeState(Enum.HumanoidStateType.Dead)
							api.DestroyObject(value22, value23)
							table16[value22] = true

							task.delay(1, function()
								table16[value22] = nil
							end)
						end
					end
end
end
api.Void = function(arg)
				local value22, value23, value24 = api.Char(arg)

				if value24 and value24.Health ~= 0 and value23 and api.GetMagnitude(workspace.SpawnLocation, value23) < 15000 and api.SNO(value23) then
					local cframe = CFrame.new(0, 9e9, 0)
					api.PivotTo(value22, cframe * value23.CFrame:Inverse() * value22:GetPivot())
					api.Teleport(value23, cframe)
					value23.Velocity = Vector3.new(0, 9e9, 0)
					task.delay(0.35, api.RNO, value23)
				end
			end
end
api.AddRainbowToggle = function(arg, arg2, arg3, arg4)
			local value = nil
			local num36 = 0
			local state12 = false

			arg:AddToggle(arg2, {
				Text = arg3,
				Default = false,
				Callback = function(arg5)
					if arg5 == state12 then
						return
					end
					state12 = arg5
					num36 += 1

					if not arg5 then
						if value and options[arg4] then
							options[arg4]:SetValue(value)
						end

						value = nil
						return
					end

					value = options[arg4] and options[arg4].Value
					local value22 = num36

					task.spawn(function()
						while num36 == value22 and toggles[arg2] and toggles[arg2].Value do
							if options[arg4] then
								options[arg4]:SetValue(Color3.fromHSV(os.clock() / 5 % 1, 1, 1))
							end

							task.wait(0.05)
						end
					end)
				end,
			})
		end
task.spawn(function()
			local value22 = nil
			local boolValue = nil

			local function func21()
				local value23
				value23, value23 = api.Char()

				if value22 then
					if value22.Parent and value23 then
						value22.Parent = value23
					end

					value22 = nil
				end

				if boolValue then
					if boolValue.Parent then
						boolValue:Destroy()
					end

					boolValue = nil
				end
			end

			while task.wait() do
				if unloaded then
					func21()
					return
				end

				if not featureState.AntiBlobman then
					if value22 or boolValue then
						func21()
					end

					if not api.WaitForRuntimeToggle("AntiBlobman") then
						return
					end
				end

				local value23, value24, value25 = api.Char()

				if not value24 or not value25 then
					if value22 then
						value22:Destroy()
						value22 = nil
					end

					if boolValue then
						if boolValue.Parent then
							boolValue:Destroy()
						end

						boolValue = nil
					end
				else
					local rootAttachment = not (value22 and value22.Parent) and value24:FindFirstChild("RootAttachment")

					if rootAttachment then
						task.wait(0.5)
						value22 = rootAttachment
						value22.Parent = ReplicatedStorage
						boolValue = Instance.new("BoolValue", value24)
						boolValue.Name = "RootAttachment"
					end

					if value24.Massless then
						value24.Massless = false
					end
				end
			end
		end)
task.spawn(function()
			local value22 = nil
			local value23 = nil

			while true do
				task.wait(configValues.InputLgDelay)

				if unloaded then
					if value22 then
						api.DestroyToy(value22)
					end

					return
				else
					if not featureState.AntiInputLag then
						if value22 then
							api.DestroyToy(value22)
							value22 = nil
						end

						if not api.WaitForRuntimeToggle("AntiInputLag") then
							break
						end
					end

					if not value23 or not value23.Parent then
						value23 = api.DisableEndGrabEarly()
					end

					local value24, value25, value26 = api.Char()

					if not value22 or not value22.Parent then
						value22 = api.SpawnToy(configValues.AntiInputType, CFrame.new(0, 1e20, 0), nil, true)
						if not value22 then
							continue
						end
					end

					local holdPart = value22 and value22:WaitForChild("HoldPart", 2)
					local holdItemRemoteFunction = holdPart and holdPart:WaitForChild("HoldItemRemoteFunction", 2)
					local dropItemRemoteFunction = holdItemRemoteFunction and holdPart:WaitForChild("DropItemRemoteFunction", 2)

					if value22.Name ~= configValues.AntiInputType then
						api.DestroyToy(value22)
					end

					pcall(function()
						if holdPart.RigidConstraint.Attachment1 ~= value24["Left Arm"].LeftGripAttachment and holdPart.RigidConstraint.Attachment1 ~= nil and holdPart.RigidConstraint.Attachment1 ~= value24["Right Arm"].RightGripAttachment then
							api.DestroyToy(value22)
						end
					end)

					task.spawn(function()
						for _, value27 in pairs(value22:QueryDescendants("BasePart")) do
							value27.CanCollide = false

							if value27:IsA("MeshPart") or value27.Name == "Part" then
								value27.Transparency = configValues.AILTransparency
							end
						end
					end)

					if value24 and value26 and value26.Health ~= 0 and holdItemRemoteFunction and dropItemRemoteFunction then
						task.spawn(function()
							local vector = Vector3.new
							dropItemRemoteFunction:InvokeServer(value22, CFrame.new(0, 1e20, 0), vector())
						end)

						task.spawn(function()
							holdItemRemoteFunction:InvokeServer(value22, value24)
						end)
					elseif not holdItemRemoteFunction or not dropItemRemoteFunction then
						api.DestroyToy(value22)
						value22 = nil
					end
				end
			end
		end)
workspace.ChildAdded:Connect(function(child)
			local value22, value23, value24 = api.Char()

			if child.Name == "Part" and featureState.AntiExplosion and value23 and value24 then
				if (child.Position - value23.Position).Magnitude <= 20 then
					value23.Anchored = true
					task.wait(0.02)

					if not value24.SeatPart then
						value24.Sit = false
					end

					for _, value25 in pairs(value22:QueryDescendants("#RagdollLimbPart")) do
						value25.CanCollide = false
					end

					api.ResetVelocity(value23)
					value23.Anchored = false
				end
			end
		end)
task.spawn(function()
			local extinguishPart = map.Hole.PoisonSmallHole:FindFirstChild("ExtinguishPart")
			if not extinguishPart then
				return
			end

			if extinguishPart:FindFirstChild("Tex") then
				extinguishPart.Tex:Destroy()
			end

			extinguishPart.Transparency = 1

			local function func21(character)
				if unloaded then
					return
				end
				local humanoidRootPart = character:WaitForChild("HumanoidRootPart", 2)
				if not humanoidRootPart then
					return
				end

				humanoidRootPart.ChildAdded:Connect(function(child)
					if unloaded then
						return
					end

					if child.Name == "FireParticleEmitter" and featureState.AntiBurn then
						local cFrame2 = extinguishPart.CFrame
						local fireLight = humanoidRootPart:FindFirstChild("FireLight")

						if fireLight then
							fireLight:Destroy()
						end

						child.Enabled = false
						local screenOverlayGui = playerGui:FindFirstChild("ScreenOverlayGui")
						screenOverlayGui = screenOverlayGui and screenOverlayGui:FindFirstChild("FireFade")

						if screenOverlayGui then
							screenOverlayGui.Visible = false
						end

						while true do
							extinguishPart.CFrame = humanoidRootPart.CFrame
							task.wait()
							if not (not child.Parent or not humanoidRootPart.Parent) then
								continue
							end
							break
						end

						extinguishPart.CFrame = cFrame2
					end
				end)
			end

			localPlayer.CharacterAdded:Connect(func21)
			local value22 = api.Char()

			if value22 then
				func21(value22)
			end
		end)
task.spawn(function()
			while task.wait(0.03) do
				if unloaded then
					return
				end

				if not featureState.AntiVoid and not api.WaitForRuntimeToggle("AntiVoid") then
					return
				end
				local value22, value23 = api.Char()
				local state12

				if value23 then
					state12 = value23.Position.Y >= 10000 or value23.Position.Y <= -500
				else
					state12 = value23
				end

				state12 = state12 and not ((value23.Position - part3.Position).Magnitude < 150)

				if state12 then
					api.Teleport(value23, CFrame.new(0, 15, 0))
				end
			end
		end)
do
local function func21()
				local num36 = os.clock() + 0.35

				repeat
					local value22 = api.DetectPCLD(localPlayer)
					if value22 and value22.Parent and not api.IsWaitingPCLD(value22) then
						return value22
					end
					task.wait(0.05)
				until unloaded or not featureState.AntiKick or os.clock() >= num36
			end
local AK_TOY_NAMES = {
				Shuriken = "NinjaShuriken",
				Katana = "NinjaKatana",
				Kunai = "NinjaKunai",
				Cleaver = "ToolCleaver",
				["Rusty Fork"] = "ToolDiggingForkRusty",
				Pencil = "ToolPencil",
				Pickaxe = "ToolPickaxe",
			}
local function func22(arg)
				local toyName = AK_TOY_NAMES[configValues.AKType] or "NinjaShuriken"
				local toy = api.SpawnToy(toyName, arg.CFrame + Vector3.new(0, 15, 0), 3, true)
				local stickyPart = toy and toy:WaitForChild("StickyPart", 1.5)
				local stickyWeld = stickyPart and stickyPart:WaitForChild("StickyWeld", 1.5)

				if stickyPart and stickyWeld and api.SNO(stickyPart) then
					return toy, stickyPart, stickyWeld
				end

				if toy then
					api.DestroyToy(toy)
				end

				if toy and toyName ~= "NinjaShuriken" then
					local shuriken = api.SpawnToy("NinjaShuriken", arg.CFrame + Vector3.new(0, 15, 0), 3, true)
					local sPart = shuriken and shuriken:WaitForChild("StickyPart", 1.5)
					local sWeld = sPart and sPart:WaitForChild("StickyWeld", 1.5)

					if sPart and sWeld and api.SNO(sPart) then
						return shuriken, sPart, sWeld
					end

					if shuriken then
						api.DestroyToy(shuriken)
					end
				end
			end
task.spawn(function()
				while task.wait(0.03) do
					if unloaded then
						return
					end

					if not featureState.AntiKick then
						if value18 then
							api.DestroyToy(value18)
							value18 = nil
						end

						if not api.WaitForRuntimeToggle("AntiKick") then
							return
						end
					end

					local antiKickSettings = sharedState.AntiKickSettings
					local value22, value23, value24 = api.Char()
					local ragdollTouchedHitbox = value23 and value23:FindFirstChild("RagdollTouchedHitbox")

					if value23 and value24 and ragdollTouchedHitbox and value24.Health > 0 then
						if localPlayer.InPlot.Value then
							while true do
								task.wait()
								if not (not localPlayer.InPlot.Value or localPlayer.InOwnedPlot.Value) then
									continue
								end
								break
							end
						end

						if configValues.AKType ~= nil then
							local parent2, shurHighlight, highlight2, antiKick, forcefieldChar, transparency, isMeshPart

							if not (value18 and value18.Name == "ShurikenRSC" and value18:FindFirstChild("StickyPart") and value18.StickyPart:FindFirstChild("StickyWeld") and value18.StickyPart.StickyWeld.Part1 == ragdollTouchedHitbox) then
								local stickyPart = nil
								local stickyWeld, now3, state12, state13

								if not value18 or not value18.Parent then
									api.DestroyToy(value18)
									value18 = nil
									local value25 = func21()
									stickyWeld = nil

									if value25 then
										local value26
										value26, stickyPart, stickyWeld = func22(value25)
										value18 = value26
									end

									if not value18 then
										local value26
										value26, stickyPart, stickyWeld = func22(value23)
										value18 = value26

										if value18 then
											value18.Name = "ShurikenRSC"

											task.spawn(function()
												local touchInterest = stickyPart:WaitForChild("TouchInterest", 2.5)

												if touchInterest then
													touchInterest:Destroy()
												end
											end)

											remotes.StickyPartEvent:FireServer(stickyPart, ragdollTouchedHitbox, CFrame.new(configValues.AKOffsetX, configValues.AKOffsetY, configValues.AKOffsetZ) * CFrame.Angles(math.rad(configValues.AKRotX), math.rad(configValues.AKRotY), math.rad(configValues.AKRotZ)))
											now3 = tick()

											while true do
												waitAtLeast()
												state12 = stickyWeld.Part1 == ragdollTouchedHitbox or not stickyWeld.Parent or not ragdollTouchedHitbox.Parent or not value24.Parent
												state13 = state12 or value24.Health == 0 or tick() - now3 > 0.5
												if not state13 then
													continue
												end
												break
											end

											parent2 = value18 and value18.Parent

											if parent2 then
												if not featureState.AntiKick then
													api.DestroyToy(value18)
													value18 = nil
												else
													shurHighlight = value18:FindFirstChild("ShurHighlight")

													if not shurHighlight then
														shurHighlight = Instance.new("Highlight")
														shurHighlight.Name = "ShurHighlight"
														shurHighlight.Adornee = value18
														shurHighlight.Parent = value18
													end

													if shurHighlight.Enabled ~= antiKickSettings.Highlight then
														shurHighlight.Enabled = antiKickSettings.Highlight
													end

													if shurHighlight.FillColor ~= antiKickSettings.HighlightFill then
														shurHighlight.FillColor = antiKickSettings.HighlightFill
													end

													if shurHighlight.OutlineColor ~= antiKickSettings.HighlightOutl then
														shurHighlight.OutlineColor = antiKickSettings.HighlightOutl
													end

													if shurHighlight.FillTransparency ~= antiKickSettings.HighlightFT then
														shurHighlight.FillTransparency = antiKickSettings.HighlightFT
													end

													if shurHighlight.OutlineTransparency ~= antiKickSettings.HighlightOT then
														shurHighlight.OutlineTransparency = antiKickSettings.HighlightOT
													end

													highlight2 = antiKickSettings.Highlight

													if highlight2 then
														antiKick = highlight2
													else
														forcefieldChar = featureState.ForcefieldChar
														antiKick = forcefieldChar and sharedState.CharacterHighlightAffects["Anti Kick"]
													end

													if antiKick then
														transparency = 0
													else
														transparency = antiKickSettings.Transparency
													end

													for _, child in ipairs(value18:GetChildren()) do
														if child:IsA("BasePart") then
															if api.ApplyCharacterHighlightPart then
																api.ApplyCharacterHighlightPart(child, "Anti Kick")
															end

															isMeshPart = child.Transparency ~= transparency and (child:IsA("MeshPart") or child.Name == "Part")

															if isMeshPart then
																child.Transparency = transparency
															end

															if child.CanCollide then
																child.CanCollide = false
															end

															if child.CanQuery then
																child.CanQuery = false
															end
														end
													end
												end
											end
										end
									elseif value18 then
										value18.Name = "ShurikenRSC"

										task.spawn(function()
											local touchInterest = stickyPart:WaitForChild("TouchInterest", 2.5)

											if touchInterest then
												touchInterest:Destroy()
											end
										end)

										remotes.StickyPartEvent:FireServer(stickyPart, ragdollTouchedHitbox, CFrame.new(configValues.AKOffsetX, configValues.AKOffsetY, configValues.AKOffsetZ) * CFrame.Angles(math.rad(configValues.AKRotX), math.rad(configValues.AKRotY), math.rad(configValues.AKRotZ)))
										now3 = tick()

										while true do
											waitAtLeast()
											state12 = stickyWeld.Part1 == ragdollTouchedHitbox or not stickyWeld.Parent or not ragdollTouchedHitbox.Parent or not value24.Parent
											state13 = state12 or value24.Health == 0 or tick() - now3 > 0.5
											if not state13 then
												continue
											end
											break
										end

										parent2 = value18 and value18.Parent

										if parent2 then
											if not featureState.AntiKick then
												api.DestroyToy(value18)
												value18 = nil
											else
												shurHighlight = value18:FindFirstChild("ShurHighlight")

												if not shurHighlight then
													shurHighlight = Instance.new("Highlight")
													shurHighlight.Name = "ShurHighlight"
													shurHighlight.Adornee = value18
													shurHighlight.Parent = value18
												end

												if shurHighlight.Enabled ~= antiKickSettings.Highlight then
													shurHighlight.Enabled = antiKickSettings.Highlight
												end

												if shurHighlight.FillColor ~= antiKickSettings.HighlightFill then
													shurHighlight.FillColor = antiKickSettings.HighlightFill
												end

												if shurHighlight.OutlineColor ~= antiKickSettings.HighlightOutl then
													shurHighlight.OutlineColor = antiKickSettings.HighlightOutl
												end

												if shurHighlight.FillTransparency ~= antiKickSettings.HighlightFT then
													shurHighlight.FillTransparency = antiKickSettings.HighlightFT
												end

												if shurHighlight.OutlineTransparency ~= antiKickSettings.HighlightOT then
													shurHighlight.OutlineTransparency = antiKickSettings.HighlightOT
												end

												highlight2 = antiKickSettings.Highlight

												if highlight2 then
													antiKick = highlight2
												else
													forcefieldChar = featureState.ForcefieldChar
													antiKick = forcefieldChar and sharedState.CharacterHighlightAffects["Anti Kick"]
												end

												if antiKick then
													transparency = 0
												else
													transparency = antiKickSettings.Transparency
												end

												for _, child in ipairs(value18:GetChildren()) do
													if child:IsA("BasePart") then
														if api.ApplyCharacterHighlightPart then
															api.ApplyCharacterHighlightPart(child, "Anti Kick")
														end

														isMeshPart = child.Transparency ~= transparency and (child:IsA("MeshPart") or child.Name == "Part")

														if isMeshPart then
															child.Transparency = transparency
														end

														if child.CanCollide then
															child.CanCollide = false
														end

														if child.CanQuery then
															child.CanQuery = false
														end
													end
												end
											end
										end
									end
								else
									stickyPart = value18:WaitForChild("StickyPart", 1.5)
									stickyWeld = stickyPart and stickyPart:WaitForChild("StickyWeld", 1.5)

									if not (stickyPart and stickyWeld) or not api.SNO(stickyPart) then
										api.DestroyToy(value18)
										value18 = nil
									elseif value18 then
										value18.Name = "ShurikenRSC"

										task.spawn(function()
											local touchInterest = stickyPart:WaitForChild("TouchInterest", 2.5)

											if touchInterest then
												touchInterest:Destroy()
											end
										end)

										remotes.StickyPartEvent:FireServer(stickyPart, ragdollTouchedHitbox, CFrame.new(configValues.AKOffsetX, configValues.AKOffsetY, configValues.AKOffsetZ) * CFrame.Angles(math.rad(configValues.AKRotX), math.rad(configValues.AKRotY), math.rad(configValues.AKRotZ)))
										now3 = tick()

										while true do
											waitAtLeast()
											state12 = stickyWeld.Part1 == ragdollTouchedHitbox or not stickyWeld.Parent or not ragdollTouchedHitbox.Parent or not value24.Parent
											state13 = state12 or value24.Health == 0 or tick() - now3 > 0.5
											if not state13 then
												continue
											end
											break
										end

										parent2 = value18 and value18.Parent

										if parent2 then
											if not featureState.AntiKick then
												api.DestroyToy(value18)
												value18 = nil
											else
												shurHighlight = value18:FindFirstChild("ShurHighlight")

												if not shurHighlight then
													shurHighlight = Instance.new("Highlight")
													shurHighlight.Name = "ShurHighlight"
													shurHighlight.Adornee = value18
													shurHighlight.Parent = value18
												end

												if shurHighlight.Enabled ~= antiKickSettings.Highlight then
													shurHighlight.Enabled = antiKickSettings.Highlight
												end

												if shurHighlight.FillColor ~= antiKickSettings.HighlightFill then
													shurHighlight.FillColor = antiKickSettings.HighlightFill
												end

												if shurHighlight.OutlineColor ~= antiKickSettings.HighlightOutl then
													shurHighlight.OutlineColor = antiKickSettings.HighlightOutl
												end

												if shurHighlight.FillTransparency ~= antiKickSettings.HighlightFT then
													shurHighlight.FillTransparency = antiKickSettings.HighlightFT
												end

												if shurHighlight.OutlineTransparency ~= antiKickSettings.HighlightOT then
													shurHighlight.OutlineTransparency = antiKickSettings.HighlightOT
												end

												highlight2 = antiKickSettings.Highlight

												if highlight2 then
													antiKick = highlight2
												else
													forcefieldChar = featureState.ForcefieldChar
													antiKick = forcefieldChar and sharedState.CharacterHighlightAffects["Anti Kick"]
												end

												if antiKick then
													transparency = 0
												else
													transparency = antiKickSettings.Transparency
												end

												for _, child in ipairs(value18:GetChildren()) do
													if child:IsA("BasePart") then
														if api.ApplyCharacterHighlightPart then
															api.ApplyCharacterHighlightPart(child, "Anti Kick")
														end

														isMeshPart = child.Transparency ~= transparency and (child:IsA("MeshPart") or child.Name == "Part")

														if isMeshPart then
															child.Transparency = transparency
														end

														if child.CanCollide then
															child.CanCollide = false
														end

														if child.CanQuery then
															child.CanQuery = false
														end
													end
												end
											end
										end
									end
								end
							else
								parent2 = value18 and value18.Parent

								if parent2 then
									if not featureState.AntiKick then
										api.DestroyToy(value18)
										value18 = nil
									else
										shurHighlight = value18:FindFirstChild("ShurHighlight")

										if not shurHighlight then
											shurHighlight = Instance.new("Highlight")
											shurHighlight.Name = "ShurHighlight"
											shurHighlight.Adornee = value18
											shurHighlight.Parent = value18
										end

										if shurHighlight.Enabled ~= antiKickSettings.Highlight then
											shurHighlight.Enabled = antiKickSettings.Highlight
										end

										if shurHighlight.FillColor ~= antiKickSettings.HighlightFill then
											shurHighlight.FillColor = antiKickSettings.HighlightFill
										end

										if shurHighlight.OutlineColor ~= antiKickSettings.HighlightOutl then
											shurHighlight.OutlineColor = antiKickSettings.HighlightOutl
										end

										if shurHighlight.FillTransparency ~= antiKickSettings.HighlightFT then
											shurHighlight.FillTransparency = antiKickSettings.HighlightFT
										end

										if shurHighlight.OutlineTransparency ~= antiKickSettings.HighlightOT then
											shurHighlight.OutlineTransparency = antiKickSettings.HighlightOT
										end

										highlight2 = antiKickSettings.Highlight

										if highlight2 then
											antiKick = highlight2
										else
											forcefieldChar = featureState.ForcefieldChar
											antiKick = forcefieldChar and sharedState.CharacterHighlightAffects["Anti Kick"]
										end

										if antiKick then
											transparency = 0
										else
											transparency = antiKickSettings.Transparency
										end

										for _, child in ipairs(value18:GetChildren()) do
											if child:IsA("BasePart") then
												if api.ApplyCharacterHighlightPart then
													api.ApplyCharacterHighlightPart(child, "Anti Kick")
												end

												isMeshPart = child.Transparency ~= transparency and (child:IsA("MeshPart") or child.Name == "Part")

												if isMeshPart then
													child.Transparency = transparency
												end

												if child.CanCollide then
													child.CanCollide = false
												end

												if child.CanQuery then
													child.CanQuery = false
												end
											end
										end
									end
								end
							end
						end
					end
				end
			end)
end
task.spawn(function()
			while task.wait(0.2) do
				if unloaded then
					return
				end

				if not featureState.AntiKick2 and not api.WaitForRuntimeToggle("AntiKick2") then
					return
				end
				local value22, value23, value24 = api.Char()

				if value24 then
					if not value24:GetAttribute("BrokenPCLD") or value24.Health <= 0 then
						local result = nil

						if value24.Health > 0 then
							notify("Starting PCLD Break...", "PCLD Breaker")

							task.spawn(function()
								repeat
									value24.Health = 0
									value24:ChangeState(Enum.HumanoidStateType.Dead)
									waitAtLeast()
								until result
							end)
						else
							notify("Detected death, breaking PCLD again...", "PCLD Breaker")
						end

						result = localPlayer.CharacterAdded:Wait()
						local humanoid = result:WaitForChild("Humanoid", 5)

						if humanoid then
							local result2 = nil

							task.spawn(function()
								repeat
									humanoid.Health = 0
									humanoid:ChangeState(Enum.HumanoidStateType.Dead)
									waitAtLeast()
								until result2
							end)

							result2 = localPlayer.CharacterAdded:Wait()
							local humanoid2 = result2:WaitForChild("Humanoid", 5)

							if humanoid2 then
								humanoid2:SetAttribute("BrokenPCLD", true)
								notify("Done!", "PCLD Breaker")
							end
						end
					end
				end
			end
		end)
do
local state12 = false
task.delay(2.5, function()
				state12 = true
			end)
RunService.Heartbeat:Connect(function(deltaTime)
				if unloaded or not state12 or not featureState.AutoAntiLag then
					return
				end
				local antiLagSens = configValues.AntiLagSens

				if math.floor(1 / deltaTime) < antiLagSens and toggles.AntiLag and not toggles.AntiLag.Value then
					notify("Anti Lag Enabled || Too low fps", "Auto Anti Lag")
					toggles.AntiLag:SetValue(true)
				end
			end)
end
task.spawn(function()
			task.wait(0.5)

			while task.wait(0.03) do
				if unloaded then
					return
				end

				if not featureState.AntiSnowball and not api.WaitForRuntimeToggle("AntiSnowball") then
					return
				end

				if featureState.GucciAntiGrab then
					repeat
						task.wait()
					until not featureState.GucciAntiGrab

					task.wait(1)
				end

				if featureState.AntiBanana then
					local value22 = api.Char()

					if value22 and value22:FindFirstChild("Right Leg") then
						while true do
							task.wait()
							local value23 = api.Char()
							if value23 and value23:FindFirstChild("Right Leg") then
								continue
							end
							break
						end
					end
				end

				local value22, value23, value24 = api.Char()
				local weldHRP = value23 and value23:FindFirstChild("WeldHRP")

				if not (not weldHRP or not value24 or value24.Health == 0 or not value23) then
					remotes.RagdollRemote:FireServer(value23, 0.5)

					if not value24.SeatPart then
						value24.Sit = false
					end

					value24.AutoRotate = true

					if weldHRP.Enabled then
						ContextActionService:UnbindAction("JumpRemover")
						value24:SetStateEnabled(Enum.HumanoidStateType.Jumping, true)
						api.RepositionLimbs(value22)
						api.ToggleCollisions(value22, false, false, true)
					end
				end
			end
		end)
task.spawn(function()
			task.wait(2)

			while task.wait(0.03) do
				if unloaded then
					return
				end

				if not featureState.AntiBanana and not api.WaitForRuntimeToggle("AntiBanana") then
					return
				end
				local rightLeg, value22, value23 = api.Char()
				rightLeg = rightLeg and rightLeg:FindFirstChild("Right Leg")
				local gucciAntiGrab = featureState.GucciAntiGrab

				if rightLeg and value22 and value23 and value23.Health ~= 0 and api.IsNetworkOwner(value22) then
					if gucciAntiGrab then
						toggles.GucciAntiGrab:SetValue(false)
						task.wait(0.25)
					end

					value23.Sit = false
					value23.HipHeight = 2
					api.BreakLimb(localPlayer, "Legs")
					local connection = nil

					connection = value23:GetPropertyChangedSignal("HipHeight"):Connect(function()
						if not featureState.AntiBanana then
							return connection:Disconnect()
						end
						value23.HipHeight = 2
					end)

					local now3 = tick()

					while true do
						task.wait()
						if not (not rightLeg.Parent or value23.Health == 0 or tick() - now3 > 0.75) then
							continue
						end
						break
					end

					if gucciAntiGrab then
						toggles.GucciAntiGrab:SetValue(true)
					end
				elseif value23 and value23.Health == 0 then
					localPlayer.CharacterAdded:Wait()
					task.wait(0.5)
				end
			end
		end)
do
local gameCorrectionsNotify = ReplicatedStorage.GameCorrectionEvents.GameCorrectionsNotify
if gameCorrectionsNotify then
				local num36 = 0

				gameCorrectionsNotify.OnClientEvent:Connect(function(arg)
					if unloaded then
						return
					end

					if arg == "Flying" then
						local now3 = tick()

						if now3 - num36 > 1 then
							num36 = now3
							configValues.KickFlags = 1
						else
							configValues.KickFlags = configValues.KickFlags + 1
						end

						if featureState.AutoReset then
							if configValues.KickFlags >= 4 and featureState.AutoLeave then
								return localPlayer:Kick("Tesma (Auto Reset)\nAvoided Kick")
							end
							local value22, value23, value24 = api.Char()

							if value24 then
								value24:ChangeState(Enum.HumanoidStateType.Running)
								value24:ChangeState(Enum.HumanoidStateType.Dead)

								if configValues.KickFlags == 1 then
									notify("Reset due to kick flag", "Auto Reset")
								end
							end
						end
					end
				end)
			end
end
do
local connection = nil
local function func21()
				local value22, head = api.Char()
				head = head and value22:FindFirstChild("Head")
				if not head then
					return
				end

				connection = head.ChildAdded:Connect(function(child)
					if unloaded then
						return
					end

					if not child:IsA("StringValue") then
						return
					end
					local value23 = Players:FindFirstChild(child.Value)

					if child.Name == "PartOwner" and value23 then
						configValues.WhoGrabbed = api.FormatPlayer(value23)

						if api.UpdateLastGrabbedLabel then
							api.UpdateLastGrabbedLabel()
						end

						if featureState.CounterAttack and not api.IsProtectedPlayer(value23, true) then
							local value24, value25 = api.Char(value23)

							if configValues.CounterMethod == "Kill" then
								api.Kill(value23)
							elseif configValues.CounterMethod == "Void" then
								api.Void(value23)
							elseif configValues.CounterMethod == "Grab" and value25 then
								api.Grab(value25)
							elseif configValues.CounterMethod == "Delete Limbs" then
								api.BreakLimb(value23, configValues.TargetedLimbCA)
							elseif configValues.CounterMethod == "Fling" and value25 and api.SNO(value25) then
								local _, ownRoot = api.Char()
                                if ownRoot then value25.AssemblyLinearVelocity = ownRoot.CFrame.LookVector * 100 + Vector3.new(0, 25, 0) end
							elseif configValues.CounterMethod == "Teleport to Spawn" and api.SNO(value25) then
								api.Teleport(value25, CFrame.new(0, 10, 0))
							elseif configValues.CounterMethod == "Anchor" then
								task.spawn(api.SetAnchored, value23, true)
							end
						end
					end
				end)
			end
end
sharedState.PacketDetectCallbacks = {}
task.spawn(function()
			while task.wait(0.03) do
				if unloaded then
					return
				end

				if not featureState.ImmunityAntiKick then
					for k, value22 in sharedState.ImmuneShurikens, nil, nil do
						api.DestroyToy(value22)
						sharedState.ImmuneShurikens[k] = nil
					end

					if not api.WaitForRuntimeToggle("ImmunityAntiKick") then
						return
					end
				end

				for k in sharedState.ImmunePlayers, nil, nil do
					local value22, value23, value24 = api.Char()
					local value25, ragdollTouchedHitbox, value26 = api.Char(k)
					ragdollTouchedHitbox = ragdollTouchedHitbox and ragdollTouchedHitbox:FindFirstChild("RagdollTouchedHitbox")
					local inPlot2 = k:FindFirstChild("InPlot")

					if not (not value25 or not value23 or not value24 or value24.Health == 0 or not ragdollTouchedHitbox or inPlot2 and inPlot2.Value) then
						local value27 = sharedState.ImmuneShurikens[k]
						local stickyWeld = value27 and value27:FindFirstChild("StickyPart") and value27.StickyPart:FindFirstChild("StickyWeld")

						if not (stickyWeld and stickyWeld.Part1 == ragdollTouchedHitbox) then
							api.DestroyToy(sharedState.ImmuneShurikens[k])
							local NinjaShuriken = api.SpawnToy("NinjaShuriken")
							local stickyPart = NinjaShuriken and NinjaShuriken:WaitForChild("StickyPart", 1.5)
							local stickyWeld2 = stickyPart and stickyPart:WaitForChild("StickyWeld", 1.5)

							if not (stickyPart and stickyWeld2) or not api.SNO(stickyPart) then
								api.DestroyToy(NinjaShuriken)
							else
								task.spawn(function()
									local touchInterest = stickyPart:WaitForChild("TouchInterest", 2.5)

									if touchInterest then
										touchInterest:Destroy()
									end
								end)

								remotes.StickyPartEvent:FireServer(stickyPart, ragdollTouchedHitbox, CFrame.new(configValues.AKOffsetX, configValues.AKOffsetY, configValues.AKOffsetZ) * CFrame.Angles(math.rad(configValues.AKRotX), math.rad(configValues.AKRotY), math.rad(configValues.AKRotZ)))
								local now3 = tick()

								while true do
									waitAtLeast()
									if not (stickyWeld2.Part1 == ragdollTouchedHitbox or not stickyWeld2.Parent or not ragdollTouchedHitbox.Parent or not value26.Parent or value26.Health == 0 or tick() - now3 > 0.5) then
										continue
									end
									break
								end

								sharedState.ImmuneShurikens[k] = NinjaShuriken
							end
						end
					end
				end
			end
		end)
tabPages = { Invincibility = Tabs.Invisibility }
end
do
local Antis = tabPages.Invincibility:AddLeftGroupbox("Antis", "brick-wall-shield")
Antis:AddToggle("AntiGrab", {
			Text = "Anti Grab",
			Default = false,
			Tooltip = "The most default anti-grab",
			Callback = function(antiGrab)
				featureState.AntiGrab = antiGrab
				api.AntiGrab()
			end,
		})
Antis:AddToggle("GucciAntiGrab", {
			Text = "[GUCCI] Anti Grab",
			Default = false,
			Tooltip = "Can't be touched.",
			Callback = function(arg)
				api.SetGucciAntiGrab(arg)
			end,
		}):AddKeyPicker("GucciK", {
			Text = "[GUCCI] Anti Grab",
			Default = nil,
			Mode = "Toggle",
			NoUI = false,
			SyncToggleState = true,
		})
	-- bridge for other ported tabs (e.g. Server Lag's Lobotomy button) that live outside this do-block
	F.GucciAntiGrabToggle = toggles.GucciAntiGrab
	F.IsGucciAntiGrabOn = function()
		return toggles.GucciAntiGrab ~= nil and toggles.GucciAntiGrab.Value == true
	end
Antis:AddToggle("AntiBlobman", {
			Text = "Anti Blobman",
			Default = false,
			Tooltip = "People can't grab you using Blobman",
			Callback = function(arg)
				api.SetRuntimeToggle("AntiBlobman", arg)
			end,
		})
Antis:AddToggle("AntiInputLag", {
			Text = "Anti Network Ownership",
			Default = false,
			Tooltip = "Anti Blob-kill, etc.",
			Callback = function(arg)
				api.SetRuntimeToggle("AntiInputLag", arg)
			end,
		}):AddKeyPicker("AntiNetK", {
			Text = "Anti Network Ownership",
			Default = nil,
			Mode = "Toggle",
			NoUI = false,
			SyncToggleState = true,
		})
Antis:AddToggle("AntiExplosion", {
			Text = "Anti Explosion",
			Default = false,
			Tooltip = "Makes you not able to be exploded",
			Callback = function(antiExplosion)
				featureState.AntiExplosion = antiExplosion
			end,
		})
Antis:AddToggle("AntiBurn", {
			Text = "Anti Burn",
			Default = false,
			Tooltip = "Makes you not able to be burnt",
			Callback = function(antiBurn)
				featureState.AntiBurn = antiBurn
			end,
		})
Antis:AddToggle("AntiVoid", {
			Text = "Anti Void",
			Default = false,
			Tooltip = "Teleports you up if you go far down into the void",
			Callback = function(arg)
				api.SetRuntimeToggle("AntiVoid", arg)
			end,
		})
Antis:AddToggle("AntiKick", {
			Text = "Anti Kick",
			Default = false,
			Tooltip = "Default shuriken anti-kick",
			Callback = function(arg)
				api.SetRuntimeToggle("AntiKick", arg)
				api.WakeRuntimeGate("PCLDTracking")
			end,
		})
Antis:AddToggle("AntiKick2", {
			Text = "[Break PCLD] Anti Kick",
			Default = false,
			Tooltip = "Unable to get kicked at all",
			Callback = function(arg)
				api.SetRuntimeToggle("AntiKick2", arg)
			end,
		})
Antis:AddToggle("AntiSticky", {
			Text = "Anti Sticky",
			Default = false,
			Tooltip = "Protects your character from sticky toys",
			Callback = function(antiSticky)
				featureState.AntiSticky = antiSticky

				if antiSticky and featureState.AntiStickyExploit then
					toggles.AntiStickyExploit:SetValue(false)
				end

				toggles.AntiStickyExploit:SetDisabled(antiSticky)

				task.spawn(function()
					while featureState.AntiSticky and task.wait(0.1) do
						local value20 = api.Char()

						if value20 then
							for _, value21 in pairs(value20:QueryDescendants("BasePart")) do
								for _, value22 in pairs(value21:GetConnectedParts()) do
									if not (value22.Name ~= "StickyPart" or value22:IsDescendantOf(toysFolder) or value22:IsDescendantOf(workspace.PlotItems) and not localPlayer.InOwnedPlot.Value) then
										for _, child in pairs(value22:GetChildren()) do
											if child:IsA("TouchInterest") then
												child:Destroy()
											end
										end

										local parent2 = value22.Parent

										if parent2 then
											local value23 = api.FindNicePart(parent2)

											if value23 then
												api.Grab(value23)
											end
										end
									end
								end
							end
						end
					end
				end)
			end,
		})
Antis:AddToggle("AntiStickyExploit", {
			Text = "Anti Sticky-Exploit",
			Default = false,
			Tooltip = "Destroys sticky parts that get welded onto you (anti sticky lag)",
			Callback = function(arg)
				featureState.AntiStickyExploit = arg

				if arg and featureState.AntiSticky then
					toggles.AntiSticky:SetValue(false)
				end

				toggles.AntiSticky:SetDisabled(arg)

				task.spawn(function()
					while featureState.AntiStickyExploit and task.wait(0.1) do
						local value20 = api.Char()

						if value20 then
							for _, value21 in pairs(value20:QueryDescendants("BasePart")) do
								for _, value22 in pairs(value21:GetConnectedParts()) do
									if value22.Name == "StickyPart" and value22.Parent and not value22:IsDescendantOf(value20) and not value22:IsDescendantOf(workspace.PlotItems) then
										value22:Destroy()
										end
									end
								end
							end
					end
				end)
			end,
		})
Antis:AddToggle("AntiSnowball", {
			Text = "Anti Snowball",
			Default = false,
			Tooltip = "Prevents you from getting snowballed",
			Callback = function(arg)
				api.SetRuntimeToggle("AntiSnowball", arg)

				if not arg then
					local value20 = api.Char()
					if not value20 then
						return
					end
					api.ToggleCollisions(value20, true)
				end
			end,
		})
Antis:AddToggle("AntiBanana", {
			Text = "Anti Banana",
			Default = false,
			Tooltip = "Bananas won't touch you",
			Callback = function(arg)
				api.SetRuntimeToggle("AntiBanana", arg)
			end,
		})
Antis:AddToggle("AntiPaint", {
			Text = "Anti Paint",
			Default = false,
			Tooltip = "You won't get painted",
			Callback = function(antiPaint)
				featureState.AntiPaint = antiPaint

				task.spawn(function()
					local table16 = {}

					local function func21(descendant)
						if descendant:IsA("BasePart") and descendant.Name == "PaintPlayerPart" then
							descendant.CanTouch = not antiPaint

							if antiPaint then
								table16[descendant] = descendant:GetPropertyChangedSignal("CanTouch"):Connect(function()
									if not featureState.AntiPaint then
										return
									end
									descendant.CanTouch = false
								end)
							end
						end
					end

					for _, value20 in pairs(workspace:QueryDescendants("BasePart#PaintPlayerPart")) do
						func21(value20)
					end

					if antiPaint then
						local connection = workspace.DescendantAdded:Connect(func21)

						repeat
							task.wait()
						until not featureState.AntiPaint

						connection:Disconnect()

						for _, value20 in pairs(table16) do
							value20:Disconnect()
						end
					end
				end)
			end,
		})
Antis:AddToggle("AntiPoison", {
			Text = "Anti Poison",
			Default = false,
			Tooltip = "Poison parts won't kill you",
			Callback = function(arg)
				local hole = map:FindFirstChild("Hole")
				local poisonBigHole = hole and hole:FindFirstChild("PoisonBigHole")
				hole = hole and hole:FindFirstChild("PoisonSmallHole")

				for _, value20 in pairs({ poisonBigHole, hole }) do
					if value20 then
						local poisonHurtPart = value20:FindFirstChild("PoisonHurtPart")
						local paintPlayerPart = value20:FindFirstChild("PaintPlayerPart")

						if poisonHurtPart then
							poisonHurtPart.CanTouch = not arg
						end

						if paintPlayerPart then
							paintPlayerPart.CanTouch = not arg
						end
					end
				end
			end,
		})
local antiLagCharConn = nil
local function setRakNetPacketFilter(filterOn)
			if typeof(getconnections) ~= "function" then
				return
			end

			for _, value20 in ipairs({ remotes.Packet, remotes.CreateGrabLine }) do
				if value20 then
					local ok, connections = pcall(getconnections, value20.OnClientEvent)

					if ok and connections then
						for _, value21 in ipairs(connections) do
							if value21.Disable and value21.Function then
								local isOurs = false

								for _, value22 in ipairs(sharedState.PacketDetectCallbacks or {}) do
									if value21.Function == value22 then
										isOurs = true
										break
									end
								end

								if not isOurs then
									if filterOn then
										value21:Disable()
									elseif value21.Enable then
										value21:Enable()
									end
								end
							end
						end
					end
				end
			end
		end
local function applyDeepAntiLag(antiLagOn)
			local playerScripts = localPlayer:FindFirstChildOfClass("PlayerScripts")

			setRakNetPacketFilter(antiLagOn)

			if not playerScripts then
				return
			end

			for _, descendant in ipairs(playerScripts:GetDescendants()) do
				if descendant:IsA("LocalScript") and (descendant.Name == "StickyPartsTouchDetection" or descendant.Name:lower():find("sticky") or descendant.Name:lower():find("touchdetect")) then
					descendant.Enabled = not antiLagOn
				end
			end
		end
local function stopDeepAntiLag()
			if antiLagCharConn then
				antiLagCharConn:Disconnect()
				antiLagCharConn = nil
			end
		end
local function startDeepAntiLag()
			applyDeepAntiLag(true)
			stopDeepAntiLag()
			antiLagCharConn = localPlayer.CharacterAdded:Connect(function()
				task.wait(1)

				if unloaded or not (toggles.AntiLag and toggles.AntiLag.Value and configValues.AntiLagMode == "New") then
					return
				end

				applyDeepAntiLag(true)
			end)
		end
Antis:AddToggle("AntiLag", {
			Text = "Anti Lag",
			Default = true,
			Tooltip = "Anti Line-Lag & Sticky-Lag",
			Callback = function(arg)
				local enabled = not arg
				if enabled and sharedState.LookFigures.Enabled then
					toggles.AntiLag:SetValue(true)
					return
				end
				localPlayer.PlayerScripts.CharacterAndBeamMove.Enabled = enabled
				localPlayer.PlayerScripts.StickyPartsTouchDetection.Enabled = enabled
				api.SetAntiShurikenLag(arg)

				stopDeepAntiLag()

				if configValues.AntiLagMode == "New" then
					if arg then
						startDeepAntiLag()
					else
						applyDeepAntiLag(false)
					end
				end

				if arg then
					task.delay(1.5, function()
						if unloaded or not toggles.AntiLag.Value then
							return
						end

						for _, value20 in pairs(sharedState.PlayerList) do
							local value21 = api.Char(value20)

							if value21 then
								for _, child in pairs(value21:GetChildren()) do
									if child.Name == "GrabParts" then
										child:Destroy()
									end
								end
							end
						end
					end)
				end
			end,
		}):AddKeyPicker("AntiLagK", { Text = "Anti Lag", Default = nil, Mode = "Toggle", NoUI = false, SyncToggleState = true })
Antis:AddDropdown("AntiLagMode", {
			Values = { "Default", "New" },
			ValueImages = {
				Default = "circle",
				New = "zap",
			},
			Default = 1,
			Text = "Anti Lag Mode",
			Tooltip = "New also disables every sticky and touch detection script in PlayerScripts, keeps them disabled after respawn and protects you from packet lag via RakNet",
			Callback = function(mode)
				configValues.AntiLagMode = mode

				if not (toggles.AntiLag and toggles.AntiLag.Value) then
					return
				end

				if mode == "New" then
					startDeepAntiLag()
				else
					stopDeepAntiLag()
					applyDeepAntiLag(false)
					localPlayer.PlayerScripts.CharacterAndBeamMove.Enabled = false
					localPlayer.PlayerScripts.StickyPartsTouchDetection.Enabled = false
				end
			end,
		})
Antis:AddToggle("AutoAntiLag", {
			Text = "Auto Anti Lag",
			Default = true,
			Tooltip = "Enables anti-lag for you if too low fps",
			Callback = function(autoAntiLag)
				featureState.AutoAntiLag = autoAntiLag
			end,
		})
Antis:AddToggle("AntiInvis", {
			Text = "Anti Invis",
			Default = false,
			Tooltip = "Makes any invisible players visible",
			Callback = function()
				task.spawn(function()
					while toggles.AntiInvis and toggles.AntiInvis.Value do
						for _, value20 in sharedState.PlayerList, nil, nil do
							if value20 ~= localPlayer then
								local value21, value22, value23 = api.Char(value20)

								if value22 then
									value22.Massless = false
								end

								if value23 and value23.Sit and value23.SeatPart then
									local seatPart = value23.SeatPart
									local seatWeld = seatPart:FindFirstChild("SeatWeld")

									if seatPart.Parent and seatWeld and not seatWeld.Enabled then
										seatWeld.Enabled = true
									end
								end
							end
						end

						task.wait(0.1)
					end
				end)
			end,
		})
Antis:AddToggle("AutoReset", {
			Text = "Auto Reset",
			Default = true,
			Tooltip = "Checks for kick frame and resets when needed",
			Callback = function(autoReset)
				featureState.AutoReset = autoReset
			end,
		})
Antis:AddToggle("LoopTP", {
			Text = "Loop TP",
			Default = false,
			Tooltip = "Teleports you infinitely so you're unable to be grabbed",
			Callback = function(loopTP)
				featureState.LoopTP = loopTP

				task.spawn(function()
					local value20
					value20, value20 = api.Char()
					local cFrame2

					if value20 then
						cFrame2 = value20.CFrame
					else
						cFrame2 = CFrame.new(0, -5, 0)
					end

					while featureState.LoopTP and waitAtLeast(0.04) do
						local value21 = api.Char()

						if value21 then
							local random = math.random
							local cframe = CFrame.new(math.random(-1000, 1000), -7.35, random(-1000, 1000))
							api.PivotTo(value21, cframe)
						end
					end

					local value21 = api.Char()

					if value21 then
						api.PivotTo(value21, cFrame2)
					end
				end)
			end,
		})
end
do
local Miscellaneous = tabPages.Invincibility:AddRightGroupbox("Miscellaneous", "bolt")
Miscellaneous:AddToggle("DisblVoid", {
			Text = "Disable Void",
			Default = true,
			Tooltip = "Makes you not get killed in void",
			DisabledTooltip = "This function is currently being managed by another function.",
			Callback = function(destroyVoid)
				featureState.DestroyVoid = destroyVoid

				if destroyVoid then
					workspace.FallenPartsDestroyHeight = (0/0)
				else
					workspace.FallenPartsDestroyHeight = -100
				end
			end,
		})
Miscellaneous:AddToggle("InvWaterWalk", {
			Text = "Water Walk",
			Default = false,
			Tooltip = "Walk on water",
			Callback = function(arg)
				for _, child in pairs(alwaysHereTweenedObjects.Ocean.Object.ObjectModel:GetChildren()) do
					local table16 = sharedState.WaterPartStates[child]

					if arg and not table16 then
						table16 = { child.CanCollide, child.Transparency }
						sharedState.WaterPartStates[child] = table16
					end

					if arg then
						child.CanCollide = true

						if child.Transparency ~= 1 and table16[2] ~= 1 then
							child.Transparency = 0.5
						end
					elseif table16 then
						child.CanCollide = table16[1]
						local transparency

						if toggles.CustomWaterT and toggles.CustomWaterT.Value then
							transparency = 1
						else
							transparency = table16[2]
						end

						child.Transparency = transparency

						if not (toggles.CustomWaterT and toggles.CustomWaterT.Value) then
							sharedState.WaterPartStates[child] = nil
						end
					end
				end
			end,
		})
Miscellaneous:AddToggle("DeleteBarriers", {
			Text = "Noclip Barrier",
			Default = false,
			Callback = function(arg)
				local plots = workspace:FindFirstChild("Plots")
				if not plots then
					return
				end

				for _, child in ipairs(plots:GetChildren()) do
					local barrier = child:FindFirstChild("Barrier")

					if barrier then
						for _, child2 in ipairs(barrier:GetChildren()) do
							if child2:IsA("BasePart") and child2.Name == "PlotBarrier" then
								child2.CanCollide = not arg
							end
						end
					end
				end
			end,
		})
Miscellaneous:AddToggle("OtherInvCollisions", {
			Text = "Anti-Fling [Objects Noclip]",
			Default = false,
			Callback = function(arg)
				if arg then
					task.spawn(function()
						while task.wait(0.1) and toggles.OtherInvCollisions.Value and not unloaded do
							for _, value20 in api.Char():QueryDescendants("BasePart") do
								PhysicsService:SetPartCollisionGroup(value20, "PlotPlayers")
							end
						end

						for _, value20 in api.Char():QueryDescendants("BasePart") do
							local value21 = PhysicsService
							local setPartCollisionGroup = value21.SetPartCollisionGroup
							local text5

							if not localPlayer.InOwnedPlot.Value then
								text5 = "Players"
							else
								text5 = "PlotPlayers"
							end

							setPartCollisionGroup(value21, value20, text5)
						end
					end)
				end
			end,
		})
local LastGrabbedLabel = Miscellaneous:AddLabel("LastGrabbedLabel", { Text = "Last person who grabbed you: nobody", DoesWrap = true })
api.UpdateLastGrabbedLabel = function()
			LastGrabbedLabel:SetVisible(configValues.WhoGrabbed ~= nil)

			if configValues.WhoGrabbed then
				LastGrabbedLabel:SetText("Last person who grabbed you: " .. configValues.WhoGrabbed)
			end
		end
end
api.UpdateLastGrabbedLabel()
do
local value20 = tabPages.Invincibility:AddLeftGroupbox("Counter-attack", "airplay")
value20:AddDropdown("CADropdown", {
			Values = { "Grab", "Kill", "Void", "Delete Limbs", "Fling", "Teleport to Spawn", "Anchor" },
			ValueImages = {
				["Grab"] = "hand-grab",
				["Kill"] = "skull",
				["Void"] = "eye-off",
				["Delete Limbs"] = "accessibility",
				["Fling"] = "tornado",
				["Teleport to Spawn"] = "waypoints",
				["Anchor"] = "anchor",
			},
			Default = "Kill",
			Multi = false,
			Text = "Consequences",
			Tooltip = "What will you do when someone touches you and you have Counter-attack on",
			Callback = function(counterMethod)
				configValues.CounterMethod = counterMethod
			end,
		})
value20:AddToggle("CAToggle", {
			Text = "Counter Attack",
			Default = false,
			Tooltip = "People who touch you will have the selected consequences",
			Callback = function(counterAttack)
				featureState.CounterAttack = counterAttack
			end,
		})
local value21 = value20:AddDependencyBox()
value21:SetupDependencies({ { options.CADropdown, "Delete Limbs" } })
value21:AddDivider("Delete Limb Settings")
value21:AddDropdown("deleteLimbsCounterBoxDropdown", {
			Values = { "Legs", "Arms", "All" },
			ValueImages = {
				["Legs"] = "footprints",
				["Arms"] = "hand",
				["All"] = "accessibility",
			},
			Default = 3,
			Multi = false,
			Searchable = true,
			Text = "Limbs to delete",
			Tooltip = "What limbs will you delete",
			Callback = function(targetedLimbCA)
				configValues.TargetedLimbCA = targetedLimbCA
			end,
		})
end
do
local Config = tabPages.Invincibility:AddRightGroupbox("Config", "settings")
Config:AddSlider("AntiLagSens", {
			Text = "Auto Anti-Lag Sensitivity",
			Default = 3,
			Min = 1,
			Max = 20,
			Suffix = " FPS",
			Callback = function(antiLagSens)
				configValues.AntiLagSens = antiLagSens
			end,
		})
Config:AddDivider("Auto Reset")
Config:AddToggle("AutoLeave", {
			Text = "Auto Leave",
			Default = true,
			Tooltip = "Leaves after four detected kick flags instead of continuing to reset",
			Callback = function(autoLeave)
				featureState.AutoLeave = autoLeave
			end,
		})
Config:AddDivider("Anti-Grabs")
Config:AddDropdown("AGTDropdown", {
			Values = { "Normal", "No Ragdoll", "Anti-Kill", "Escapes Anything, but buggy" },
			ValueImages = {
				["Normal"] = "shield",
				["No Ragdoll"] = "person-standing",
				["Anti-Kill"] = "heart",
				["Escapes Anything, but buggy"] = "wand-sparkles",
			},
			Default = 1,
			Multi = false,
			Text = "Anti-Grab Type",
			Tooltip = "Type of default Anti-Grab",
			Callback = function(agType)
				configValues.AGType = agType
			end,
		})
Config:AddDropdown("GTDropdown", {
			Values = { "Blobman", "Tractor [Invisible]", "Train [Invisible]", "Sleigh [Invisible]" },
			ValueImages = {
				["Blobman"] = "bot",
				["Tractor [Invisible]"] = "tractor",
				["Train [Invisible]"] = "train-front",
				["Sleigh [Invisible]"] = "snowflake",
			},
			Default = 1,
			Multi = false,
			Text = "GUCCI Type",
			Tooltip = "What vehicle will you sit on during Gucci Anti Grab",
			Callback = function(arg)
				if arg == "Blobman" then
					configValues.GucciType = "CreatureBlobman"
				elseif arg == "Tractor [Invisible]" then
					configValues.GucciType = "TractorGreen"
				elseif arg == "Train [Invisible]" then
					configValues.GucciType = "Train"
				elseif arg == "Sleigh [Invisible]" then
					configValues.GucciType = "SantaSleigh"
				end
			end,
		})
Config:AddDivider("Anti Net-Owner")
Config:AddDropdown("AITDropdown", {
			Values = {
				"FoodHamburger",
				"InstrumentDrumBongos",
				"InstrumentBrassTrumpet",
				"InstrumentBrassBugle",
				"InstrumentVoiceMicrophone",
				"InstrumentWoodwindOcarina",
				"InstrumentGuitarUkulele",
				"InstrumentGuitarLyre",
				"InstrumentGuitarBanjo",
				"InstrumentGuitarAcoustic",
				"CupMugBrown",
				"CupMugWhite",
				"FoodBanana",
				"FoodBread",
				"FoodBroccoli",
				"FoodCakePink",
				"FoodCoconut",
				"FoodDippyEgg",
				"FoodDonut",
				"FoodFrenchFries",
				"FoodHotdog",
				"FoodMayonnaise",
				"FoodMeatStick",
				"FoodMushroomPoison",
				"FoodPizzaCheese",
				"FoodPizzaPepperoni",
				"FoodSodaCan",
				"PoopPile",
				"PoopPileSparkle",
			},
			ValueImages = {
				["FoodHamburger"] = "drumstick",
				["InstrumentDrumBongos"] = "music",
				["InstrumentBrassTrumpet"] = "music",
				["InstrumentBrassBugle"] = "music",
				["InstrumentVoiceMicrophone"] = "mic",
				["InstrumentWoodwindOcarina"] = "music",
				["InstrumentGuitarUkulele"] = "music",
				["InstrumentGuitarLyre"] = "music",
				["InstrumentGuitarBanjo"] = "music",
				["InstrumentGuitarAcoustic"] = "music",
				["CupMugBrown"] = "cup-soda",
				["CupMugWhite"] = "cup-soda",
				["FoodBanana"] = "banana",
				["FoodBread"] = "wheat",
				["FoodBroccoli"] = "broccoli",
				["FoodCakePink"] = "cake-slice",
				["FoodCoconut"] = "citrus",
				["FoodDippyEgg"] = "egg",
				["FoodDonut"] = "donut",
				["FoodFrenchFries"] = "utensils",
				["FoodHotdog"] = "drumstick",
				["FoodMayonnaise"] = "droplet",
				["FoodMeatStick"] = "drumstick",
				["FoodMushroomPoison"] = "skull",
				["FoodPizzaCheese"] = "pizza",
				["FoodPizzaPepperoni"] = "pizza",
				["FoodSodaCan"] = "cup-soda",
				["PoopPile"] = "bean",
				["PoopPileSparkle"] = "bean",
			},
			Default = 1,
			Multi = false,
			Text = "Type",
			Tooltip = "What interactable item will you use when doing anti-Net Owner",
			Callback = function(antiInputType)
				configValues.AntiInputType = antiInputType
			end,
		})
Config:AddSlider("AntiInpLagDel", {
			Text = "Grab & Drop Delay",
			Default = 0.05,
			Min = 0,
			Max = 0.3,
			Suffix = " sec",
			Rounding = 2,
			Callback = function(inputLgDelay)
				configValues.InputLgDelay = inputLgDelay
			end,
		})
Config:AddLabel("Below 0.05 can cause high ping")
Config:AddSlider("ItemTransAK", {
			Text = "Item Transparency",
			Default = configValues.AILTransparency,
			Min = 0,
			Max = 1,
			Rounding = 2,
			Callback = function(ailTransparency)
				configValues.AILTransparency = ailTransparency
			end,
		})
end
do
local Highlight = tabPages.Invincibility:AddRightTabbox("Highlight", "highlighter")
local PositionsTab = Highlight:AddTab("Positions", "move-diagonal")
local PresetsTab = Highlight:AddTab("Presets", "settings-2")
local applyAntiKickOffsets = function()
			local character, root, humanoid = api.Char()

			if not (character and humanoid and humanoid.Health > 0) then
				return
			end

			local hitbox = character:FindFirstChild("RagdollTouchedHitbox")

			if not hitbox then
				return
			end

			local cframe = CFrame.new(configValues.AKOffsetX, configValues.AKOffsetY, configValues.AKOffsetZ) * CFrame.Angles(math.rad(configValues.AKRotX), math.rad(configValues.AKRotY), math.rad(configValues.AKRotZ))

			for _, part in ipairs(character:GetChildren()) do
				if part:IsA("BasePart") then
				for _, connected in ipairs(part:GetConnectedParts()) do
					local weld = connected:FindFirstChild("StickyWeld")

					if weld and weld.Part1 == hitbox then
						remotes.StickyPartEvent:FireServer(connected, hitbox, cframe)
					end
				end
			end
			end
		end
local reanchorAntiKickToy = function()
			local character, root, humanoid = api.Char()

			if not character then
				return
			end

			local hitbox = character:FindFirstChild("RagdollTouchedHitbox")

			if not hitbox then
				return
			end

			for _, part in ipairs(character:GetChildren()) do
				if part:IsA("BasePart") then
				for _, connected in ipairs(part:GetConnectedParts()) do
					local weld = connected:FindFirstChild("StickyWeld")

					if weld and weld.Part1 == hitbox then
						local model = connected:FindFirstAncestorOfClass("Model")

						if model then
							api.DestroyToy(model)
						else
							weld:Destroy()
						end

						return
					end
				end
			end
			end
		end
PositionsTab:AddDropdown("AKToy", {
			Values = { "Shuriken", "Katana", "Kunai", "Cleaver", "Rusty Fork", "Pencil", "Pickaxe", "Any Sticky Toy" },
			ValueImages = {
				["Shuriken"] = "star",
				["Katana"] = "sword",
				["Kunai"] = "wand",
				["Cleaver"] = "utensils",
				["Rusty Fork"] = "utensils",
				["Pencil"] = "pencil",
				["Pickaxe"] = "hammer",
				["Any Sticky Toy"] = "sticker",
			},
			Default = "Shuriken",
			Multi = false,
			Text = "Toy",
			Tooltip = "Which kind of toy anchors you while Anti Kick is running",
			Callback = function(akToy)
				configValues.AKType = akToy == "Any Sticky Toy" and "Any" or akToy

				if featureState.AntiKick then
					reanchorAntiKickToy()
				end
			end,
		})
PresetsTab:AddDropdown("AKPreset", {
			Values = { "Pickaxe on Back", "Head Katana", "Ass Shuriken", "Belt Kunai", "Pencil Penis" },
			ValueImages = {
				["Pickaxe on Back"] = "hammer",
				["Head Katana"] = "sword",
				["Ass Shuriken"] = "star",
				["Belt Kunai"] = "wand",
				["Pencil Penis"] = "pencil",
			},
			Default = nil,
			Multi = false,
			Text = "Preset",
			Callback = function(akPreset)
				configValues.AKPresetChoice = akPreset
			end,
		})
PresetsTab:AddButton({
			Text = "Load Preset",
			Icon = "settings",
			Func = function()
				local akPreset = configValues.AKPresetChoice or (options.AKPreset and options.AKPreset.Value)

				local akPresets = {
					["Pickaxe on Back"] = { 0, 0.2, 1.1, 45, 0, 180 },
					["Head Katana"] = { 0, 1.6, 0, 45, 0, 0 },
					["Ass Shuriken"] = { 0, 0.4, -1, 90, 0, 0 },
					["Belt Kunai"] = { 1.2, 0.2, 0, 0, 0, 90 },
					["Pencil Penis"] = { 0, -0.4, 0.9, 0, 90, 0 },
				}
				local preset = akPresets[akPreset]

				if not preset then
					return notify("Select a preset first!")
				end

				configValues.AKOffsetX, configValues.AKOffsetY, configValues.AKOffsetZ = preset[1], preset[2], preset[3]
				configValues.AKRotX, configValues.AKRotY, configValues.AKRotZ = preset[4], preset[5], preset[6]

				if options.AKOffsetXS then
					options.AKOffsetXS:SetValue(preset[1])
				end

				if options.AKOffsetYS then
					options.AKOffsetYS:SetValue(preset[2])
				end

				if options.AKOffsetZS then
					options.AKOffsetZS:SetValue(preset[3])
				end

				if options.AKRotXS then
					options.AKRotXS:SetValue(preset[4])
				end

				if options.AKRotYS then
					options.AKRotYS:SetValue(preset[5])
				end

				if options.AKRotZS then
					options.AKRotZS:SetValue(preset[6])
				end

				if featureState.AntiKick then
					applyAntiKickOffsets()
				end
			end,
		})
PresetsTab:AddInput("AKCustomPresetName", {
			Text = "Custom Preset Name",
			ClearTextOnFocus = false,
			Callback = function() end,
		})
PresetsTab:AddButton({
			Text = "Save Custom Preset",
			Icon = "settings",
			Func = function()
				local presetName = options.AKCustomPresetName and options.AKCustomPresetName.Value or ""

				if presetName == "" then
					return notify("Enter a preset name first!")
				end

				if not (writefile and makefolder and isfolder) then
					return notify("Your executor does not support filesystem presets.")
				end

				local ok = pcall(function()
					if not isfolder("Tesma") then
						makefolder("Tesma")
					end

					if not isfolder("Tesma/AntiKickPresets") then
						makefolder("Tesma/AntiKickPresets")
					end

					writefile("Tesma/AntiKickPresets/" .. presetName .. ".json", HttpService:JSONEncode({
						X = configValues.AKOffsetX,
						Y = configValues.AKOffsetY,
						Z = configValues.AKOffsetZ,
						RotX = configValues.AKRotX,
						RotY = configValues.AKRotY,
						RotZ = configValues.AKRotZ,
					}))
				end)

				notify(ok and ("Preset saved: " .. presetName) or "Couldn't write the preset file.")
			end,
		})
PresetsTab:AddButton({
			Text = "Load Custom Preset",
			Icon = "settings-2",
			Func = function()
				local presetName = options.AKCustomPresetName and options.AKCustomPresetName.Value or ""

				if presetName == "" then
					return notify("Enter a preset name first!")
				end

				if not (readfile and isfile) then
					return notify("Your executor does not support filesystem presets.")
				end

				local path = "Tesma/AntiKickPresets/" .. presetName .. ".json"

				if not isfile(path) then
					return notify("Preset not found: " .. presetName)
				end

				local ok, result = pcall(function()
					return HttpService:JSONDecode(readfile(path))
				end)

				if not ok or type(result) ~= "table" then
					return notify("Couldn't read the preset file.")
				end

				configValues.AKOffsetX = tonumber(result.X) or 0
				configValues.AKOffsetY = tonumber(result.Y) or -0.3
				configValues.AKOffsetZ = tonumber(result.Z) or 0
				configValues.AKRotX = tonumber(result.RotX) or 90
				configValues.AKRotY = tonumber(result.RotY) or 0
				configValues.AKRotZ = tonumber(result.RotZ) or 0

				if options.AKOffsetXS then
					options.AKOffsetXS:SetValue(configValues.AKOffsetX)
				end

				if options.AKOffsetYS then
					options.AKOffsetYS:SetValue(configValues.AKOffsetY)
				end

				if options.AKOffsetZS then
					options.AKOffsetZS:SetValue(configValues.AKOffsetZ)
				end

				if options.AKRotXS then
					options.AKRotXS:SetValue(configValues.AKRotX)
				end

				if options.AKRotYS then
					options.AKRotYS:SetValue(configValues.AKRotY)
				end

				if options.AKRotZS then
					options.AKRotZS:SetValue(configValues.AKRotZ)
				end

				if featureState.AntiKick then
					applyAntiKickOffsets()
				end

				notify("Preset loaded: " .. presetName)
			end,
		})
PositionsTab:AddSlider("AKOffsetXS", {
			Text = "Offset X",
			Default = 0,
			Min = -2,
			Max = 2,
			Rounding = 1,
			Compact = true,
			Callback = function(akOffsetX)
				configValues.AKOffsetX = akOffsetX

				if featureState.AntiKick then
					applyAntiKickOffsets()
				end
			end,
		})
PositionsTab:AddSlider("AKOffsetYS", {
			Text = "Offset Y",
			Default = -0.3,
			Min = -2,
			Max = 2,
			Rounding = 1,
			Compact = true,
			Callback = function(akOffsetY)
				configValues.AKOffsetY = akOffsetY

				if featureState.AntiKick then
					applyAntiKickOffsets()
				end
			end,
		})
PositionsTab:AddSlider("AKOffsetZS", {
			Text = "Offset Z",
			Default = 0,
			Min = -2,
			Max = 2,
			Rounding = 1,
			Compact = true,
			Callback = function(akOffsetZ)
				configValues.AKOffsetZ = akOffsetZ

				if featureState.AntiKick then
					applyAntiKickOffsets()
				end
			end,
		})
PositionsTab:AddSlider("AKRotXS", {
			Text = "Rotation X",
			Default = 90,
			Min = 0,
			Max = 360,
			Rounding = 0,
			Compact = true,
			Suffix = " deg",
			Callback = function(akRotX)
				configValues.AKRotX = akRotX

				if featureState.AntiKick then
					applyAntiKickOffsets()
				end
			end,
		})
PositionsTab:AddSlider("AKRotYS", {
			Text = "Rotation Y",
			Default = 0,
			Min = 0,
			Max = 360,
			Rounding = 0,
			Compact = true,
			Suffix = " deg",
			Callback = function(akRotY)
				configValues.AKRotY = akRotY

				if featureState.AntiKick then
					applyAntiKickOffsets()
				end
			end,
		})
PositionsTab:AddSlider("AKRotZS", {
			Text = "Rotation Z",
			Default = 0,
			Min = 0,
			Max = 360,
			Rounding = 0,
			Compact = true,
			Suffix = " deg",
			Callback = function(akRotZ)
				configValues.AKRotZ = akRotZ

				if featureState.AntiKick then
					applyAntiKickOffsets()
				end
			end,
		})
PositionsTab:AddDivider()
local antiKickSettings = sharedState.AntiKickSettings
local AntiKickHL = PositionsTab:AddToggle("AntiKickHL", {
			Text = "Highlight",
			Default = antiKickSettings.Highlight,
			Tooltip = "Highlights the shuriken",
			Callback = function(highlight)
				antiKickSettings.Highlight = highlight
			end,
		})
AntiKickHL:AddColorPicker("AKFill", {
			Default = antiKickSettings.HighlightFill,
			Title = "Fill Color",
			Callback = function(highlightFill)
				antiKickSettings.HighlightFill = highlightFill
			end,
		})
AntiKickHL:AddColorPicker("AKOutline", {
			Default = antiKickSettings.HighlightOutl,
			Title = "Outline Color",
			Callback = function(highlightOutl)
				antiKickSettings.HighlightOutl = highlightOutl
			end,
		})
api.AddRainbowToggle(PositionsTab, "RGBAKFill", "RGB Fill", "AKFill")
api.AddRainbowToggle(PositionsTab, "RGBAKOutline", "RGB Outline", "AKOutline")
PositionsTab:AddSlider("FillTransAK", {
			Text = "Fill Transparency",
			Default = antiKickSettings.HighlightFT,
			Min = 0,
			Max = 1,
			Rounding = 2,
			Callback = function(highlightFT)
				antiKickSettings.HighlightFT = highlightFT
			end,
		})
PositionsTab:AddSlider("OutlTransAK", {
			Text = "Outline Transparency",
			Default = antiKickSettings.HighlightOT,
			Min = 0,
			Max = 1,
			Rounding = 2,
			Callback = function(highlightOT)
				antiKickSettings.HighlightOT = highlightOT
			end,
		})
PositionsTab:AddSlider("ShurTransAK", {
			Text = "Shuriken Transparency",
			Default = antiKickSettings.Transparency,
			Min = 0,
			Max = 1,
			Rounding = 2,
			Callback = function(transparency)
				antiKickSettings.Transparency = transparency
			end,
		})
end
end
	end)
	if not okInv then
		warn("[Tesma] Invisibility tab failed to load: " .. tostring(errInv))
	end
end

---------------------------------------------------------------- Grabs + Server Lag (Main; engine ported from Resonance, built before config autoload so it saves)
do
	local okMain, errMain = pcall(function()
		local unloaded = false
		F.mainPortCleanup = function()
			unloaded = true
		end

		-- state for the new Grabs dropdown (old GRAB box toggles/functions above are untouched)
		local grabOn = false
		local sharedGrabs = {}

		local function waitAtLeast(sec)
			local t0 = os.clock()
			repeat
				task.wait()
			until os.clock() - t0 >= sec
		end

		local function getChar2(plr)
			plr = plr or LocalPlayer
			local c = plr.Character
			if not c then
				return nil
			end
			return c, c:FindFirstChild("HumanoidRootPart"), c:FindFirstChildOfClass("Humanoid")
		end

		local recentKill = setmetatable({}, { __mode = "k" })
		local function doKill(plr)
			local c, hrp, hum = getChar2(plr)
			if hum and hum.Health ~= 0 and hrp and not recentKill[c] then
				recentKill[c] = true
				task.delay(1, function()
					recentKill[c] = nil
				end)
				pcall(function()
					hum.BreakJointsOnDeath = false
					hum:ChangeState(Enum.HumanoidStateType.Dead)
				end)
			end
		end

		local function doVoid(plr)
			local _, hrp, hum = getChar2(plr)
			if hum and hum.Health ~= 0 and hrp then
				pcall(function()
					hrp.CFrame = CFrame.new(0, 9e9, 0)
					hrp.AssemblyLinearVelocity = Vector3.new(0, 500, 0)
				end)
			end
		end

		local endGrabEarlyRemote = nil
		local function disableEndGrabEarly()
			pcall(function()
				local ge = RS:FindFirstChild("GrabEvents")
				if not ge then
					return
				end
				local old = ge:FindFirstChild("EndGrabEarly")
				if old == endGrabEarlyRemote then
					return
				end
				if old then
					old:Destroy()
				end
				endGrabEarlyRemote = Instance.new("RemoteEvent")
				endGrabEarlyRemote.Name = "EndGrabEarly"
				endGrabEarlyRemote.Parent = ge
			end)
		end

		local function grabPulse(part)
			if not (part and part.Parent and part:IsA("BasePart")) then
				return
			end
			local _, hrp = getChar2()
			if not hrp then
				return
			end
			pcall(function()
				SetNetworkOwner:FireServer(part, hrp.CFrame * CFrame.new(0, 1.593, 0))
			end)
		end

		local function releaseOwner(part)
			pcall(function()
				DestroyGrabLine:FireServer(part)
			end)
		end

		-- GrabParts watcher for the new Grabs dropdown; independent from Tesma's existing grab code
		track(Workspace.ChildAdded:Connect(function(child)
			if unloaded or not grabOn then
				return
			end
			if child.Name ~= "GrabParts" then
				return
			end
			task.spawn(function()
				local dragPart = child:WaitForChild("DragPart", 0.5)
				local grabPart = child:WaitForChild("GrabPart", 0.5)
				local weld = grabPart and grabPart:WaitForChild("WeldConstraint", 0.5)
				local part1 = weld and weld.Part1
				if not (part1 and part1:IsA("BasePart")) then
					return
				end
				local parent2 = part1.Parent and Players:FindFirstChild(part1.Parent.Name)
				local map = Workspace:FindFirstChild("Map")

				if sharedGrabs.Kill and parent2 then
					task.spawn(function()
						task.wait()
						if child.Parent then
							child:Destroy()
						end
						doKill(parent2)
					end)
				end

				if sharedGrabs.Void and parent2 then
					task.spawn(function()
						task.wait()
						if child.Parent then
							child:Destroy()
						end
						doVoid(parent2)
					end)
				end

				if sharedGrabs.Invisible then
					task.spawn(function()
						pcall(function()
							CreateGrabLine:FireServer()
						end)
					end)
				end

				if sharedGrabs["Teleport to Spawn"] then
					task.spawn(function()
						task.wait()
						if child.Parent then
							child:Destroy()
						end
						pcall(function()
							part1.CFrame = CFrame.new(0, 100, 0)
							part1.AssemblyLinearVelocity = Vector3.new()
						end)
					end)
				end

				if sharedGrabs.Noclip then
					task.spawn(function()
						if (map and part1:IsDescendantOf(map)) or part1.Parent == Workspace then
							return
						end
						local parent3 = part1.Parent
						local touched = {}
						for _, c2 in ipairs(parent3:GetChildren()) do
							if c2:IsA("BasePart") and c2.CanCollide then
								touched[#touched + 1] = c2
							end
						end
						while task.wait(0.25) and child.Parent and not unloaded do
							for _, c2 in ipairs(parent3:GetDescendants()) do
								if c2:IsA("BasePart") then
									c2.CanCollide = false
								end
							end
						end
						for _, c2 in ipairs(touched) do
							if c2.Parent then
								c2.CanCollide = true
							end
						end
					end)
				end

				if sharedGrabs.Infinite then
					task.spawn(function()
						if map and part1:IsDescendantOf(map) then
							return
						end
						disableEndGrabEarly()
						while part1 and part1.Parent and child.Parent and not unloaded do
							grabPulse(part1)
							RunService.Heartbeat:Wait()
						end
						releaseOwner(part1)
					end)
				end

				if sharedGrabs.Kick and parent2 then
					task.spawn(function()
						disableEndGrabEarly()
						while part1 and part1.Parent and child.Parent and not unloaded do
							grabPulse(part1)
							task.wait()
							releaseOwner(part1)
							task.wait()
							task.wait()
						end
						releaseOwner(part1)
					end)
				end

				if sharedGrabs.Massless then
					task.spawn(function()
						local d2 = child:FindFirstChild("DragPart")
						local d1 = child:FindFirstChild("DragPart1")
						pcall(function()
							if d2 then
								d2.AlignOrientation.MaxTorque = math.huge
								d2.AlignOrientation.Responsiveness = 200
								d2.AlignPosition.MaxForce = math.huge
								d2.AlignPosition.Responsiveness = 200
							end
							if d1 then
								d1.AlignOrientation.MaxTorque = math.huge
								d1.AlignOrientation.Responsiveness = 200
								d1.AlignPosition.MaxForce = math.huge
								d1.AlignPosition.Responsiveness = 200
							end
						end)
					end)
				end

				if sharedGrabs.Ragdoll and part1.Parent and part1.Parent:FindFirstChildOfClass("Humanoid") then
					task.spawn(function()
						while part1 and part1.Parent and child.Parent and not unloaded and task.wait() do
							pcall(function()
								RagdollRemote:FireServer(part1, 0.35)
							end)
						end
					end)
				end

				if sharedGrabs.Unstick and part1.Parent and part1.Parent:FindFirstChildOfClass("Humanoid") then
					task.spawn(function()
						while part1 and part1.Parent and child.Parent and not unloaded and task.wait() do
							pcall(function()
								for _, d in ipairs(part1:GetConnectedParts()) do
									if d.Name == "StickyPart" then
										for _, t in ipairs(d:GetChildren()) do
											if t:IsA("TouchInterest") then
												t:Destroy()
											end
										end
									end
								end
							end)
						end
					end)
				end

				if grabPart and grabPart:FindFirstChild("GrabAttach") and sharedGrabs.Spin and part1.Parent ~= Workspace and not (map and part1:IsDescendantOf(map)) then
					task.spawn(function()
						while part1 and part1.Parent and child.Parent and not unloaded and task.wait() do
							grabPart.RotVelocity = Vector3.new(50, 50, 50)
						end
					end)
				end

				if grabPart and grabPart:FindFirstChild("GrabAttach") and sharedGrabs.Fling and part1.Parent ~= Workspace and not (map and part1:IsDescendantOf(map)) then
					task.spawn(function()
						while part1 and part1.Parent and child.Parent and not unloaded and task.wait() do
							grabPart.RotVelocity = Vector3.new(1500, 1500, 1500)
						end
					end)
				end
			end)
		end))

		GRAB:AddDropdown("GrabsDropdown", {
			Values = {
				"Invisible", "Kill", "Void", "Kick", "Spin", "Fling",
				"Teleport to Spawn", "Unstick", "Ragdoll", "Massless", "Infinite", "Noclip",
			},
			ValueImages = {
				["Invisible"] = "ghost", ["Kill"] = "skull", ["Void"] = "eye-off",
				["Kick"] = "footprints", ["Spin"] = "rotate-cw", ["Fling"] = "tornado",
				["Teleport to Spawn"] = "waypoints", ["Unstick"] = "unlink",
				["Ragdoll"] = "person-standing", ["Massless"] = "feather",
				["Infinite"] = "infinity", ["Noclip"] = "circle-off",
			},
			Multi = true,
			AllowNull = true,
			Searchable = true,
			Text = "Grabs",
			Tooltip = "What will you do to the things that you grab with a line",
			Callback = function(grabs)
				sharedGrabs = grabs
			end,
		})

		GRAB:AddToggle("ToggleGrabs", {
			Text = "Toggle Grabs",
			Default = false,
			Callback = function(v)
				grabOn = v
			end,
		})

		local grabsDep = GRAB:AddDependencyBox()
		grabsDep:SetupDependencies({ { Options.GrabsDropdown, "Unstick" } })
		grabsDep:AddDivider()
		grabsDep:AddDropdown("UnstickGrabDD", {
			Values = { "All Toys Near", "Only Sticked" },
			ValueImages = { ["All Toys Near"] = "toy-brick", ["Only Sticked"] = "unlink" },
			Default = 1,
			AllowNull = false,
			Multi = false,
			Searchable = true,
			Text = "Unstick Grab",
			Tooltip = "What toys to unstick from the player",
		})

		-- Server Lag tabbox (Lines / Packets / Lobotomy), full from Resonance
		local lagOn = false
		local packetLagOn = false
		local SLTB = Tabs.Main:AddRightTabbox("Server Lag", "gauge")
		local Lines = SLTB:AddTab("Lines", "spline")
		local Packets = SLTB:AddTab("Packets", "package")
		local Lobotomy = SLTB:AddTab("Lobotomy", "flask-conical")

		local lagLinesStrength = 11
		Lines:AddToggle("LineLagToggle", {
			Text = "Line-Lag Server",
			Default = false,
			Callback = function(v)
				lagOn = v
				if v then
					task.spawn(function()
						local spawnLocation = Workspace:FindFirstChild("SpawnLocation")
						while lagOn and not unloaded do
							task.wait()
							local num = -2 ^ (20 + lagLinesStrength)
							pcall(function()
								CreateGrabLine:FireServer(spawnLocation, CFrame.new(num, 0, num))
							end)
						end
					end)
				else
					task.spawn(function()
						task.wait(0.1)
						pcall(function()
							CreateGrabLine:FireServer()
						end)
					end)
				end
			end,
		}):AddKeyPicker("LineLagKey", {
			Text = "Line-Lag Server",
			Default = nil,
			Mode = "Toggle",
			NoUI = false,
			SyncToggleState = true,
		})

		Lines:AddSlider("LineLagSSlider", {
			Text = "Lag Strength",
			Default = 11,
			Min = 1,
			Max = 11,
			Rounding = 0,
			Compact = true,
			Callback = function(v)
				lagLinesStrength = v
			end,
		})

		Lines:AddDivider()

		Lines:AddToggle("CrazyLineToggle", {
			Text = "Crazy Line",
			Tooltip = "Spams lines on everybody on the server (you don't see it)",
			Default = false,
			Callback = function()
				task.spawn(function()
					while Toggles.CrazyLineToggle.Value and not unloaded do
						for _, plr in ipairs(Players:GetPlayers()) do
							if plr ~= LocalPlayer then
								local torso = select(1, getChar2(plr))
								torso = torso and torso:FindFirstChild("Torso")
								if torso then
									pcall(function()
										CreateGrabLine:FireServer(torso, CFrame.new())
									end)
									waitAtLeast(Options.SoftLagSlider.Value)
								end
							end
						end
						task.wait()
					end
				end)
			end,
		})

		Lines:AddSlider("SoftLagSlider", {
			Text = "Speed (seconds)",
			Default = 0.04,
			Min = 0,
			Max = 0.5,
			Rounding = 2,
			Compact = true,
		})

		Lines:AddButton({
			Text = "Off Server",
			Risky = true,
			Tooltip = "Tries to take the whole server down (extreme)",
			Func = function()
				pcall(function()
					local updTextures = RS:WaitForChild("DataEvents"):WaitForChild("UpdateTexturesChoice")
					updTextures:FireServer(string.rep("A", 5000000))
					local dataRemote = RS.DataEvents:WaitForChild("DataRemoteEvent")
					for _ = 1, 1000000 do
						dataRemote:FireServer()
					end
				end)
			end,
		})

		local packetPrefix = ""
		local packetSize = 0.35
		local packetDelay = 0.1
		local Packet = nil
		pcall(function()
			Packet = GrabEvents:WaitForChild("ExtendGrabLine", 2)
		end)

		Packets:AddToggle("PacketLagToggle", {
			Text = "Packet-Lag Server",
			Default = false,
			Risky = true,
			Tooltip = "Only use if you know what you're doing!",
			Callback = function(v)
				packetLagOn = v
				if not Packet then
					return
				end
				task.spawn(function()
					while packetLagOn and not unloaded do
						local n = #packetPrefix
						pcall(function()
							Packet:FireServer(packetPrefix .. string.rep("0", math.max(0, math.floor(packetSize * 1000000) - n)))
						end)
						waitAtLeast(packetDelay)
					end
				end)
			end,
		}):AddKeyPicker("PacketLagKey", {
			Text = "Packet-Lag Server",
			Default = nil,
			Mode = "Toggle",
			NoUI = false,
			Risky = true,
			SyncToggleState = true,
		})

		Packets:AddButton({
			Text = "Send One Packet",
			Risky = true,
			Tooltip = "Only use if you know what you're doing!",
			Func = function()
				if not Packet then
					return
				end
				local n = #packetPrefix
				pcall(function()
					Packet:FireServer(packetPrefix .. string.rep("0", math.max(0, math.floor(packetSize * 1000000) - n)))
				end)
			end,
		}):AddKeyPicker("OnePacketKey", { Text = "Packet Once", Default = nil, Mode = "Press", NoUI = true })

		Packets:AddDivider()

		Packets:AddSlider("PacketLagSlider", {
			Text = "Packet Size",
			Default = 0.35,
			Min = 0.05,
			Max = 9.8,
			Rounding = 2,
			Compact = true,
			Suffix = " MB",
			Callback = function(v)
				packetSize = v
			end,
		})

		Packets:AddSlider("PacketLagSlider2", {
			Text = "Sending Delay",
			Default = 0.1,
			Min = 0,
			Max = 5,
			Rounding = 2,
			Compact = true,
			Suffix = " seconds",
			Callback = function(v)
				packetDelay = v
			end,
		})

		Packets:AddInput("CustomPacketPrefix", {
			Text = "Custom Prefix",
			Tooltip = "If exploiters have a packet detector, this prefix will show up for them if the detector shows the text",
			ClearTextOnFocus = false,
			Callback = function(v)
				packetPrefix = tostring(v)
			end,
		})

		local loboStrength = 500 / 3
		local lobotomyBtn = nil
		lobotomyBtn = Lobotomy:AddButton({
			Text = "Break Server (Lobotomy)",
			Tooltip = "This requires GUCCI Anti-Grab to be on! Breaks the server's grabs, casinos, etc.",
			Func = function()
				if not (F.IsGucciAntiGrabOn and F.IsGucciAntiGrabOn()) then
					return
				end
				local _, hrp, hum = getChar2()
				if not hrp or not hum or hum.Health == 0 then
					return
				end
				lobotomyBtn:SetDisabled(true)
				if F.GucciAntiGrabToggle then
					pcall(function()
						F.GucciAntiGrabToggle:SetDisabled(true)
					end)
				end
				for i = 0, loboStrength * 45 do
					if i % 5 == 0 then
						task.wait()
					end
					pcall(function()
						RagdollRemote:FireServer(hrp, 0)
					end)
				end
				if F.GucciAntiGrabToggle then
					pcall(function()
						F.GucciAntiGrabToggle:SetDisabled(false)
						F.GucciAntiGrabToggle:SetValue(false)
					end)
				end
				pcall(function()
					hum.Sit = true
					task.wait(0.1)
					hum.Sit = false
				end)
				lobotomyBtn:SetDisabled(false)
			end,
		})

		Lobotomy:AddDivider()

		Lobotomy:AddSlider("LoboStrengthSl", {
			Text = "Length",
			Default = 500,
			Min = 450,
			Max = 1500,
			Rounding = 0,
			Compact = true,
			Callback = function(v)
				loboStrength = v / 3
			end,
		})
	end)
	if not okMain then
		warn("[Tesma] Grabs/Server Lag section failed to load: " .. tostring(errMain))
	end
end

---------------------------------------------------------------- Game Tweaks (Main; ported from Resonance, built before config autoload so it saves)
do
	local okGT, errGT = pcall(function()
		local GT = Tabs.Main:AddLeftTabbox("Game Tweaks", "sliders-horizontal")

		-- assumption: custom asset inputs accept a numeric asset id, "rbxassetid://<id>", or a roblox.com
		-- catalog/library link; arbitrary direct image/mp3 URLs are not downloaded (no network fetch of
		-- user-supplied links), unlike Resonance's own LoadCustomAsset path.
		local function resolveAssetId(input)
			local s = tostring(input or ""):match("^%s*(.-)%s*$")
			if s == "" then
				return nil
			end
			local id = s:match("^%d+$") or s:match("^rbxassetid://(%d+)$")
			if not id then
				local lower = s:lower()
				if lower:find("roblox.com", 1, true) then
					id = lower:match("[?&]id=(%d+)") or lower:match("/asset/(%d+)") or lower:match("/library/(%d+)")
				end
			end
			if id then
				return "rbxassetid://" .. id
			end
			return nil
		end

		------------------------------------------------------------------
		do -- Line Texture
			local LineT = GT:AddTab(nil, "spline")

			local lineTypeNames = {}
			for name in pairs(sharedState.LineTypes) do
				table.insert(lineTypeNames, name)
			end
			table.sort(lineTypeNames)

			local gtCustomLine = nil
			local gtEnableCL = false
			local gtBeamConn = nil

			LineT:AddDropdown("CustomLineDropdown", {
				Values = lineTypeNames,
				Multi = false,
				Default = table.find(lineTypeNames, "Chain 2") or 1,
				Searchable = true,
				Text = "Line Texture",
				Callback = function(v)
					gtCustomLine = v
				end,
			})

			LineT:AddToggle("EnableCL", {
				Text = "Toggle Custom Line",
				Default = false,
				Callback = function(v)
					gtEnableCL = v
					if v and not gtBeamConn then
						gtBeamConn = track(Workspace.DescendantAdded:Connect(function(inst)
							if gtEnableCL and gtCustomLine and inst.Name == "GrabBeam" and inst:IsA("Beam") then
								local assetId = sharedState.LineTypes[gtCustomLine]
								if assetId then
									inst.Texture = assetId
								end
							end
						end))
					end
				end,
			})

			LineT:AddDivider()

			local goiLabel = nil
			LineT:AddToggle("GObjectInfo", {
				Text = "Grabbed Object Information",
				Default = false,
				Tooltip = "Shows info about what you're currently grabbing",
				Callback = function(v)
					if v and not goiLabel then
						goiLabel = LineT:AddLabel("Not holding anything")
					end
					if goiLabel then
						goiLabel:SetVisible(v)
					end
				end,
			})

			task.spawn(function()
				while true do
					task.wait(0.25)
					if unloaded then
						return
					end
					if goiLabel and Toggles.GObjectInfo and Toggles.GObjectInfo.Value then
						local grabbed = getGrabbed()
						if grabbed and grabbed.Parent then
							local model = grabbed:FindFirstAncestorOfClass("Model")
							local ownerPlr = model and Players:GetPlayerFromCharacter(model)
							if ownerPlr then
								goiLabel:SetText(("Holding: %s (@%s)"):format(ownerPlr.DisplayName, ownerPlr.Name))
							else
								goiLabel:SetText("Holding: " .. grabbed.Name)
							end
						else
							goiLabel:SetText("Not holding anything")
						end
					end
				end
			end)
		end

		------------------------------------------------------------------
		do -- Custom Crosshair (separate from the existing Fosfor-Visuals crosshair)
			local CrossT = GT:AddTab(nil, "crosshair")

			local crosshairGui, crosshairImg
			local crosshairImageId = nil

			local function updateCustomCrosshair()
				local enabled = Toggles.RSCustomCrosshair and Toggles.RSCustomCrosshair.Value
				if not enabled then
					if crosshairGui then
						crosshairGui.Enabled = false
					end
					return
				end
				if not crosshairGui then
					crosshairGui = Instance.new("ScreenGui")
					crosshairGui.Name = "TesmaRSCrosshair"
					crosshairGui.IgnoreGuiInset = true
					crosshairGui.ResetOnSpawn = false
					crosshairGui.DisplayOrder = 100
					crosshairImg = Instance.new("ImageLabel")
					crosshairImg.Name = "Crosshair"
					crosshairImg.AnchorPoint = Vector2.new(0.5, 0.5)
					crosshairImg.Position = UDim2.fromScale(0.5, 0.5)
					crosshairImg.BackgroundTransparency = 1
					crosshairImg.BorderSizePixel = 0
					crosshairImg.ScaleType = Enum.ScaleType.Fit
					crosshairImg.Image = "rbxasset://textures/ui/Cursors/KeyboardMouse/ArrowFarCursor.png"
					crosshairImg.Parent = crosshairGui
					crosshairGui.Parent = CoreGui
				end
				crosshairGui.Enabled = true
				if crosshairImageId then
					crosshairImg.Image = crosshairImageId
				end
				crosshairImg.ImageColor3 = configValues.CustomCrosshairColor or Color3.new(1, 1, 1)
				local size = configValues.CustomCrosshairSize or 32
				crosshairImg.Size = UDim2.fromOffset(size, size)
			end

			F.gtCrosshairCleanup = function()
				if crosshairGui then
					pcall(function()
						crosshairGui:Destroy()
					end)
					crosshairGui = nil
				end
			end

			CrossT:AddToggle("RSCustomCrosshair", {
				Text = "Custom Crosshair",
				Default = false,
				Callback = function()
					updateCustomCrosshair()
				end,
			}):AddColorPicker("CustomCrosshairColor", {
				Default = Color3.new(1, 1, 1),
				Title = "Crosshair Color",
				Callback = function(v)
					configValues.CustomCrosshairColor = v
					updateCustomCrosshair()
				end,
			})

			CrossT:AddInput("CustomCrosshairImage", {
				Text = "Image Link/ID",
				ClearTextOnFocus = false,
				Callback = function(v)
					crosshairImageId = resolveAssetId(v)
					updateCustomCrosshair()
				end,
			})

			CrossT:AddSlider("CustomCrosshairSize", {
				Text = "Crosshair Size",
				Default = configValues.CustomCrosshairSize or 32,
				Min = 8,
				Max = 128,
				Rounding = 0,
				Suffix = " px",
				Compact = true,
				Callback = function(v)
					configValues.CustomCrosshairSize = v
					updateCustomCrosshair()
				end,
			})
		end

		------------------------------------------------------------------
		do -- Blackhole customization
			local BHT = GT:AddTab(nil, "orbit")

			local blackholeSoundId = nil
			local blackholeImageId = nil

			local function forEachBlackHole(fn)
				for _, inst in ipairs(Workspace:GetChildren()) do
					if inst.Name == "BlackHoleKick" or inst.Name == "StayedBH" then
						fn(inst)
					end
				end
			end

			local function applyBlackHoleImage()
				local useImg = Toggles.EnableCBH and Toggles.EnableCBH.Value and blackholeImageId
				local useColor = configValues.CustomBHColor or Color3.new(1, 1, 1)
				forEachBlackHole(function(inst)
					local hole = inst:FindFirstChild("Hole")
					local bb = hole and hole:FindFirstChild("BillboardGui")
					local large = bb and bb:FindFirstChild("Large")
					local small = bb and bb:FindFirstChild("Small")
					if hole and large and large:IsA("ImageLabel") then
						large.Image = useImg or "rbxassetid://9920612764"
						large.ImageColor3 = useColor
						if small and small:IsA("ImageLabel") then
							small.ImageColor3 = useColor
						end
						hole.Transparency = useImg and 1 or 0
						if bb then
							bb.Visible = not useImg
						end
					end
				end)
			end

			-- "staying" can't intercept the server's own despawn of a replicated blackhole; as a best-effort
			-- stand-in we freeze a visual clone in place for a few seconds after the real one is removed,
			-- so it doesn't just vanish the instant it would normally despawn.
			local bhStayConn = track(Workspace.ChildRemoved:Connect(function(inst)
				if not (Toggles.EnableBHStaying and Toggles.EnableBHStaying.Value) then
					return
				end
				if inst.Name ~= "BlackHoleKick" and inst.Name ~= "StayedBH" then
					return
				end
				local ok, clone = pcall(function()
					return inst:Clone()
				end)
				if ok and clone then
					for _, d in ipairs(clone:GetDescendants()) do
						if d:IsA("BasePart") then
							d.Anchored = true
							d.CanCollide = false
						end
					end
					clone.Parent = Workspace
					task.delay(8, function()
						pcall(function()
							clone:Destroy()
						end)
					end)
				end
			end))

			BHT:AddDivider("Blackhole Sound")

			BHT:AddInput("BlackholeSoundLink", {
				Text = "Sound ID/MP3 Link",
				ClearTextOnFocus = false,
				Callback = function(v)
					blackholeSoundId = resolveAssetId(v)
				end,
			})

			BHT:AddToggle("EnableCBHS", {
				Text = "Toggle Custom Sound",
				Default = false,
				Callback = function(v)
					if v and blackholeSoundId then
						forEachBlackHole(function(inst)
							local hole = inst:FindFirstChild("Hole")
							local snd = hole and hole:FindFirstChildOfClass("Sound")
							if snd then
								snd.SoundId = blackholeSoundId
							end
						end)
					end
				end,
			})

			BHT:AddDivider("Blackhole Image")

			BHT:AddInput("BlackholeLink", {
				Text = "Image Link/ID",
				ClearTextOnFocus = false,
				Callback = function(v)
					blackholeImageId = resolveAssetId(v)
					applyBlackHoleImage()
				end,
			})

			BHT:AddToggle("EnableCBH", {
				Text = "Toggle Custom Image",
				Default = false,
				Callback = function()
					applyBlackHoleImage()
				end,
			})

			BHT:AddDivider("Misc")

			BHT:AddLabel("Blackhole Color"):AddColorPicker("BHColorPicker", {
				Default = Color3.new(1, 1, 1),
				Title = "Blackhole Color",
				Callback = function(v)
					configValues.CustomBHColor = v
					applyBlackHoleImage()
				end,
			})

			BHT:AddToggle("EnableBHStaying", {
				Text = "Toggle Blackhole Staying",
				Default = false,
				Tooltip = "Keeps a frozen copy of blackholes around for a few seconds after they'd normally disappear",
			})
		end

		------------------------------------------------------------------
		do -- Mute Sounds
			local MuteT = GT:AddTab(nil, "volume-2")

			local muteOriginal = setmetatable({}, { __mode = "k" })
			local muteDescConn = nil

			local muteCategories = {
				{
					"MuteAmbience",
					"Mute Ambience",
					function(s)
						local map = Workspace:FindFirstChild("Map")
						local mapNoises = map and map:FindFirstChild("MapNoises")
						return mapNoises ~= nil and s:IsDescendantOf(mapNoises)
					end,
				},
				{
					"MuteBoomboxes",
					"Mute Boomboxes & Jukeboxes",
					function(s)
						return s.Name ~= "SineWave" and s.Parent ~= nil and s.Parent.Name == "Speaker"
					end,
				},
				{
					"MuteScreams",
					"Mute Screams",
					function(s)
						return s.Name == "Scream" and s.Parent ~= nil and s.Parent.Name == "HumanoidRootPart"
					end,
					true,
				},
				{
					"MuteExplosions",
					"Mute Explosions",
					function(s)
						local p = s.Parent
						return p ~= nil and p:IsA("BasePart") and p.Name == "Part" and p.Parent == Workspace
					end,
				},
				{
					"MuteSoundwaves",
					"Mute Soundwaves",
					function(s)
						return s.Name == "SineWave"
					end,
					true,
				},
				{
					"MuteRhythmMakers",
					"Mute Rhythm Makers",
					function(s)
						return s.Name:lower():match("^sound[1-8]$") ~= nil
					end,
					true,
				},
				{
					"MuteInstruments",
					"Mute Instruments",
					function(s)
						return s.Parent ~= nil and s.Parent.Name == "MusicPart"
					end,
					true,
				},
			}

			local function matchedMuteRule(snd)
				for _, rule in ipairs(muteCategories) do
					local t = Toggles[rule[1]]
					if t and t.Value and rule[3](snd) then
						return rule
					end
				end
				return nil
			end

			local function applyMute(snd)
				if not snd:IsA("Sound") then
					return
				end
				local rule = matchedMuteRule(snd)
				local saved = muteOriginal[snd]
				if rule then
					if not saved then
						saved = { Volume = snd.Volume }
						muteOriginal[snd] = saved
						if rule[4] then
							saved.Conn = snd:GetPropertyChangedSignal("Volume"):Connect(function()
								if matchedMuteRule(snd) and snd.Volume ~= 0 then
									snd.Volume = 0
								end
							end)
						end
					end
					snd.Volume = 0
				elseif saved then
					muteOriginal[snd] = nil
					if saved.Conn then
						saved.Conn:Disconnect()
					end
					if snd.Parent then
						snd.Volume = saved.Volume
					end
				end
			end

			local function refreshMuteConnection()
				local anyOn = false
				for _, rule in ipairs(muteCategories) do
					local t = Toggles[rule[1]]
					if t and t.Value then
						anyOn = true
						break
					end
				end
				if anyOn and not muteDescConn then
					muteDescConn = track(Workspace.DescendantAdded:Connect(applyMute))
					for _, d in ipairs(Workspace:GetDescendants()) do
						if d:IsA("Sound") then
							applyMute(d)
						end
					end
				elseif not anyOn and muteDescConn then
					muteDescConn:Disconnect()
					muteDescConn = nil
				end
			end

			F.gtMuteCleanup = function()
				if muteDescConn then
					muteDescConn:Disconnect()
					muteDescConn = nil
				end
				for snd, saved in pairs(muteOriginal) do
					if saved.Conn then
						pcall(function()
							saved.Conn:Disconnect()
						end)
					end
					if snd.Parent then
						pcall(function()
							snd.Volume = saved.Volume
						end)
					end
				end
				table.clear(muteOriginal)
			end

			for _, rule in ipairs(muteCategories) do
				MuteT:AddToggle(rule[1], {
					Text = rule[2],
					Default = false,
					Callback = function()
						refreshMuteConnection()
					end,
				})
			end
		end
	end)
	if not okGT then
		warn("[Tesma] Game Tweaks section failed to load: " .. tostring(errGT))
	end
end

---------------------------------------------------------------- Presets (full Auto-Click tab from Resonance, renamed; new top-level tab, built before config autoload so it saves)
do
	local okPresets, errPresets = pcall(function()
		Tabs.Presets = Window:AddTab({ Name = "Presets", Description = "Pose other players into custom figures", Icon = "mouse-pointer-click" })

		local unloaded = false
		F.presetsCleanup = function()
			unloaded = true
		end

		local limbPartNames = { "Torso", "Right Leg", "Left Leg", "Right Arm", "Left Arm", "Head" }
		local acSelected = {} -- [Player] = true
		local acCache = setmetatable({}, { __mode = "k" }) -- [Player] = state table

		local function getChar(plr)
			plr = plr or LocalPlayer
			local c = plr and plr.Character
			local hrp = c and c:FindFirstChild("HumanoidRootPart")
			local hum = c and c:FindFirstChildOfClass("Humanoid")
			return c, hrp, hum
		end

		local function releaseTarget(plr)
			local st = acCache[plr]
			acCache[plr] = nil
			if not st then
				return
			end
			if st.TransparencyConn then
				st.TransparencyConn:Disconnect()
			end
			for part, v in pairs(st.Transparency) do
				if part.Parent then
					pcall(function()
						part.LocalTransparencyModifier = v
					end)
				end
			end
			if st.BodyPosition then
				pcall(function()
					st.BodyPosition:Destroy()
				end)
			end
			for _, g in pairs(st.Gyros) do
				pcall(function()
					g:Destroy()
				end)
			end
			local char = st.Character
			if char then
				for _, name in ipairs(limbPartNames) do
					local p = char:FindFirstChild(name)
					if p then
						local bsc = p:FindFirstChild("BallSocketConstraint")
						if bsc then
							bsc.LimitsEnabled = true
							bsc.TwistLimitsEnabled = true
						end
					end
				end
			end
		end

		-- shared pose capture/apply, used both by per-target "Independent Target Poses" and by the
		-- named Presets library; shape matches sharedState.AutoClickerPoses (Rotation triples + BodyPos)
		-- plus an optional LimbOffset table that only the per-target editor uses.
		local function capturePose()
			local pose = { Rotation = {}, LimbOffset = {} }
			for _, name in ipairs(limbPartNames) do
				local r = sharedState.ACRotation[name] or Vector3.new()
				pose.Rotation[name] = { r.X, r.Y, r.Z }
				if name ~= "Torso" then
					local o = sharedState.ACOffset[name] or Vector3.new()
					pose.LimbOffset[name] = { o.X, o.Y, o.Z }
				end
			end
			local off = configValues.AutoClickerOffset
			pose.BodyPos = { off.X, off.Y, off.Z }
			return pose
		end

		local function applyPose(pose)
			if not pose then
				return
			end
			for _, name in ipairs(limbPartNames) do
				local r = pose.Rotation and pose.Rotation[name] or pose[name]
				if r then
					sharedState.ACRotation[name] = Vector3.new(r[1], r[2], r[3])
					if Options["ACRSecXO" .. name] then
						Options["ACRSecXO" .. name]:SetValue(r[1])
					end
					if Options["ACRSecYO" .. name] then
						Options["ACRSecYO" .. name]:SetValue(r[2])
					end
					if Options["ACRSecZO" .. name] then
						Options["ACRSecZO" .. name]:SetValue(r[3])
					end
				end
				if name ~= "Torso" then
					local o = pose.LimbOffset and pose.LimbOffset[name]
					if o then
						sharedState.ACOffset[name] = Vector3.new(o[1], o[2], o[3])
						if Options["ACOSecXO" .. name] then
							Options["ACOSecXO" .. name]:SetValue(o[1])
						end
						if Options["ACOSecYO" .. name] then
							Options["ACOSecYO" .. name]:SetValue(o[2])
						end
						if Options["ACOSecZO" .. name] then
							Options["ACOSecZO" .. name]:SetValue(o[3])
						end
					end
				end
			end
			if pose.BodyPos then
				configValues.AutoClickerOffset = CFrame.new(pose.BodyPos[1], pose.BodyPos[2], pose.BodyPos[3])
				if Options.ACCSecXO then
					Options.ACCSecXO:SetValue(pose.BodyPos[1])
				end
				if Options.ACCSecYO then
					Options.ACCSecYO:SetValue(pose.BodyPos[2])
				end
				if Options.ACCSecZO then
					Options.ACCSecZO:SetValue(pose.BodyPos[3])
				end
			end
		end

		local function rotationFor(plr, name)
			if featureState.IndependentACPoses then
				local pose = sharedState.AutoClickerTargetPoses[plr.UserId]
				if pose and pose.Rotation and pose.Rotation[name] then
					local r = pose.Rotation[name]
					return Vector3.new(r[1], r[2], r[3])
				end
			end
			return sharedState.ACRotation[name] or Vector3.new()
		end

		local function limbOffsetFor(plr, name)
			if featureState.IndependentACPoses then
				local pose = sharedState.AutoClickerTargetPoses[plr.UserId]
				if pose and pose.LimbOffset and pose.LimbOffset[name] then
					local o = pose.LimbOffset[name]
					return Vector3.new(o[1], o[2], o[3])
				end
			end
			return sharedState.ACOffset[name] or Vector3.new()
		end

		local function bodyOffsetFor(plr)
			if featureState.IndependentACPoses then
				local pose = sharedState.AutoClickerTargetPoses[plr.UserId]
				if pose and pose.BodyPos then
					return Vector3.new(pose.BodyPos[1], pose.BodyPos[2], pose.BodyPos[3])
				end
			end
			local off = configValues.AutoClickerOffset
			return Vector3.new(off.X, off.Y, off.Z)
		end

		local function listSelectedNames()
			local names = {}
			for plr in pairs(acSelected) do
				if plr and plr.Parent then
					table.insert(names, plr.Name)
				end
			end
			table.sort(names, function(a, b)
				return a:lower() < b:lower()
			end)
			return names
		end

		local function listOtherPlayerNames()
			local names = {}
			for _, p in ipairs(Players:GetPlayers()) do
				if p ~= LocalPlayer then
					table.insert(names, p.Name)
				end
			end
			table.sort(names, function(a, b)
				return a:lower() < b:lower()
			end)
			return names
		end

		------------------------------------------------------------------
		do -- Target
			local TargetGB = Tabs.Presets:AddLeftGroupbox("Target", "user")

			TargetGB:AddDropdown("ACTargetDropdown", {
				Values = listOtherPlayerNames(),
				Multi = true,
				AllowNull = true,
				Searchable = true,
				Text = "Select players",
				Callback = function(sel)
					local set = {}
					for name, isSel in pairs(sel) do
						if isSel then
							local p = Players:FindFirstChild(name)
							if p then
								set[p] = true
							end
						end
					end
					acSelected = set
					if Options.ACPoseTarget then
						Options.ACPoseTarget:SetValues(listSelectedNames())
					end
				end,
			})

			track(Players.PlayerAdded:Connect(function()
				if Options.ACTargetDropdown then
					Options.ACTargetDropdown:SetValues(listOtherPlayerNames())
				end
			end))
			track(Players.PlayerRemoving:Connect(function(p)
				acSelected[p] = nil
				acCache[p] = nil
				if Options.ACTargetDropdown then
					Options.ACTargetDropdown:SetValues(listOtherPlayerNames())
				end
				if Options.ACPoseTarget then
					Options.ACPoseTarget:SetValues(listSelectedNames())
				end
			end))
		end

		------------------------------------------------------------------
		local currentEditTarget = nil -- Player currently shown in the Offset/Rotation sliders, when Independent is on

		do -- Pose Setup
			local Config = Tabs.Presets:AddLeftGroupbox("Pose Setup", "settings")

			Config:AddToggle("AutoClicker", {
				Text = "Enabled",
				Default = false,
			})

			Config:AddToggle("IndependentACPoses", {
				Text = "Independent Target Poses",
				Default = false,
				Tooltip = "Keeps separate position and limb settings for every selected target",
				Callback = function(v)
					if v then
						featureState.IndependentACPoses = true
						if Options.ACPoseTarget then
							Options.ACPoseTarget:SetValues(listSelectedNames())
						end
					else
						if currentEditTarget then
							sharedState.AutoClickerTargetPoses[currentEditTarget.UserId] = capturePose()
							currentEditTarget = nil
						end
						featureState.IndependentACPoses = false
					end
				end,
			})

			local indepDep = Config:AddDependencyBox()
			indepDep:SetupDependencies({ { Toggles.IndependentACPoses, true } })

			indepDep:AddDropdown("ACPoseTarget", {
				Values = {},
				Default = nil,
				Multi = false,
				AllowNull = true,
				Searchable = true,
				Text = "Edit Target Pose",
				Callback = function(name)
					if currentEditTarget then
						sharedState.AutoClickerTargetPoses[currentEditTarget.UserId] = capturePose()
					end
					local plr = name and Players:FindFirstChild(name) or nil
					currentEditTarget = plr
					if plr then
						local pose = sharedState.AutoClickerTargetPoses[plr.UserId]
						if pose then
							applyPose(pose)
						end
					end
				end,
			})

			Config:AddToggle("CustomACPoseCenter", {
				Text = "Custom Pose Center",
				Default = false,
				Tooltip = "Centers every target pose around the selected player instead of you",
				Callback = function(v)
					featureState.CustomACPoseCenter = v
				end,
			})

			local centerDep = Config:AddDependencyBox()
			centerDep:SetupDependencies({ { Toggles.CustomACPoseCenter, true } })

			centerDep:AddDropdown("ACPoseCenter", {
				Values = listOtherPlayerNames(),
				Default = nil,
				Multi = false,
				AllowNull = true,
				Searchable = true,
				Text = "Pose Center",
				Callback = function(name)
					configValues.SelectedACPoseCenter = name and Players:FindFirstChild(name) or nil
				end,
			})

			track(Players.PlayerAdded:Connect(function()
				if Options.ACPoseCenter then
					Options.ACPoseCenter:SetValues(listOtherPlayerNames())
				end
			end))

			Config:AddDivider("Position")

			Config:AddSlider("ACCSecXO", {
				Text = "X Offset",
				Default = 0,
				Min = -10,
				Max = 10,
				Compact = true,
				Rounding = 1,
				Callback = function(v)
					local off = configValues.AutoClickerOffset
					configValues.AutoClickerOffset = CFrame.new(v, off.Y, off.Z)
				end,
			})

			Config:AddSlider("ACCSecYO", {
				Text = "Y Offset",
				Default = 0,
				Min = -5,
				Max = 20,
				Compact = true,
				Rounding = 1,
				Callback = function(v)
					local off = configValues.AutoClickerOffset
					configValues.AutoClickerOffset = CFrame.new(off.X, v, off.Z)
				end,
			})

			Config:AddSlider("ACCSecZO", {
				Text = "Z Offset",
				Default = -5,
				Min = -10,
				Max = 10,
				Compact = true,
				Rounding = 1,
				Callback = function(v)
					local off = configValues.AutoClickerOffset
					configValues.AutoClickerOffset = CFrame.new(off.X, off.Y, v)
				end,
			})

			Config:AddDivider("Movement")

			Config:AddSlider("ACLimbDampingS", {
				Text = "Limb Damping",
				Default = 500,
				Min = 50,
				Max = 2000,
				Rounding = 0,
				Compact = true,
				Tooltip = "How softly the limbs react to rotation changes",
				Callback = function(v)
					configValues.ACLimbDamping = v
				end,
			})

			Config:AddSlider("ACBodyDampingS", {
				Text = "Body Damping",
				Default = 850,
				Min = 50,
				Max = 2000,
				Rounding = 0,
				Compact = true,
				Tooltip = "How softly the figures react to position changes",
				Callback = function(v)
					configValues.ACBodyDamping = v
				end,
			})

			Config:AddToggle("HoldACPosition", {
				Text = "Hold Position",
				Default = false,
				Tooltip = "Freezes the figures in place instead of following you around",
				Callback = function(v)
					featureState.HoldACPosition = v
				end,
			})

			Config:AddSlider("ACCharacterTransparency", {
				Text = "Targets Transparency",
				Default = 0,
				Min = 0,
				Max = 1,
				Rounding = 2,
				Compact = true,
				Callback = function(v)
					configValues.AutoClickerTransparency = v
				end,
			})
		end

		------------------------------------------------------------------
		do -- Offset / Rotation tabbox
			local OffRot = Tabs.Presets:AddRightTabbox()
			local Offset = OffRot:AddTab("Offset", "move-diagonal")
			local Rotation = OffRot:AddTab("Rotation", "refresh-cw")

			Rotation:AddButton({
				Text = "Copy Your Limb Rotations",
				Icon = "refresh-cw",
				Func = function()
					local char, hrp, hum = getChar(LocalPlayer)
					local torso = char and char:FindFirstChild("Torso")
					if not (hrp and hum and hum.Health > 0 and torso) then
						return
					end
					for _, name in ipairs({ "Head", "Right Arm", "Left Arm", "Right Leg", "Left Leg" }) do
						local part = char:FindFirstChild(name)
						if part then
							local relCFrame = torso.CFrame:ToObjectSpace(part.CFrame)
							local relX, relY, relZ = relCFrame:ToOrientation()
							local rot = Vector3.new(math.deg(relX), math.deg(relY), math.deg(relZ))
							sharedState.ACRotation[name] = rot
							if Options["ACRSecXO" .. name] then
								Options["ACRSecXO" .. name]:SetValue(rot.X)
							end
							if Options["ACRSecYO" .. name] then
								Options["ACRSecYO" .. name]:SetValue(rot.Y)
							end
							if Options["ACRSecZO" .. name] then
								Options["ACRSecZO" .. name]:SetValue(rot.Z)
							end
						end
					end
				end,
			})

			Offset:AddDropdown("ACLimbO", {
				Values = { "Head", "Right Leg", "Right Arm", "Left Leg", "Left Arm" },
				ValueImages = {
					["Head"] = "circle",
					["Right Leg"] = "footprints",
					["Right Arm"] = "hand",
					["Left Leg"] = "footprints",
					["Left Arm"] = "hand",
				},
				Default = 1,
				Multi = false,
				Searchable = true,
				Text = "Select limb",
			})

			Rotation:AddDropdown("ACLimbR", {
				Values = { "Head", "Torso", "Right Leg", "Right Arm", "Left Leg", "Left Arm" },
				ValueImages = {
					["Head"] = "circle",
					["Torso"] = "square",
					["Right Leg"] = "footprints",
					["Right Arm"] = "hand",
					["Left Leg"] = "footprints",
					["Left Arm"] = "hand",
				},
				Default = 1,
				Multi = false,
				Searchable = true,
				Text = "Select limb",
			})

			for _, limb in ipairs({ "Head", "Torso", "Right Leg", "Right Arm", "Left Leg", "Left Arm" }) do
				local rotDep = Rotation:AddDependencyBox()
				rotDep:SetupDependencies({ { Options.ACLimbR, limb } })

				rotDep:AddSlider("ACRSecXO" .. limb, {
					Text = "X Rotation",
					Default = 0,
					Min = -180,
					Max = 180,
					Compact = true,
					Rounding = 1,
					Callback = function(v)
						local r = sharedState.ACRotation[limb] or Vector3.new()
						sharedState.ACRotation[limb] = Vector3.new(v, r.Y, r.Z)
					end,
				})

				rotDep:AddSlider("ACRSecYO" .. limb, {
					Text = "Y Rotation",
					Default = 0,
					Min = -180,
					Max = 180,
					Compact = true,
					Rounding = 1,
					Callback = function(v)
						local r = sharedState.ACRotation[limb] or Vector3.new()
						sharedState.ACRotation[limb] = Vector3.new(r.X, v, r.Z)
					end,
				})

				rotDep:AddSlider("ACRSecZO" .. limb, {
					Text = "Z Rotation",
					Default = 0,
					Min = -180,
					Max = 180,
					Compact = true,
					Rounding = 1,
					Callback = function(v)
						local r = sharedState.ACRotation[limb] or Vector3.new()
						sharedState.ACRotation[limb] = Vector3.new(r.X, r.Y, v)
					end,
				})

				if limb ~= "Torso" then
					local offDep = Offset:AddDependencyBox()
					offDep:SetupDependencies({ { Options.ACLimbO, limb } })

					local defaultOff = sharedState.ACOffset[limb] or Vector3.new()

					offDep:AddSlider("ACOSecXO" .. limb, {
						Text = "X Offset",
						Default = defaultOff.X,
						Min = -5,
						Max = 5,
						Compact = true,
						Rounding = 1,
						Callback = function(v)
							local o = sharedState.ACOffset[limb] or Vector3.new()
							sharedState.ACOffset[limb] = Vector3.new(v, o.Y, o.Z)
						end,
					})

					offDep:AddSlider("ACOSecYO" .. limb, {
						Text = "Y Offset",
						Default = defaultOff.Y,
						Min = -5,
						Max = 5,
						Compact = true,
						Rounding = 1,
						Callback = function(v)
							local o = sharedState.ACOffset[limb] or Vector3.new()
							sharedState.ACOffset[limb] = Vector3.new(o.X, v, o.Z)
						end,
					})

					offDep:AddSlider("ACOSecZO" .. limb, {
						Text = "Z Offset",
						Default = defaultOff.Z,
						Min = -5,
						Max = 5,
						Compact = true,
						Rounding = 1,
						Callback = function(v)
							local o = sharedState.ACOffset[limb] or Vector3.new()
							sharedState.ACOffset[limb] = Vector3.new(o.X, o.Y, v)
						end,
					})
				end
			end
		end

		------------------------------------------------------------------
		do -- Presets (named saved poses)
			local PresetsGB = Tabs.Presets:AddRightGroupbox("Presets", "settings-2")

			local function presetNames()
				local names = {}
				for name in pairs(sharedState.AutoClickerPoses) do
					table.insert(names, name)
				end
				table.sort(names, function(a, b)
					return a:lower() < b:lower()
				end)
				return names
			end

			local applyingPresetsData = false
			local function persistPresets()
				if applyingPresetsData then
					return
				end
				local ok, json = pcall(function()
					return game:GetService("HttpService"):JSONEncode(sharedState.AutoClickerPoses)
				end)
				if ok and Options.ACPresetsData then
					applyingPresetsData = true
					Options.ACPresetsData:SetValue(json)
					applyingPresetsData = false
				end
			end

			PresetsGB:AddDropdown("ACPresetsDropdown", {
				Values = presetNames(),
				Default = 1,
				Multi = false,
				Searchable = true,
				Text = "Saved Poses",
			})

			PresetsGB:AddButton({
				Text = "Load",
				Func = function()
					local sel = Options.ACPresetsDropdown and Options.ACPresetsDropdown.Value
					if sel and sharedState.AutoClickerPoses[sel] then
						applyPose(sharedState.AutoClickerPoses[sel])
					end
				end,
			})

			PresetsGB:AddInput("ACPresetName", {
				Text = "Preset Name",
				Default = "",
				ClearTextOnFocus = false,
			})

			PresetsGB:AddButton({
				Text = "Save As New",
				Func = function()
					local name = Options.ACPresetName and Options.ACPresetName.Value
					name = name and tostring(name):match("^%s*(.-)%s*$")
					if not name or name == "" then
						return
					end
					sharedState.AutoClickerPoses[name] = capturePose()
					if Options.ACPresetsDropdown then
						Options.ACPresetsDropdown:SetValues(presetNames())
						Options.ACPresetsDropdown:SetValue(name)
					end
					persistPresets()
				end,
			}):AddButton({
				Text = "Delete Selected",
				Func = function()
					local sel = Options.ACPresetsDropdown and Options.ACPresetsDropdown.Value
					if sel and sharedState.AutoClickerPoses[sel] then
						sharedState.AutoClickerPoses[sel] = nil
						if Options.ACPresetsDropdown then
							Options.ACPresetsDropdown:SetValues(presetNames())
						end
						persistPresets()
					end
				end,
			})

			PresetsGB:AddDivider()

			PresetsGB:AddInput("ACPresetsData", {
				Text = "Saved Poses Data (auto)",
				Default = "{}",
				ClearTextOnFocus = false,
				Tooltip = "Internal: holds your custom saved poses so they survive a config save/load. Don't edit by hand.",
				Callback = function(json)
					if applyingPresetsData then
						return
					end
					applyingPresetsData = true
					pcall(function()
						local decoded = game:GetService("HttpService"):JSONDecode(json)
						if typeof(decoded) == "table" then
							for name, pose in pairs(decoded) do
								sharedState.AutoClickerPoses[name] = pose
							end
							if Options.ACPresetsDropdown then
								Options.ACPresetsDropdown:SetValues(presetNames())
							end
						end
					end)
					applyingPresetsData = false
				end,
			})
		end

		------------------------------------------------------------------
		-- engine loop: BodyPosition on the torso + BodyGyro on each limb of every selected target
		task.spawn(function()
			while true do
				task.wait()
				if unloaded then
					for plr in pairs(acCache) do
						releaseTarget(plr)
					end
					return
				end

				for plr in pairs(acCache) do
					if not acSelected[plr] or not plr.Parent then
						releaseTarget(plr)
					end
				end

				if not (Toggles.AutoClicker and Toggles.AutoClicker.Value) then
					continue
				end

				local centerPlr = LocalPlayer
				if featureState.CustomACPoseCenter and configValues.SelectedACPoseCenter then
					centerPlr = configValues.SelectedACPoseCenter
				end
				local _, centerHrp, centerHum = getChar(centerPlr)
				if not (centerHrp and centerHum and centerHum.Health > 0) then
					continue
				end

				for plr in pairs(acSelected) do
					if plr and plr.Parent and plr ~= centerPlr then
						local char, hrp, hum = getChar(plr)
						if char and hrp and hum and hum.Health > 0 then
							local torso = char:FindFirstChild("Torso")
							if torso then
								local st = acCache[plr]
								if not st or st.Character ~= char then
									if st then
										releaseTarget(plr)
									end
									st = { Character = char, Gyros = {}, Transparency = {} }
									acCache[plr] = st
									st.TransparencyConn = char.DescendantAdded:Connect(function(d)
										if acCache[plr] ~= st or not d:IsA("BasePart") then
											return
										end
										st.Transparency[d] = d.LocalTransparencyModifier
										d.LocalTransparencyModifier = configValues.AutoClickerTransparency or 0
									end)
									for _, part in ipairs(char:GetDescendants()) do
										if part:IsA("BasePart") then
											if st.Transparency[part] == nil then
												st.Transparency[part] = part.LocalTransparencyModifier
											end
											part.LocalTransparencyModifier = configValues.AutoClickerTransparency or 0
											part.CanCollide = false
										end
									end
								end

								if featureState.IndependentACPoses and not sharedState.AutoClickerTargetPoses[plr.UserId] then
									sharedState.AutoClickerTargetPoses[plr.UserId] = capturePose()
								end

								local bp = st.BodyPosition
								if not bp or bp.Parent ~= torso then
									bp = torso:FindFirstChild("TesmaACBP") or Instance.new("BodyPosition")
									bp.Name = "TesmaACBP"
									bp.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
									bp.Parent = torso
									st.BodyPosition = bp
								end
								bp.D = math.clamp(configValues.ACBodyDamping or 850, 50, 2000)

								local targetPos
								if featureState.HoldACPosition then
									st.HeldPosition = st.HeldPosition or torso.Position
									targetPos = st.HeldPosition
								else
									st.HeldPosition = nil
									targetPos = (centerHrp.CFrame * CFrame.new(bodyOffsetFor(plr))).Position
								end
								bp.Position = targetPos

								local lookCFrame = CFrame.lookAt(torso.Position, Vector3.new(centerHrp.Position.X, torso.Position.Y, centerHrp.Position.Z))

								for _, name in ipairs(limbPartNames) do
									local part = char:FindFirstChild(name)
									if part then
										part.CanCollide = false
										local bsc = part:FindFirstChild("BallSocketConstraint")
										if bsc then
											bsc.LimitsEnabled = false
											bsc.TwistLimitsEnabled = false
											if name ~= "Torso" and bsc.Attachment1 then
												bsc.Attachment1.Position = limbOffsetFor(plr, name)
											end
										end

										local bg = st.Gyros[name]
										if not bg or bg.Parent ~= part then
											bg = part:FindFirstChild("TesmaACGyro") or Instance.new("BodyGyro")
											bg.Name = "TesmaACGyro"
											bg.MaxTorque = Vector3.new(math.huge, math.huge, math.huge)
											bg.P = 7500
											bg.Parent = part
											st.Gyros[name] = bg
										end
										bg.D = math.clamp(configValues.ACLimbDamping or 500, 50, 2000)

										local rot = rotationFor(plr, name)
										local rotCFrame = CFrame.Angles(math.rad(rot.X), math.rad(rot.Y), math.rad(rot.Z))
										bg.CFrame = (name == "Torso") and (lookCFrame * rotCFrame) or (torso.CFrame * rotCFrame)
									end
								end

								pcall(function()
									SetNetworkOwner:FireServer(torso, torso.CFrame)
								end)
							end
						end
					end
				end
			end
		end)
	end)
	if not okPresets then
		warn("[Tesma] Presets tab failed to load: " .. tostring(errPresets))
	end
end

---------------------------------------------------------------- Mobile Buttons (Settings; generalized to any existing Toggle, built before config autoload so it saves)
do
	local okMB, errMB = pcall(function()
		local MobileGB = Tabs.Settings:AddLeftGroupbox("Mobile Buttons", "smartphone")

		local activeMobileButtons = {} -- [name] = { gui, button }
		local applyingMobileData = false

		F.mobileButtonsCleanup = function()
			for _, data in pairs(activeMobileButtons) do
				pcall(function()
					data.gui:Destroy()
				end)
			end
			table.clear(activeMobileButtons)
		end

		local function listToggleNames()
			local names = {}
			for name in pairs(Toggles) do
				table.insert(names, name)
			end
			table.sort(names)
			return names
		end

		local function persistMobileButtons()
			if applyingMobileData then
				return
			end
			local data = {}
			for name, info in pairs(activeMobileButtons) do
				data[name] = { X = info.button.Position.X.Scale, Y = info.button.Position.Y.Scale }
			end
			local ok, json = pcall(function()
				return game:GetService("HttpService"):JSONEncode(data)
			end)
			if ok and Options.MobileButtonsData then
				applyingMobileData = true
				Options.MobileButtonsData:SetValue(json)
				applyingMobileData = false
			end
		end

		local function makeDraggable(button, onTap)
			local dragging = false
			local moved = false
			local dragStart, startPos

			button.InputBegan:Connect(function(input)
				if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
					dragging = true
					moved = false
					dragStart = input.Position
					startPos = button.Position
				end
			end)

			track(UIS.InputChanged:Connect(function(input)
				if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
					local delta = input.Position - dragStart
					if delta.Magnitude > 3 then
						moved = true
					end
					button.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
				end
			end))

			track(UIS.InputEnded:Connect(function(input)
				if dragging and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
					dragging = false
					if moved then
						persistMobileButtons()
					else
						onTap()
					end
				end
			end))
		end

		local function createMobileButton(name, position)
			if activeMobileButtons[name] then
				return activeMobileButtons[name]
			end
			local toggle = Toggles[name]
			if not toggle then
				return nil
			end

			local gui = Instance.new("ScreenGui")
			gui.Name = "TesmaMobileButton_" .. name
			gui.ResetOnSpawn = false
			gui.IgnoreGuiInset = true
			gui.DisplayOrder = 1000
			gui.Parent = CoreGui

			local button = Instance.new("TextButton")
			button.Name = "Button"
			button.Size = UDim2.fromOffset(60, 60)
			button.Position = position or UDim2.fromScale(0.5, 0.5)
			button.AnchorPoint = Vector2.new(0.5, 0.5)
			button.BackgroundColor3 = Color3.fromRGB(30, 30, 30)
			button.BackgroundTransparency = 0.15
			button.BorderSizePixel = 0
			button.Text = name
			button.TextWrapped = true
			button.TextScaled = true
			button.TextColor3 = Color3.new(1, 1, 1)
			button.Font = Enum.Font.GothamBold
			button.AutoButtonColor = false
			button.Parent = gui

			local corner = Instance.new("UICorner")
			corner.CornerRadius = UDim.new(1, 0)
			corner.Parent = button

			makeDraggable(button, function()
				toggle:SetValue(not toggle.Value)
			end)

			activeMobileButtons[name] = { gui = gui, button = button }
			return activeMobileButtons[name]
		end

		local function removeMobileButton(name)
			local data = activeMobileButtons[name]
			if not data then
				return
			end
			pcall(function()
				data.gui:Destroy()
			end)
			activeMobileButtons[name] = nil
		end

		local MobileButtonsList = MobileGB:AddDropdown("MobileButtonsList", {
			Values = listToggleNames(),
			Default = 1,
			Multi = false,
			Searchable = true,
			Text = "Select Function",
		})

		MobileGB:AddButton({
			Text = "Create Button",
			Func = function()
				local sel = MobileButtonsList.Value
				if sel then
					createMobileButton(sel)
					persistMobileButtons()
				end
			end,
		}):AddButton({
			Text = "Remove Button",
			Func = function()
				local sel = MobileButtonsList.Value
				if sel then
					removeMobileButton(sel)
					persistMobileButtons()
				end
			end,
		})

		MobileGB:AddLabel("Drag a button to move it, tap it to trigger its function.", true)

		MobileGB:AddInput("MobileButtonsData", {
			Text = "Saved Buttons Data (auto)",
			Default = "{}",
			ClearTextOnFocus = false,
			Tooltip = "Internal: holds your mobile button layout so it survives a config save/load. Don't edit by hand.",
			Callback = function(json)
				if applyingMobileData then
					return
				end
				applyingMobileData = true
				pcall(function()
					F.mobileButtonsCleanup()
					local decoded = game:GetService("HttpService"):JSONDecode(json)
					if typeof(decoded) == "table" then
						for name, pos in pairs(decoded) do
							if typeof(pos) == "table" and pos.X and pos.Y then
								createMobileButton(name, UDim2.fromScale(pos.X, pos.Y))
							end
						end
					end
				end)
				applyingMobileData = false
			end,
		})
	end)
	if not okMB then
		warn("[Tesma] Mobile Buttons section failed to load: " .. tostring(errMB))
	end
end

ThemeManager:SetLibrary(Library)
SaveManager:SetLibrary(Library)
SaveManager:IgnoreThemeSettings()
ThemeManager:SetFolder("Tesma")
SaveManager:SetFolder("Tesma/Configs")
SaveManager:BuildConfigSection(Tabs.Settings)
ThemeManager:ApplyToTab(Tabs.Settings)
SaveManager:LoadAutoloadConfig()

---------------------------------------------------------------- remember the menu look (theme colors, accent, font, background picture)
do
	local HttpService = game:GetService("HttpService")
	local FILE = "Tesma/ui.json"
	local ui = {}
	pcall(function()
		if isfile and isfile(FILE) then
			ui = HttpService:JSONDecode(readfile(FILE))
		end
	end)
	if type(ui) ~= "table" then
		ui = {}
	end
	local pending = 0
	local function flush()
		pcall(function()
			if writefile then
				if makefolder and isfolder and not isfolder("Tesma") then
					makefolder("Tesma")
				end
				writefile(FILE, HttpService:JSONEncode(ui))
			end
		end)
	end
	local function save()
		pending = pending + 1
		local t = pending
		task.delay(0.8, function()
			if t == pending then
				flush()
			end
		end)
	end
	function F.uiSet(k, v)
		ui[k] = v
		save()
	end

	local COLORS = { "BackgroundColor", "MainColor", "AccentColor", "OutlineColor", "FontColor" }
	-- put the saved look back (this fires the theme manager's own update, so the menu repaints)
	for _, k in ipairs(COLORS) do
		local o = Options[k]
		if o then
			if type(ui[k]) == "string" then
				pcall(function()
					o:SetValue(Color3.fromHex(ui[k]))
				end)
			end
		end
	end
	if type(ui.font) == "string" and Options.FontFace then
		pcall(function()
			Options.FontFace:SetValue(ui.font)
		end)
	end
	-- from now on every change is written down
	for _, k in ipairs(COLORS) do
		local o = Options[k]
		if o then
			-- OnChanged REPLACES the old handler in this library, so keep the theme manager's own one and add ours on top
			local prev = o.Changed
			o:OnChanged(function(...)
				if prev then
					prev(...)
				end
				pcall(function()
					ui[k] = o.Value:ToHex()
				end)
				save()
			end)
		end
	end
	if Options.FontFace then
		local prevFont = Options.FontFace.Changed
		Options.FontFace:OnChanged(function(v, ...)
			if prevFont then
				prevFont(v, ...)
			end
			ui.font = tostring(v)
			save()
		end)
	end
	if ui.bgUrl or ui.bgOpacity then
		pcall(F.bgRestore, ui.bgUrl, ui.bgOpacity)
	end
end

---------------------------------------------------------------- Target tab: Auto Grab (trigger-bot style, logic taken from Resonance)
do
	local CAS = game:GetService("ContextActionService")
	local VIM
	pcall(function()
		VIM = game:GetService("VirtualInputManager")
	end)
	local AG = F.ag
	local cfg = { on = false, mode = "Game grab", retryMs = 0, regrab = 0.15, dist = 22, predict = true }
	local st = { held = false, nextAt = 0 }

	-- the game binds its grab to the ContextActionService action "Grab": call it directly (no real input, so no PC interface)
	local function click()
		if pcall(function()
			CAS:CallFunction("Grab", Enum.UserInputState.Begin, game)
		end) then
			return true
		end
		local btn
		pcall(function()
			btn = CAS:GetButton("Grab")
		end)
		if btn and btn.Visible and VIM then
			local p = btn.AbsolutePosition + btn.AbsoluteSize / 2
			pcall(function()
				VIM:SendTouchEvent(1, 0, p.X, p.Y)
			end)
			RunService.RenderStepped:Wait()
			pcall(function()
				VIM:SendTouchEvent(1, 2, p.X, p.Y)
			end)
			return true
		end
		if not UIS.TouchEnabled and mouse1click then
			pcall(mouse1click)
			return true
		end
		return false
	end

	local function remoteGrab(target)
		local c = target.Character
		local part = c and (c:FindFirstChild("Torso") or c:FindFirstChild("HumanoidRootPart"))
		if part then
			pcall(function()
				SetNetworkOwner:FireServer(part, part.CFrame)
				CreateGrabLine:FireServer(part, Vector3.zero, part.Position, false)
			end)
		end
	end

	-- nearest Silent Aim target; fast fliers are judged by where they will be in a ping, so we fire before they arrive
	local function pickTarget(myHrp)
		local ping = 0
		pcall(function()
			ping = math.clamp(LocalPlayer:GetNetworkPing(), 0, 0.35)
		end)
		local best, bestD
		for _, p in ipairs(Players:GetPlayers()) do
			local c = p ~= LocalPlayer and p.Character
			local th = c and c:FindFirstChild("HumanoidRootPart")
			local hum = c and c:FindFirstChildOfClass("Humanoid")
			local inPlot = p:FindFirstChild("InPlot")
			if th and hum and hum.Health > 0 and not (inPlot and inPlot.Value) and silentAllowed(p, th) then
				local pos = th.Position
				if cfg.predict then
					pos = pos + th.AssemblyLinearVelocity * ping
				end
				local d = math.min((pos - myHrp.Position).Magnitude, (th.Position - myHrp.Position).Magnitude)
				if d <= cfg.dist and (not bestD or d < bestD) then
					best, bestD = p, d
				end
			end
		end
		return best
	end

	local function step()
		if not cfg.on then
			AG.force = nil
			return
		end
		local holding = Workspace:FindFirstChild("GrabParts") ~= nil
		if holding then
			st.held = true
			AG.force = nil
			return
		elseif st.held then
			st.held = false
			st.nextAt = os.clock() + cfg.regrab
		end
		if UIS:GetFocusedTextBox() then
			return
		end
		local _, hrp, hum = getHRH(char)
		if not (hrp and hum and hum.Health > 0) then
			return
		end
		local target = pickTarget(hrp)
		if not target then
			AG.force = nil
			return
		end
		if os.clock() < st.nextAt then
			return
		end
		st.nextAt = os.clock() + cfg.retryMs / 1000
		if cfg.mode == "Remote only" then
			remoteGrab(target)
			return
		end
		-- the game's own raycast now returns the Silent Aim target, then the game's grab fires
		AG.force = target
		if not patchRaycast() or not click() then
			remoteGrab(target)
		end
	end

	track(RunService.Heartbeat:Connect(function()
		pcall(step)
	end))

	local GB = Tabs.Target:AddLeftGroupbox("Auto Grab", "hand")
	GB:AddToggle("AutoGrab", {
		Text = "Auto Grab",
		Default = false,
		Tooltip = "сам берёт цель Silent Aim в руки",
		Callback = function(v)
			cfg.on = v
			if not v then
				AG.force = nil
			end
		end,
	})
	GB:AddDropdown("AutoGrabMode", {
		Text = "Mode",
		Values = { "Game grab", "Remote only" },
		Default = "Game grab",
		Multi = false,
		Callback = function(v)
			cfg.mode = v
		end,
	})
	GB:AddSlider("AutoGrabDist", {
		Text = "Grab distance",
		Default = 22,
		Min = 5,
		Max = 60,
		Rounding = 0,
		Suffix = " st",
		Compact = true,
		Callback = function(v)
			cfg.dist = v
		end,
	})
	GB:AddToggle("AutoGrabPredict", {
		Text = "Predict fast movers",
		Default = true,
		Tooltip = "считает позицию цели на пинг вперёд, берёт до того, как она долетит",
		Callback = function(v)
			cfg.predict = v
		end,
	})
	GB:AddSlider("AutoGrabRetry", {
		Text = "Retry",
		Default = 0,
		Min = 0,
		Max = 300,
		Rounding = 0,
		Suffix = " ms",
		Compact = true,
		Callback = function(v)
			cfg.retryMs = v
		end,
	})
	GB:AddSlider("AutoGrabRegrab", {
		Text = "Pause after release",
		Default = 0.15,
		Min = 0,
		Max = 3,
		Rounding = 1,
		Suffix = " s",
		Compact = true,
		Callback = function(v)
			cfg.regrab = v
		end,
	})
	GB:AddLabel("Берёт того, на кого наводится Silent Aim (выбранные игроки и дистанция учитываются). Работает как trigger bot: игра сама делает граб, пока цель не в руках, попытки повторяются.", true)

	F.autoGrabCleanup = function()
		cfg.on = false
		AG.force = nil
	end
end

---------------------------------------------------------------- Main tab: Super Grab (from Oblivion)
do
	local Debris = game:GetService("Debris")
	local SG = Tabs.Main:AddLeftGroupbox("Super Grab", "hand-fist")
	SG:AddToggle("EnableSuperGrab", {
		Text = "Super Grab",
		Default = false,
		Tooltip = "бросает цель вперёд, когда ты отпускаешь граб",
	})
	SG:AddSlider("SuperGrabPower", {
		Text = "Super Grab Power",
		Default = 15,
		Min = 1,
		Max = 1000,
		Rounding = 0,
		Compact = false,
		Tooltip = "сила броска при отпускании (1-1000)",
	})
	SG:AddDropdown("SuperGrabTargets", {
		Text = "Affects",
		Default = { "Players", "Items" },
		Values = { "Players", "Items" },
		Multi = true,
		Tooltip = "на что действует бросок",
	})

	local targetPart = nil

	local function throw(part)
		if not part or not part:IsA("BasePart") or not part.Parent then
			return
		end
		local model = part.Parent
		local throwPart = part
		if model:FindFirstChildOfClass("Humanoid") and model:FindFirstChild("HumanoidRootPart") then
			throwPart = model.HumanoidRootPart
		end
		if throwPart.Parent == char then
			return
		end
		local pl = throwPart.Parent and Players:GetPlayerFromCharacter(throwPart.Parent)
		if pl == LocalPlayer then
			return
		end
		local power = Options.SuperGrabPower and Options.SuperGrabPower.Value or 100
		local cam = Workspace.CurrentCamera
		if not cam then
			return
		end
		local force = cam.CFrame.LookVector * (power * 20)
		pcall(function()
			SetNetworkOwner:FireServer(throwPart, throwPart.CFrame)
		end)
		pcall(function()
			throwPart.AssemblyLinearVelocity = force
		end)
		local bv = Instance.new("BodyVelocity")
		bv.Name = "SuperGrabVelocity"
		bv.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
		bv.P = 100000
		bv.Velocity = force
		bv.Parent = throwPart
		Debris:AddItem(bv, 0.15)
	end

	track(Workspace.ChildAdded:Connect(function(child)
		if child.Name ~= "GrabParts" then
			return
		end
		if not (Toggles.EnableSuperGrab and Toggles.EnableSuperGrab.Value) then
			return
		end
		targetPart = nil
		local grabPart = child:WaitForChild("GrabPart", 1)
		local weld = grabPart and grabPart:WaitForChild("WeldConstraint", 1)
		local part = weld and weld.Part1
		local model = part and part.Parent
		local pl = model and Players:GetPlayerFromCharacter(model)
		local t = Options.SuperGrabTargets and Options.SuperGrabTargets.Value or {}
		local hitPlayers = t["Players"] or false
		local hitItems = t["Items"] or false
		if part and part.Parent and model ~= char and ((hitPlayers and pl and pl ~= LocalPlayer) or (hitItems and not pl)) then
			targetPart = part
		end
	end))

	track(Workspace.ChildRemoved:Connect(function(child)
		if child.Name ~= "GrabParts" then
			return
		end
		if Toggles.EnableSuperGrab and Toggles.EnableSuperGrab.Value and targetPart and targetPart.Parent then
			throw(targetPart)
		end
		targetPart = nil
	end))
end

---------------------------------------------------------------- Sounds tab: music player (playlist, next / prev, seek, volume, loop, shuffle)
do
	local SoundService = game:GetService("SoundService")
	local HttpService = game:GetService("HttpService")

	-- FILL: tracks that ship with the menu: { "name", "link to .mp3/.ogg  or  rbxassetid number" }
	-- embedded tracks (base64, decoded to a file on first play)
	local EMBED = {}
	local DEFAULT_TRACKS = {
		-- { "Track name", "https://example.com/song.mp3" },
	}
	local SAVE_FILE = "Tesma/sounds.json"

	local P = {
		list = {}, -- { name =, src = }
		cur = 0,
		sound = nil,
		cache = {}, -- src -> asset id
		loading = false,
		shuffle = false,
		loop = "All", -- Off / One / All
		userSeekAt = 0,
		setting = false,
		lastAssetErr = nil,
	}

	local function trim(s)
		return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
	end
	local function djb(str)
		local h = 5381
		for i = 1, #str do
			h = (h * 33 + str:byte(i)) % 4294967296
		end
		return h
	end
	local function fmt(t)
		t = math.max(0, math.floor(t or 0))
		return string.format("%d:%02d", t // 60, t % 60)
	end

	local function save()
		if not (writefile and makefolder and isfolder) then
			return
		end
		pcall(function()
			if not isfolder("Tesma") then
				makefolder("Tesma")
			end
			local out = {}
			for i = #DEFAULT_TRACKS + 1, #P.list do
				out[#out + 1] = { n = P.list[i].name, s = P.list[i].src }
			end
			writefile(SAVE_FILE, HttpService:JSONEncode(out))
		end)
	end

	for _, t in ipairs(DEFAULT_TRACKS) do
		P.list[#P.list + 1] = { name = t[1], src = trim(t[2]) }
	end
	pcall(function()
		if isfile and readfile and isfile(SAVE_FILE) then
			for _, t in ipairs(HttpService:JSONDecode(readfile(SAVE_FILE))) do
				if t.s and t.s ~= "" then
					P.list[#P.list + 1] = { name = tostring(t.n or "Track"), src = tostring(t.s) }
				end
			end
		end
	end)

	-- base64 -> binary, yields between parts so the game doesn't freeze
	local B64 = {}
	do
		local al = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
		for i = 1, #al do
			B64[al:byte(i)] = i - 1
		end
	end
	local function decodeEmbedded(key)
		local e = EMBED[key]
		if not e then
			return nil, "unknown embedded track"
		end
		local gca = getcustomasset or getsynasset
		if not (writefile and gca) then
			return nil, "executor has no writefile / getcustomasset"
		end
		local fname = "tesma_snd_" .. key .. "_" .. e.size .. ".mp3"
		local have = false
		pcall(function()
			have = isfile and isfile(fname) and #readfile(fname) == e.size
		end)
		if not have then
			local out = {}
			for _, part in ipairs(e.parts) do
				local buf, n = {}, 0
				for i = 1, #part - 3, 4 do
					local a, b, c, d = part:byte(i, i + 3)
					local v = B64[a] * 262144 + B64[b] * 4096 + (B64[c] or 0) * 64 + (B64[d] or 0)
					buf[#buf + 1] = string.char(v // 65536, (v // 256) % 256, v % 256)
				end
				out[#out + 1] = table.concat(buf)
				task.wait()
			end
			local data = table.concat(out)
			-- base64 padding: last group may be shorter
			data = data:sub(1, e.size)
			if not pcall(writefile, fname, data) then
				return nil, "writefile failed"
			end
		end
		local ok, id = pcall(gca, fname)
		if ok and id and id ~= "" then
			return id
		end
		return nil, "getcustomasset failed"
	end

	-- link / number -> something Sound.SoundId accepts
	local function resolve(src)
		if P.cache[src] then
			return P.cache[src]
		end
		local ek = src:match("^embed:(.+)$")
		if ek then
			local id, err = decodeEmbedded(ek)
			if id then
				P.cache[src] = id
			end
			return id, err
		end
		if tonumber(src) then
			return "rbxassetid://" .. src
		end
		if src:match("^rbxassetid://") or src:match("^rbxasset://") then
			return src
		end
		local gca = getcustomasset or getsynasset
		if not (writefile and gca) then
			return nil, "executor has no writefile / getcustomasset"
		end
		local data
		local req = request or http_request or (syn and syn.request) or (http and http.request)
		if req then
			pcall(function()
				local r = req({ Url = src, Method = "GET" })
				if r and (r.StatusCode == nil or r.StatusCode == 200) then
					data = r.Body
				end
			end)
		end
		if not data or #data < 512 then
			pcall(function()
				data = game:HttpGet(src)
			end)
		end
		if not data or #data < 512 then
			return nil, "could not download the track"
		end
		local ext = src:lower():match("%.(ogg)") or "mp3"
		local fname = "tesma_snd_" .. djb(src) .. "." .. ext
		if not pcall(writefile, fname, data) then
			return nil, "writefile failed"
		end
		local ok, id = pcall(gca, fname)
		if ok and id and id ~= "" then
			P.cache[src] = id
			return id
		end
		return nil, "getcustomasset failed"
	end

	local function ensureSound()
		if P.sound and P.sound.Parent then
			return P.sound
		end
		local s = Instance.new("Sound")
		s.Name = "TesmaMusic"
		s.Volume = (Options.SoundVolume and Options.SoundVolume.Value or 50) / 100
		s.Looped = false
		s.Parent = SoundService
		P.sound = s
		return s
	end

	local nowLabel, seekSlider, listDD

	local function setNow(txt)
		if nowLabel then
			pcall(function()
				nowLabel:SetText(txt)
			end)
		end
	end

	local function names()
		local v = {}
		for i, t in ipairs(P.list) do
			v[i] = i .. ". " .. t.name
		end
		return v
	end
	local function refreshList()
		if listDD then
			pcall(function()
				listDD:SetValues(names())
			end)
		end
	end

	local play
	local function nextIndex(dir)
		local n = #P.list
		if n == 0 then
			return nil
		end
		if P.shuffle and n > 1 and dir > 0 then
			local i
			repeat
				i = math.random(1, n)
			until i ~= P.cur
			return i
		end
		local i = P.cur + dir
		if i > n then
			i = 1
		elseif i < 1 then
			i = n
		end
		return i
	end

	play = function(i)
		local t = P.list[i]
		if not t then
			return
		end
		P.cur = i
		setNow("Loading: " .. t.name)
		local token = (P.token or 0) + 1
		P.token = token
		task.spawn(function()
			local id, err = resolve(t.src)
			if token ~= P.token then
				return
			end
			if not id then
				setNow("Error: " .. tostring(err))
				return
			end
			local s = ensureSound()
			s:Stop()
			s.SoundId = id
			s.TimePosition = 0
			s:Play()
			setNow(i .. "/" .. #P.list .. "  " .. t.name)
		end)
	end

	local function toggle()
		local s = ensureSound()
		if s.IsPlaying then
			s:Pause()
		elseif s.SoundId ~= "" then
			s:Resume()
		elseif #P.list > 0 then
			play(P.cur > 0 and P.cur or 1)
		else
			setNow("Playlist is empty - add a link below")
		end
	end

	local function step(dir)
		local i = nextIndex(dir)
		if i then
			play(i)
		end
	end

	local GB = Tabs.Sounds:AddLeftGroupbox("Player", "music")
	nowLabel = GB:AddLabel("Nothing playing", true)

	GB:AddButton({ Text = "Play / Pause", Func = toggle })
	GB:AddButton({ Text = "Next", Func = function() step(1) end })
	GB:AddButton({ Text = "Previous", Func = function() step(-1) end })
	GB:AddButton({
		Text = "Stop",
		Func = function()
			P.token = (P.token or 0) + 1
			local s = ensureSound()
			s:Stop()
			setNow("Stopped")
		end,
	})

	seekSlider = GB:AddSlider("SoundSeek", {
		Text = "Seek",
		Default = 0,
		Min = 0,
		Max = 1000,
		Rounding = 0,
		Compact = true,
		HideMax = true,
		Callback = function(v)
			if P.setting then
				return
			end
			P.userSeekAt = os.clock()
			local s = P.sound
			if s and s.TimeLength > 0 then
				s.TimePosition = s.TimeLength * v / 1000
			end
		end,
	})
	GB:AddButton({
		Text = "-10 sec",
		Func = function()
			local s = P.sound
			if s then s.TimePosition = math.max(0, s.TimePosition - 10) end
		end,
	})
	GB:AddButton({
		Text = "+10 sec",
		Func = function()
			local s = P.sound
			if s and s.TimeLength > 0 then s.TimePosition = math.min(s.TimeLength - 0.1, s.TimePosition + 10) end
		end,
	})

	GB:AddSlider("SoundVolume", {
		Text = "Volume",
		Default = 50,
		Min = 0,
		Max = 100,
		Rounding = 0,
		Suffix = "%",
		Compact = true,
		Callback = function(v)
			if P.sound then
				P.sound.Volume = v / 100
			end
		end,
	})
	GB:AddDropdown("SoundLoop", {
		Text = "Repeat",
		Values = { "Off", "One", "All" },
		Default = "All",
		Multi = false,
		Callback = function(v)
			P.loop = v
		end,
	})
	GB:AddToggle("SoundShuffle", {
		Text = "Shuffle",
		Default = false,
		Callback = function(v)
			P.shuffle = v
		end,
	})

	local LB = Tabs.Sounds:AddRightGroupbox("Playlist", "list-music")
	listDD = LB:AddDropdown("SoundTrackList", {
		Text = "Tracks (tap to play)",
		Values = names(),
		Default = nil,
		AllowNull = true,
		Multi = false,
		Searchable = true,
		Callback = function(v)
			local i = tonumber(tostring(v or ""):match("^(%d+)%."))
			if i then
				play(i)
			end
		end,
	})
	LB:AddInput("SoundAddName", { Text = "Name", Default = "", Placeholder = "track name (optional)", ClearTextOnFocus = false, Callback = function() end })
	LB:AddInput("SoundAddLink", { Text = "Link / asset id", Default = "", Placeholder = "https://...mp3  or  rbxassetid number", ClearTextOnFocus = false, Callback = function() end })
	LB:AddButton({
		Text = "Add track",
		Func = function()
			local link = trim(Options.SoundAddLink and Options.SoundAddLink.Value)
			if link == "" then
				return
			end
			local name = trim(Options.SoundAddName and Options.SoundAddName.Value)
			if name == "" then
				name = "Track " .. (#P.list + 1)
			end
			P.list[#P.list + 1] = { name = name, src = link }
			save()
			refreshList()
			pcall(function()
				Options.SoundAddName:SetValue("")
				Options.SoundAddLink:SetValue("")
			end)
		end,
	})
	LB:AddButton({
		Text = "Remove current track",
		Func = function()
			local i = P.cur
			if i < 1 or not P.list[i] then
				return
			end
			if i <= #DEFAULT_TRACKS then
				return
			end
			table.remove(P.list, i)
			P.cur = math.min(i, #P.list)
			if P.sound then P.sound:Stop() end
			save()
			refreshList()
			setNow("Removed")
		end,
	})

	-- progress + auto next
	local acc = 0
	local lastEnded = false
	track(RunService.Heartbeat:Connect(function(dt)
		local s = P.sound
		if not s or not s.Parent then
			return
		end
		acc = acc + dt
		if acc < 0.5 then
			return
		end
		acc = 0
		local len = s.TimeLength
		if s.IsPlaying and len > 0 then
			local t = P.list[P.cur]
			if t and os.clock() - P.userSeekAt > 2 then
				P.setting = true
				pcall(function()
					seekSlider:SetValue(math.floor(s.TimePosition / len * 1000))
				end)
				P.setting = false
			end
			if t then
				setNow(P.cur .. "/" .. #P.list .. "  " .. t.name .. "\n" .. fmt(s.TimePosition) .. " / " .. fmt(len))
			end
		end
	end))
	track(RunService.Heartbeat:Connect(function()
		local s = P.sound
		if not s or not s.Parent then
			return
		end
		local ended = s.IsLoaded and not s.IsPlaying and not s.IsPaused and s.TimeLength > 0 and s.TimePosition >= s.TimeLength - 0.3
		if ended and not lastEnded and not P.loading then
			if P.loop == "One" then
				s.TimePosition = 0
				s:Play()
			elseif P.loop == "All" or P.shuffle then
				step(1)
			elseif P.cur < #P.list then
				step(1)
			end
		end
		lastEnded = ended and true or false
	end))

	F.soundsCleanup = function()
		P.token = (P.token or 0) + 1
		if P.sound then
			pcall(function()
				P.sound:Stop()
				P.sound:Destroy()
			end)
			P.sound = nil
		end
	end
end

---------------------------------------------------------------- Shaders tab: lighting themes (ported from the Oblivion shader list)
do
	local MaterialService = game:GetService("MaterialService")
	local SKY = {
		Bk = "rbxassetid://323494035", Dn = "rbxassetid://323494368", Ft = "rbxassetid://323494130",
		Lf = "rbxassetid://323494252", Rt = "rbxassetid://323494067", Up = "rbxassetid://323493360",
	}
	local C = Color3.fromRGB
	local THEMES = {
		Night = { Brightness = 2.0, Ambient = C(60, 70, 130), OutdoorAmbient = C(70, 80, 150), ClockTime = 12, FogEnd = 100000, FogStart = 90000, Exposure = 0.3,
			CC = { 0, 0.1, -0.1, C(120, 140, 220) }, Bloom = { 0.6, 32, 0.7 } },
		Dusk = { Brightness = 2.5, Ambient = C(170, 110, 75), OutdoorAmbient = C(190, 120, 85), ClockTime = 12, FogEnd = 100000, FogStart = 90000, Exposure = 0.4,
			CC = { 0, 0.1, 0.2, C(255, 200, 160) }, Bloom = { 0.6, 32, 0.7 } },
		Sunset = { Brightness = 2.5, Ambient = C(210, 120, 75), OutdoorAmbient = C(230, 130, 85), ClockTime = 12, FogEnd = 100000, FogStart = 90000, Exposure = 0.4,
			CC = { 0, 0.15, 0.35, C(255, 170, 120) }, Bloom = { 0.8, 40, 0.5 } },
		Fog = { Brightness = 2.5, Ambient = C(200, 200, 210), OutdoorAmbient = C(200, 200, 210), ClockTime = 12, FogEnd = 300, FogStart = 50, Exposure = 0,
			CC = { 0.05, -0.1, -0.2, C(220, 220, 230) }, Bloom = { 0.3, 48, 0.9 } },
		Bright = { Brightness = 3.0, Ambient = C(220, 220, 220), OutdoorAmbient = C(240, 240, 240), ClockTime = 12, FogEnd = 100000, FogStart = 90000, Exposure = 0.5,
			CC = { 0.1, 0.2, 0.5, C(255, 255, 240) }, Bloom = { 1.0, 32, 0.4 } },
		Neon = { Brightness = 2.5, Ambient = C(80, 40, 120), OutdoorAmbient = C(90, 50, 140), ClockTime = 22, FogEnd = 1500, FogStart = 200, Exposure = 0.3,
			CC = { 0, 0.4, 0.8, C(180, 100, 255) }, Bloom = { 1.3, 44, 0.35 } },
		Cold = { Brightness = 2.5, Ambient = C(120, 140, 180), OutdoorAmbient = C(140, 160, 200), ClockTime = 12, FogEnd = 100000, FogStart = 90000, Exposure = 0.1,
			CC = { 0, 0.1, 0.1, C(150, 180, 255) }, Bloom = { 0.4, 24, 0.8 } },
		Warm = { Brightness = 2.5, Ambient = C(180, 140, 100), OutdoorAmbient = C(200, 160, 120), ClockTime = 12, FogEnd = 100000, FogStart = 90000, Exposure = 0.2,
			CC = { 0.02, 0.1, 0.3, C(255, 200, 150) }, Bloom = { 0.5, 28, 0.6 } },
		Realistic = { Brightness = 3.5, Ambient = C(80, 80, 80), OutdoorAmbient = C(120, 120, 120), ClockTime = 14, FogEnd = 50000, FogStart = 5000, Exposure = 0.3,
			Shadows = true, Mat2022 = true, CC = { 0.05, 0.2, 0.3, C(255, 250, 245) }, Bloom = { 0.3, 24, 0.8 }, Rays = { 0.05, 0.1 } },
		UltraRealism = { Brightness = 3.0, Ambient = C(50, 50, 50), OutdoorAmbient = C(130, 130, 130), ClockTime = 15.5, FogEnd = 8000, FogStart = 500, Exposure = 0.2,
			Shadows = true, Mat2022 = true, EnvDiffuse = 1, EnvSpecular = 1, CC = { 0.05, 0.25, 0.3, C(255, 250, 240) }, Bloom = { 0.05, 10, 2.0 },
			Rays = { 0.3, 0.2 }, DOF = { 25, 50, 0.1, 0.3 } },
		Twilight = { Brightness = 3.5, Ambient = C(59, 33, 27), OutdoorAmbient = C(34, 0, 49), ClockTime = 6.7, FogEnd = 1000, FogStart = 0, FogColor = C(94, 76, 106),
			Exposure = 0.24, Top = C(240, 127, 14), Bottom = C(11, 0, 20), CC = { 0, 0, 0.05, C(255, 224, 219) }, Bloom = { 0.1, 100, 0 }, Rays = { 0.05, 0.8 }, Sky = true },
		Luminous = { Brightness = 2, Ambient = C(50, 50, 50), OutdoorAmbient = C(150, 150, 150), ClockTime = 10, FogEnd = 10000, FogStart = 0, FogColor = C(20, 20, 20),
			Exposure = 0.5, Top = C(250, 250, 250), Bottom = C(250, 250, 250), CC = { 0, 0, 0, C(255, 255, 255) }, Bloom = { 0.1, 100, 0 }, Sky = true },
		Sandstorm = { Brightness = 2.5, Ambient = C(80, 40, 10), OutdoorAmbient = C(100, 50, 10), ClockTime = 7, FogEnd = 1000, FogStart = 0, FogColor = C(100, 55, 20),
			Exposure = 0.5, Top = C(240, 127, 14), Bottom = C(240, 120, 20), CC = { 0, 0, 0, C(255, 220, 180) }, Bloom = { 0.1, 100, 0 }, Sky = true },
		Arctic = { Brightness = 2, Ambient = C(0, 50, 100), OutdoorAmbient = C(150, 170, 200), Exposure = 0, Shadows = true,
			CC = { 0, 0.2, -0.3, C(220, 240, 255) }, Bloom = { 0.8, 24, 0.6 }, Atmo = { 0.45, C(180, 200, 255), C(255, 255, 255), 0.6 } },
	}
	local NAMES = { "Night", "Dusk", "Sunset", "Fog", "Bright", "Neon", "Cold", "Warm", "Realistic", "UltraRealism", "Twilight", "Luminous", "Sandstorm", "Arctic" }
	local LKEYS = { "Brightness", "Ambient", "OutdoorAmbient", "ClockTime", "FogEnd", "FogStart", "FogColor", "ExposureCompensation",
		"ColorShift_Top", "ColorShift_Bottom", "GlobalShadows", "EnvironmentDiffuseScale", "EnvironmentSpecularScale" }

	local st = { on = false, theme = "Night", saved = nil, fx = {}, off = {}, atmo = nil, sky = nil, skyMade = nil, acc = 0, mat = nil, origMat = {} }

	local function setL(k, v)
		pcall(function()
			Lighting[k] = v
		end)
	end

	local function mkfx(cls)
		local e = st.fx[cls]
		if not e or not e.Parent then
			e = Instance.new(cls)
			e.Name = "TesmaTheme"
			e.Parent = Lighting
			st.fx[cls] = e
		end
		e.Enabled = true
		return e
	end
	local function dropfx(cls)
		local e = st.fx[cls]
		if e then
			e:Destroy()
			st.fx[cls] = nil
		end
	end

	local function muteOthers()
		for _, v in ipairs(Lighting:GetChildren()) do
			if not v:GetAttribute("TesmaTheme") and v.Name ~= "TesmaTheme"
				and (v:IsA("ColorCorrectionEffect") or v:IsA("BloomEffect") or v:IsA("BlurEffect") or v:IsA("SunRaysEffect") or v:IsA("DepthOfFieldEffect")) then
				if v.Enabled then
					st.off[v] = true
					v.Enabled = false
				end
			end
		end
	end

	local function forceMaterials(on)
		if on and not st.mat then
			st.mat = true
			task.spawn(function()
				for _, p in ipairs(workspace:GetDescendants()) do
					if st.mat and p:IsA("BasePart") and (p.Material == Enum.Material.Plastic or p.Material == Enum.Material.SmoothPlastic) then
						st.origMat[p] = p.Material
						p.Material = Enum.Material.Concrete
					end
				end
			end)
		elseif not on and st.mat then
			st.mat = nil
			for p, m in pairs(st.origMat) do
				if p and p.Parent then
					p.Material = m
				end
			end
			table.clear(st.origMat)
		end
	end

	local function applyLight(t)
		setL("Brightness", t.Brightness)
		setL("Ambient", t.Ambient)
		setL("OutdoorAmbient", t.OutdoorAmbient)
		if t.ClockTime then setL("ClockTime", t.ClockTime) end
		setL("FogEnd", t.FogEnd or 100000)
		setL("FogStart", t.FogStart or 90000)
		if t.FogColor then setL("FogColor", t.FogColor) end
		if t.Exposure then setL("ExposureCompensation", t.Exposure) end
		if t.Top then setL("ColorShift_Top", t.Top) end
		if t.Bottom then setL("ColorShift_Bottom", t.Bottom) end
		setL("GlobalShadows", t.Shadows == true)
		if t.EnvDiffuse then setL("EnvironmentDiffuseScale", t.EnvDiffuse) end
		if t.EnvSpecular then setL("EnvironmentSpecularScale", t.EnvSpecular) end
		pcall(function()
			MaterialService.Use2022Materials = t.Mat2022 == true
		end)
	end

	local function applyFx(t)
		muteOthers()
		if t.CC then
			local e = mkfx("ColorCorrectionEffect")
			e.Brightness, e.Contrast, e.Saturation, e.TintColor = t.CC[1], t.CC[2], t.CC[3], t.CC[4]
		else
			dropfx("ColorCorrectionEffect")
		end
		if t.Bloom then
			local e = mkfx("BloomEffect")
			e.Intensity, e.Size, e.Threshold = t.Bloom[1], t.Bloom[2], t.Bloom[3]
		else
			dropfx("BloomEffect")
		end
		if t.Rays then
			local e = mkfx("SunRaysEffect")
			e.Intensity, e.Spread = t.Rays[1], t.Rays[2]
		else
			dropfx("SunRaysEffect")
		end
		if t.DOF then
			local e = mkfx("DepthOfFieldEffect")
			e.FocusDistance, e.InFocusRadius, e.NearIntensity, e.FarIntensity = t.DOF[1], t.DOF[2], t.DOF[3], t.DOF[4]
		else
			dropfx("DepthOfFieldEffect")
		end
	end

	local function applySky(t)
		local sky = Lighting:FindFirstChildOfClass("Sky")
		if t.Sky then
			if sky and not st.sky and not st.skyMade then
				st.sky = {}
				for _, k in ipairs({ "SkyboxBk", "SkyboxDn", "SkyboxFt", "SkyboxLf", "SkyboxRt", "SkyboxUp", "SunAngularSize" }) do
					st.sky[k] = sky[k]
				end
				st.sky.inst = sky
			end
			if not sky then
				sky = Instance.new("Sky")
				sky.Name = "TesmaThemeSky"
				sky.Parent = Lighting
				st.skyMade = sky
			end
			sky.SkyboxBk, sky.SkyboxDn, sky.SkyboxFt = SKY.Bk, SKY.Dn, SKY.Ft
			sky.SkyboxLf, sky.SkyboxRt, sky.SkyboxUp = SKY.Lf, SKY.Rt, SKY.Up
			sky.SunAngularSize = 14
		else
			-- leaving a sky theme: put the original sky back
			if st.sky and st.sky.inst and st.sky.inst.Parent then
				for k, v in pairs(st.sky) do
					if k ~= "inst" then
						pcall(function()
							st.sky.inst[k] = v
						end)
					end
				end
				st.sky = nil
			end
			if st.skyMade then
				st.skyMade:Destroy()
				st.skyMade = nil
			end
		end
	end

	local function applyAtmo(t)
		local a = Lighting:FindFirstChildOfClass("Atmosphere")
		if t.Atmo then
			if a and not st.atmo then
				st.atmo = { inst = a, Density = a.Density, Color = a.Color, Decay = a.Decay, Glare = a.Glare, Enabled = a.Enabled }
			end
			if not a then
				a = Instance.new("Atmosphere")
				a.Name = "TesmaThemeAtmo"
				a.Parent = Lighting
				st.atmo = { made = a }
			end
			a.Density, a.Color, a.Decay, a.Glare = t.Atmo[1], t.Atmo[2], t.Atmo[3], t.Atmo[4]
			a.Enabled = true
		elseif a then
			-- themes without atmosphere hide the map's own haze, like the original
			if not st.atmo then
				st.atmo = { inst = a, Density = a.Density, Color = a.Color, Decay = a.Decay, Glare = a.Glare, Enabled = a.Enabled }
			end
			if st.atmo.inst == a then
				a.Enabled = false
			end
		end
	end

	local function restoreAtmo()
		local s = st.atmo
		if not s then
			return
		end
		if s.made then
			s.made:Destroy()
		elseif s.inst and s.inst.Parent then
			pcall(function()
				s.inst.Density, s.inst.Color, s.inst.Decay, s.inst.Glare, s.inst.Enabled = s.Density, s.Color, s.Decay, s.Glare, s.Enabled
			end)
		end
		st.atmo = nil
	end

	local function apply()
		local t = THEMES[st.theme]
		if not t then
			return
		end
		if not st.saved then
			st.saved = {}
			for _, k in ipairs(LKEYS) do
				pcall(function()
					st.saved[k] = Lighting[k]
				end)
			end
			pcall(function()
				st.saved.Mat2022 = MaterialService.Use2022Materials
			end)
		end
		applyLight(t)
		applyFx(t)
		applySky(t)
		restoreAtmo()
		applyAtmo(t)
		forceMaterials(t.Force == true)
	end

	local function off()
		for _, k in ipairs({ "ColorCorrectionEffect", "BloomEffect", "SunRaysEffect", "DepthOfFieldEffect" }) do
			dropfx(k)
		end
		for v in pairs(st.off) do
			if v and v.Parent then
				v.Enabled = true
			end
		end
		table.clear(st.off)
		applySky({})
		restoreAtmo()
		forceMaterials(false)
		if st.saved then
			for k, v in pairs(st.saved) do
				if k == "Mat2022" then
					pcall(function()
						MaterialService.Use2022Materials = v
					end)
				else
					setL(k, v)
				end
			end
			st.saved = nil
		end
	end

	local GB = Tabs.Shaders:AddLeftGroupbox("Themes", "palette")
	GB:AddToggle("ThemeShadersOn", {
		Text = "Theme Shaders",
		Default = false,
		Tooltip = "ночь, закат, неон, туман, реализм и др. — меняет освещение игры",
		Callback = function(v)
			st.on = v
			if v then
				apply()
			else
				off()
			end
		end,
	})
	GB:AddDropdown("ThemeShaderName", {
		Text = "Theme",
		Values = NAMES,
		Default = "Night",
		Multi = false,
		Callback = function(v)
			st.theme = v
			if st.on then
				apply()
			end
		end,
	})

	-- the map keeps resetting lighting, so hold the theme (10x/sec, as the original does)
	track(RunService.Heartbeat:Connect(function(dt)
		if not st.on then
			return
		end
		st.acc = st.acc + dt
		if st.acc < 0.1 then
			return
		end
		st.acc = 0
		local t = THEMES[st.theme]
		if t then
			applyLight(t)
			muteOthers()
			for _, e in pairs(st.fx) do
				if e and not e.Enabled then
					e.Enabled = true
				end
			end
		end
	end))

	F.themeShaderCleanup = function()
		st.on = false
		pcall(off)
	end
end

---------------------------------------------------------------- Kick notification (logic taken from Resonance)
-- a kick by blobman spawns "BlackHoleKick" in workspace; the player whose root part is anchored at that moment is the one that was kicked.
-- Each player is reported once. This is the only notification Tesma shows.
do
	local kickLogs = setmetatable({}, { __mode = "k" })
	track(Workspace.ChildAdded:Connect(function(child)
		if child.Name ~= "BlackHoleKick" then
			return
		end
		for _, plr in ipairs(Players:GetPlayers()) do
			if plr ~= LocalPlayer then
				local c = plr.Character
				local root = c and c:FindFirstChild("HumanoidRootPart")
				if root and root.Anchored and not kickLogs[plr] then
					kickLogs[plr] = true
					kickToast("Player Kicked", plr.DisplayName .. " (@" .. plr.Name .. ") has been kicked.")
					break
				end
			end
		end
	end))
end

---------------------------------------------------------------- Bloodman tab (moved 1:1 from Oblivion: Kick / Bring / Void / Kill / Spin Kick / Kick2, Loop Player / Loop Server, Auto Sit, Freeze)
-- bm* functions are untouched. Only the wiring is adapted to Tesma's library:
--   L() -> English, Library:Notify(text, time) -> silent, AddImage guarded, connections go through track().
do
	local ReplicatedStorage = game:GetService("ReplicatedStorage")
	local bmAlive = true

	local function L(ru, en)
		return en
	end
	local RealLibrary = Library
	local Library = setmetatable({
		Notify = function() end, -- notifications are off in Tesma
	}, { __index = RealLibrary })

	F.bloodmanCleanup = function()
		bmAlive = false
		bmLoopPlayer = false
		bmLoopServer = false
		pcall(function()
			if Toggles.AutoSitBloodman then
				Toggles.AutoSitBloodman:SetValue(false)
			end
			if Toggles.FreezeBloodman then
				Toggles.FreezeBloodman:SetValue(false)
			end
		end)
	end


-- helpers the branch needs (Oblivion: Target tab / Movement tab)
-- ==============================================
-- FRIEND WHITELIST — не кикать друзей
-- Загружает список друзей через GetFriendsAsync и хранит в _friendWhitelist
-- Используется в Target Loop Server, Bloodman Loop Server, Test Bomba
-- ==============================================
_friendWhitelist = {}
_friendWhitelistEnabled = false

function LoadFriendsIntoWhitelist()
    _friendWhitelist = {}
    if not LocalPlayer then return end
    local success, pages = pcall(function()
        return LocalPlayer:GetFriendsAsync()
    end)
    if not success or not pages then return end
    repeat
        local currentPage = pages:GetCurrentPage()
        for _, friend in ipairs(currentPage) do
            if friend and friend.Id then
                _friendWhitelist[friend.Id] = true
            end
        end
        if not pages.IsFinished then
            pages:AdvanceToNextPageAsync()
        else
            break
        end
    until false
    Library:Notify("Друзья загружены: " .. #_friendWhitelist .. " в вайтлисте", 2)
end

function isFriendWhitelisted(plr)
    if not _friendWhitelistEnabled then return false end
    if not plr then return false end
    return _friendWhitelist[plr.UserId] == true
end

local function getKickGrabWait()
    local v = Options.KickSpamDelay and Options.KickSpamDelay.Value or 0.05
    local bv = Options.BmSpamDelay and Options.BmSpamDelay.Value or 0.05
    return math.min(v, bv) * 6 -- при 0.05 → 0.3 как в 9rr
end

-- Спавним блоба в точке игрока чтобы посадка не телепортировала черт-знает-куда
function spawnBlobman()
 local char = LocalPlayer.Character
 local hrp = char and char:FindFirstChild("HumanoidRootPart")
 local spawnCF = hrp and hrp.CFrame or CFrame.new(0, 100, 0)
 pcall(function()
 ReplicatedStorage.MenuToys.SpawnToyRemoteFunction:InvokeServer("CreatureBlobman", spawnCF, Vector3.zero)
 end)
 local folder = workspace:FindFirstChild(LocalPlayer.Name .. "SpawnedInToys")
 if not folder then
 folder = workspace:WaitForChild(LocalPlayer.Name .. "SpawnedInToys", 5)
 end
 if folder then
 local blob = folder:WaitForChild("CreatureBlobman", 5)
 if blob then
 Library:Notify(L("Blobman заспавнен!", "Blobman spawned!"), 3)
 return blob
 end
 end
 return nil
end

-- Спавним если надо и сажаем игрока на сиденье блоба
bmKickingInProgress = false -- флаг: идёт кик — не пересоздавать блобман!

function sitOnBlobman()
 local char = LocalPlayer.Character
 local hrp = char and char:FindFirstChild("HumanoidRootPart")
 local hum = char and char:FindFirstChild("Humanoid")
 if not hrp or not hum then return false end
 local folder = workspace:FindFirstChild(LocalPlayer.Name .. "SpawnedInToys")
 local blob = folder and folder:FindFirstChild("CreatureBlobman")
 -- ЧИСТКА: если старый блобман есть, но сиденье сл��мано/занято — уничтожаем!
 -- НО НЕ во время кика!
 if blob and not bmKickingInProgress then
 local seat = blob:FindFirstChild("VehicleSeat")
 if not seat or (seat and seat.Occupant and seat.Occupant ~= hum) then
 pcall(function()
 local destroyRem = ReplicatedStorage:FindFirstChild("MenuToys")
 destroyRem = destroyRem and destroyRem:FindFirstChild("DestroyToy")
 if destroyRem then destroyRem:FireServer(blob) end
 end)
 -- ждём удаления старого блобмана
 local dw = tick()
 while folder and folder:FindFirstChild("CreatureBlobman") and tick() - dw < 2 do
 task.wait(0.05)
 end
 blob = nil
 end
 end
 if not blob then
 blob = spawnBlobman()
 task.wait(0.5)
 end
 if not blob then return false end
 local seat = blob:WaitForChild("VehicleSeat", 5)
 if not seat then return false end
 -- если сиденье занято кем-то другим — уничтожаем блобмана и спавним новый
 if seat.Occupant and seat.Occupant ~= hum then
 pcall(function()
 local destroyRem = ReplicatedStorage:FindFirstChild("MenuToys")
 destroyRem = destroyRem and destroyRem:FindFirstChild("DestroyToy")
 if destroyRem then destroyRem:FireServer(blob) end
 end)
 task.wait(0.3)
 blob = spawnBlobman()
 if not blob then return false end
 seat = blob:WaitForChild("VehicleSeat", 5)
 if not seat then return false end
 end
 local t = tick()
 repeat
 if not hum.SeatPart then
 hrp.CFrame = seat.CFrame + Vector3.new(0, 1, 0)
 hrp.AssemblyLinearVelocity = Vector3.zero
 seat:Sit(hum)
 end
 RunService.Heartbeat:Wait()
 until hum.SeatPart == seat or tick() - t > 3
 return hum.SeatPart == seat
end

function bmKickTarget(targetName, keepGoing, reacquire, maxSeconds)
-- 9rr LoopKickBlob 1:1
    local myChar = LocalPlayer.Character
    local myRoot = myChar and myChar:FindFirstChild("HumanoidRootPart")
    if not myRoot then return end

    local fnStart = tick()
    bmKickingInProgress = true

    local myHum = myChar and myChar:FindFirstChildOfClass("Humanoid")
    local seat = myHum and myHum.SeatPart
    if not (seat and seat.Parent and seat.Parent.Name == "CreatureBlobman") then
        if not sitOnBlobman() then
            Library:Notify(L("Kick: blobman sit failed", "Kick: blobman sit failed"), 3)
            bmKickingInProgress = false
            return
        end
        task.wait(0.3)
    end

    local GE = GE_Bloodman or ReplicatedStorage:FindFirstChild("GrabEvents")
    if not GE then
        Library:Notify(L("Kick: GrabEvents not found", "Kick: GrabEvents not found"), 3)
        bmKickingInProgress = false
        return
    end

    local savedPos = myRoot.CFrame
    local dragging = false
    local grabStartTime = 0
    local kickHeight = Options.KickOffsetY.Value or 15

    -- 9rr: обновляем myChar/myRoot один раз в начале, потом внутри цикла не переопределяем
    myChar = LocalPlayer.Character
    myRoot = myChar and myChar:FindFirstChild("HumanoidRootPart")

    while keepGoing() do
        if maxSeconds and (tick() - fnStart) > maxSeconds then break end

        local target = Players:FindFirstChild(targetName)
        if not target or not target.Parent or not target.Character then
            if not reacquire then break end
            dragging = false
            grabStartTime = 0
            RunService.Heartbeat:Wait()
            continue
        end

        local tChar = target.Character
        local tRoot = tChar:FindFirstChild("HumanoidRootPart")
        local tHum = tChar:FindFirstChild("Humanoid")

        seat = myChar and myChar.Humanoid and myChar.Humanoid.SeatPart

        if tRoot and tHum and tHum.Health > 0 then
            tRoot.AssemblyLinearVelocity = Vector3.zero
            tRoot.Velocity = Vector3.zero

            if seat then
                local blobman = seat.Parent
                local remoteFolder = blobman:FindFirstChild("BlobmanSeatAndOwnerScript")
                local grab = remoteFolder and remoteFolder:FindFirstChild("CreatureGrab")
                local drop = remoteFolder and remoteFolder:FindFirstChild("CreatureDrop")

                local L_Det = blobman:FindFirstChild("LeftDetector")
                local R_Det = blobman:FindFirstChild("RightDetector")
                local L_Weld = L_Det and (L_Det:FindFirstChild("LeftWeld") or L_Det:FindFirstChild("RigidConstraint"))
                local R_Weld = R_Det and (R_Det:FindFirstChild("RightWeld") or R_Det:FindFirstChild("RigidConstraint"))

                if grab and drop and L_Weld and R_Weld then
                    pcall(function()
                        grab:FireServer(L_Det, tRoot, L_Weld)
                        grab:FireServer(R_Det, tRoot, R_Weld)
                        drop:FireServer(L_Weld, tRoot)
                        drop:FireServer(R_Weld, tRoot)
                    end)
                end
            end

            if not dragging then
                myRoot.CFrame = tRoot.CFrame
                if GE then
                    pcall(function()
                        tHum.PlatformStand = true
                        if GE.SetNetworkOwner then GE.SetNetworkOwner:FireServer(tRoot, myRoot.CFrame) end
                        if GE.CreateGrabLine then GE.CreateGrabLine:FireServer(tRoot, Vector3.zero, tRoot.Position, false) end
                    end)
                end

                if grabStartTime == 0 then grabStartTime = tick() end
                if tick() - grabStartTime > 0.3 then
                    dragging = true
                    grabStartTime = 0
                end
            else
                local lockPos = savedPos * CFrame.new(0, kickHeight, 0)
                myRoot.CFrame = savedPos
                tRoot.CFrame = lockPos

                if GE then
                    pcall(function()
                        tHum.PlatformStand = true
                        if GE.SetNetworkOwner then GE.SetNetworkOwner:FireServer(tRoot, lockPos) end
                        if GE.DestroyGrabLine then GE.DestroyGrabLine:FireServer(tRoot) end
                        if GE.CreateGrabLine then GE.CreateGrabLine:FireServer(tRoot, Vector3.zero, tRoot.Position, false) end
                    end)
                end
            end
        else
            dragging = false
            grabStartTime = 0
        end

        RunService.Heartbeat:Wait()
    end

    if myRoot and savedPos then
        myRoot.CFrame = savedPos
    end
    bmKickingInProgress = false
end




function bmKickServer(keepGoing)
 for _, plr in ipairs(Players:GetPlayers()) do
 if keepGoing and not keepGoing() then return end
 if plr ~= LocalPlayer and not isFriendWhitelisted(plr) then
 bmKickTarget(plr.Name, function()
 return (not keepGoing) or keepGoing()
 end, false, 12)
 end
 end
 end

 -- ===== UI: создание groupboxes =====
 BloodmanTargets = Tabs.Bloodman:AddLeftGroupbox(L("Игроки на сервере", "Players on Server"), "users")
 BloodmanAction = Tabs.Bloodman:AddRightGroupbox(L("Действие", "Action"), "hand")

 GE_Bloodman = ReplicatedStorage:FindFirstChild("GrabEvents")
 or ReplicatedStorage:WaitForChild("GrabEvents", 10)

 bmLoopPlayer = false
 bmLoopServer = false

 function bmPlayerList()
 local list = {}
 for _, plr in ipairs(Players:GetPlayers()) do
 if plr ~= LocalPlayer then
 table.insert(list, plr.DisplayName .. " (@" .. plr.Name .. ")")
 end
 end
 return list
 end

 function bmGetPlayerByName(value)
 if not value or value == "" then return nil end
 local username = value:match("@([^)]+)")
 if username then
 return Players:FindFirstChild(username)
 end
 return Players:FindFirstChild(value)
 end

 -- === АВАТАР + СТАТИСТИКА ===
 do
  local okImg, img = pcall(function()
   return BloodmanTargets:AddImage("BloodmanAvatarDisplay", {
    Image = "rbxassetid://0",
    Size = Vector2.new(150, 150),
   })
  end)
  BloodmanAvatarImage = (okImg and img) or { SetImage = function() end }
 end

 BloodmanAvatarLabel = BloodmanTargets:AddLabel(L("<b><font color='#aaaaaa'>Цель не выбрана</font></b>", "<b><font color='#aaaaaa'>No target selected</font></b>"))

 BloodmanStatName        = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>Name:</font></b> <font color='#888888'>—</font>")
 BloodmanStatUsername    = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>Username:</font></b> <font color='#888888'>—</font>")
 BloodmanStatHealth      = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>Health:</font></b> <font color='#888888'>—</font>")
 BloodmanStatStuds        = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>Studs:</font></b> <font color='#888888'>—</font>")
 BloodmanStatCord        = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>Cord:</font></b> <font color='#888888'>—</font>")
 BloodmanStatInPlot      = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>In plot:</font></b> <font color='#888888'>—</font>")
 BloodmanStatRagdoll     = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>Ragdoll:</font></b> <font color='#888888'>—</font>")
 BloodmanStatKick        = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>Kick:</font></b> <font color='#888888'>—</font>")
 BloodmanStatLeft        = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>Left:</font></b> <font color='#888888'>—</font>")
 BloodmanStatRejoin      = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>Rejoin:</font></b> <font color='#888888'>—</font>")
 BloodmanStatLastGrab    = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>Last grab:</font></b> <font color='#888888'>None</font>")
 BloodmanStatPCLDBreak   = BloodmanTargets:AddLabel("<b><font color='#aaaaaa'>PCLD Break:</font></b> <font color='#888888'>—</font>")

 _bloodmanAvatarCurrentUid = nil

 function bmUpdateStats()
  if not Options.BloodmanTarget then return end
  local value = Options.BloodmanTarget.Value
  if not value or value == "" then return end
  local plr = bmGetPlayerByName(value)
  if not plr or not plr.Character then return end

  local char = plr.Character
  local hrp = char:FindFirstChild("HumanoidRootPart")
  local hum = char:FindFirstChildOfClass("Humanoid")
  local lpHrp = LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart")

  pcall(function() BloodmanStatName:SetText("<b><font color='#aaaaaa'>Name:</font></b> <font color='#ffffff'>" .. tostring(plr.DisplayName) .. "</font>") end)
  pcall(function() BloodmanStatUsername:SetText("<b><font color='#aaaaaa'>Username:</font></b> <font color='#ffffff'>" .. tostring(plr.Name) .. "</font>") end)

  if hum then
   local hp = math.floor(hum.Health)
   local hpMax = math.floor(hum.MaxHealth)
   local pct = hpMax > 0 and math.floor((hp / hpMax) * 100) or 0
   local color = "#55ff55"
   if pct <= 0 then color = "#ff5555"
   elseif pct <= 50 then color = "#ffff55" end
   pcall(function() BloodmanStatHealth:SetText("<b><font color='#aaaaaa'>Health:</font></b> <font color='" .. color .. "'>" .. pct .. "%</font>") end)
  end

  if hrp and lpHrp then
   local studs = math.floor((lpHrp.Position - hrp.Position).Magnitude)
   pcall(function() BloodmanStatStuds:SetText("<b><font color='#aaaaaa'>Studs:</font></b> <font color='#ffffff'>" .. studs .. "</font>") end)
  end

  if hrp then
   local pos = hrp.Position
   pcall(function() BloodmanStatCord:SetText("<b><font color='#aaaaaa'>Cord:</font></b> <font color='#ffffff'>" .. math.floor(pos.X) .. ", " .. math.floor(pos.Y) .. ", " .. math.floor(pos.Z) .. "</font>") end)
  end

  local inPlot = false
  pcall(function() inPlot = plr:FindFirstChild("InPlot") and plr.InPlot.Value or false end)
  local plotColor = inPlot and "#55ff55" or "#ff5555"
  pcall(function() BloodmanStatInPlot:SetText("<b><font color='#aaaaaa'>In plot:</font></b> <font color='" .. plotColor .. "'>" .. (inPlot and "Yes" or "No") .. "</font>") end)

  local isRagdolled = false
  if hum then
   local ragVal = hum:FindFirstChild("Ragdolled")
   isRagdolled = ragVal and ragVal.Value or false
  end
  local ragColor = isRagdolled and "#ff5555" or "#55ff55"
  pcall(function() BloodmanStatRagdoll:SetText("<b><font color='#aaaaaa'>Ragdoll:</font></b> <font color='" .. ragColor .. "'>" .. (isRagdolled and "Yes" or "No") .. "</font>") end)

  local kickText = "—"
  local kickColor = "#888888"
  pcall(function()
   local kickAttr = char:GetAttribute("KickedBy")
   if kickAttr and kickAttr ~= "" then
    kickText = tostring(kickAttr)
    kickColor = "#ff5555"
   end
  end)
  pcall(function() BloodmanStatKick:SetText("<b><font color='#aaaaaa'>Kick:</font></b> <font color='" .. kickColor .. "'>" .. kickText .. "</font>") end)

  local leftText = "—"
  pcall(function()
   local leaveTime = plr:GetAttribute("TimeUntilKick")
   if leaveTime and leaveTime > 0 then
    local h = math.floor(leaveTime / 3600)
    local m = math.floor((leaveTime % 3600) / 60)
    local s = math.floor(leaveTime % 60)
    leftText = string.format("%d (%02d:%02d:%02d)", leaveTime, h, m, s)
   end
  end)
  pcall(function() BloodmanStatLeft:SetText("<b><font color='#aaaaaa'>Left:</font></b> <font color='#ffffff'>" .. leftText .. "</font>") end)

  local rejoinText = "—"
  pcall(function()
   local rejoinTime = plr:GetAttribute("TimeUntilRejoin")
   if rejoinTime and rejoinTime > 0 then
    local h = math.floor(rejoinTime / 3600)
    local m = math.floor((rejoinTime % 3600) / 60)
    local s = math.floor(rejoinTime % 60)
    rejoinText = string.format("%d (%02d:%02d:%02d)", rejoinTime, h, m, s)
   end
  end)
  pcall(function() BloodmanStatRejoin:SetText("<b><font color='#aaaaaa'>Rejoin:</font></b> <font color='#ffffff'>" .. rejoinText .. "</font>") end)

  local lastGrabText = "None"
  local lastGrabColor = "#ff9955"
  pcall(function()
   local grabber = char:GetAttribute("LastGrabber")
   if grabber and grabber ~= "" then
    lastGrabText = tostring(grabber)
    lastGrabColor = "#ffaa55"
   end
  end)
  pcall(function() BloodmanStatLastGrab:SetText("<b><font color='#aaaaaa'>Last grab:</font></b> <font color='" .. lastGrabColor .. "'>" .. lastGrabText .. "</font>") end)

  local pcldBreak = false
  pcall(function() pcldBreak = char:GetAttribute("PCLDBreak") == true end)
  local pcldColor = pcldBreak and "#ff5555" or "#55ff55"
  pcall(function() BloodmanStatPCLDBreak:SetText("<b><font color='#aaaaaa'>PCLD Break:</font></b> <font color='" .. pcldColor .. "'>" .. (pcldBreak and "Yes" or "No") .. "</font>") end)
 end

 task.spawn(function()
  while bmAlive do
   if Options.BloodmanTarget and Options.BloodmanTarget.Value and Options.BloodmanTarget.Value ~= "" then
    pcall(bmUpdateStats)
   end
   task.wait(0.5)
  end
 end)

 function bmUpdateAvatarDisplay()
  if not Options.BloodmanTarget then return end
  local value = Options.BloodmanTarget.Value
  if not value or value == "" then
   _bloodmanAvatarCurrentUid = nil
   pcall(function() BloodmanAvatarImage:SetImage("rbxassetid://0") end)
   pcall(function() BloodmanAvatarLabel:SetText("<b><font color='#aaaaaa'>Цель не выбрана</font></b>") end)
   pcall(function() BloodmanStatName:SetText("<b><font color='#aaaaaa'>Name:</font></b> <font color='#888888'>—</font>") end)
   pcall(function() BloodmanStatUsername:SetText("<b><font color='#aaaaaa'>Username:</font></b> <font color='#888888'>—</font>") end)
   pcall(function() BloodmanStatHealth:SetText("<b><font color='#aaaaaa'>Health:</font></b> <font color='#888888'>—</font>") end)
   pcall(function() BloodmanStatStuds:SetText("<b><font color='#aaaaaa'>Studs:</font></b> <font color='#888888'>—</font>") end)
   pcall(function() BloodmanStatCord:SetText("<b><font color='#aaaaaa'>Cord:</font></b> <font color='#888888'>—</font>") end)
   pcall(function() BloodmanStatInPlot:SetText("<b><font color='#aaaaaa'>In plot:</font></b> <font color='#888888'>—</font>") end)
   pcall(function() BloodmanStatRagdoll:SetText("<b><font color='#aaaaaa'>Ragdoll:</font></b> <font color='#888888'>—</font>") end)
   pcall(function() BloodmanStatKick:SetText("<b><font color='#aaaaaa'>Kick:</font></b> <font color='#888888'>—</font>") end)
   pcall(function() BloodmanStatLeft:SetText("<b><font color='#aaaaaa'>Left:</font></b> <font color='#888888'>—</font>") end)
   pcall(function() BloodmanStatRejoin:SetText("<b><font color='#aaaaaa'>Rejoin:</font></b> <font color='#888888'>—</font>") end)
   pcall(function() BloodmanStatLastGrab:SetText("<b><font color='#aaaaaa'>Last grab:</font></b> <font color='#888888'>None</font>") end)
   pcall(function() BloodmanStatPCLDBreak:SetText("<b><font color='#aaaaaa'>PCLD Break:</font></b> <font color='#888888'>—</font>") end)
   return
  end
  local plr = bmGetPlayerByName(value)
  if not plr then
   _bloodmanAvatarCurrentUid = nil
   pcall(function() BloodmanAvatarImage:SetImage("rbxassetid://0") end)
   pcall(function() BloodmanAvatarLabel:SetText("<b><font color='#ff5555'>Игрок не найден</font></b>") end)
   return
  end
  local uid = plr.UserId
  if uid == _bloodmanAvatarCurrentUid then return end
  _bloodmanAvatarCurrentUid = uid
  pcall(function()
   BloodmanAvatarLabel:SetText("<b><font color='#ffffff'>" .. plr.DisplayName .. "</font></b> <font color='#888888'>(@" .. plr.Name .. ")</font>")
  end)
  task.spawn(function()
   local ok, content = pcall(Players.GetUserThumbnailAsync, Players, uid, Enum.ThumbnailType.HeadShot, Enum.ThumbnailSize.Size420x420)
   if ok and content and content ~= "" and plr.Parent then
    if _bloodmanAvatarCurrentUid == uid then
     pcall(function() BloodmanAvatarImage:SetImage(content) end)
    end
   end
  end)
 end

 -- ===== UI: список игроков =====
 BloodmanTargets:AddDropdown("BloodmanTarget", {
 Text = L("Цель", "Target"),
 Values = bmPlayerList(),
 Default = (bmPlayerList())[1] or nil,
 Tooltip = L("Список игроков обновляется сам", "Player list updates automatically"),
 Callback = function() bmUpdateAvatarDisplay() end,
 })

 function bmRefresh()
 if not Options.BloodmanTarget then return end
 local list = bmPlayerList()
 pcall(function() Options.BloodmanTarget:SetValues(list) end)
 local cur = Options.BloodmanTarget.Value
 local stillHere = false
 for _, n in ipairs(list) do if n == cur then stillHere = true break end end
 if (not stillHere) and #list > 0 then
 pcall(function() Options.BloodmanTarget:SetValue(list[1]) end)
 end
 bmUpdateAvatarDisplay()
 end

 track(Players.PlayerAdded:Connect(function() task.wait(0.3) bmRefresh() end))
 track(Players.PlayerRemoving:Connect(function() task.defer(bmRefresh) end))

 -- Стартовое обновление аватара и списка через 1 сек (ждём загрузки игроков)
 task.spawn(function() task.wait(1) bmRefresh(); bmUpdateAvatarDisplay() end)

 BloodmanTargets:AddButton({
 Text = L("Обновить список", "Refresh List"),
 Func = function() bmRefresh() end,
 })

 -- ===== UI: лупы тумблеры =====
 BloodmanTargets:AddToggle("BloodmanLoopPlayer", {
 Text = "Loop Player",
 Default = false,
 Tooltip = L("Держит и кикает выбранную цель, пока она не выйдет (даже после ресета)", "Holds and kicks selected target until they leave (even after reset)"),
 })

 BloodmanTargets:AddToggle("BloodmanLoopServer", {
 Text = "Loop Server",
 Default = false,
 Tooltip = L("Кикает весь сервер по кругу, пока включено", "Kicks entire server in rotation while enabled"),
 })

 BloodmanTargets:AddToggle("BloodmanSkipFriends", {
 Text = L("Не трогать друзей", "Skip Friends"),
 Default = false,
 Tooltip = L("Исключает друзей из кика по всему серверу", "Excludes friends from server-wide kick"),
 })

 -- ===== UI: кнопки один раз =====


 -- ===== UI: выбор действия =====
 BloodmanAction:AddDropdown("BloodmanMethod", {
 Text = L("Что делаем", "Action"),
 Values = { "Kick", "Bring", "Void", "Kill", "Spin Kick", "Кик2" },
 Default = "Kick",
 Tooltip = L("Работают: Кик, Бринг, Килл, Войд, Спин Кик, Кик2 (grab+blob)", "Works: Kick, Bring, Kill, Void, Spin Kick, Kick2 (grab+blob)"),
 Callback = function() end,
 })

BloodmanAction:AddSlider("BmSpamDelay", {
 Text = L("Спам задержка", "Spam Delay"),
 Default = 0.05,
 Min = 0.01,
 Max = 1,
 Rounding = 2,
 Compact = false,
 Tooltip = L("Задержка между спамом grab/drop. Меньше = быстрее", "Delay between grab/drop spam. Lower = faster"),
 Callback = function() end,
})

 -- === SPIN KICK sliders из 9rr.txt 6532-6552 ===
 BloodmanAction:AddSlider("SpinKickRadius", {
  Text = "Spin Radius",
  Default = 25,
  Min = 5,
  Max = 50,
  Rounding = 0,
  Compact = false,
  Tooltip = L("Радиус вращения вокруг цели", "Rotation radius around target"),
  Callback = function(v)
   bmSpinRadius = v
  end,
 })

 BloodmanAction:AddSlider("SpinKickSpeed", {
  Text = "Spin Speed",
  Default = 0.25,
  Min = 0.05,
  Max = 1,
  Rounding = 2,
  Compact = false,
  Tooltip = L("Скорость вращения (больше = быстрее)", "Rotation speed (higher = faster)"),
  Callback = function(v)
   bmSpinSpeed = v
  end,
 })

 BloodmanAction:AddSlider("SpinKickHeight", {
  Text = "Spin Height",
  Default = 20,
  Min = 5,
  Max = 100,
  Rounding = 0,
  Compact = false,
  Tooltip = L("Высота на которой цель вращается над тобой", "Height at which target rotates above you"),
  Callback = function(v)
   bmSpinKickHeight = v
  end,
 })

 -- KickOffsetY: bmKickTarget reads Options.KickOffsetY (in Oblivion it sits in the Target tab)
 BloodmanAction:AddSlider("KickOffsetY", {
  Text = L("Позиция Y (высота)", "Position Y (height)"),
  Default = 15,
  Min = 0,
  Max = 30,
  Rounding = 1,
  Compact = false,
  Tooltip = L("Координата Y (высота) где будет стоять игрок", "Y coordinate (height) where player will stand"),
 })

 -- ===== Auto Sit Bloodman =====
 local bmAutoSitRunning = false

 BloodmanAction:AddToggle("AutoSitBloodman", {
  Text = "Auto Sit Bloodman",
  Default = false,
  Tooltip = L("Авто-спавнит блодмана и сажает в него. Если уже сидишь — не спавнит нового.", "Auto-spawns blobman and seats you. If already seated — doesn't spawn new one."),
 })

 Toggles.AutoSitBloodman:OnChanged(function()
  if Toggles.AutoSitBloodman.Value then
   bmAutoSitRunning = true
   task.spawn(function()
    while bmAutoSitRunning do
     local char = LocalPlayer.Character
     local hum = char and char:FindFirstChild("Humanoid")
     local seat = hum and hum.SeatPart
     -- Если уже сидим на блодмане — ничего не делаем
     if seat and seat.Parent and seat.Parent.Name == "CreatureBlobman" then
      task.wait(0.5)
     else
      -- Не сидим — спавним и садимся
      local ok = sitOnBlobman()
      if not ok then
       task.wait(1)
      end
     end
    end
   end)
  else
   bmAutoSitRunning = false
  end
 end)

 -- ===== Freeze Bloodman =====
 local bmFreezeRunning = false
 local bmFreezeConn = nil
 local bmFreezeBP = nil

 BloodmanAction:AddToggle("FreezeBloodman", {
  Text = "Freeze Bloodman",
  Default = false,
  Tooltip = L("Замораживает блодмана на месте — не можешь двигаться.", "Freezes blobman in place — cannot move."),
 })
 Toggles.FreezeBloodman:OnChanged(function()
  if Toggles.FreezeBloodman.Value then
   bmFreezeRunning = true
   bmFreezeConn = RunService.Heartbeat:Connect(function()
    if not bmFreezeRunning then return end
    local char = LocalPlayer.Character
    local hum = char and char:FindFirstChild("Humanoid")
    if not hum then return end
    local seat = hum.SeatPart
    if not (seat and seat.Parent and seat.Parent.Name == "CreatureBlobman") then return end
    local blob = seat.Parent
    local root = blob:FindFirstChild("HumanoidRootPart") or blob.PrimaryPart
    if not root then return end
    -- Замораживаем скорость
    pcall(function()
     root.AssemblyLinearVelocity = Vector3.zero
     root.AssemblyAngularVelocity = Vector3.zero
    end)
    -- BodyPosition чтобы не двигался
    if not bmFreezeBP or not bmFreezeBP.Parent then
     bmFreezeBP = Instance.new("BodyPosition")
     bmFreezeBP.Name = "BmFreezeBP"
     bmFreezeBP.P = 50000
     bmFreezeBP.D = 1000
     bmFreezeBP.MaxForce = Vector3.new(math.huge, math.huge, math.huge)
     bmFreezeBP.Position = root.Position
     bmFreezeBP.Parent = root
    else
     bmFreezeBP.Position = root.Position
    end
   end)
  else
   bmFreezeRunning = false
   if bmFreezeConn then bmFreezeConn:Disconnect(); bmFreezeConn = nil end
   if bmFreezeBP and bmFreezeBP.Parent then bmFreezeBP:Destroy() end
   bmFreezeBP = nil
  end
 end)

 -- Проверка выбранного метода
-- ==============================================
-- КИК2 — Loop Kick (grab + blob) из Ragalic
-- Grab через RightDetector, затем держит в воздухе на blob
-- ==============================================
function bmGrabBlobKickTarget(targetName, keepGoing)
    local myChar = LocalPlayer.Character
    local myHum = myChar and myChar:FindFirstChild("Humanoid")
    local seat = myHum and myHum.SeatPart
    if not (seat and seat.Parent and seat.Parent.Name == "CreatureBlobman") then
        Library:Notify(L("Кик2: сядь на блобмана", "Kick2: sit on blobman"), 3)
        return
    end

    local RS = ReplicatedStorage
    local GE = RS:FindFirstChild("GrabEvents")
    if not GE then
        Library:Notify(L("Кик2: GrabEvents не найден", "Kick2: GrabEvents not found"), 3)
        return
    end

    local blob = seat.Parent
    local blobRoot = blob:FindFirstChild("HumanoidRootPart") or blob.PrimaryPart
    local scriptObj = blob:FindFirstChild("BlobmanSeatAndOwnerScript")
    local CG = scriptObj and scriptObj:FindFirstChild("CreatureGrab")
    local CD = scriptObj and scriptObj:FindFirstChild("CreatureDrop")
    local R_Det = blob:FindFirstChild("RightDetector")
    local R_Weld = R_Det and (R_Det:FindFirstChild("RightWeld") or R_Det:FindFirstChildWhichIsA("Weld"))

    if not (blobRoot and CG and CD and R_Det) then
        Library:Notify(L("Кик2: не найдены части блобмана", "Kick2: blobman parts not found"), 3)
        return
    end

    local SavedPos = blobRoot.CFrame
    local target = Players:FindFirstChild(targetName)
    if not target or not target.Character then return end
    local tChar = target.Character
    local tRoot = tChar:FindFirstChild("HumanoidRootPart")
    if not tRoot then return end

    -- Фаза 1: подлет к цели (0.35 сек)
    local bringStart = tick()
    while tick() - bringStart < 0.35 do
        if not keepGoing() then return end
        blobRoot.CFrame = tRoot.CFrame
        blobRoot.Velocity = Vector3.zero
        pcall(function()
            if CG and R_Det then
                CG:FireServer(R_Det, tRoot, R_Weld)
            end
            GE.CreateGrabLine:FireServer(tRoot, Vector3.zero, tRoot.Position, false)
            GE.SetNetworkOwner:FireServer(tRoot, blobRoot.CFrame)
        end)
        RunService.Heartbeat:Wait()
    end
    blobRoot.CFrame = SavedPos
    blobRoot.Velocity = Vector3.zero
    task.wait(0.05)

    -- Фаза 2: держим в воздухе, спам grab/drop
    local packetTimer = 0
    while keepGoing() do
        target = Players:FindFirstChild(targetName)
        if not target or not target.Parent or not target.Character then break end
        tChar = target.Character
        tRoot = tChar:FindFirstChild("HumanoidRootPart")
        local tHum = tChar:FindFirstChild("Humanoid")

        if tRoot and tHum and tHum.Health > 0 and blobRoot then
            blobRoot.CFrame = SavedPos
            blobRoot.Velocity = Vector3.zero
            local lockPos = SavedPos * CFrame.new(0, 23, 0)
            tRoot.CFrame = lockPos
            tRoot.Velocity = Vector3.zero
            tRoot.RotVelocity = Vector3.zero
            if tick() - packetTimer > 0.05 then
                packetTimer = tick()
                pcall(function()
                    tHum.PlatformStand = true
                    tHum.Sit = true
                    GE.SetNetworkOwner:FireServer(tRoot, lockPos)
                    if R_Det then
                        local weld = R_Det:FindFirstChild("RightWeld") or R_Det:FindFirstChildWhichIsA("Weld")
                        if weld then
                            CD:FireServer(weld)
                        end
                    end
                    GE.DestroyGrabLine:FireServer(tRoot)
                    if R_Det then
                        CG:FireServer(R_Det, tRoot, R_Weld)
                    end
                    GE.CreateGrabLine:FireServer(tRoot, Vector3.zero, tRoot.Position, false)
                end)
            end
        else
            blobRoot.CFrame = SavedPos
            blobRoot.Velocity = Vector3.zero
        end
        RunService.Heartbeat:Wait()
    end

    -- Возврат
    if blobRoot then
        blobRoot.CFrame = SavedPos
        blobRoot.Velocity = Vector3.zero
    end
end

 function bmCheckMethod()
                local m = (Options.BloodmanMethod and Options.BloodmanMethod.Value) or "Kick"
                if m == "Kick" or m == "Bring" or m == "Kill" or m == "Void" or m == "Spin Kick" or m == "Кик2" then
                        return true
                end
                Library:Notify("Bloodman: неизвестный метод " .. m, 4)
                return false
        end

 -- ===== Логика тумблеров =====
 Toggles.BloodmanLoopPlayer:OnChanged(function()
 if Toggles.BloodmanLoopPlayer.Value then
 if not bmCheckMethod() then
 Toggles.BloodmanLoopPlayer:SetValue(false)
 return
 end
 local rawValue = Options.BloodmanTarget and Options.BloodmanTarget.Value or ""
 local targetPlayer = bmGetPlayerByName(rawValue)
 local targetName = targetPlayer and targetPlayer.Name or ""
 if not targetName or targetName == "" then
 Library:Notify(L("Bloodman: выбери игрока", "Bloodman: select a player"), 3)
 Toggles.BloodmanLoopPlayer:SetValue(false)
 return
 end
 local m = (Options.BloodmanMethod and Options.BloodmanMethod.Value) or "Kick"
 bmLoopPlayer = true
 task.spawn(function()
                                Library:Notify("Bloodman: луп-" .. (m == "Bring" and "bring" or "kick") .. " " .. targetName, 2)
                                if m == "Bring" then
                                        bmBringTarget(targetName, function() return bmLoopPlayer end, true, nil)
                                elseif m == "Kill" then
                                        bmKillTarget(targetName, function() return bmLoopPlayer end, true, nil)
                                elseif m == "Void" then
                                        bmVoidTarget(targetName, function() return bmLoopPlayer end, true, nil)
                                elseif m == "Spin Kick" then
                                        bmSpinKickTarget(targetName, function() return bmLoopPlayer end, true, nil)
                                elseif m == "Кик2" then
                                        bmGrabBlobKickTarget(targetName, function() return bmLoopPlayer end)
                                else
                                        bmKickTarget(targetName, function() return bmLoopPlayer end, true, nil)
                                end
 bmLoopPlayer = false
 if Toggles.BloodmanLoopPlayer.Value then
 Toggles.BloodmanLoopPlayer:SetValue(false)
 end
 end)
 else
 bmLoopPlayer = false
 end
 end)

 Toggles.BloodmanLoopServer:OnChanged(function()
 if Toggles.BloodmanLoopServer.Value then
 if not bmCheckMethod() then
 Toggles.BloodmanLoopServer:SetValue(false)
 return
 end
 bmLoopServer = true
 task.spawn(function()
 local m = (Options.BloodmanMethod and Options.BloodmanMethod.Value) or "Kick"
                        Library:Notify("Bloodman: луп-" .. (m == "Bring" and "bring" or "kick") .. " сервера", 2)
                        while bmLoopServer do
                                if m == "Bring" then
                                        bmBringServer(function() return bmLoopServer end)
                                elseif m == "Kill" then
                                        bmKillServer(function() return bmLoopServer end)
                                elseif m == "Void" then
                                        bmVoidServer(function() return bmLoopServer end)
                                elseif m == "Spin Kick" then
                                        bmSpinKickServer(function() return bmLoopServer end)
                                elseif m == "Kick" then
                                        bmKickServer(function() return bmLoopServer end)
                                end
                                task.wait(0.2)
 end
 end)
 else
 bmLoopServer = false
 end
 end)

 -- Skip friends handler Bloodman
 Toggles.BloodmanSkipFriends:OnChanged(function()
  _friendWhitelistEnabled = Toggles.BloodmanSkipFriends.Value
  if _friendWhitelistEnabled then
   task.spawn(function()
    LoadFriendsIntoWhitelist()
   end)
  else
   _friendWhitelist = {}
  end
 end)

-- BRING через блобмана как кик, но тащит цель к тебе
function bmBringTarget(targetName, keepGoing, reacquire, maxSeconds)
fnStart = tick()
bringSavedPos = nil
grabbed = false
myHRP = nil

while keepGoing() do
 if maxSeconds and (tick() - fnStart) > maxSeconds then break end

 local target = Players:FindFirstChild(targetName)
 if not target then
  if not reacquire then break end
  grabbed = false
  RunService.Heartbeat:Wait()
  continue
 end

 local char = LocalPlayer.Character
 local myHum = char and char:FindFirstChildOfClass("Humanoid")
 myHRP = char and char:FindFirstChild("HumanoidRootPart")
 if not (myHum and myHRP) then
  RunService.Heartbeat:Wait()
  continue
 end

 if not bringSavedPos then
  bringSavedPos = myHRP.CFrame
 end

 -- Sit on blobman
 local seat = myHum.SeatPart
 if not (seat and seat.Parent and seat.Parent.Name == "CreatureBlobman") then
  if not bmKickingInProgress then
   if not sitOnBlobman() then
    RunService.Heartbeat:Wait()
    continue
   end
   task.wait(0.1)
   seat = myHum.SeatPart
   if seat and seat.Parent then
    local br = seat.Parent:FindFirstChild("HumanoidRootPart") or seat.Parent.PrimaryPart
    if br then
     br.CFrame = bringSavedPos
     br.AssemblyLinearVelocity = Vector3.zero
    end
   end
   myHRP.CFrame = bringSavedPos
   myHRP.AssemblyLinearVelocity = Vector3.zero
   RunService.Heartbeat:Wait()
   continue
  else
   RunService.Heartbeat:Wait()
   continue
  end
 end

 local blob = seat.Parent
 local blobRoot = blob:FindFirstChild("HumanoidRootPart") or blob.PrimaryPart

 local tChar = target.Character
 local tRoot = tChar and tChar:FindFirstChild("HumanoidRootPart")
 local tHum = tChar and tChar:FindFirstChildOfClass("Humanoid")
 if not (tRoot and tHum and tHum.Health > 0) then
  grabbed = false
  if not reacquire then break end
  RunService.Heartbeat:Wait()
  continue
 end

 bmKickingInProgress = true

 -- Find grab remotes
 local remoteFolder = blob:FindFirstChild("BlobmanSeatAndOwnerScript")
 local grab = remoteFolder and remoteFolder:FindFirstChild("CreatureGrab")
 local L_Det = blob:FindFirstChild("LeftDetector")
 local R_Det = blob:FindFirstChild("RightDetector")
 local L_Weld = L_Det and (L_Det:FindFirstChild("LeftWeld") or L_Det:FindFirstChild("RigidConstraint"))
 local R_Weld = R_Det and (R_Det:FindFirstChild("RightWeld") or R_Det:FindFirstChild("RigidConstraint"))

 if not grabbed then
  -- Phase 1: Move near target and grab
  myHRP.CFrame = tRoot.CFrame
  if blobRoot then blobRoot.CFrame = tRoot.CFrame end
  if grab and L_Weld and R_Weld then
   pcall(function()
    grab:FireServer(L_Det, tRoot, L_Weld)
    grab:FireServer(R_Det, tRoot, R_Weld)
   end)
  end
  task.wait(0.5)
  grabbed = true

  -- Phase 2: Bring target back to saved position
  myHRP.CFrame = bringSavedPos
  myHRP.AssemblyLinearVelocity = Vector3.zero
  if blobRoot then
   blobRoot.CFrame = bringSavedPos
   blobRoot.AssemblyLinearVelocity = Vector3.zero
  end
  -- Take ownership and teleport target to us
  pcall(function()
   GE_Bloodman.SetNetworkOwner:FireServer(tRoot, bringSavedPos * CFrame.new(0, 0, 3))
   tRoot.CFrame = bringSavedPos * CFrame.new(0, 0, 3)
   tRoot.AssemblyLinearVelocity = Vector3.zero
  end)
  -- Fire grab again to hold at new position
  if grab and L_Weld and R_Weld then
   pcall(function()
    grab:FireServer(L_Det, tRoot, L_Weld)
    grab:FireServer(R_Det, tRoot, R_Weld)
   end)
  end

  -- For button not reacquire: STOP after bringing target back
  if not reacquire then
   task.wait(0.3)
   if grab and L_Weld and R_Weld then
    pcall(function()
     grab:FireServer(L_Det, tRoot, L_Weld)
     grab:FireServer(R_Det, tRoot, R_Weld)
    end)
   end
   break
  end
 end

 -- For loop reacquire: keep holding target at saved position
 if grabbed and reacquire then
  myHRP.CFrame = bringSavedPos
  myHRP.AssemblyLinearVelocity = Vector3.zero
  if blobRoot then
   blobRoot.CFrame = bringSavedPos
   blobRoot.AssemblyLinearVelocity = Vector3.zero
  end
  pcall(function()
   if (tRoot.Position - myHRP.Position).Magnitude > 15 then
    GE_Bloodman.SetNetworkOwner:FireServer(tRoot, bringSavedPos * CFrame.new(0, 0, 3))
    tRoot.CFrame = bringSavedPos * CFrame.new(0, 0, 3)
    tRoot.AssemblyLinearVelocity = Vector3.zero
   end
  end)
  if grab and L_Weld and R_Weld then
   pcall(function()
    grab:FireServer(L_Det, tRoot, L_Weld)
    grab:FireServer(R_Det, tRoot, R_Weld)
   end)
  end
 end

 RunService.Heartbeat:Wait()
end

-- Cleanup DON'T destroy blobman!
bmKickingInProgress = false
if myHRP and myHRP.Parent then
 myHRP.CFrame = bringSavedPos or myHRP.CFrame
 myHRP.AssemblyLinearVelocity = Vector3.zero
end
bringSavedPos = nil
end

function bmBringServer(keepGoing)
 for _, plr in ipairs(Players:GetPlayers()) do
 if keepGoing and not keepGoing() then return end
 if plr ~= LocalPlayer then
 bmBringTarget(plr.Name, function()
 return (not keepGoing) or keepGoing()
 end, false, 12)
 end
 end
end

-- Граб через блобмана хватает и держит цель рядом
function bmGrabTarget(targetName, keepGoing, reacquire, maxSeconds)
fnStart = tick()
grabSavedPos = nil
dragging = false
grabStartTime = 0
blobRoot = nil

while keepGoing() do
 if maxSeconds and (tick() - fnStart) > maxSeconds then break end

 local target = Players:FindFirstChild(targetName)
 if not target then break end

 local char = LocalPlayer.Character
 local myHum = char and char:FindFirstChildOfClass("Humanoid")
 local myHRP = char and char:FindFirstChild("HumanoidRootPart")
 if not (myHum and myHRP) then
 RunService.Heartbeat:Wait()
 continue
 end

 if not grabSavedPos then
 grabSavedPos = myHRP.CFrame
 end

 local seat = myHum.SeatPart
 if not (seat and seat.Parent and seat.Parent.Name == "CreatureBlobman") then
 if not bmKickingInProgress then
 if not sitOnBlobman() then
 RunService.Heartbeat:Wait()
 continue
 end
 task.wait(0.1)
 seat = myHum.SeatPart
 if seat and seat.Parent then
 blobRoot = seat.Parent:FindFirstChild("HumanoidRootPart") or seat.Parent.PrimaryPart
 if blobRoot then
 blobRoot.CFrame = grabSavedPos
 blobRoot.AssemblyLinearVelocity = Vector3.zero
 end
 end
 myHRP.CFrame = grabSavedPos
 myHRP.AssemblyLinearVelocity = Vector3.zero
 RunService.Heartbeat:Wait()
 continue
 else
 RunService.Heartbeat:Wait()
 continue
 end
 end

 local blob = seat.Parent
 blobRoot = blob:FindFirstChild("HumanoidRootPart") or blob.PrimaryPart

 myHRP.CFrame = grabSavedPos
 myHRP.AssemblyLinearVelocity = Vector3.zero
 if blobRoot then
 blobRoot.CFrame = grabSavedPos
 blobRoot.AssemblyLinearVelocity = Vector3.zero
 end

 local tChar = target.Character
 local tRoot = tChar and tChar:FindFirstChild("HumanoidRootPart")
 local tHum = tChar and tChar:FindFirstChild("Humanoid")
 if not (tRoot and tHum and tHum.Health > 0) then
 dragging = false
 grabStartTime = 0
 RunService.Heartbeat:Wait()
 continue
 end

 bmKickingInProgress = true

 local remoteFolder = blob:FindFirstChild("BlobmanSeatAndOwnerScript")
 local grab = remoteFolder and remoteFolder:FindFirstChild("CreatureGrab")
 local drop = remoteFolder and remoteFolder:FindFirstChild("CreatureDrop")
 local L_Det = blob:FindFirstChild("LeftDetector")
 local R_Det = blob:FindFirstChild("RightDetector")
 local L_Weld = L_Det and (L_Det:FindFirstChild("LeftWeld") or L_Det:FindFirstChild("RigidConstraint"))
 local R_Weld = R_Det and (R_Det:FindFirstChild("RightWeld") or R_Det:FindFirstChild("RigidConstraint"))

 if grab and drop and L_Weld and R_Weld then
 pcall(function()
 grab:FireServer(L_Det, tRoot, L_Weld)
 grab:FireServer(R_Det, tRoot, R_Weld)
 drop:FireServer(L_Weld, tRoot)
 drop:FireServer(R_Weld, tRoot)
 end)
 end

 if not dragging then
 myHRP.CFrame = tRoot.CFrame
 if blobRoot then blobRoot.CFrame = tRoot.CFrame end
 pcall(function()
 tHum.PlatformStand = true
 tRoot.AssemblyLinearVelocity = Vector3.zero
 GE_Bloodman.SetNetworkOwner:FireServer(tRoot, myHRP.CFrame)
 if createGrabLineEvent then
 createGrabLineEvent:FireServer(tRoot, Vector3.zero, tRoot.Position, false)
 end
 end)

 if grabStartTime == 0 then grabStartTime = tick() end
 if tick() - grabStartTime > getKickGrabWait() then
 dragging = true
 grabStartTime = 0
 end
 else
 local holdPos = grabSavedPos * CFrame.new(0, 0, 3)
 myHRP.CFrame = grabSavedPos
 myHRP.AssemblyLinearVelocity = Vector3.zero
 if blobRoot then
 blobRoot.CFrame = grabSavedPos
 blobRoot.AssemblyLinearVelocity = Vector3.zero
 end

 pcall(function()
 tRoot.CFrame = holdPos
 tRoot.AssemblyLinearVelocity = Vector3.zero
 tHum.PlatformStand = true
 GE_Bloodman.SetNetworkOwner:FireServer(tRoot, holdPos)
 GE_Bloodman.DestroyGrabLine:FireServer(tRoot)
 if createGrabLineEvent then
 createGrabLineEvent:FireServer(tRoot, Vector3.zero, tRoot.Position, false)
 end
 end)
 end

 RunService.Heartbeat:Wait()
end

bmKickingInProgress = false
if myHRP and myHRP.Parent then
 myHRP.CFrame = grabSavedPos or myHRP.CFrame
 myHRP.AssemblyLinearVelocity = Vector3.zero
end
grabSavedPos = nil
dragging = false

folder = workspace:FindFirstChild(LocalPlayer.Name .. "SpawnedInToys")
blobToDestroy = folder and folder:FindFirstChild("CreatureBlobman")
if blobToDestroy then
 local destroyRem = ReplicatedStorage:FindFirstChild("MenuToys")
 destroyRem = destroyRem and destroyRem:FindFirstChild("DestroyToy")
 if destroyRem then destroyRem:FireServer(blobToDestroy) end
end
end

function bmGrabServer(keepGoing)
 for _, plr in ipairs(Players:GetPlayers()) do
 if keepGoing and not keepGoing() then return end
 if plr ~= LocalPlayer then
 bmGrabTarget(plr.Name, function()
 return (not keepGoing) or keepGoing()
 end, false, 12)
 end
 end
end



-- ===== BLOODMAN KILL перенос из кряк.txt: blobKickAction с RigType-трюком =====

-- ==============================================
-- SPIN KICK — логика из 9rr SpinLoopKick
-- Вращается вокруг цели на blobman → забирает ownership → поднимает на высоту
-- Точная логика из 9rr SpinLoopKick (6554-6688)
-- ==============================================
bmSpinAngle = 0
bmSpinRadius = 25
bmSpinSpeed = 0.25
bmSpinKickHeight = 20

function bmSpinKickTarget(targetName, keepGoing, reacquire, maxSeconds)
-- 9rr SpinLoopKick 1:1
    local myChar = LocalPlayer.Character
    local myRoot = myChar and myChar:FindFirstChild("HumanoidRootPart")
    if not myRoot then return end

    local fnStart = tick()
    bmKickingInProgress = true

    local myHum = myChar and myChar:FindFirstChildOfClass("Humanoid")
    local seat = myHum and myHum.SeatPart
    if not (seat and seat.Parent and seat.Parent.Name == "CreatureBlobman") then
        if not sitOnBlobman() then
            Library:Notify(L("Spin Kick: blobman sit failed", "Spin Kick: blobman sit failed"), 3)
            bmKickingInProgress = false
            return
        end
        task.wait(0.3)
    end

    local GE = GE_Bloodman or ReplicatedStorage:FindFirstChild("GrabEvents")
    if not GE then
        Library:Notify(L("Spin Kick: GrabEvents not found", "Spin Kick: GrabEvents not found"), 3)
        bmKickingInProgress = false
        return
    end

    local savedPos = myRoot.CFrame
    local spinAngle = 0
    local dragging = false
    local grabStartTime = 0
    local spinRadius = bmSpinRadius or 25
    local spinSpeed = bmSpinSpeed or 0.25
    local customKickHeight = bmSpinKickHeight or 20

    myChar = LocalPlayer.Character
    myRoot = myChar and myChar:FindFirstChild("HumanoidRootPart")

    while keepGoing() do
        if maxSeconds and (tick() - fnStart) > maxSeconds then break end

        local target = Players:FindFirstChild(targetName)
        if not target or not target.Parent or not target.Character then
            if not reacquire then break end
            dragging = false
            grabStartTime = 0
            RunService.Heartbeat:Wait()
            continue
        end

        local tChar = target.Character
        local tRoot = tChar:FindFirstChild("HumanoidRootPart")
        local tHum = tChar:FindFirstChild("Humanoid")

        seat = myChar and myChar.Humanoid and myChar.Humanoid.SeatPart

        if tRoot and tHum and tHum.Health > 0 then
            tRoot.AssemblyLinearVelocity = Vector3.zero
            tRoot.Velocity = Vector3.zero

            if seat then
                local blobman = seat.Parent
                local remoteFolder = blobman:FindFirstChild("BlobmanSeatAndOwnerScript")
                local grab = remoteFolder and remoteFolder:FindFirstChild("CreatureGrab")
                local drop = remoteFolder and remoteFolder:FindFirstChild("CreatureDrop")

                local L_Det = blobman:FindFirstChild("LeftDetector")
                local R_Det = blobman:FindFirstChild("RightDetector")
                local L_Weld = L_Det and (L_Det:FindFirstChild("LeftWeld") or L_Det:FindFirstChild("RigidConstraint"))
                local R_Weld = R_Det and (R_Det:FindFirstChild("RightWeld") or R_Det:FindFirstChild("RigidConstraint"))

                if grab and drop and L_Weld and R_Weld then
                    pcall(function()
                        grab:FireServer(L_Det, tRoot, L_Weld)
                        grab:FireServer(R_Det, tRoot, R_Weld)
                        drop:FireServer(L_Weld, tRoot)
                        drop:FireServer(R_Weld, tRoot)
                    end)
                end
            end

            if not dragging then
                spinAngle = spinAngle + spinSpeed
                if spinAngle > 6.28 then spinAngle = 0 end

                local x = math.cos(spinAngle) * spinRadius
                local z = math.sin(spinAngle) * spinRadius

                myRoot.CFrame = tRoot.CFrame * CFrame.new(x, 0, z)

                if GE then
                    pcall(function()
                        tHum.PlatformStand = true
                        if GE.SetNetworkOwner then GE.SetNetworkOwner:FireServer(tRoot, myRoot.CFrame) end
                        if GE.CreateGrabLine then GE.CreateGrabLine:FireServer(tRoot, Vector3.zero, tRoot.Position, false) end
                    end)
                end

                if grabStartTime == 0 then grabStartTime = tick() end
                if tick() - grabStartTime > 0.3 then
                    dragging = true
                    grabStartTime = 0
                end
            else
                spinAngle = spinAngle + spinSpeed
                if spinAngle > 6.28 then spinAngle = 0 end

                local x = math.cos(spinAngle) * spinRadius
                local z = math.sin(spinAngle) * spinRadius

                myRoot.CFrame = tRoot.CFrame * CFrame.new(x, 0, z)

                local lockPos = savedPos * CFrame.new(0, customKickHeight, 0)
                tRoot.CFrame = lockPos

                if GE then
                    pcall(function()
                        tHum.PlatformStand = true
                        if GE.SetNetworkOwner then GE.SetNetworkOwner:FireServer(tRoot, lockPos) end
                        if GE.DestroyGrabLine then GE.DestroyGrabLine:FireServer(tRoot) end
                        if GE.CreateGrabLine then GE.CreateGrabLine:FireServer(tRoot, Vector3.zero, tRoot.Position, false) end
                    end)
                end
            end
        else
            dragging = false
            grabStartTime = 0
        end

        RunService.Heartbeat:Wait()
    end

    if myRoot and savedPos then
        myRoot.CFrame = savedPos
    end
    bmKickingInProgress = false
end


function bmSpinKickServer(keepGoing)
    for _, plr in ipairs(Players:GetPlayers()) do
        if keepGoing and not keepGoing() then return end
        if plr ~= LocalPlayer then
            bmSpinKickTarget(plr.Name, function()
                return (not keepGoing) or keepGoing()
            end, false, 12)
        end
    end
end

function bmKillTarget(targetName, keepGoing, reacquire, maxSeconds)
fnStart = tick()
killSavedPos = nil
highPos = nil
myHRP = nil  -- объявляем ВНЕ цикла, чтобы финальная очистка работала

-- Вспомогательная функция: проверить, владеем ли целью через Head.PartOwner
local function isOwningTarget(targetHead)
    if not targetHead then return false end
    local po = targetHead:FindFirstChild("PartOwner")
    return po and po.Value == LocalPlayer.Name
end

while keepGoing() do
 if maxSeconds and (tick() - fnStart) > maxSeconds then break end

 local target = Players:FindFirstChild(targetName)
 if not target then
  if not reacquire then break end
  RunService.Heartbeat:Wait()
  continue
 end

 local char = LocalPlayer.Character
 local myHum = char and char:FindFirstChildOfClass("Humanoid")
 local myHRP = char and char:FindFirstChild("HumanoidRootPart")
 if not (myHum and myHRP) then
  RunService.Heartbeat:Wait()
  continue
 end

 -- 1. Сохраняем позицию, поднимаемся на 500 вверх
 if not killSavedPos then
  killSavedPos = myHRP.CFrame
  highPos = killSavedPos * CFrame.new(0, 500, 0)
  myHRP.CFrame = highPos
  myHRP.AssemblyLinearVelocity = Vector3.zero
  task.wait(0.1)
 end

 -- 2. Сесть на блобмана если не сидим
 local seat = myHum.SeatPart
 if not (seat and seat.Parent and seat.Parent.Name == "CreatureBlobman") then
  if not bmKickingInProgress then
   if not sitOnBlobman() then
    RunService.Heartbeat:Wait()
    continue
   end
   task.wait(0.1)
   seat = myHum.SeatPart
   if seat and seat.Parent then
    local br = seat.Parent:FindFirstChild("HumanoidRootPart") or seat.Parent.PrimaryPart
    if br then
     br.CFrame = highPos
     br.AssemblyLinearVelocity = Vector3.zero
    end
   end
   myHRP.CFrame = highPos
   myHRP.AssemblyLinearVelocity = Vector3.zero
   RunService.Heartbeat:Wait()
   continue
  else
   RunService.Heartbeat:Wait()
   continue
  end
 end

 local blob = seat.Parent
 local blobRoot = blob:FindFirstChild("HumanoidRootPart") or blob.PrimaryPart

 -- Держим себя на highPos
 myHRP.CFrame = highPos
 myHRP.AssemblyLinearVelocity = Vector3.zero

 local tChar = target.Character
 local tRoot = tChar and tChar:FindFirstChild("HumanoidRootPart")
 local tHead = tChar and tChar:FindFirstChild("Head")
 local tHum = tChar and tChar:FindFirstChildOfClass("Humanoid")
 if not (tRoot and tHum and tHum.Health > 0) then
  RunService.Heartbeat:Wait()
  continue
 end

 bmKickingInProgress = true

 -- 3. БЛОБМАН ИДЁТ К ЦЕЛИ не я!
 if blobRoot then
  blobRoot.CFrame = tRoot.CFrame + Vector3.new(0, 5, 0)
  blobRoot.AssemblyLinearVelocity = Vector3.zero
 end
 task.wait(0.1)

 -- 4. ЗАБИРАЕМ OWNERSHIP ЦЕЛИ SetNetworkOwner
 pcall(function() GE_Bloodman.SetNetworkOwner:FireServer(tRoot, myHRP.CFrame) end)
 task.wait(0.1)
 pcall(function() GE_Bloodman.SetNetworkOwner:FireServer(tRoot, myHRP.CFrame) end)
 task.wait(0.1)

 -- 5. СПАМ CreatureGrab обеими руками 10 раз с интервалом 0.05
 local script = blob:FindFirstChild("BlobmanSeatAndOwnerScript")
 local L_Det = blob:FindFirstChild("LeftDetector")
 local R_Det = blob:FindFirstChild("RightDetector")
 local L_Weld = L_Det and (L_Det:FindFirstChild("LeftWeld") or L_Det:FindFirstChild("RigidConstraint"))
 local R_Weld = R_Det and (R_Det:FindFirstChild("RightWeld") or R_Det:FindFirstChild("RigidConstraint"))

 if script and (L_Det or R_Det) and (L_Weld or R_Weld) then
  local grab = script:FindFirstChild("CreatureGrab")
  local release = script:FindFirstChild("CreatureRelease")
  local drop = script:FindFirstChild("CreatureDrop")
  if grab then
   for _ = 1, 10 do
    if not keepGoing() then break end
    pcall(function()
     if L_Det and L_Weld then grab:FireServer(L_Det, tRoot, L_Weld) end
     if R_Det and R_Weld then grab:FireServer(R_Det, tRoot, R_Weld) end
    end)
    task.wait(0.05)
   end
  end
 end
 task.wait(0.2)

 -- 6. КИЛЛ без проверки PartOwner — просто выполняем
 -- Парализуем
 pcall(function()
  tHum.BreakJointsOnDeath = false
  tHum.WalkSpeed = 0
  tHum.JumpPower = 0
  tHum.PlatformStand = true
 end)

 -- RigType-трюк из кряка
 if tHum.SeatPart == nil then
  pcall(function()
   if tHum.RigType ~= Enum.HumanoidRigType.R15 then
    tHum.RigType = Enum.HumanoidRigType.R15
   end
   if tHum.RigType ~= Enum.HumanoidRigType.R6 then
    tHum.RigType = Enum.HumanoidRigType.R6
   end
   if tHum.RigType ~= Enum.HumanoidRigType.R15 then
    tHum.RigType = Enum.HumanoidRigType.R15
   end
  end)
 end
 task.wait(0.05)

 -- Финальный спам grab + release
 if script and L_Det and L_Weld then
  pcall(function()
   local grab = script:FindFirstChild("CreatureGrab")
   local release = script:FindFirstChild("CreatureRelease")
   if grab and release then
    for _ = 1, 4 do
     grab:FireServer(L_Det, tRoot, L_Weld)
     task.wait(0.05)
     release:FireServer(L_Weld, tRoot)
    end
   end
  end)
 end

 -- КИЛЛ — используем fling как в BlobKick из unstable.txt 11945
 -- НЕ используем ChangeStateDead / Health=0 — это клиентский фейк
 -- Вместо этого: SetNetworkOwner спам → AssemblyLinearVelocity 0, 1e10, 0 вверх
 pcall(function() GE_Bloodman.SetNetworkOwner:FireServer(tRoot, tRoot.CFrame) end)
 task.wait(0.05)
 pcall(function() tRoot.AssemblyLinearVelocity = Vector3.new(0, 1e10, 0) end)
 task.wait(0.05)
 -- Дополнительный fling через граб+релиз как unstable BlobKick line 11945-11950
 if script and L_Det and L_Weld then
  pcall(function()
   local grab = script:FindFirstChild("CreatureGrab")
   local release = script:FindFirstChild("CreatureRelease")
   if grab and release then
    for _ = 1, 4 do
     grab:FireServer(L_Det, tRoot, L_Weld)
     task.wait(0.05)
     release:FireServer(L_Weld, tRoot)
    end
   end
  end)
 end
 -- Финальный fling 10 млрд вверх
 pcall(function() tRoot.AssemblyLinearVelocity = Vector3.new(0, 1e10, 0) end)
 task.wait(0.1)

 -- Ещё спам после килла
 if script and L_Det and L_Weld then
  pcall(function()
   local grab = script:FindFirstChild("CreatureGrab")
   local release = script:FindFirstChild("CreatureRelease")
   if grab and release then
    for _ = 1, 4 do
     grab:FireServer(L_Det, tRoot, L_Weld)
     task.wait(0.05)
     release:FireServer(L_Weld, tRoot)
    end
   end
  end)
 end

 -- 6. Возвращаем блобман на highPos он у нас
 if blobRoot then
  blobRoot.CFrame = highPos
  blobRoot.AssemblyLinearVelocity = Vector3.zero
 end
 myHRP.CFrame = highPos
 myHRP.AssemblyLinearVelocity = Vector3.zero

 bmKickingInProgress = false

 if not reacquire then break end

 RunService.Heartbeat:Wait()
end

-- Финальная очистка: возвращаем игрока на землю killSavedPos
bmKickingInProgress = false
finalChar = LocalPlayer.Character
finalHRP = finalChar and finalChar:FindFirstChild("HumanoidRootPart")
if finalHRP and killSavedPos then
 finalHRP.CFrame = killSavedPos
 finalHRP.AssemblyLinearVelocity = Vector3.zero
end
killSavedPos = nil
highPos = nil
end

function bmKillServer(keepGoing)
while (not keepGoing or keepGoing()) do
 for _, plr in ipairs(Players:GetPlayers()) do
  if plr ~= LocalPlayer and plr.Character then
   local tHum = plr.Character:FindFirstChildOfClass("Humanoid")
   if tHum and tHum.Health > 0 then
    bmKillTarget(plr.Name, function() return true end, false, 8)
   end
  end
 end
 task.wait(0.2)
end
end

-- ===== BLOODMAN VOID телепорт цели в далёкую точку + BodyPosition lock =====
function bmVoidTarget(targetName, keepGoing, reacquire, maxSeconds)
fnStart = tick()
voidSavedPos = nil
highPos = nil
myHRP = nil  -- объявляем ВНЕ цикла, чтобы финальная очистка работала

-- Вспомогательная функция: проверить, владеем ли целью через Head.PartOwner
local function isOwningTarget(targetHead)
    if not targetHead then return false end
    local po = targetHead:FindFirstChild("PartOwner")
    return po and po.Value == LocalPlayer.Name
end

while keepGoing() do
 if maxSeconds and (tick() - fnStart) > maxSeconds then break end

 local target = Players:FindFirstChild(targetName)
 if not target then
  if not reacquire then break end
  RunService.Heartbeat:Wait()
  continue
 end

 local char = LocalPlayer.Character
 local myHum = char and char:FindFirstChildOfClass("Humanoid")
 local myHRP = char and char:FindFirstChild("HumanoidRootPart")
 if not (myHum and myHRP) then
  RunService.Heartbeat:Wait()
  continue
 end

 -- 1. Сохраняем позицию, поднимаемся на 500 вверх
 if not voidSavedPos then
  voidSavedPos = myHRP.CFrame
  highPos = voidSavedPos * CFrame.new(0, 500, 0)
  myHRP.CFrame = highPos
  myHRP.AssemblyLinearVelocity = Vector3.zero
  task.wait(0.1)
 end

 -- 2. Сесть на блобмана если не сидим
 local seat = myHum.SeatPart
 if not (seat and seat.Parent and seat.Parent.Name == "CreatureBlobman") then
  if not bmKickingInProgress then
   if not sitOnBlobman() then
    RunService.Heartbeat:Wait()
    continue
   end
   task.wait(0.1)
   seat = myHum.SeatPart
   if seat and seat.Parent then
    local br = seat.Parent:FindFirstChild("HumanoidRootPart") or seat.Parent.PrimaryPart
    if br then
     br.CFrame = highPos
     br.AssemblyLinearVelocity = Vector3.zero
    end
   end
   myHRP.CFrame = highPos
   myHRP.AssemblyLinearVelocity = Vector3.zero
   RunService.Heartbeat:Wait()
   continue
  else
   RunService.Heartbeat:Wait()
   continue
  end
 end

 local blob = seat.Parent
 local blobRoot = blob:FindFirstChild("HumanoidRootPart") or blob.PrimaryPart

 -- Держим себя на highPos
 myHRP.CFrame = highPos
 myHRP.AssemblyLinearVelocity = Vector3.zero

 local tChar = target.Character
 local tRoot = tChar and tChar:FindFirstChild("HumanoidRootPart")
 local tHead = tChar and tChar:FindFirstChild("Head")
 local tHum = tChar and tChar:FindFirstChildOfClass("Humanoid")
 if not (tRoot and tHum and tHum.Health > 0) then
  RunService.Heartbeat:Wait()
  continue
 end

 bmKickingInProgress = true

 -- 3. БЛОБМАН ИДЁТ К ЦЕЛИ не я!
 if blobRoot then
  blobRoot.CFrame = tRoot.CFrame + Vector3.new(0, 5, 0)
  blobRoot.AssemblyLinearVelocity = Vector3.zero
 end
 task.wait(0.1)

 -- 4. ЗАБИРАЕМ OWNERSHIP ЦЕЛИ SetNetworkOwner
 pcall(function() GE_Bloodman.SetNetworkOwner:FireServer(tRoot, myHRP.CFrame) end)
 task.wait(0.1)
 pcall(function() GE_Bloodman.SetNetworkOwner:FireServer(tRoot, myHRP.CFrame) end)
 task.wait(0.1)

 -- 5. СПАМ CreatureGrab обеими руками 10 раз с интервалом 0.05
 local script = blob:FindFirstChild("BlobmanSeatAndOwnerScript")
 local L_Det = blob:FindFirstChild("LeftDetector")
 local R_Det = blob:FindFirstChild("RightDetector")
 local L_Weld = L_Det and (L_Det:FindFirstChild("LeftWeld") or L_Det:FindFirstChild("RigidConstraint"))
 local R_Weld = R_Det and (R_Det:FindFirstChild("RightWeld") or R_Det:FindFirstChild("RigidConstraint"))

 if script and (L_Det or R_Det) and (L_Weld or R_Weld) then
  local grab = script:FindFirstChild("CreatureGrab")
  local release = script:FindFirstChild("CreatureRelease")
  local drop = script:FindFirstChild("CreatureDrop")
  if grab then
   for _ = 1, 10 do
    if not keepGoing() then break end
    pcall(function()
     if L_Det and L_Weld then grab:FireServer(L_Det, tRoot, L_Weld) end
     if R_Det and R_Weld then grab:FireServer(R_Det, tRoot, R_Weld) end
    end)
    task.wait(0.05)
   end
  end
 end
 task.wait(0.2)

 -- 6. ТЕЛЕПОРТ ЦЕЛИ В ВОЙД без проверки PartOwner — просто выполняем
 -- Парализуем цель
 pcall(function()
  tHum.PlatformStand = true
  tHum.WalkSpeed = 0
  tHum.JumpPower = 0
 end)

 -- 8 циклов: сдвигаем цель вниз на 100000 + BodyVelocity -9e9 как Void Aura, только сильнее
 for _ = 1, 8 do
  pcall(function()
   tRoot.CFrame = tRoot.CFrame - Vector3.new(0, 100000, 0)
   local bv2 = Instance.new("BodyVelocity", tRoot)
   bv2.Velocity = Vector3.new(0, -9e9, 0)
   bv2.MaxForce = Vector3.one * math.huge
   game:GetService("Debris"):AddItem(bv2, 0.1)
  end)
  task.wait(0.05)
 end

 -- Спам ремок блобмана для удержания цели пока та падает
 if script and L_Det and L_Weld then
  pcall(function()
   local grab = script:FindFirstChild("CreatureGrab")
   local release = script:FindFirstChild("CreatureRelease")
   local drop = script:FindFirstChild("CreatureDrop")
   for _ = 1, 3 do
    if grab then grab:FireServer(L_Det, tRoot, L_Weld) end
    task.wait(0.05)
    if drop then drop:FireServer(L_Weld, tRoot) end
    if release then release:FireServer(L_Weld, tRoot) end
    task.wait(0.05)
   end
  end)
 end

 -- Финальный пушёк вниз на 1 000 000 + BodyVelocity на 0.5 сек
 pcall(function()
  tRoot.CFrame = tRoot.CFrame - Vector3.new(0, 1000000, 0)
  local bvFinal = Instance.new("BodyVelocity", tRoot)
  bvFinal.Velocity = Vector3.new(0, -9e9, 0)
  bvFinal.MaxForce = Vector3.one * math.huge
  game:GetService("Debris"):AddItem(bvFinal, 0.5)
 end)
 task.wait(0.3)

 -- 6. Возвращаем блобман на highPos он у нас
 if blobRoot then
  blobRoot.CFrame = highPos
  blobRoot.AssemblyLinearVelocity = Vector3.zero
 end
 myHRP.CFrame = highPos
 myHRP.AssemblyLinearVelocity = Vector3.zero

 bmKickingInProgress = false

 if not reacquire then break end

 RunService.Heartbeat:Wait()
end

-- Финальная очистка: возвращаем игрока на землю voidSavedPos
bmKickingInProgress = false
finalChar = LocalPlayer.Character
finalHRP = finalChar and finalChar:FindFirstChild("HumanoidRootPart")
if finalHRP and voidSavedPos then
 finalHRP.CFrame = voidSavedPos
 finalHRP.AssemblyLinearVelocity = Vector3.zero
end
voidSavedPos = nil
highPos = nil
end

function bmVoidServer(keepGoing)
while (not keepGoing or keepGoing()) do
 for _, plr in ipairs(Players:GetPlayers()) do
  if plr ~= LocalPlayer and plr.Character then
   local tHum = plr.Character:FindFirstChildOfClass("Humanoid")
   if tHum and tHum.Health > 0 then
    bmVoidTarget(plr.Name, function() return true end, false, 8)
   end
  end
 end
 task.wait(0.2)
end
end

end

---------------------------------------------------------------- menu buttons: Lock removed, Toggle button pure AMOLED black
do
	local function fixButtons()
		local roots = {}
		if Library.ScreenGui then
			roots[#roots + 1] = Library.ScreenGui
		end
		pcall(function()
			if Library.Gui then
				roots[#roots + 1] = Library.Gui
			end
		end)
		pcall(function()
			local pg = LocalPlayer:FindFirstChild("PlayerGui")
			if pg then
				for _, sg in ipairs(pg:GetChildren()) do
					if sg:IsA("ScreenGui") and sg.Name:lower():find("obsidian") then
						roots[#roots + 1] = sg
					end
				end
			end
		end)
		for _, sg in ipairs(roots) do
			for _, c in ipairs(sg:GetDescendants()) do
				if c:IsA("TextButton") or c:IsA("ImageButton") then
					local t = (c:IsA("TextButton") and c.Text) or ""
					local nm = c.Name
					if t == "Lock" or t == "Unlock" or nm == "Lock" or nm == "Unlock" or nm:lower():find("lock") then
						c:Destroy()
					elseif t == "Toggle" or nm == "Toggle" then
						pcall(function()
							c.BackgroundColor3 = Color3.new(0, 0, 0)
							c.BackgroundTransparency = 0
						end)
					end
				end
			end
		end
	end
	pcall(fixButtons)
	local acc = 0
	track(RunService.Heartbeat:Connect(function(dt)
		acc = acc + dt
		if acc >= 0.5 then
			acc = 0
			pcall(fixButtons)
		end
	end))
end

env.TesmaCleanup = unloadAll
print("[Tesma] build 5 loaded")
