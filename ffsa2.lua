--============================================================
-- FISH FOR SEA ANIMALS
-- AUTO FISH FARM + AUTO HULLBREAKER (AUTO CAMERA-LOCK / WORLD-AIM FIX)
--
-- Combined workflow:
--   1. Farm fish normally.
--   2. Auto-join Hullbreaker when its Join window opens.
--   3. At 15 seconds before the spawn/start timestamp, pause
--      fishing and turn off FishMode.
--   4. Wait for the game's own teleport and SubBoss intro.
--   5. Auto-skip the intro when the game's Skip button exists.
--   6. Use the native SubHarpoon / BossReel client modules.
--   7. Detect the SubBoss End event and auto-press Continue
--      on the actual BossVictory GUI.
--   8. Wait until the player has left the SubBoss session,
--      then reactivate FishMode and resume auto-farming.
--
-- Press TURN ON to start the combined automation.
-- Press TURN OFF to stop both systems.
--============================================================

--============================================================
-- SERVICES
--============================================================

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")

local LocalPlayer = Players.LocalPlayer
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui")
local Remotes = ReplicatedStorage:WaitForChild("Remotes")

-- Fishing remotes
local FishMode = Remotes:WaitForChild("FishMode")
local Cast = Remotes:WaitForChild("Cast")
local Land = Remotes:WaitForChild("Land")
local CastDone = Remotes:WaitForChild("CastDone")
local SetSetting = Remotes:WaitForChild("SetSetting")

-- Hullbreaker remote
local SubBossRemote = Remotes:WaitForChild("SubBoss")

-- Shared data
local Shared = ReplicatedStorage:WaitForChild("Shared")
local Economy = require(Shared:WaitForChild("Economy"))
local Config = require(Shared:WaitForChild("Config"))
local SubBoss = Economy.SubBoss

local Animals
pcall(function()
    Animals = require(Shared:WaitForChild("Animals"))
end)

--============================================================
-- LOAD NATIVE HULLBREAKER CLIENT MODULES
--============================================================

local Client = LocalPlayer:WaitForChild("PlayerScripts")
    :WaitForChild("Client")

local SubBossFolder = Client:WaitForChild("SubBoss")

local SubHarpoon = require(
    SubBossFolder:WaitForChild("SubHarpoon")
)

local SubFleet = require(
    SubBossFolder:WaitForChild("SubFleet")
)

local SubPilot = require(
    SubBossFolder:WaitForChild("SubPilot")
)

--============================================================
-- CONFIGURATION
--============================================================

local CFG = {
    -- Fishing farm settings (preserved from the supplied script)
    CastPower = 0.9999999999999999,
    CycleCooldown = 3.15,
    MinCooldown = 0.01,
    CastToLandDelay = 0.00001,
    World = 2,
    KeepFishing = true,
    ReEnterFishMode = false,

    -- Boss scheduling
    PauseBeforeBossSeconds = 15,
    JoinRetry = 1.5,

    -- Boss actions
    CombatInterval = 0.075,
    SkipRetry = 1,
    ContinueRetry = 1,

    -- Resume only after the game has fully exited the boss
    ReturnStableSeconds = 1.25,
}

local AUTO_JOIN = true
local AUTO_SKIP_INTRO = true
local AUTO_HARPOON = true
local AUTO_REEL = true
local AUTO_CONTINUE = true

--============================================================
-- MASTER / FARM / BOSS STATE
--============================================================

local env = (type(getgenv) == "function" and getgenv()) or _G

local automationEnabled = false
local automationGeneration = 0
local farmPaused = false
local farmBusy = false
local fishModeActive = false

local farmThread = nil
local bossThread = nil

local cycles = 0
local fails = 0
local farmStartedAt = 0
local lastCatchAt = 0

local lastJoinAttempt = 0
local lastSkipAttempt = 0
local lastContinueAttempt = 0
local lastCombatAction = 0

local bossSessionSeen = false
local bossEndSeen = false
local bossWon = false
local continueWasActivated = false
local victoryGuiSeen = false
local returnStableAt = nil

local bossStatus = "BOSS: WAITING"

-- Harpoon state is tracked from the game's actual server replies.
-- SubHarpoon.press() returns no success value, so never assume that
-- a click resulted in a cast until Hooked/Missed/Unhooked arrives.
local harpoonPending = false
local harpoonPendingAt = 0
local harpoonRetryAt = 0
local lastHarpoonEvent = "none"
local lastHarpoonEventAt = 0
local lastHarpoonResetAt = 0
local lastTargetDiagnostic = ""
local lastTargetDiagnosticAt = 0

--============================================================
-- BASIC HELPERS
--============================================================

local function invoke(remote, ...)
    local ok, result = pcall(remote.InvokeServer, remote, ...)
    if not ok then
        return nil, tostring(result)
    end
    return result
end

local function sendCastDone()
    pcall(CastDone.FireServer, CastDone)
end

local function characterParts()
    local char = LocalPlayer.Character
    if not char then
        return nil
    end

    local hum = char:FindFirstChildOfClass("Humanoid")
    local hrp = char:FindFirstChild("HumanoidRootPart")

    if not (hum and hrp and hum.Health > 0) then
        return nil
    end

    return char, hum, hrp
end

local function safeSubPilotIsOn()
    local ok, result = pcall(function()
        return SubPilot.isOn()
    end)

    return ok and result == true
end

local function safeSubHarpoonIsHooked()
    local ok, result = pcall(function()
        return SubHarpoon.isHooked()
    end)

    return ok and result == true
end

local function getSubBossState()
    return workspace:GetAttribute("SubBossState") or ""
end

local function getSubBossStartTime()
    local value = workspace:GetAttribute("SubBossStartAt")
    if type(value) == "number" then
        return value
    end
    return nil
end

local function secondsUntilBossStart()
    if getSubBossState() ~= "Join" then
        return nil
    end

    local startAt = getSubBossStartTime()
    if not startAt then
        return nil
    end

    return math.max(
        0,
        startAt - workspace:GetServerTimeNow()
    )
end

--============================================================
-- FISH FARM: ORIGINAL CHARACTER / DOCK LOGIC
--============================================================

local function standOnPad()
    if farmPaused or not automationEnabled then
        return false
    end

    local char, hum, hrp = characterParts()
    if not char then
        return false
    end

    local map = workspace:WaitForChild("Map")
    local world = map:WaitForChild("World" .. CFG.World)
    local dock = world:WaitForChild("FishingDock")
    local zone = dock:WaitForChild("CastZone")
    local deck = dock:FindFirstChild("Deck")

    local half = zone.Size / 2

    local pos = zone.CFrame:PointToWorldSpace(
        Vector3.new(0, 0, -half.Z + 2.5)
    )

    if deck then
        local deckTop = deck.Position.Y + deck.Size.Y / 2

        pos = Vector3.new(
            pos.X,
            deckTop + (hum.HipHeight or 2) + hrp.Size.Y / 2 + 0.2,
            pos.Z
        )
    end

    -- Recheck immediately before moving the character.
    if farmPaused or not automationEnabled then
        return false
    end

    char:PivotTo(
        CFrame.lookAt(
            pos,
            pos + Vector3.new(0, 0, -1)
        )
    )

    hrp.AssemblyLinearVelocity = Vector3.zero

    return true
end

local function killScenes()
    local gui = PlayerGui:FindFirstChild("Cutscene")
    if gui then
        gui.Enabled = false
    end

    local cam = workspace.CurrentCamera
    if cam then
        cam.CameraType = Enum.CameraType.Custom
    end

    for _, name in ipairs({
        "SpectateCatch",
        "SpectateBobber",
        "Bobber",
        "FishPOV",
        "Reveal",
        "WaterCover",
    }) do
        local inst = workspace:FindFirstChild(name)
        if inst then
            inst:Destroy()
        end
    end
end

--============================================================
-- FISH FARM: CATCH LABELS / LOGGING
--============================================================

local function fishLabel(result)
    if Animals then
        local ok, name = pcall(Animals.displayName, {
            Id = result.Id,
            Mutation = result.Mutation,
            Size = result.Size,
        })

        if ok and name then
            return tostring(name)
        end
    end

    return tostring(result.Id or "unknown")
end

local function fishRarity(result)
    if Animals then
        local ok, data = pcall(Animals.get, result.Id)

        if ok and data and data.Rarity then
            return tostring(data.Rarity)
        end
    end

    return tostring(result.Rarity or "?")
end

local function logCatch(result)
    local now = os.clock()
    local elapsed = now - lastCatchAt
    lastCatchAt = now

    local bits = {
        ("catch #%d"):format(cycles),
        fishLabel(result),
        fishRarity(result),
    }

    if result.Mutation then
        table.insert(bits, tostring(result.Mutation))
    end

    local weight = tonumber(result.Weight)
    if weight and weight > 0 then
        table.insert(bits, ("wt %.1f"):format(weight))
    end

    table.insert(bits, ("%.2fs"):format(elapsed))
    table.insert(bits, ("uid %s"):format(tostring(result.Uid or "?")))

    print("[fishfarm] " .. table.concat(bits, " | "))
end

--============================================================
-- FISH FARM: ONE CAST / LAND CYCLE
--============================================================

local function castOnce()
    if not automationEnabled or farmPaused then
        return false, "paused"
    end

    if not standOnPad() then
        return false, "no live character or farming paused"
    end

    if farmPaused or not automationEnabled then
        return false, "paused"
    end

    killScenes()

    if CFG.ReEnterFishMode then
        local _, err = invoke(FishMode, true)
        if err then
            return false, "FishMode: " .. err
        end
        fishModeActive = true
    end

    if farmPaused or not automationEnabled then
        sendCastDone()
        return false, "paused"
    end

    local result, err = invoke(Cast, CFG.CastPower)

    if err or type(result) ~= "table" or not result.ok then
        sendCastDone()
        return false, err or (result and result.msg) or "Cast rejected"
    end

    -- If the boss scheduler paused farming while Cast was
    -- returning, end this cycle instead of starting another.
    if farmPaused or not automationEnabled then
        sendCastDone()
        return false, "paused"
    end

    task.wait(CFG.CastToLandDelay)

    if farmPaused or not automationEnabled then
        sendCastDone()
        return false, "paused"
    end

    local _, landErr = invoke(Land, true)

    if landErr then
        sendCastDone()
        return false, "Land: " .. landErr
    end

    if not farmPaused and automationEnabled then
        killScenes()
    end

    sendCastDone()

    return true, result
end

--============================================================
-- FISH MODE CONTROL
--============================================================

local function enableFishMode()
    if not automationEnabled or farmPaused or fishModeActive then
        return false
    end

    pcall(SetSetting.FireServer, SetSetting, "KeepFishing", CFG.KeepFishing)

    local _, err = invoke(FishMode, true)

    if err then
        fails += 1
        warn("[fishfarm] FishMode(true) failed: " .. tostring(err))
        return false
    end

    fishModeActive = true
    task.wait(0.15)

    return true
end

local function disableFishMode()
    sendCastDone()

    if fishModeActive then
        local _, err = invoke(FishMode, false)

        if err then
            warn("[fishfarm] FishMode(false) failed: " .. tostring(err))
        end

        fishModeActive = false
    end
end

--============================================================
-- GUI: FISH FARM PANEL
--============================================================

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "FishFarmUI"
screenGui.ResetOnSpawn = false
screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
screenGui.Parent = PlayerGui

local main = Instance.new("Frame")
main.Name = "Main"
main.Size = UDim2.fromOffset(290, 174)
main.Position = UDim2.fromOffset(24, 132)
main.BackgroundColor3 = Color3.fromRGB(14, 14, 20)
main.BorderSizePixel = 0
main.Parent = screenGui

local mainCorner = Instance.new("UICorner")
mainCorner.CornerRadius = UDim.new(0, 10)
mainCorner.Parent = main

local bar = Instance.new("Frame")
bar.Name = "Bar"
bar.Size = UDim2.new(1, 0, 0, 34)
bar.BackgroundColor3 = Color3.fromRGB(22, 26, 38)
bar.BorderSizePixel = 0
bar.Parent = main

local barCorner = Instance.new("UICorner")
barCorner.CornerRadius = UDim.new(0, 10)
barCorner.Parent = bar

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, -46, 1, 0)
title.Position = UDim2.fromOffset(12, 0)
title.BackgroundTransparency = 1
title.Font = Enum.Font.GothamBold
title.Text = "FISH FARM  •  HULLBREAKER"
title.TextColor3 = Color3.new(1, 1, 1)
title.TextSize = 13
title.TextXAlignment = Enum.TextXAlignment.Left
title.Parent = bar

local dot = Instance.new("Frame")
dot.Name = "Dot"
dot.AnchorPoint = Vector2.new(1, 0.5)
dot.Position = UDim2.new(1, -14, 0.5, 0)
dot.Size = UDim2.fromOffset(10, 10)
dot.BackgroundColor3 = Color3.fromRGB(240, 70, 70)
dot.BorderSizePixel = 0
dot.Parent = bar

local dotCorner = Instance.new("UICorner")
dotCorner.CornerRadius = UDim.new(1, 0)
dotCorner.Parent = dot

local toggle = Instance.new("TextButton")
toggle.Name = "Toggle"
toggle.Size = UDim2.new(1, -24, 0, 42)
toggle.Position = UDim2.fromOffset(12, 48)
toggle.BackgroundColor3 = Color3.fromRGB(190, 60, 70)
toggle.BorderSizePixel = 0
toggle.Font = Enum.Font.GothamBold
toggle.Text = "TURN ON"
toggle.TextColor3 = Color3.new(1, 1, 1)
toggle.TextSize = 16
toggle.Parent = main

local toggleCorner = Instance.new("UICorner")
toggleCorner.CornerRadius = UDim.new(0, 8)
toggleCorner.Parent = toggle

local status = Instance.new("TextLabel")
status.Name = "Status"
status.Size = UDim2.new(1, -24, 0, 32)
status.Position = UDim2.fromOffset(12, 99)
status.BackgroundTransparency = 1
status.Font = Enum.Font.Gotham
status.Text = "CASTS 0  |  ERRORS 0"
status.TextColor3 = Color3.fromRGB(180, 190, 210)
status.TextSize = 13
status.TextXAlignment = Enum.TextXAlignment.Left
status.Parent = main

local hint = Instance.new("TextLabel")
hint.Size = UDim2.new(1, -24, 0, 26)
hint.Position = UDim2.fromOffset(12, 137)
hint.BackgroundTransparency = 1
hint.Font = Enum.Font.Gotham
hint.Text = "drag the bar  •  console logs catches"
hint.TextColor3 = Color3.fromRGB(120, 130, 150)
hint.TextSize = 10
hint.TextWrapped = true
hint.TextXAlignment = Enum.TextXAlignment.Left
hint.Parent = main

local function refreshHud()
    toggle.Text = automationEnabled and "TURN OFF" or "TURN ON"

    if not automationEnabled then
        toggle.BackgroundColor3 = Color3.fromRGB(190, 60, 70)
        dot.BackgroundColor3 = Color3.fromRGB(240, 70, 70)
    elseif farmPaused then
        toggle.BackgroundColor3 = Color3.fromRGB(190, 125, 35)
        dot.BackgroundColor3 = Color3.fromRGB(255, 190, 65)
    else
        toggle.BackgroundColor3 = Color3.fromRGB(40, 170, 90)
        dot.BackgroundColor3 = Color3.fromRGB(90, 255, 110)
    end

    status.Text = ("CASTS %d  |  ERRORS %d"):format(cycles, fails)

    if not automationEnabled then
        hint.Text = "automation stopped"
    elseif farmPaused then
        hint.Text = bossStatus
    else
        hint.Text = bossStatus
    end
end

local function setBossStatus(message)
    bossStatus = message
    if hint and hint.Parent then
        hint.Text = message
    end
end

--============================================================
-- GUI: DRAGGING (PRESERVED)
--============================================================

local dragging = false
local dragStart
local startPos

local function overBar(x, y)
    local ap = bar.AbsolutePosition
    local as = bar.AbsoluteSize

    return x >= ap.X
        and x <= ap.X + as.X
        and y >= ap.Y
        and y <= ap.Y + as.Y
end

UserInputService.InputBegan:Connect(function(input, processed)
    if processed then
        return
    end

    local inputType = input.UserInputType

    if inputType == Enum.UserInputType.MouseButton1
        or inputType == Enum.UserInputType.Touch then

        local p = input.Position

        if overBar(p.X, p.Y) then
            dragging = true
            dragStart = Vector2.new(p.X, p.Y)
            startPos = main.Position
        end
    end
end)

UserInputService.InputChanged:Connect(function(input)
    if not dragging then
        return
    end

    local inputType = input.UserInputType

    if inputType == Enum.UserInputType.MouseMovement
        or inputType == Enum.UserInputType.Touch then

        local delta = Vector2.new(
            input.Position.X - dragStart.X,
            input.Position.Y - dragStart.Y
        )

        local camera = workspace.CurrentCamera
        if not camera then
            return
        end

        local vp = camera.ViewportSize
        local size = main.AbsoluteSize

        local x = math.clamp(
            startPos.X.Offset + delta.X,
            0,
            math.max(0, vp.X - size.X)
        )

        local y = math.clamp(
            startPos.Y.Offset + delta.Y,
            0,
            math.max(0, vp.Y - size.Y)
        )

        main.Position = UDim2.fromOffset(x, y)
    end
end)

UserInputService.InputEnded:Connect(function(input)
    local inputType = input.UserInputType

    if inputType == Enum.UserInputType.MouseButton1
        or inputType == Enum.UserInputType.Touch then

        dragging = false
    end
end)

--============================================================
-- BOSS COUNTDOWN / JOIN HELPERS
--============================================================

local function formatTime(seconds)
    seconds = math.max(0, math.ceil(seconds))

    return string.format(
        "%02d:%02d",
        math.floor(seconds / 60),
        seconds % 60
    )
end

local function getCountdownText()
    local state = getSubBossState()
    local now = workspace:GetServerTimeNow()

    if state == "Join" then
        local startAt = getSubBossStartTime() or now

        return "HULLBREAKER SPAWNS IN " ..
            formatTime(startAt - now)
    end

    if state == "Fight" then
        local endsAt = workspace:GetAttribute("SubBossEndsAt") or now

        return "HULLBREAKER FIGHT | " ..
            formatTime(endsAt - now)
    end

    local nextAt = workspace:GetAttribute("SubBossNextAt")

    if type(nextAt) == "number" then
        return "NEXT HULLBREAKER | " ..
            formatTime(nextAt - now)
    end

    return "WAITING FOR HULLBREAKER"
end

local function getJoinEligibility()
    local tutorial = LocalPlayer:GetAttribute("Tutorial") or 0

    local offered = (
        tutorial >= Config.TutorialDone
        and LocalPlayer:GetAttribute("World2Unlocked") == true
    ) or LocalPlayer:GetAttribute("SubBossInvite") == true

    local joined =
        LocalPlayer:GetAttribute("SubBossJoined") == true

    local alreadyIn =
        LocalPlayer:GetAttribute("SubBossIn") ~= nil
        or LocalPlayer:GetAttribute("BossIn") ~= nil

    local joinCount =
        workspace:GetAttribute("SubBossJoinCount") or 0

    if joined then
        return false, "ALREADY JOINED"
    end

    if alreadyIn then
        return false, "ALREADY IN ANOTHER BOSS"
    end

    if not offered then
        return false, "WORLD 2 ACCESS REQUIRED"
    end

    if joinCount >= SubBoss.MaxFighters then
        return false, "HULLBREAKER TEAM FULL"
    end

    return true, "ELIGIBLE"
end

--============================================================
-- AUTOMATIC YES / JOIN
--============================================================

local function autoJoin()
    if not AUTO_JOIN or getSubBossState() ~= "Join" then
        return false
    end

    if LocalPlayer:GetAttribute("SubBossJoined") == true then
        bossSessionSeen = true
        return false
    end

    local eligible, reason = getJoinEligibility()

    if not eligible then
        setBossStatus(reason)
        return false
    end

    if os.clock() - lastJoinAttempt < CFG.JoinRetry then
        return false
    end

    lastJoinAttempt = os.clock()

    -- Same remote action used by SubBossClient's YES callback.
    SubBossRemote:FireServer("Join")

    setBossStatus("JOIN REQUEST SENT")
    return true
end

--============================================================
-- GENERIC GUI BUTTON ACTIVATION
--============================================================

local function activateButton(button)
    if not button or not button.Parent then
        return false
    end

    if type(firesignal) == "function" then
        local ok = pcall(function()
            firesignal(button.Activated)
        end)

        if ok then
            return true
        end
    end

    local ok = pcall(function()
        button:Activate()
    end)

    if ok then
        return true
    end

    -- Input fallback for executors exposing VirtualInputManager.
    local inputOk = pcall(function()
        local VIM = game:GetService("VirtualInputManager")

        local position =
            button.AbsolutePosition + button.AbsoluteSize / 2

        VIM:SendMouseMoveEvent(
            position.X,
            position.Y,
            game
        )

        VIM:SendMouseButtonEvent(
            position.X,
            position.Y,
            0,
            true,
            game,
            0
        )

        task.wait(0.06)

        VIM:SendMouseButtonEvent(
            position.X,
            position.Y,
            0,
            false,
            game,
            0
        )
    end)

    return inputOk
end

--============================================================
-- AUTOMATIC INTRO SKIP
--============================================================

local function autoSkipIntro()
    if not AUTO_SKIP_INTRO then
        return false
    end

    -- The game only creates this button after two SubBoss fights.
    if (LocalPlayer:GetAttribute("SubBossesFought") or 0) < 2 then
        return false
    end

    local introGui = PlayerGui:FindFirstChild("SubIntroSkip")

    if not introGui or not introGui.Enabled then
        return false
    end

    local skipButton = introGui:FindFirstChild("Skip", true)

    if not skipButton or not skipButton:IsA("GuiButton") then
        return false
    end

    if not skipButton.Visible then
        return false
    end

    if os.clock() - lastSkipAttempt < CFG.SkipRetry then
        return false
    end

    lastSkipAttempt = os.clock()

    if activateButton(skipButton) then
        setBossStatus("INTRO SKIP ACTIVATED")
        return true
    end

    return false
end

--============================================================
-- AUTOMATIC VICTORY CONTINUE
--============================================================

local function autoContinueVictory()
    if not AUTO_CONTINUE or not bossEndSeen or not bossWon then
        return false
    end

    local victoryGui = PlayerGui:FindFirstChild("BossVictory")

    if not victoryGui or not victoryGui.Enabled then
        return false
    end

    victoryGuiSeen = true

    local continueButton =
        victoryGui:FindFirstChild("Continue", true)

    if not continueButton
        or not continueButton:IsA("GuiButton")
        or not continueButton.Visible then

        return false
    end

    if os.clock() - lastContinueAttempt < CFG.ContinueRetry then
        return false
    end

    lastContinueAttempt = os.clock()

    setBossStatus("VICTORY | ACTIVATING CONTINUE")

    if activateButton(continueButton) then
        continueWasActivated = true
        setBossStatus("CONTINUE ACTIVATED | WAITING TO RETURN")
        return true
    end

    return false
end

--============================================================
-- SUBBOSS REMOTE END DETECTION
--============================================================

SubBossRemote.OnClientEvent:Connect(function(action, data)
    -- These are the same replies consumed by the native SubHarpoon module.
    -- They are the authoritative local signals for harpoon state changes.
    if action == "Hooked" then
        harpoonPending = false
        lastHarpoonEvent = "Hooked"
        lastHarpoonEventAt = os.clock()
        setBossStatus("HOOK CONFIRMED | REELING")

    elseif action == "Missed" then
        harpoonPending = false
        lastHarpoonEvent = "Missed"
        lastHarpoonEventAt = os.clock()
        harpoonRetryAt = os.clock() + (SubBoss.HarpoonGap or 0.8)
        setBossStatus("HARPOON MISSED | REACQUIRING TARGET")

    elseif action == "Unhooked" then
        harpoonPending = false
        lastHarpoonEvent = "Unhooked"
        lastHarpoonEventAt = os.clock()
        harpoonRetryAt = os.clock() + (SubBoss.HarpoonGap or 0.8)
        setBossStatus("HOOK LOST | REACQUIRING TARGET")

    elseif action == "End" then
        harpoonPending = false
        bossEndSeen = true

        bossWon =
            type(data) == "table"
            and data.Won == true
            and (tonumber(data.Damage) or 0) > 0

        returnStableAt = nil

        if bossWon then
            setBossStatus("HULLBREAKER DEFEATED | WAITING FOR REWARDS")
        else
            setBossStatus("BOSS SESSION ENDED | WAITING TO RETURN")
        end
    end
end)

--============================================================
-- FISH FARM PAUSE / RESUME
--============================================================

local function pauseFarmForBoss(generation)
    if generation ~= automationGeneration or farmPaused then
        return
    end

    -- Set this first so the farm loop cannot start another cycle.
    farmPaused = true

    setBossStatus("BOSS IN 15 SECONDS | STOPPING FISH FARM")
    refreshHud()

    -- Let an already-started remote cycle finish/abort safely.
    while farmBusy do
        task.wait(0.025)
    end

    -- End the current fish cycle and exit FishMode.
    disableFishMode()

    setBossStatus("FISH FARM PAUSED | WAITING FOR HULLBREAKER TELEPORT")
    refreshHud()
end

local function resumeFarmAfterBoss()
    if not automationEnabled then
        return
    end

    bossSessionSeen = false
    bossEndSeen = false
    bossWon = false
    continueWasActivated = false
    victoryGuiSeen = false
    returnStableAt = nil

    farmPaused = false

    setBossStatus("BOSS COMPLETE | RESUMING AUTO FISH FARM")
    refreshHud()
end

local function checkBossReturn()
    if not bossEndSeen then
        return false
    end

    local state = getSubBossState()

    if state == "Fight" or state == "Join" then
        return false
    end

    if LocalPlayer:GetAttribute("SubBossIn") ~= nil then
        return false
    end

    if safeSubPilotIsOn() then
        return false
    end

    local victoryGui = PlayerGui:FindFirstChild("BossVictory")

    if victoryGui and victoryGui.Enabled then
        victoryGuiSeen = true
        return false
    end

    -- On a win, do not resume before the victory panel has appeared
    -- and either Continue was activated or the panel has closed.
    if bossWon and not victoryGuiSeen then
        return false
    end

    if not returnStableAt then
        returnStableAt = os.clock()
        return false
    end

    if os.clock() - returnStableAt < CFG.ReturnStableSeconds then
        return false
    end

    return true
end

--============================================================
-- HULLBREAKER CAMERA LOCK + WORLD TARGET AIM
--============================================================

-- SubHarpoon.aim() converts a screen coordinate into a camera ray.
-- If the Hullbreaker is behind the current camera, projecting its
-- world position produces a negative Z and the previous script gave up.
--
-- This controller instead points the camera at SubFleet.middle(), then
-- uses the center of the viewport. That makes the native SubHarpoon ray
-- pass through the actual Hullbreaker target, even if the player was
-- looking in another direction before the lock.

local CAMERA_LOCK_BIND_NAME = "AutoHullbreakerTargetCameraLock"
local cameraLockBound = false

local function getHullbreakerWorldTarget()
    -- SubFleet is the game's own source for the animated Hullbreaker pivot.
    -- It falls back to SubBossArena.Core while its local display model loads.
    local arena = workspace:FindFirstChild("SubBossArena")
    local core = arena and arena:FindFirstChild("Core")

    if not core or not core:IsA("BasePart") or not core:IsDescendantOf(workspace) then
        return nil, "WAITING FOR HULLBREAKER ARENA CORE"
    end

    local ok, middle = pcall(function()
        return SubFleet.middle()
    end)

    if not ok or typeof(middle) ~= "Vector3" then
        return nil, "HULLBREAKER MODEL NOT READY"
    end

    return middle, nil
end

local function pointCameraAtWorldTarget(camera, worldTarget)
    if not camera or not camera.Parent or typeof(worldTarget) ~= "Vector3" then
        return false
    end

    local origin = camera.CFrame.Position
    local direction = worldTarget - origin

    if direction.Magnitude < 0.05 then
        return false
    end

    -- Preserve camera position but directly rotate its viewing direction.
    -- No WorldToViewportPoint visibility check is needed: the target is
    -- deliberately brought in front of the camera before aiming.
    camera.CFrame = CFrame.lookAt(origin, worldTarget)
    return true
end

local function updateHullbreakerCameraLock()
    if not automationEnabled
        or getSubBossState() ~= "Fight"
        or LocalPlayer:GetAttribute("SubBossIn") ~= true
        or not safeSubPilotIsOn() then
        return
    end

    local camera = workspace.CurrentCamera
    if not camera then
        return
    end

    local middle = getHullbreakerWorldTarget()
    if middle then
        pointCameraAtWorldTarget(camera, middle)
    end
end

local function setHullbreakerCameraLock(enabled)
    if enabled and not cameraLockBound then
        local ok, err = pcall(function()
            RunService:BindToRenderStep(
                CAMERA_LOCK_BIND_NAME,
                Enum.RenderPriority.Camera.Value + 1,
                updateHullbreakerCameraLock
            )
        end)

        if ok then
            cameraLockBound = true
        else
            warn("[hullbreaker] Camera lock could not start: " .. tostring(err))
        end

    elseif not enabled and cameraLockBound then
        pcall(function()
            RunService:UnbindFromRenderStep(CAMERA_LOCK_BIND_NAME)
        end)

        cameraLockBound = false
    end
end

local function getTargetSolution()
    local camera = workspace.CurrentCamera
    if not camera then
        return nil, nil, "WAITING FOR CAMERA"
    end

    local builtOk, built = pcall(function()
        return SubFleet.isBuilt()
    end)

    if not builtOk or not built then
        return nil, nil, "WAITING FOR SUBMARINE FLEET SETUP"
    end

    local noseOk, nose = pcall(function()
        return SubFleet.nose(LocalPlayer)
    end)

    if not noseOk or typeof(nose) ~= "Vector3" then
        return nil, nil, "WAITING FOR LOCAL SUBMARINE NOSE"
    end

    local middle, targetError = getHullbreakerWorldTarget()
    if not middle then
        return nil, nil, targetError
    end

    -- Force the camera toward the boss immediately before producing the
    -- screen ray. This is intentionally repeated even while the render-step
    -- lock is active, so the actual firing call never depends on camera state
    -- from a previous frame.
    if not pointCameraAtWorldTarget(camera, middle) then
        return nil, nil, "COULD NOT AIM CAMERA AT HULLBREAKER"
    end

    -- The center pixel now points directly at SubFleet.middle().
    -- This works on portrait/mobile viewports and does not depend on the
    -- target having been visible before the camera lock.
    local screenPoint = camera.ViewportSize / 2

    local rayOk, ray = pcall(function()
        return camera:ViewportPointToRay(screenPoint.X, screenPoint.Y)
    end)

    if not rayOk or not ray then
        return nil, nil, "WAITING FOR TARGET RAY"
    end

    -- Reproduce SubHarpoon.aim()'s exact nearest-point calculation.
    local depth = math.max(0, (middle - ray.Origin):Dot(ray.Direction))
    local aimPoint = ray.Origin + ray.Direction * depth

    local missDistance = (aimPoint - middle).Magnitude
    local castDistance = (aimPoint - nose).Magnitude

    local latchRadius = SubBoss.LatchRadius or 34
    local harpoonRange = SubBoss.HarpoonRange or 200

    if depth <= 0 then
        return nil, nil, "TARGET RAY DID NOT REACH HULLBREAKER"
    end

    if castDistance > harpoonRange then
        return nil, nil, ("HULLBREAKER OUT OF RANGE | %.1f / %.1f STUDS"):format(
            castDistance,
            harpoonRange
        )
    end

    if missDistance > latchRadius then
        return nil, nil, ("AIM ALIGNMENT ERROR | %.2f / %.1f STUDS"):format(
            missDistance,
            latchRadius
        )
    end

    return screenPoint, {
        middle = middle,
        nose = nose,
        aimPoint = aimPoint,
        missDistance = missDistance,
        castDistance = castDistance,
        onScreen = true,
        cameraLocked = true,
    }, nil
end

--============================================================
-- HULLBREAKER FIGHT VALIDATION
--============================================================

local function canFight()
    if getSubBossState() ~= "Fight" then
        return false, "WAITING FOR FIGHT STATE"
    end

    if LocalPlayer:GetAttribute("SubBossIn") ~= true then
        return false, "WAITING FOR TELEPORT / SUBBOSS-IN"
    end

    if not safeSubPilotIsOn() then
        return false, "WAITING FOR SUBMARINE PILOT INITIALIZATION"
    end

    local character, humanoid = characterParts()
    if not character or not humanoid then
        return false, "WAITING FOR LIVE CHARACTER"
    end

    local fightAt = workspace:GetAttribute("SubBossFightAt")
    if type(fightAt) ~= "number" then
        return false, "WAITING FOR FIGHT START TIMESTAMP"
    end

    if workspace:GetServerTimeNow() < fightAt then
        return false, "WAITING FOR FIGHT START"
    end

    return true, "READY"
end

--============================================================
-- HARPOON STUCK-STATE RECOVERY
--============================================================

local function recoverStalledHarpoon()
    if not harpoonPending then
        return false
    end

    -- A valid server reply is normally Hooked or Missed. If neither
    -- arrives, SubHarpoon's private state can remain "flying" forever,
    -- causing every later press() to be ignored. Reset only after a
    -- generous timeout and never while the module says it is hooked.
    if safeSubHarpoonIsHooked() then
        harpoonPending = false
        return false
    end

    if os.clock() - harpoonPendingAt < 4.5 then
        return false
    end

    if os.clock() - lastHarpoonResetAt < 2 then
        return false
    end

    lastHarpoonResetAt = os.clock()
    harpoonPending = false
    harpoonRetryAt = os.clock() + 0.25

    pcall(function()
        SubHarpoon.setActive(false)
    end)

    task.wait(0.08)

    if getSubBossState() == "Fight"
        and LocalPlayer:GetAttribute("SubBossIn") == true
        and safeSubPilotIsOn() then

        pcall(function()
            SubHarpoon.setActive(true)
        end)
    end

    setBossStatus("NO HOOK REPLY | RESETTING HARPOON STATE")
    return true
end

--============================================================
-- HULLBREAKER HARPOON / REEL CYCLE
--============================================================

local function fightHullbreaker()
    local ready, reason = canFight()
    if not ready then
        setBossStatus(reason)
        return false
    end

    -- Match the native SubBossClient's canAct() gate by enabling the
    -- shared SubHarpoon module only after SubBossIn + SubPilot + FightAt.
    pcall(function()
        SubHarpoon.setActive(true)
    end)

    -- Reeling is permitted only after the game's Hooked event changes
    -- the native SubHarpoon state. Never send Reel just because Fight began.
    if safeSubHarpoonIsHooked() then
        harpoonPending = false

        if AUTO_REEL then
            local camera = workspace.CurrentCamera
            if not camera then
                setBossStatus("HOOKED | WAITING FOR CAMERA")
                return false
            end

            local reelOk, reelError = pcall(function()
                SubHarpoon.press(camera.ViewportSize / 2)
            end)

            if not reelOk then
                setBossStatus("REEL MODULE ERROR | " .. tostring(reelError))
                return false
            end

            setBossStatus("HOOK CONFIRMED | AUTOMATIC REELING")
            return true
        end

        return false
    end

    -- A cast is in flight: wait for the server's Hooked/Missed reply.
    if harpoonPending then
        if recoverStalledHarpoon() then
            return false
        end

        if harpoonPending then
            setBossStatus("HARPOON IN FLIGHT | WAITING FOR SERVER RESULT")
            return false
        end
    end

    if not AUTO_HARPOON then
        return false
    end

    if os.clock() < harpoonRetryAt then
        setBossStatus("HARPOON COOLDOWN | REACQUIRING TARGET")
        return false
    end

    if os.clock() - lastCombatAction < CFG.CombatInterval then
        return false
    end

    local target, solution, targetReason = getTargetSolution()

    if not target then
        -- Rate-limit unchanged diagnostic messages to avoid HUD flicker.
        if targetReason ~= lastTargetDiagnostic
            or os.clock() - lastTargetDiagnosticAt >= 1 then

            lastTargetDiagnostic = targetReason or "TARGET NOT READY"
            lastTargetDiagnosticAt = os.clock()
            setBossStatus(lastTargetDiagnostic)
        end

        return false
    end

    lastCombatAction = os.clock()

    -- The actual native SubHarpoon controller sends Harpoon(position),
    -- then switches to BossReel only after the server replies Hooked.
    local pressOk, pressError = pcall(function()
        SubHarpoon.press(target)
    end)

    if not pressOk then
        setBossStatus("HARPOON MODULE ERROR | " .. tostring(pressError))
        harpoonPending = false
        harpoonRetryAt = os.clock() + 1
        return false
    end

    harpoonPending = true
    harpoonPendingAt = os.clock()

    local visibility = solution.cameraLocked and "CAMERA LOCKED" or "AIM SET"
    setBossStatus(("VALID TARGET | %s | RANGE %.1f | AIM ERROR %.2f | WAITING HOOK"):format(
        visibility,
        solution.castDistance,
        solution.missDistance
    ))

    return true
end

--============================================================
-- FISH FARM LOOP
--============================================================

local function farmLoop(generation)
    pcall(
        SetSetting.FireServer,
        SetSetting,
        "KeepFishing",
        CFG.KeepFishing
    )

    while automationEnabled and generation == automationGeneration do

        if farmPaused then
            task.wait(0.1)

        else
            if not fishModeActive then
                farmBusy = true
                if automationEnabled and not farmPaused and generation == automationGeneration then
                    pcall(enableFishMode)
                end
                farmBusy = false
            end

            if automationEnabled and generation == automationGeneration and not farmPaused and fishModeActive then

                -- No yielding between the pause check and busy flag.
                farmBusy = true

                local ok, info

                if not farmPaused and automationEnabled and generation == automationGeneration then
                    local callOk
                    callOk, ok, info = pcall(castOnce)

                    if not callOk then
                        warn("[fishfarm] castOnce error: " .. tostring(ok))
                        ok, info = false, tostring(ok)
                    end
                else
                    ok, info = false, "paused"
                end

                farmBusy = false

                if ok then
                    cycles += 1
                    logCatch(info)

                elseif info ~= "paused" then
                    fails += 1
                    warn("[fishfarm] " .. tostring(info))

                    if fails % 3 == 0
                        and automationEnabled
                        and not farmPaused then

                        local _, err = invoke(FishMode, true)

                        if not err then
                            fishModeActive = true
                        end

                        task.wait(0.2)
                    end
                end

                refreshHud()

                -- Interruptible cooldown: boss scheduler can pause it.
                local cooldownEnds =
                    os.clock() + math.max(
                        CFG.MinCooldown,
                        CFG.CycleCooldown
                    )

                while automationEnabled
                    and generation == automationGeneration
                    and not farmPaused
                    and os.clock() < cooldownEnds do

                    task.wait(0.05)
                end
            else
                task.wait(0.1)
            end
        end
    end
end

--============================================================
-- BOSS SCHEDULER / AUTOMATION LOOP
--============================================================

local function bossLoop(generation)
    while automationEnabled and generation == automationGeneration do

        local state = getSubBossState()

        -- Keep the camera aimed at the Hullbreaker throughout the fight.
        -- Do not interfere with the game's own join / submarine intro camera.
        setHullbreakerCameraLock(
            state == "Fight"
            and LocalPlayer:GetAttribute("SubBossIn") == true
            and safeSubPilotIsOn()
        )

        -- Track successful join / active session.
        if LocalPlayer:GetAttribute("SubBossJoined") == true
            or LocalPlayer:GetAttribute("SubBossIn") == true then

            bossSessionSeen = true
        end

        -- Join automatically as soon as the Join state opens.
        if state == "Join" then
            autoJoin()
            local joinSeconds = secondsUntilBossStart()
            if not farmPaused and joinSeconds then
                setBossStatus("JOIN OPEN | SPAWNS IN " .. formatTime(joinSeconds))
            end
        elseif state ~= "Fight" and not bossSessionSeen and not bossEndSeen then
            setBossStatus(getCountdownText())
        end

        -- Stop farming at 15 seconds before SubBossStartAt,
        -- but only after the server confirms the player joined.
        local secondsLeft = secondsUntilBossStart()

        local joined =
            LocalPlayer:GetAttribute("SubBossJoined") == true
            or LocalPlayer:GetAttribute("SubBossIn") == true

        if state == "Join"
            and joined
            and secondsLeft
            and secondsLeft <= CFG.PauseBeforeBossSeconds
            and not farmPaused then

            pauseFarmForBoss(generation)
        end

        -- If the server places the player into the fight earlier,
        -- stop fishing immediately.
        if LocalPlayer:GetAttribute("SubBossIn") == true
            and not farmPaused then

            pauseFarmForBoss(generation)
        end

        -- Skip the dedicated SubBoss introduction when its button exists.
        autoSkipIntro()

        -- Fight only after the game has completed its own teleport,
        -- intro sequence, and SubPilot setup.
        if canFight() then
            fightHullbreaker()
        elseif state == "Fight" and farmPaused then
            setBossStatus("HULLBREAKER SESSION | WAITING FOR FIGHT CONTROL")
        elseif state == "Join" and joined and farmPaused then
            setBossStatus(
                "FARM PAUSED | WAITING FOR TELEPORT | "
                .. formatTime(secondsLeft or 0)
            )
        end

        -- Victory screen: wait for actual End event and visible Continue.
        autoContinueVictory()

        -- Resume only after the End event, victory page closure,
        -- SubBossIn cleared, and SubPilot shutdown.
        if checkBossReturn() then
            resumeFarmAfterBoss()
        end

        task.wait(LOOP_DELAY)
    end
end

--============================================================
-- START / STOP THE COMBINED AUTOMATION
--============================================================

local function stopAutomation()
    if not automationEnabled then
        return
    end

    automationEnabled = false
    automationGeneration += 1
    farmPaused = true
    setHullbreakerCameraLock(false)

    -- Wait for the current fishing remote cycle to finish.
    while farmBusy do
        task.wait(0.025)
    end

    disableFishMode()

    -- Do not reset camera/cutscenes while a SubBoss session is active.
    if LocalPlayer:GetAttribute("SubBossIn") == nil
        and not safeSubPilotIsOn() then

        killScenes()
    end

    farmThread = nil
    bossThread = nil

    bossStatus = "AUTOMATION STOPPED"

    refreshHud()
end

local function startAutomation()
    if automationEnabled then
        return
    end

    automationGeneration += 1
    local generation = automationGeneration
    automationEnabled = true
    setHullbreakerCameraLock(false)

    cycles = 0
    fails = 0

    farmStartedAt = os.clock()
    lastCatchAt = farmStartedAt

    lastJoinAttempt = 0
    lastSkipAttempt = 0
    lastContinueAttempt = 0
    lastCombatAction = 0
    harpoonPending = false
    harpoonPendingAt = 0
    harpoonRetryAt = 0
    lastHarpoonEvent = "none"
    lastHarpoonEventAt = 0
    lastHarpoonResetAt = 0
    lastTargetDiagnostic = ""
    lastTargetDiagnosticAt = 0

    -- If started during an active Hullbreaker session,
    -- do not start fishing on top of the boss controller.
    local state = getSubBossState()
    local alreadyIn =
        LocalPlayer:GetAttribute("SubBossIn") == true

    local alreadyJoined =
        LocalPlayer:GetAttribute("SubBossJoined") == true

    if alreadyIn then
        farmPaused = true
        bossSessionSeen = true
    elseif state == "Fight" and alreadyJoined then
        farmPaused = true
        bossSessionSeen = true
    else
        farmPaused = false
    end

    bossSessionSeen = alreadyIn or (state == "Fight" and alreadyJoined)
    bossEndSeen = false
    bossWon = false
    continueWasActivated = false
    victoryGuiSeen = false
    returnStableAt = nil

    bossStatus = farmPaused
        and "BOSS SESSION | FARMING PAUSED"
        or "BOSS: MONITORING COUNTDOWN"

    refreshHud()

    farmThread = task.spawn(function()
        local ok, err = pcall(farmLoop, generation)

        if not ok then
            warn("[fishfarm] Farm loop error: " .. tostring(err))
            fails += 1
        end
    end)

    bossThread = task.spawn(function()
        local ok, err = pcall(bossLoop, generation)

        if not ok then
            warn("[hullbreaker] Boss loop error: " .. tostring(err))
            setBossStatus("BOSS LOOP ERROR | CHECK CONSOLE")
        end
    end)
end

--============================================================
-- MAIN TOGGLE
--============================================================

toggle.MouseButton1Click:Connect(function()
    if automationEnabled then
        stopAutomation()
    else
        startAutomation()
    end
end)

-- Executor controls preserved / combined.
env.StopFishFarm = stopAutomation
env.StartFishFarm = startAutomation

env.StopAutoHullbreaker = stopAutomation
env.StartAutoHullbreaker = startAutomation

refreshHud()

print("[combined] Auto Fish Farm + Auto Hullbreaker v3 loaded.")
print("[combined] Press TURN ON to start.")
