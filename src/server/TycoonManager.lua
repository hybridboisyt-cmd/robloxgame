-- TycoonManager.lua
-- Server-side authoritative tycoon system: assigns each player a private plot
-- from workspace.TycoonPlots, tracks and persists purchased upgrades via
-- DataStoreService, validates purchases server-side, and notifies clients via
-- RemoteEvents. Upgrades unlock new egg types and dungeon tiers.

local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerStorage = game:GetService("ServerStorage")
local Workspace = game:GetService("Workspace")

local TycoonManager = {}

local UPGRADE_DATASTORE_NAME = "TycoonUpgrades_v1"
local COINS_DATASTORE_NAME = "TycoonCoins_v1"
local MAX_DATASTORE_RETRIES = 5
local DATASTORE_RETRY_DELAY = 1
local PLOT_FOLDER_NAME = "TycoonPlots"
local REMOTES_FOLDER_NAME = "TycoonRemotes"

local upgradeDataStore = DataStoreService:GetDataStore(UPGRADE_DATASTORE_NAME)
local coinsDataStore = DataStoreService:GetDataStore(COINS_DATASTORE_NAME)

-- Upgrade definitions: each upgrade has a unique id, display name, cost,
-- prerequisites, and what it unlocks (egg types or dungeon tier).
local UPGRADE_DEFINITIONS = {
	{
		id = "BasicEggStand",
		displayName = "Basic Egg Stand",
		cost = 100,
		padName = "Pad_BasicEggStand",
		prerequisites = {},
		unlocksEggs = { "BasicEgg" },
		unlocksDungeonTier = 1,
	},
	{
		id = "RareEggStand",
		displayName = "Rare Egg Stand",
		cost = 500,
		padName = "Pad_RareEggStand",
		prerequisites = { "BasicEggStand" },
		unlocksEggs = { "RareEgg" },
		unlocksDungeonTier = 2,
	},
	{
		id = "EpicEggStand",
		displayName = "Epic Egg Stand",
		cost = 2500,
		padName = "Pad_EpicEggStand",
		prerequisites = { "RareEggStand" },
		unlocksEggs = { "EpicEgg" },
		unlocksDungeonTier = 3,
	},
	{
		id = "LegendaryEggStand",
		displayName = "Legendary Egg Stand",
		cost = 10000,
		padName = "Pad_LegendaryEggStand",
		prerequisites = { "EpicEggStand" },
		unlocksEggs = { "LegendaryEgg" },
		unlocksDungeonTier = 4,
	},
	{
		id = "MythicEggStand",
		displayName = "Mythic Egg Stand",
		cost = 50000,
		padName = "Pad_MythicEggStand",
		prerequisites = { "LegendaryEggStand" },
		unlocksEggs = { "MythicEgg" },
		unlocksDungeonTier = 5,
	},
}

-- Build a quick lookup table for upgrades by id.
local upgradeById = {}
for _, definition in ipairs(UPGRADE_DEFINITIONS) do
	upgradeById[definition.id] = definition
end

-- Per-player runtime state, keyed by UserId.
local playerStates = {}
-- Map of plot model -> userId (or nil if unassigned).
local plotAssignments = {}

-- Ensure RemoteEvents folder and required RemoteEvents exist in ReplicatedStorage.
local function ensureRemotes()
	local remotesFolder = ReplicatedStorage:FindFirstChild(REMOTES_FOLDER_NAME)
	if not remotesFolder then
		remotesFolder = Instance.new("Folder")
		remotesFolder.Name = REMOTES_FOLDER_NAME
		remotesFolder.Parent = ReplicatedStorage
	end

	local function ensureRemote(remoteName, className)
		local existing = remotesFolder:FindFirstChild(remoteName)
		if existing and existing:IsA(className) then
			return existing
		end
		if existing then
			existing:Destroy()
		end
		local remote = Instance.new(className)
		remote.Name = remoteName
		remote.Parent = remotesFolder
		return remote
	end

	local remotes = {}
	remotes.PurchaseUpgrade = ensureRemote("PurchaseUpgrade", "RemoteEvent")
	remotes.UpgradePurchased = ensureRemote("UpgradePurchased", "RemoteEvent")
	remotes.TycoonDataSync = ensureRemote("TycoonDataSync", "RemoteEvent")
	remotes.UpgradeDefinitionsRequest = ensureRemote("UpgradeDefinitionsRequest", "RemoteFunction")
	remotes.GetPlotRequest = ensureRemote("GetPlotRequest", "RemoteFunction")
	return remotesFolder, remotes
end

local remotesFolder, remoteEvents = ensureRemotes()

-- Ensure the TycoonPlots folder exists in workspace.
local function getPlotsFolder()
	local folder = Workspace:FindFirstChild(PLOT_FOLDER_NAME)
	if not folder then
		warn(string.format("[TycoonManager] Workspace.%s folder is missing.", PLOT_FOLDER_NAME))
		return nil
	end
	return folder
end

-- Find the next unassigned plot in workspace.TycoonPlots.
local function findAvailablePlot()
	local plotsFolder = getPlotsFolder()
	if not plotsFolder then
		return nil
	end
	for _, plot in ipairs(plotsFolder:GetChildren()) do
		if plot:IsA("Model") or plot:IsA("Folder") then
			if not plotAssignments[plot] then
				return plot
			end
		end
	end
	return nil
end

-- DataStore helpers wrap calls in pcall and retry transient failures.
local function safeGetAsync(dataStore, key)
	local lastError
	for attempt = 1, MAX_DATASTORE_RETRIES do
		local success, result = pcall(function()
			return dataStore:GetAsync(key)
		end)
		if success then
			return true, result
		end
		lastError = result
		task.wait(DATASTORE_RETRY_DELAY * attempt)
	end
	warn(string.format("[TycoonManager] GetAsync failed for %s: %s", tostring(key), tostring(lastError)))
	return false, nil
end

local function safeUpdateAsync(dataStore, key, transformFunction)
	local lastError
	for attempt = 1, MAX_DATASTORE_RETRIES do
		local success, result = pcall(function()
			return dataStore:UpdateAsync(key, transformFunction)
		end)
		if success then
			return true, result
		end
		lastError = result
		task.wait(DATASTORE_RETRY_DELAY * attempt)
	end
	warn(string.format("[TycoonManager] UpdateAsync failed for %s: %s", tostring(key), tostring(lastError)))
	return false, nil
end

-- Build the public upgrade definition table that gets sent to clients.
local function buildClientUpgradeDefinitions()
	local definitions = {}
	for _, upgrade in ipairs(UPGRADE_DEFINITIONS) do
		local copy = {
			id = upgrade.id,
			displayName = upgrade.displayName,
			cost = upgrade.cost,
			padName = upgrade.padName,
			prerequisites = table.clone(upgrade.prerequisites),
			unlocksEggs = table.clone(upgrade.unlocksEggs),
			unlocksDungeonTier = upgrade.unlocksDungeonTier,
		}
		table.insert(definitions, copy)
	end
	return definitions
end

local CLIENT_UPGRADE_DEFINITIONS = buildClientUpgradeDefinitions()

-- Check whether the given player meets all prerequisites for an upgrade.
local function hasPrerequisites(state, upgradeDefinition)
	for _, requiredId in ipairs(upgradeDefinition.prerequisites) do
		if not state.upgrades[requiredId] then
			return false
		end
	end
	return true
end

-- Build the data payload sent to a single client (only their own data).
local function buildClientPayload(state)
	local payload = {
		coins = state.coins,
		upgrades = {},
		unlockedEggs = {},
		dungeonTier = state.dungeonTier,
		plotName = state.plot and state.plot.Name or nil,
	}
	for upgradeId in pairs(state.upgrades) do
		payload.upgrades[upgradeId] = true
	end
	for eggName in pairs(state.unlockedEggs) do
		table.insert(payload.unlockedEggs, eggName)
	end
	return payload
end

-- Recompute derived data (unlocked eggs, dungeon tier) from owned upgrades.
local function recomputeUnlocks(state)
	state.unlockedEggs = {}
	state.dungeonTier = 0
	for upgradeId in pairs(state.upgrades) do
		local definition = upgradeById[upgradeId]
		if definition then
			for _, eggName in ipairs(definition.unlocksEggs) do
				state.unlockedEggs[eggName] = true
			end
			if definition.unlocksDungeonTier > state.dungeonTier then
				state.dungeonTier = definition.unlocksDungeonTier
			end
		end
	end
end

-- Sync the player's full tycoon state to their client.
local function syncToClient(player, state)
	if not player or not player.Parent then
		return
	end
	local payload = buildClientPayload(state)
	remoteEvents.TycoonDataSync:FireClient(player, payload)
end

-- Persist a player's upgrades and coins back to the DataStore.
local function savePlayerData(player, state)
	local userKey = "user_" .. tostring(player.UserId)
	local upgradesSnapshot = {}
	for upgradeId in pairs(state.upgrades) do
		table.insert(upgradesSnapshot, upgradeId)
	end
	safeUpdateAsync(upgradeDataStore, userKey, function(previous)
		previous = previous or {}
		previous.upgrades = upgradesSnapshot
		previous.lastSavedAt = os.time()
		return previous
	end)
	safeUpdateAsync(coinsDataStore, userKey, function(previous)
		previous = previous or {}
		previous.coins = state.coins
		previous.lastSavedAt = os.time()
		return previous
	end)
end

-- Load a player's upgrades and coins from the DataStore.
local function loadPlayerData(player)
	local userKey = "user_" .. tostring(player.UserId)
	local upgrades = {}
	local coins = 0

	local upgradesOk, upgradesData = safeGetAsync(upgradeDataStore, userKey)
	if upgradesOk and typeof(upgradesData) == "table" and typeof(upgradesData.upgrades) == "table" then
		for _, upgradeId in ipairs(upgradesData.upgrades) do
			if upgradeById[upgradeId] then
				upgrades[upgradeId] = true
			end
		end
	end

	local coinsOk, coinsData = safeGetAsync(coinsDataStore, userKey)
	if coinsOk and typeof(coinsData) == "table" and typeof(coinsData.coins) == "number" then
		coins = coinsData.coins
	end

	return upgrades, coins
end

-- Reveal a purchased upgrade's pad/model inside the player's plot.
local function revealUpgradeOnPlot(plot, upgradeDefinition)
	if not plot then
		return
	end
	local pad = plot:FindFirstChild(upgradeDefinition.padName, true)
	if pad then
		local marker = pad:FindFirstChild("Purchased")
		if not marker then
			marker = Instance.new("BoolValue")
			marker.Name = "Purchased"
			marker.Value = true
			marker.Parent = pad
		else
			marker.Value = true
		end
	end
end

-- Assign a plot to a freshly joined player.
local function assignPlot(player)
	local plot = findAvailablePlot()
	if not plot then
		warn(string.format("[TycoonManager] No available plot for %s.", player.Name))
		return nil
	end
	plotAssignments[plot] = player.UserId
	local ownerValue = plot:FindFirstChild("Owner")
	if not ownerValue then
		ownerValue = Instance.new("ObjectValue")
		ownerValue.Name = "Owner"
		ownerValue.Parent = plot
	end
	ownerValue.Value = player
	return plot
end

-- Release a plot when a player leaves.
local function releasePlot(plot)
	if not plot then
		return
	end
	plotAssignments[plot] = nil
	local ownerValue = plot:FindFirstChild("Owner")
	if ownerValue then
		ownerValue.Value = nil
	end
	-- Reset purchased markers so the plot is clean for the next player.
	for _, descendant in ipairs(plot:GetDescendants()) do
		if descendant:IsA("BoolValue") and descendant.Name == "Purchased" then
			descendant.Value = false
		end
	end
end

-- Award coins to a player (server-only; never trust the client).
function TycoonManager.awardCoins(player, amount)
	if typeof(amount) ~= "number" or amount <= 0 then
		return false
	end
	local state = playerStates[player.UserId]
	if not state then
		return false
	end
	state.coins = state.coins + math.floor(amount)
	syncToClient(player, state)
	return true
end

-- Validate and process a purchase request from a client.
local function handlePurchaseRequest(player, upgradeId)
	if typeof(upgradeId) ~= "string" then
		return false, "Invalid upgrade id."
	end
	local state = playerStates[player.UserId]
	if not state then
		return false, "Player state not loaded."
	end
	local definition = upgradeById[upgradeId]
	if not definition then
		return false, "Unknown upgrade."
	end
	if state.upgrades[upgradeId] then
		return false, "Already purchased."
	end
	if not hasPrerequisites(state, definition) then
		return false, "Prerequisites not met."
	end
	if state.coins < definition.cost then
		return false, "Not enough coins."
	end

	state.coins = state.coins - definition.cost
	state.upgrades[upgradeId] = true
	recomputeUnlocks(state)
	revealUpgradeOnPlot(state.plot, definition)

	-- Fire the purchase event to the client to drive UI tweens and updates.
	remoteEvents.UpgradePurchased:FireClient(player, {
		id = definition.id,
		displayName = definition.displayName,
		padName = definition.padName,
		unlocksEggs = table.clone(definition.unlocksEggs),
		unlocksDungeonTier = definition.unlocksDungeonTier,
		remainingCoins = state.coins,
	})
	syncToClient(player, state)

	-- Persist asynchronously so the player isn't blocked.
	task.spawn(function()
		savePlayerData(player, state)
	end)
	return true
end

-- Called when a player joins the game.
local function onPlayerAdded(player)
	local plot = assignPlot(player)
	local upgrades, coins = loadPlayerData(player)

	local state = {
		userId = player.UserId,
		player = player,
		plot = plot,
		coins = coins,
		upgrades = upgrades,
		unlockedEggs = {},
		dungeonTier = 0,
	}
	recomputeUnlocks(state)
	playerStates[player.UserId] = state

	-- Reveal any previously purchased upgrades on the plot.
	for upgradeId in pairs(state.upgrades) do
		local definition = upgradeById[upgradeId]
		if definition then
			revealUpgradeOnPlot(plot, definition)
		end
	end

	-- Wait briefly to ensure the client has loaded before syncing.
	task.spawn(function()
		task.wait(1)
		syncToClient(player, state)
	end)
end

-- Called when a player leaves the game.
local function onPlayerRemoving(player)
	local state = playerStates[player.UserId]
	if state then
		savePlayerData(player, state)
		releasePlot(state.plot)
		playerStates[player.UserId] = nil
	end
end

-- Save all players' data when the server is shutting down.
local function onGameClose()
	for _, player in ipairs(Players:GetPlayers()) do
		local state = playerStates[player.UserId]
		if state then
			savePlayerData(player, state)
		end
	end
end

-- Wire up RemoteEvent / RemoteFunction handlers.
remoteEvents.PurchaseUpgrade.OnServerEvent:Connect(function(player, upgradeId)
	-- Validate the character and humanoid exist before allowing a purchase,
	-- so dead or unloaded players cannot trigger purchases.
	local character = player.Character
	if not character then
		return
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not humanoid or humanoid.Health <= 0 then
		return
	end
	handlePurchaseRequest(player, upgradeId)
end)

remoteEvents.UpgradeDefinitionsRequest.OnServerInvoke = function(_player)
	return CLIENT_UPGRADE_DEFINITIONS
end

remoteEvents.GetPlotRequest.OnServerInvoke = function(player)
	local state = playerStates[player.UserId]
	if not state or not state.plot then
		return nil
	end
	return state.plot
end

Players.PlayerAdded:Connect(onPlayerAdded)
Players.PlayerRemoving:Connect(onPlayerRemoving)
game:BindToClose(onGameClose)

-- Handle players that were already in the game when the script loaded.
for _, player in ipairs(Players:GetPlayers()) do
	task.spawn(onPlayerAdded, player)
end

-- Public API surface returned by the ModuleScript.
TycoonManager.getPlayerState = function(player)
	return playerStates[player.UserId]
end

TycoonManager.getUpgradeDefinitions = function()
	return CLIENT_UPGRADE_DEFINITIONS
end

TycoonManager.handlePurchaseRequest = handlePurchaseRequest

return TycoonManager
