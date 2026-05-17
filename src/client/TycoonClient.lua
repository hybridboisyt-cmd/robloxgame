-- TycoonClient.lua
-- Client-side tycoon UI controller: builds BillboardGui purchase buttons above
-- each upgrade pad inside the local player's plot, recolors them green/red
-- based on affordability, tweens upgrade models into existence when purchased,
-- and listens for server RemoteEvents to keep the UI in sync. The client never
-- decides game logic, it only renders state pushed from the server.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local Workspace = game:GetService("Workspace")

local TycoonClient = {}

local REMOTES_FOLDER_NAME = "TycoonRemotes"
local PLOT_FOLDER_NAME = "TycoonPlots"
local BILLBOARD_NAME = "TycoonUpgradeBillboard"
local AFFORDABLE_COLOR = Color3.fromRGB(60, 200, 90)
local UNAFFORDABLE_COLOR = Color3.fromRGB(210, 60, 60)
local LOCKED_COLOR = Color3.fromRGB(120, 120, 120)
local PURCHASED_COLOR = Color3.fromRGB(40, 120, 220)
local COIN_COLOR = Color3.fromRGB(255, 215, 0)

local localPlayer = Players.LocalPlayer

-- Wait for the RemoteEvents folder created by the server.
local remotesFolder = ReplicatedStorage:WaitForChild(REMOTES_FOLDER_NAME)
local purchaseUpgradeRemote = remotesFolder:WaitForChild("PurchaseUpgrade")
local upgradePurchasedRemote = remotesFolder:WaitForChild("UpgradePurchased")
local tycoonDataSyncRemote = remotesFolder:WaitForChild("TycoonDataSync")
local upgradeDefinitionsRequest = remotesFolder:WaitForChild("UpgradeDefinitionsRequest")
local getPlotRequest = remotesFolder:WaitForChild("GetPlotRequest")

-- Local mirror of server-authoritative state (read-only on the client).
local clientState = {
	coins = 0,
	upgrades = {},
	unlockedEggs = {},
	dungeonTier = 0,
	plot = nil,
}

-- Map of upgradeId -> billboard data (gui, button, costLabel, statusLabel, pad).
local billboards = {}
local upgradeDefinitions = {}
local upgradeById = {}

-- Fetch upgrade definitions from the server.
local function fetchUpgradeDefinitions()
	local success, result = pcall(function()
		return upgradeDefinitionsRequest:InvokeServer()
	end)
	if success and typeof(result) == "table" then
		upgradeDefinitions = result
		upgradeById = {}
		for _, definition in ipairs(upgradeDefinitions) do
			upgradeById[definition.id] = definition
		end
	else
		warn("[TycoonClient] Failed to fetch upgrade definitions.")
	end
end

-- Fetch the local player's plot from the server.
local function fetchPlot()
	local success, result = pcall(function()
		return getPlotRequest:InvokeServer()
	end)
	if success and result then
		clientState.plot = result
		return result
	end
	return nil
end

-- Locate the pad part inside the plot for a given upgrade.
local function findPad(plot, padName)
	if not plot then
		return nil
	end
	local pad = plot:FindFirstChild(padName, true)
	return pad
end

-- Pick a part to anchor a BillboardGui to (pads can be Models or BaseParts).
local function getAdorneePart(pad)
	if not pad then
		return nil
	end
	if pad:IsA("BasePart") then
		return pad
	end
	if pad:IsA("Model") then
		if pad.PrimaryPart then
			return pad.PrimaryPart
		end
		for _, descendant in ipairs(pad:GetDescendants()) do
			if descendant:IsA("BasePart") then
				return descendant
			end
		end
	end
	return nil
end

-- Determine whether all prerequisites for an upgrade are met.
local function hasPrerequisites(definition)
	for _, requiredId in ipairs(definition.prerequisites) do
		if not clientState.upgrades[requiredId] then
			return false
		end
	end
	return true
end

-- Update visual state of a single billboard based on the current player data.
local function refreshBillboard(definition, entry)
	if not entry or not entry.button then
		return
	end
	local owned = clientState.upgrades[definition.id] == true
	local prereqsMet = hasPrerequisites(definition)
	local canAfford = clientState.coins >= definition.cost

	entry.costLabel.Text = string.format("%d Coins", definition.cost)
	entry.costLabel.TextColor3 = COIN_COLOR
	entry.nameLabel.Text = definition.displayName

	if owned then
		entry.button.Text = "PURCHASED"
		entry.button.BackgroundColor3 = PURCHASED_COLOR
		entry.button.AutoButtonColor = false
		entry.button.Active = false
		entry.statusLabel.Text = "Owned"
	elseif not prereqsMet then
		entry.button.Text = "LOCKED"
		entry.button.BackgroundColor3 = LOCKED_COLOR
		entry.button.AutoButtonColor = false
		entry.button.Active = false
		local missing = {}
		for _, requiredId in ipairs(definition.prerequisites) do
			if not clientState.upgrades[requiredId] then
				local prereq = upgradeById[requiredId]
				if prereq then
					table.insert(missing, prereq.displayName)
				end
			end
		end
		entry.statusLabel.Text = "Requires: " .. table.concat(missing, ", ")
	elseif canAfford then
		entry.button.Text = "BUY"
		entry.button.BackgroundColor3 = AFFORDABLE_COLOR
		entry.button.AutoButtonColor = true
		entry.button.Active = true
		entry.statusLabel.Text = "Available"
	else
		entry.button.Text = "BUY"
		entry.button.BackgroundColor3 = UNAFFORDABLE_COLOR
		entry.button.AutoButtonColor = true
		entry.button.Active = true
		local needed = definition.cost - clientState.coins
		entry.statusLabel.Text = string.format("Need %d more coins", needed)
	end
end

-- Refresh every billboard.
local function refreshAllBillboards()
	for upgradeId, entry in pairs(billboards) do
		local definition = upgradeById[upgradeId]
		if definition then
			refreshBillboard(definition, entry)
		end
	end
end

-- Build a BillboardGui above a single upgrade pad.
local function createBillboard(definition, pad)
	local adornee = getAdorneePart(pad)
	if not adornee then
		warn(string.format("[TycoonClient] No adornee part for pad %s", definition.padName))
		return nil
	end

	local existing = adornee:FindFirstChild(BILLBOARD_NAME)
	if existing then
		existing:Destroy()
	end

	local billboard = Instance.new("BillboardGui")
	billboard.Name = BILLBOARD_NAME
	billboard.AlwaysOnTop = true
	billboard.Size = UDim2.fromOffset(220, 130)
	billboard.StudsOffset = Vector3.new(0, 5, 0)
	billboard.LightInfluence = 0
	billboard.MaxDistance = 120
	billboard.Adornee = adornee
	billboard.Parent = adornee

	local background = Instance.new("Frame")
	background.Name = "Background"
	background.Size = UDim2.fromScale(1, 1)
	background.BackgroundColor3 = Color3.fromRGB(20, 20, 25)
	background.BackgroundTransparency = 0.2
	background.BorderSizePixel = 0
	background.Parent = billboard

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 8)
	corner.Parent = background

	local layout = Instance.new("UIListLayout")
	layout.FillDirection = Enum.FillDirection.Vertical
	layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
	layout.VerticalAlignment = Enum.VerticalAlignment.Top
	layout.Padding = UDim.new(0, 2)
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Parent = background

	local padding = Instance.new("UIPadding")
	padding.PaddingTop = UDim.new(0, 6)
	padding.PaddingBottom = UDim.new(0, 6)
	padding.PaddingLeft = UDim.new(0, 6)
	padding.PaddingRight = UDim.new(0, 6)
	padding.Parent = background

	local nameLabel = Instance.new("TextLabel")
	nameLabel.Name = "NameLabel"
	nameLabel.Size = UDim2.new(1, 0, 0, 22)
	nameLabel.BackgroundTransparency = 1
	nameLabel.Font = Enum.Font.GothamBold
	nameLabel.TextScaled = true
	nameLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
	nameLabel.Text = definition.displayName
	nameLabel.LayoutOrder = 1
	nameLabel.Parent = background

	local costLabel = Instance.new("TextLabel")
	costLabel.Name = "CostLabel"
	costLabel.Size = UDim2.new(1, 0, 0, 24)
	costLabel.BackgroundTransparency = 1
	costLabel.Font = Enum.Font.GothamBold
	costLabel.TextScaled = true
	costLabel.TextColor3 = COIN_COLOR
	costLabel.Text = string.format("%d Coins", definition.cost)
	costLabel.LayoutOrder = 2
	costLabel.Parent = background

	local button = Instance.new("TextButton")
	button.Name = "PurchaseButton"
	button.Size = UDim2.new(1, 0, 0, 40)
	button.BackgroundColor3 = UNAFFORDABLE_COLOR
	button.BorderSizePixel = 0
	button.Font = Enum.Font.GothamBold
	button.TextScaled = true
	button.TextColor3 = Color3.fromRGB(255, 255, 255)
	button.Text = "BUY"
	button.LayoutOrder = 3
	button.Parent = background

	local buttonCorner = Instance.new("UICorner")
	buttonCorner.CornerRadius = UDim.new(0, 6)
	buttonCorner.Parent = button

	local statusLabel = Instance.new("TextLabel")
	statusLabel.Name = "StatusLabel"
	statusLabel.Size = UDim2.new(1, 0, 0, 18)
	statusLabel.BackgroundTransparency = 1
	statusLabel.Font = Enum.Font.Gotham
	statusLabel.TextScaled = true
	statusLabel.TextColor3 = Color3.fromRGB(220, 220, 220)
	statusLabel.Text = "Available"
	statusLabel.LayoutOrder = 4
	statusLabel.Parent = background

	button.MouseButton1Click:Connect(function()
		-- The server validates everything; this is just a request.
		purchaseUpgradeRemote:FireServer(definition.id)
	end)

	return {
		gui = billboard,
		button = button,
		costLabel = costLabel,
		nameLabel = nameLabel,
		statusLabel = statusLabel,
		pad = pad,
		adornee = adornee,
	}
end

-- Tween a purchased upgrade model into existence inside the plot.
local function tweenUpgradeIn(definition)
	local plot = clientState.plot
	if not plot then
		return
	end
	local pad = findPad(plot, definition.padName)
	if not pad then
		return
	end
	-- Look for a sibling "Model" child that represents the upgrade visuals.
	local upgradeModel = pad:FindFirstChild("UpgradeModel")
	if not upgradeModel then
		-- Some setups place the upgrade model as a sibling of the pad.
		local padParent = pad.Parent
		if padParent then
			upgradeModel = padParent:FindFirstChild(definition.id)
				or padParent:FindFirstChild(definition.padName .. "_Model")
		end
	end
	if not upgradeModel then
		return
	end

	local parts = {}
	if upgradeModel:IsA("BasePart") then
		table.insert(parts, upgradeModel)
	elseif upgradeModel:IsA("Model") then
		for _, descendant in ipairs(upgradeModel:GetDescendants()) do
			if descendant:IsA("BasePart") then
				table.insert(parts, descendant)
			end
		end
	end
	if #parts == 0 then
		return
	end

	-- Record final transparency so we can tween from invisible to visible.
	upgradeModel.Parent = upgradeModel.Parent or plot
	local finalTransparency = {}
	for _, part in ipairs(parts) do
		finalTransparency[part] = part.Transparency
		part.Transparency = 1
	end

	local tweenInfo = TweenInfo.new(
		0.65,
		Enum.EasingStyle.Quad,
		Enum.EasingDirection.Out,
		0,
		false,
		0
	)
	for _, part in ipairs(parts) do
		local tween = TweenService:Create(part, tweenInfo, { Transparency = finalTransparency[part] })
		tween:Play()
	end

	-- Also pulse the pad as visual feedback.
	local padPart = getAdorneePart(pad)
	if padPart then
		local originalColor = padPart.Color
		local pulseTween = TweenService:Create(
			padPart,
			TweenInfo.new(0.3, Enum.EasingStyle.Sine, Enum.EasingDirection.Out, 0, true),
			{ Color = AFFORDABLE_COLOR }
		)
		pulseTween:Play()
		pulseTween.Completed:Connect(function()
			padPart.Color = originalColor
		end)
	end
end

-- Build billboards for every upgrade once the plot is known.
local function buildAllBillboards()
	local plot = clientState.plot
	if not plot then
		return
	end
	for _, definition in ipairs(upgradeDefinitions) do
		if not billboards[definition.id] then
			local pad = findPad(plot, definition.padName)
			if pad then
				local entry = createBillboard(definition, pad)
				if entry then
					billboards[definition.id] = entry
				end
			end
		end
	end
	refreshAllBillboards()
end

-- Apply a freshly received state payload from the server.
local function applyServerState(payload)
	if typeof(payload) ~= "table" then
		return
	end
	clientState.coins = typeof(payload.coins) == "number" and payload.coins or clientState.coins
	if typeof(payload.upgrades) == "table" then
		clientState.upgrades = {}
		for upgradeId, owned in pairs(payload.upgrades) do
			if owned then
				clientState.upgrades[upgradeId] = true
			end
		end
	end
	if typeof(payload.unlockedEggs) == "table" then
		clientState.unlockedEggs = {}
		for _, eggName in ipairs(payload.unlockedEggs) do
			clientState.unlockedEggs[eggName] = true
		end
	end
	if typeof(payload.dungeonTier) == "number" then
		clientState.dungeonTier = payload.dungeonTier
	end
	if typeof(payload.plotName) == "string" and not clientState.plot then
		local plotsFolder = Workspace:FindFirstChild(PLOT_FOLDER_NAME)
		if plotsFolder then
			clientState.plot = plotsFolder:FindFirstChild(payload.plotName)
		end
	end
	refreshAllBillboards()
end

-- Listen for server-side events.
tycoonDataSyncRemote.OnClientEvent:Connect(function(payload)
	applyServerState(payload)
	if clientState.plot and next(billboards) == nil then
		buildAllBillboards()
	end
end)

upgradePurchasedRemote.OnClientEvent:Connect(function(payload)
	if typeof(payload) ~= "table" or typeof(payload.id) ~= "string" then
		return
	end
	clientState.upgrades[payload.id] = true
	if typeof(payload.remainingCoins) == "number" then
		clientState.coins = payload.remainingCoins
	end
	if typeof(payload.unlocksEggs) == "table" then
		for _, eggName in ipairs(payload.unlocksEggs) do
			clientState.unlockedEggs[eggName] = true
		end
	end
	if typeof(payload.unlocksDungeonTier) == "number" and payload.unlocksDungeonTier > clientState.dungeonTier then
		clientState.dungeonTier = payload.unlocksDungeonTier
	end
	local definition = upgradeById[payload.id]
	if definition then
		tweenUpgradeIn(definition)
	end
	refreshAllBillboards()
end)

-- Wait for the local character before doing any UI work, so we don't try to
-- interact with the world before the player is ready.
local function waitForCharacter()
	local character = localPlayer.Character or localPlayer.CharacterAdded:Wait()
	if not character then
		return nil
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not humanoid then
		humanoid = character:WaitForChild("Humanoid", 10)
	end
	return character, humanoid
end

-- Main initialization sequence.
local function initialize()
	local character, humanoid = waitForCharacter()
	if not character or not humanoid then
		return
	end

	fetchUpgradeDefinitions()

	-- Resolve the plot. Retry a few times in case the server hasn't assigned
	-- one yet (e.g. on first join).
	for _ = 1, 10 do
		if fetchPlot() then
			break
		end
		task.wait(0.5)
	end

	buildAllBillboards()
	refreshAllBillboards()
end

task.spawn(initialize)

-- Rebuild on respawn so billboards survive character resets.
localPlayer.CharacterAdded:Connect(function()
	task.spawn(function()
		task.wait(0.5)
		if not clientState.plot then
			fetchPlot()
		end
		buildAllBillboards()
		refreshAllBillboards()
	end)
end)

-- Public API surface returned by the ModuleScript.
TycoonClient.getClientState = function()
	return clientState
end

TycoonClient.refresh = refreshAllBillboards

return TycoonClient
