--[[----------------------------------------------------------------------------
	MC : server authority

	* validates and applies all placements/breaks (clients never mutate directly)
	* owns authoritative region or chunk collision
	* streams the world to joining players
	* persists to data/mc/<map>.dat
------------------------------------------------------------------------------]]

MC = MC or {}
MC.SV = MC.SV or {}

local SV  = MC.SV
local Net = MC.Net
local C   = MC.Config

-- Compatibility cleanup for versions that globally vetoed PlayerUse after an
-- MC block interaction. MC must never stop other addons' PlayerUse hooks.
hook.Remove( "PlayerUse", "mc_use_interact_exclusive" )

local message = MC.Messages.Spec

local BULK_SET_CELLS_PER_MESSAGE = 1024
local GMOD_NET_MAX_BYTES = 65533
local NET_MESSAGE_OVERHEAD_BYTES = 64
local BULK_SET_CELL_BITS = Net.COORD_BITS * 3 + Net.ID_BITS + Net.ORIENT_BITS
local BULK_SET_HEADER_BITS = Net.COUNT_BITS + 1
local BULK_SET_FAST_CELLS_PER_MESSAGE = math.max( 1, math.min(
	bit.lshift( 1, Net.COUNT_BITS ) - 1,
	math.floor( ( ( GMOD_NET_MAX_BYTES - NET_MESSAGE_OVERHEAD_BYTES ) * 8 - BULK_SET_HEADER_BITS ) / BULK_SET_CELL_BITS )
) )
local BULK_BREAK_FX_LIMIT = 64
local SYNC_TIMER_INTERVAL = 0.05
local INTEREST_TIMER_INTERVAL = 0.25
local COLLISION_UNLOAD_DELAY = 0.75

SV.BlockCount = SV.BlockCount or 0
SV.BlockRevision = SV.BlockRevision or 0 -- one increment per committed authoritative transaction
SV.PhysDirty  = SV.PhysDirty or {}   -- chunkKey -> due time (collision needs rebuild)
SV.PhysDirtyPriority = SV.PhysDirtyPriority or {} -- player edits should not wait behind bulk rebuilds
SV.PhysDirtyBulk = SV.PhysDirtyBulk or {} -- chunkKey -> true when explosion/preset collision rebuild is throttled
SV.PhysDirtyBulkOrder = SV.PhysDirtyBulkOrder or {}
SV.ReliableNetQueues = SV.ReliableNetQueues or {} -- player -> shared reliable send queue
SV.PlayerHTTPDisabled = SV.PlayerHTTPDisabled or {} -- player -> true after client-side HTTP fetch is blocked/failed
SV.ServerCollisionActiveChunks = SV.ServerCollisionActiveChunks or {} -- chunkKey -> true for non-empty chunks with server collision
SV.ServerCollisionSignatures = SV.ServerCollisionSignatures or {} -- chunkKey -> sorted bounds signature
SV.ServerCollisionLastSeen = SV.ServerCollisionLastSeen or {} -- chunkKey -> last player-interest time
SV.ServerCollisionLazyMode = SV.ServerCollisionLazyMode == true
SV.ServerCollisionRefreshTick = SV.ServerCollisionRefreshTick or nil
SV.ServerCollisionDisabledClean = false
SV.NextBulkCollisionRebuildAt = SV.NextBulkCollisionRebuildAt or 0
SV.CollisionDebugPlayers = SV.CollisionDebugPlayers or setmetatable( {}, { __mode = "k" } )
SV.Dirty      = SV.Dirty or false    -- world changed since last save

local function syncMessagesPerTick()
	if C.SyncMsgs then
		return math.Clamp( C.SyncMsgs:GetInt(), 1, 16 )
	end
	return C.SyncMessagesPerTick or 4
end

local function syncReliableBudget()
	if C.SyncBudget then
		return math.Clamp( C.SyncBudget:GetInt(), 1024, 8192 )
	end
	return math.Clamp( C.SyncReliableBudget or 2048, 1024, 8192 )
end

local function syncFrameSeconds()
	if C.SyncFrame then
		return math.Clamp( C.SyncFrame:GetFloat(), 0.25, 20 ) / 1000
	end
	return ( C.SyncFrameMS or 4 ) / 1000
end

local function syncInFlightLimit()
	if C.SyncWindow then
		return math.Clamp( C.SyncWindow:GetInt(), 8192, 65536 )
	end
	return math.Clamp( C.SyncInFlightLimit or 32768, 8192, 65536 )
end

local function sharedReliableBudget()
	return syncReliableBudget()
end

function SV.ReliableNetBudgetBytes()
	return sharedReliableBudget()
end

function SV.ReliableNetPayloadBytes( overheadBytes, protocolMaximum )
	overheadBytes = math.max( 0, math.floor( tonumber( overheadBytes ) or 0 ) )
	protocolMaximum = math.max( 1, math.floor( tonumber( protocolMaximum ) or GMOD_NET_MAX_BYTES ) )
	return math.max( 1, math.min( protocolMaximum, sharedReliableBudget() - overheadBytes ) )
end

-- Disabled-by-default compatibility hook for old lazy-save manifests. The
-- production join path below intentionally does not call it.
local function httpChunkDeliveryEnabled()
	if C.ChunkHTTPEnabled then return C.ChunkHTTPEnabled:GetBool() end
	return ( MC.Config.ChunkHTTPEnabled or 0 ) ~= 0
end

local function httpChunkBaseURL()
	local url = C.ChunkHTTPBaseURL and C.ChunkHTTPBaseURL.GetString
		and C.ChunkHTTPBaseURL:GetString() or MC.Config.ChunkHTTPBaseURL
	url = string.Trim( tostring( url or "" ) )
	return string.gsub( url, "/+$", "" )
end

local function sendHttpManifest( ply )
	if not IsValid( ply ) or not httpChunkDeliveryEnabled() or httpChunkBaseURL() == "" then return false end
	if not SV.ChunkStore or not SV.ChunkStore.HttpManifestPayload then return false end
	local payload = SV.ChunkStore.HttpManifestPayload()
	if not payload or not payload.path or payload.path == "" then return false end
	net.Start( "mc_http_manifest" )
		net.WriteString( httpChunkBaseURL() )
		net.WriteString( payload.path )
		net.WriteUInt( math.max( 0, math.floor( tonumber( payload.chunks ) or 0 ) ), 32 )
		net.WriteUInt( math.max( 0, math.floor( tonumber( payload.blocks ) or 0 ) ), 32 )
		net.WriteUInt( math.Clamp( math.floor( tonumber( payload.height ) or MC.CH ), 1, 65535 ), 16 )
	net.Send( ply )
	return true
end

local function lazyServerCollisionEnabled()
	return MC.ChunkStreamingEnabled and MC.ChunkStreamingEnabled() == true
end

local function serverCollisionEnabled()
	if C.ServerCollision then return C.ServerCollision:GetBool() end
	return ( MC.Config.ServerCollision or 0 ) ~= 0
end

local function serverCollisionAABBPadding()
	if C.ServerCollisionAABBPadding then
		return math.Clamp( C.ServerCollisionAABBPadding:GetFloat(), 0, MC.BS * 8 )
	end
	return MC.Config.ServerCollisionAABBPadding or MC.BS
end

local function serverCollisionExtraRadius()
	if C.ServerCollisionChunkSpan then
		return math.Clamp( C.ServerCollisionChunkSpan:GetInt(), 0, 8 )
	end
	return math.Clamp( math.floor( tonumber( MC.Config.ServerCollisionChunkSpan ) or 0 ), 0, 8 )
end

local function serverCollisionAimRadius()
	if C.ServerCollisionAimRadius then
		return math.Clamp( C.ServerCollisionAimRadius:GetInt(), 0, 8 )
	end
	return math.Clamp( math.floor( tonumber( MC.Config.ServerCollisionAimRadius ) or 1 ), 0, 8 )
end

local function collisionLookaheadTime()
	if C.ServerCollisionLookaheadTime then
		return math.Clamp( C.ServerCollisionLookaheadTime:GetFloat(), 0, 2 )
	end
	return math.Clamp( tonumber( MC.Config.ServerCollisionLookaheadTime ) or 0.5, 0, 2 )
end

local function collisionLookaheadMax()
	if C.ServerCollisionLookaheadMax then
		return math.Clamp( C.ServerCollisionLookaheadMax:GetInt(), 0, 16 )
	end
	return math.Clamp( math.floor( tonumber( MC.Config.ServerCollisionLookaheadMax ) or 4 ), 0, 16 )
end

local function addCollisionChunkRange( desired, minBX, minBY, minBZ, maxBX, maxBY, maxBZ, extra )
	local minCX, minCY, minCZ = MC.CellToChunk( minBX, minBY, minBZ )
	local maxCX, maxCY, maxCZ = MC.CellToChunk( maxBX, maxBY, maxBZ )
	for cz = minCZ - extra, maxCZ + extra do
		for cy = minCY - extra, maxCY + extra do
			for cx = minCX - extra, maxCX + extra do
				desired[MC.ChunkKey( cx, cy, cz )] = true
			end
		end
	end
end

local function addCollisionAABB( desired, mins, maxs, padding )
	if not mins or not maxs then return end
	padding = math.max( 0, tonumber( padding ) or 0 )
	local minBX = math.floor( ( mins.x - padding ) / MC.BS )
	local minBY = math.floor( ( mins.y - padding ) / MC.BS )
	local minBZ = math.floor( ( mins.z - padding ) / MC.BS )
	local maxBX = math.floor( ( maxs.x + padding ) / MC.BS )
	local maxBY = math.floor( ( maxs.y + padding ) / MC.BS )
	local maxBZ = math.floor( ( maxs.z + padding ) / MC.BS )
	addCollisionChunkRange( desired, minBX, minBY, minBZ, maxBX, maxBY, maxBZ,
		serverCollisionExtraRadius() )
end

local function addCollisionCellNeighborhood( desired, bx, by, bz, radius )
	radius = math.max( 0, math.floor( tonumber( radius ) or 0 ) )
	addCollisionChunkRange( desired, bx - radius, by - radius, bz - radius,
		bx + radius, by + radius, bz + radius, 0 )
end

local function collectServerCollisionInterest()
	local desired = {}
	local padding = serverCollisionAABBPadding()
	local lookaheadTime = collisionLookaheadTime()
	local lookaheadChunks = collisionLookaheadMax()
	local lookaheadLimit = lookaheadChunks * math.max( MC.ChunkWorld, MC.ChunkWorldH )

	for _, ply in ipairs( player.GetAll() ) do
		if not IsValid( ply ) then continue end
		local mins, maxs
		if MC.EntityWorldAABB then mins, maxs = MC.EntityWorldAABB( ply )
		else mins, maxs = ply:WorldSpaceAABB() end
		addCollisionAABB( desired, mins, maxs, padding )

		local velocity = ply:GetVelocity()
		if lookaheadTime > 0 and lookaheadLimit > 0 and velocity and velocity:LengthSqr() > 1 then
			local offset = velocity * lookaheadTime
			local distance = offset:Length()
			if distance > lookaheadLimit then offset:Mul( lookaheadLimit / distance ) end
			addCollisionAABB( desired, mins + offset, maxs + offset, padding )
		end

		local hit = MC.PlayerBlockAim and MC.PlayerBlockAim( ply ) or nil
		if hit and hit.bx then
			addCollisionCellNeighborhood( desired, hit.bx, hit.by, hit.bz, serverCollisionAimRadius() )
		end
	end

	return desired
end

function SV.IsChunkCollisionActive( key )
	if not serverCollisionEnabled() then return false end
	if lazyServerCollisionEnabled() then
		key = MC.CanonicalChunkKey and MC.CanonicalChunkKey( key ) or key
		return SV.ServerCollisionActiveChunks and SV.ServerCollisionActiveChunks[key] == true
	end
	local chunk = MC.GetChunkByKey( key )
	return chunk and chunk.count and chunk.count > 0
end

local function decodeLocalWithGeometry( li, chunkSize, height )
	chunkSize = math.floor( tonumber( chunkSize ) or MC.CS )
	if chunkSize <= 0 then chunkSize = MC.CS end
	height = math.floor( tonumber( height ) or MC.CH )
	if height <= 0 then height = MC.CH end
	local cs2 = chunkSize * chunkSize
	if li < 0 or li >= cs2 * height then return nil end
	local lz = math.floor( li / cs2 )
	local rem = li - lz * cs2
	local ly = math.floor( rem / chunkSize )
	local lx = rem - ly * chunkSize
	return lx, ly, lz
end

------------------------------------------------------------------ chunk entities
local JoltCollision = MC.JoltCollision
local scannedCollisionWorld
local function nativeServerCollision()
	-- Floating-origin adapters own partition membership and the Source entity
	-- filter for each partition. Only combine chunks in a shared physics frame.
	local adapter = MC.ActiveWorldAdapter
	return JoltCollision.Available and ( not adapter or adapter.PlaceJoltCollisionRegion ~= nil )
end

local function createRegionProxy( region, origin, chunk )
	local ent = ents.Create( "mc_chunk_phys" )
	if not IsValid( ent ) then return nil, "region entity allocation failed" end
	local anchor = MC.ChunkWorldOrigin( chunk.cx, chunk.cy, chunk.cz )
	local adapter = MC.ActiveWorldAdapter
	local base
	if adapter then
		local pad = MC.API.Coords.BlockSize()
		local lo = origin - Vector( pad, pad, pad )
		local hi = origin + Vector( 16*MC.ChunkWorld+pad, 16*MC.ChunkWorld+pad, 8*MC.ChunkWorldH+pad )
		local reason
		base, reason = adapter:PlaceJoltCollisionRegion( ent, origin, lo, hi, anchor )
		if not isvector( base ) then ent:Remove() return nil, reason or "unmapped physics region" end
	else
		MC.SetEntityEnginePos( ent, MC.API.Coords.WorldToEngine( anchor, ent ) )
		base = origin - MC.EntityEnginePos( ent )
	end
	ent:Spawn()
	ent:Activate()
	ent:SetNoDraw( true )
	ent:CallOnRemove( "mc_jolt_region", function() scannedCollisionWorld = nil end )
	return ent, base
end

local function releaseRegionProxy( region )
	if IsValid( region.ent ) then
		region.ent:RemoveCallOnRemove( "mc_jolt_region" )
		region.ent:SetSolid( SOLID_NONE )
		region.ent:Remove()
	end
end

function SV.EnsureChunkEnt( chunk, force, legacy )
	if not serverCollisionEnabled() then return nil end
	if IsValid( chunk.ent ) then return chunk.ent end
	if not legacy and nativeServerCollision() then return nil end
	if not force and not SV.IsChunkCollisionActive( chunk.key ) then return nil end
	local e = ents.Create( "mc_chunk" )
	if not IsValid( e ) then return nil end
	e.cx, e.cy, e.cz = chunk.cx, chunk.cy, chunk.cz
	e.ChunkKey = chunk.key
	e:SetNWString( "MCChunkKey", tostring( chunk.key ) )
	e:SetPos( MC.ChunkWorldOrigin( chunk.cx, chunk.cy, chunk.cz ) )
	e:Spawn()
	e:Activate()
	e:CallOnRemove( "mc_collision_refresh", function() scannedCollisionWorld = nil end )
	chunk.ent = e
	return e
end

local rebuildPhysKey
local deferredWorld = setmetatable( {}, { __mode = "k" } )

function SV.MarkPhysDirty( key, priority, bounds )
	if not key then return end
	if not serverCollisionEnabled() then
		SV.PhysDirty[key] = nil
		SV.PhysDirtyPriority[key] = nil
		if SV.PhysDirtyBulk then SV.PhysDirtyBulk[key] = nil end
		return
	end
	if SV.PhysDirtyBulk then SV.PhysDirtyBulk[key] = nil end
	if priority then
		SV.PhysDirty[key] = true
		SV.PhysDirtyPriority[key] = true
	else
		SV.PhysDirty[key] = true
		SV.PhysDirtyPriority[key] = nil
	end
	if rebuildPhysKey then rebuildPhysKey( key, bounds ) end
end

function SV.MarkPhysDirtyBulk( key )
	if not key then return end
	if not serverCollisionEnabled() then
		SV.PhysDirty[key] = nil
		SV.PhysDirtyPriority[key] = nil
		SV.PhysDirtyBulk[key] = nil
		return
	end
	SV.PhysDirty[key] = true
	SV.PhysDirtyPriority[key] = nil
	if not SV.PhysDirtyBulk[key] then
		SV.PhysDirtyBulk[key] = true
		SV.PhysDirtyBulkOrder[#SV.PhysDirtyBulkOrder + 1] = key
	end
end

function rebuildPhysKey( key, bounds )
	local chunk = MC.GetChunkByKey( key )
	if not chunk or not chunk.count or chunk.count <= 0 or not SV.IsChunkCollisionActive( key ) then
		JoltCollision.RemoveChunk( chunk and chunk.key or MC.CanonicalChunkKey( key ) )
		if chunk and IsValid( chunk.ent ) then
			chunk.ent:Remove()
			chunk.ent = nil
		end
		SV.PhysDirty[key] = nil
		SV.PhysDirtyPriority[key] = nil
		if SV.PhysDirtyBulk then SV.PhysDirtyBulk[key] = nil end
		return
	end
	local installed, reason
	if nativeServerCollision() then
		installed, reason = JoltCollision.Build( chunk, nil, createRegionProxy, releaseRegionProxy )
	end
	if JoltCollision.Busy( reason ) then
		local world = MC.World
		local pending = deferredWorld[world] or {}
		deferredWorld[world] = pending
		if not pending[key] then
			pending[key] = true
			timer.Simple( 0, function()
				pending[key] = nil
				if MC.World == world and SV.PhysDirty[key] then rebuildPhysKey( key ) end
			end )
		end
		return
	end
	if installed then
		chunk.joltCollisionFallback = nil
		SV.ServerCollisionActiveChunks[chunk.key] = true
		SV.ServerCollisionSignatures[chunk.key] = "full"
		if IsValid( chunk.ent ) then chunk.ent:Remove() chunk.ent = nil end
	else
		JoltCollision.RemoveChunk( chunk.key )
		scannedCollisionWorld = nil
		chunk.joltCollisionFallback = reason
		local ent = SV.EnsureChunkEnt( chunk, false, true )
		if IsValid( ent ) then ent:RebuildPhysics() end
		if reason then MC.Fault( "jolt_chunk_build", "%s: %s", tostring( key ), reason ) end
	end
	SV.PhysDirty[key] = nil
	SV.PhysDirtyPriority[key] = nil
	if SV.PhysDirtyBulk then SV.PhysDirtyBulk[key] = nil end
end

local function flushPhysDirtyKeys( keys )
	for key, bounds in pairs( keys or {} ) do
		if SV.PhysDirty[key] then
			rebuildPhysKey( key, istable( bounds ) and bounds or nil )
		end
	end
end

local function bulkCollisionInterval()
	if C.BulkCollisionInterval then return math.max( 0, C.BulkCollisionInterval:GetFloat() ) end
	return MC.Config.BulkCollisionInterval or 0.12
end

local function bulkCollisionChunksPerInterval()
	if C.BulkCollisionChunksPerInterval then
		return math.max( 1, C.BulkCollisionChunksPerInterval:GetInt() )
	end
	return math.max( 1, MC.Config.BulkCollisionChunksPerInterval or 1 )
end

local function flushBulkCollisionQueue()
	if not serverCollisionEnabled() then return end
	local now = CurTime()
	if now < ( SV.NextBulkCollisionRebuildAt or 0 ) then return end
	local limit = bulkCollisionChunksPerInterval()
	local built = 0

	while built < limit and #SV.PhysDirtyBulkOrder > 0 do
		local key = table.remove( SV.PhysDirtyBulkOrder, 1 )
		if SV.PhysDirtyBulk[key] and SV.PhysDirty[key] then
			rebuildPhysKey( key )
			built = built + 1
		else
			SV.PhysDirtyBulk[key] = nil
		end
	end

	if built > 0 then
		SV.NextBulkCollisionRebuildAt = now + bulkCollisionInterval()
	end
end

--------------------------------------------------------------------- validation
local function cooldownOK( ply )
	if not IsValid( ply ) then return true end
	local t = CurTime()
	if ( ply.mcNextOp or 0 ) > t then return false end
	ply.mcNextOp = t + 0.03
	return true
end

local function notify( ply, msg )
	if not IsValid( ply ) then return end
	if ( ply.mcNextWarn or 0 ) > CurTime() then return end
	ply.mcNextWarn = CurTime() + 2
	MC.Messages.Notify( ply, msg )
end

local function chat( ply, msg )
	MC.Messages.Reply( ply, msg )
end

function SV.Chat( ply, msg )
	chat( ply, msg )
end

local function canEdit( ply )
	if C.AdminOnly:GetBool() and IsValid( ply ) and not ply:IsAdmin() then
		notify( ply, message( "server.admin_build" ) )
		return false
	end
	-- Public veto: protection/zone addons deny by returning false. The
	-- listener is responsible for notifying the player.
	if MC.RunEvent and MC.RunEvent( "MC.CanPlayerEdit", ply ) == false then return false end
	return true
end

function SV.CanEdit( ply )
	return canEdit( ply )
end

local function worldBoundsOK( bx, by, bz )
	if MC.WorldBoundsOK then return MC.WorldBoundsOK( bx, by, bz, C.WorldLimit:GetInt() ) end
	local protoMax = bit.lshift( 1, Net.COORD_BITS - 1 ) - 1
	local lim = math.min( C.WorldLimit:GetInt(), protoMax )
	return math.abs( bx ) <= lim
		and math.abs( by ) <= lim
		and math.abs( bz ) <= lim
end

function SV.WorldBoundsOK( bx, by, bz )
	return worldBoundsOK( bx, by, bz )
end

function SV.WorldCoordinateLimit()
	if MC.WorldCoordinateLimit then return MC.WorldCoordinateLimit( C.WorldLimit:GetInt() ) end
	local protoMax = bit.lshift( 1, Net.COORD_BITS - 1 ) - 1
	return math.min( C.WorldLimit:GetInt(), protoMax )
end

-- MC.CanPlayerEditCell carries a sixth `context` argument so protection
-- listeners can tell a container use from a break: both pass placing=false.
-- action: "place" | "break" | "use" | "modify" (state/block-entity rewrite of
-- an existing block). Callers that predate the field fall back to place/modify.
local EDIT_ACTIONS = { place = true, ["break"] = true, use = true, modify = true }

function SV.EditContext( bx, by, bz, placing, context )
	local action = istable( context ) and context.action or nil
	if not EDIT_ACTIONS[action] then action = placing == true and "place" or "modify" end
	return {
		action = action,
		reason = istable( context ) and context.reason or nil,
		stateId = MC.GetBlockState( bx, by, bz ),
		newStateId = istable( context ) and context.newStateId or nil,
	}
end

-- The cell veto alone (no cooldown, reach or global edit gate) for callers that
-- already ran those checks or deliberately skip them (owned projectiles).
function SV.CellEditAllowed( ply, bx, by, bz, placing, context )
	if not MC.RunEvent then return true end
	return MC.RunEvent( "MC.CanPlayerEditCell", ply, bx, by, bz, placing == true,
		SV.EditContext( bx, by, bz, placing, context ) ) ~= false
end

-- returns true if allowed; otherwise false (+ optional notify)
function SV.Validate( ply, bx, by, bz, placing, context )
	if not cooldownOK( ply ) then return false end
	if not canEdit( ply ) then return false end
	if not SV.CellEditAllowed( ply, bx, by, bz, placing, context ) then return false end

	local reach = C.Reach:GetFloat()
	if reach > 0 and IsValid( ply ) then
		if not MC.ReachAllowsEye( MC.API.Coords.EntityEyeWorldPos( ply ), bx, by, bz, reach ) then
			--notify( ply, "Too far (mc_reach)" )
			return false
		end
	end

	if placing then
		if not worldBoundsOK( bx, by, bz ) then
			notify( ply, message( "server.world_limit" ) )
			return false
		end
		local maxBlocks = C.MaxBlocks:GetInt()
		if maxBlocks > 0 and SV.BlockCount >= maxBlocks then
			notify( ply, message( "server.max_blocks" ) )
			return false
		end
	end

	return true
end

--------------------------------------------------------------- reliable net queue
local function reliableTargetPlayers( target )
	if istable( target ) then
		local out = {}
		for _, ply in ipairs( target ) do
			if IsValid( ply ) then out[#out + 1] = ply end
		end
		return out
	end
	if IsValid( target ) then return { target } end
	return {}
end

local function compactReliableQueue( q )
	if ( q.head or 1 ) <= 32 then return end
	if q.head <= #q.items * 0.5 then return end
	local compacted = {}
	for i = q.head, #q.items do compacted[#compacted + 1] = q.items[i] end
	q.items = compacted
	q.head = 1
end

function SV.EnqueueReliableNet( target, bytes, sendFn, waitAck )
	if not isfunction( sendFn ) then return false end
	bytes = math.max( 1, math.floor( tonumber( bytes ) or 1 ) )
	local queued = false

	for _, ply in ipairs( reliableTargetPlayers( target ) ) do
		local q = SV.ReliableNetQueues[ply]
		if not q then
			q = { items = {}, head = 1, inflightBytes = 0 }
			SV.ReliableNetQueues[ply] = q
		end
		q.items[#q.items + 1] = {
			bytes = bytes,
			send = sendFn,
			waitAck = waitAck == true and not ply:IsBot(),
		}
		queued = true
	end

	return queued
end

function SV.ReliableNetQueueDepth( target )
	local q = SV.ReliableNetQueues[target]
	if not q then return 0, 0 end
	return math.max( 0, #q.items - ( q.head or 1 ) + 1 ), math.max( 0, q.inflightBytes or 0 )
end

function SV.ClearReliableNet( target )
	for _, ply in ipairs( reliableTargetPlayers( target ) ) do
		SV.ReliableNetQueues[ply] = nil
	end
end

timer.Create( "mc_reliable_net", SYNC_TIMER_INTERVAL, 0, function()
	local frameBudget = syncFrameSeconds()
	local deadline = frameBudget and ( SysTime() + frameBudget ) or nil

	for ply, q in pairs( SV.ReliableNetQueues ) do
		if not IsValid( ply ) then
			SV.ReliableNetQueues[ply] = nil
			continue
		end

		local sent = 0
		local sentBytes = 0
		local messageBudget = syncMessagesPerTick()
		local inflightLimit = syncInFlightLimit()
		local byteBudget = math.min( sharedReliableBudget(), inflightLimit )

		while sent < messageBudget do
			if deadline and SysTime() >= deadline then break end
			local item = q.items[q.head or 1]
			if not item then break end
			local itemBytes = math.max( 1, math.floor( tonumber( item.bytes ) or 1 ) )
			if item.waitAck and ( q.inflightBytes or 0 ) + itemBytes > inflightLimit then break end
			if sentBytes + itemBytes > byteBudget then break end

			if item.send( ply ) == false then
				SV.ReliableNetQueues[ply] = nil
				break
			end
			q.head = ( q.head or 1 ) + 1
			sent = sent + 1
			sentBytes = sentBytes + itemBytes
			if item.waitAck then
				q.inflightBytes = ( q.inflightBytes or 0 ) + itemBytes
			end
		end

		if SV.ReliableNetQueues[ply] == q then
			if not q.items[q.head or 1] and ( q.inflightBytes or 0 ) <= 0 then
				SV.ReliableNetQueues[ply] = nil
			else
				compactReliableQueue( q )
			end
		end
	end
end )

net.Receive( "mc_reliable_ack", function( _, ply )
	local q = SV.ReliableNetQueues[ply]
	if not q then return end
	local bytes = math.Clamp( net.ReadUInt( 32 ), 0, 4194304 )
	q.inflightBytes = math.max( 0, ( q.inflightBytes or 0 ) - bytes )
	if not q.items[q.head or 1] and q.inflightBytes <= 0 then
		SV.ReliableNetQueues[ply] = nil
	end
end )

------------------------------------------------------------- single block update
local function broadcastSet( bx, by, bz, id, orient )
	orient = MC.NormalizeOrient( id, orient )
	net.Start( "mc_set" )
		net.WriteInt( bx, Net.COORD_BITS )
		net.WriteInt( by, Net.COORD_BITS )
		net.WriteInt( bz, Net.COORD_BITS )
		net.WriteUInt( id, Net.ID_BITS )
		net.WriteUInt( orient or 0, Net.ORIENT_BITS )
	net.Broadcast()
end

local function liveBulkTarget( target )
	if istable( target ) then
		local live = {}
		for _, ply in ipairs( target ) do
			if IsValid( ply ) then live[#live + 1] = ply end
		end
		if #live == 0 then return nil end
		return live
	end
	if IsValid( target ) then return target end
	return target
end

local function estimateBulkSetBytes( count )
	count = math.max( 0, math.floor( tonumber( count ) or 0 ) )
	return math.ceil( ( BULK_SET_HEADER_BITS + count * BULK_SET_CELL_BITS ) / 8 ) + NET_MESSAGE_OVERHEAD_BYTES
end

local function bulkSetCellsForBudget( bytes )
	local payloadBits = ( math.floor( tonumber( bytes ) or 0 ) - NET_MESSAGE_OVERHEAD_BYTES ) * 8 - BULK_SET_HEADER_BITS
	if payloadBits < BULK_SET_CELL_BITS then return 0 end
	return math.floor( payloadBits / BULK_SET_CELL_BITS )
end

local function sendSetBulkMessage( changes, target, netName, explosionMeshThrottle, first, count, ackBytes )
	target = liveBulkTarget( target )
	if not target then return false end
	net.Start( netName )
		net.WriteUInt( count, Net.COUNT_BITS )
		for j = first, first + count - 1 do
			local cell = changes[j]
			local id = math.floor( tonumber( cell.id ) or 0 )
			local orient = MC.NormalizeOrient( id, cell.orient )
			net.WriteInt( cell.bx, Net.COORD_BITS )
			net.WriteInt( cell.by, Net.COORD_BITS )
			net.WriteInt( cell.bz, Net.COORD_BITS )
			net.WriteUInt( id, Net.ID_BITS )
			net.WriteUInt( orient or 0, Net.ORIENT_BITS )
		end
		net.WriteBool( explosionMeshThrottle )
		if ackBytes then net.WriteUInt( ackBytes, 32 ) end
	net.Send( target )
	return true
end

local function sendSetBulk( changes, target, options )
	if #changes == 0 then return end
	if not target then return end
	options = options or {}
	local explosionMeshThrottle = options.explosionMeshThrottle == true
	local netName = explosionMeshThrottle and "mc_set_bulk" or "mc_set_bulk_fast"
	local defaultCellsPerMessage = explosionMeshThrottle and BULK_SET_CELLS_PER_MESSAGE or BULK_SET_FAST_CELLS_PER_MESSAGE
	local cellsPerMessage = math.Clamp( math.floor( tonumber( options.cellsPerMessage ) or defaultCellsPerMessage ), 1, defaultCellsPerMessage )
	local i = 1

	if options.netPaced == true then
		cellsPerMessage = math.min( cellsPerMessage, bulkSetCellsForBudget( sharedReliableBudget() ) )
		if cellsPerMessage < 1 then return end
		while i <= #changes do
			local first = i
			local count = math.min( cellsPerMessage, #changes - i + 1 )
			local bytes = estimateBulkSetBytes( count )
			SV.EnqueueReliableNet( target, bytes, function( ply )
				return sendSetBulkMessage( changes, ply, netName, explosionMeshThrottle, first, count, bytes )
			end, true )
			i = i + count
		end
		return
	end

	while i <= #changes do
		local count = math.min( cellsPerMessage, #changes - i + 1 )
		sendSetBulkMessage( changes, target, netName, explosionMeshThrottle, i, count )
		i = i + count
	end
end

local function broadcastSetBulk( changes, options )
	sendSetBulk( changes, player.GetAll(), options )
end

-- a player-predicted edit got rejected: push the authoritative cell state back
-- to that player right away instead of waiting for the client's prediction
-- rollback timer (the client's mc_set receiver overwrites the misprediction)
-- Input command identity is separate from the global world revision. The
-- client waits for this revision before retiring only that command's edits.
function SV.AcknowledgeBlockPrediction( ply, action, commandNumber )
	if not IsValid( ply ) or not commandNumber or commandNumber <= 0 then return end
	net.Start( "mc_block_prediction_ack" )
		net.WriteUInt( action, 2 )
		net.WriteUInt( commandNumber, 32 )
		net.WriteUInt( SV.WorldGeneration or 0, 32 )
		net.WriteUInt( SV.BlockRevision, 32 )
	net.Send( ply )
end

function SV.SyncCell( ply, bx, by, bz )
	if not IsValid( ply ) then return end
	if SV.SendStateCorrection then
		SV.SendStateCorrection( ply, bx, by, bz, MC.GetBlockState( bx, by, bz ), SV.BlockRevision )
		return
	end
	net.Start( "mc_set" )
		net.WriteInt( bx, Net.COORD_BITS )
		net.WriteInt( by, Net.COORD_BITS )
		net.WriteInt( bz, Net.COORD_BITS )
		net.WriteUInt( MC.GetBlock( bx, by, bz ), Net.ID_BITS )
		net.WriteUInt( MC.GetBlockOrient( bx, by, bz ) or 0, Net.ORIENT_BITS )
	net.Send( ply )
end

function SV.SyncCells( ply, cells )
	if not IsValid( ply ) or not istable( cells ) or #cells == 0 then return end
	local changes = {}
	for _, cell in ipairs( cells ) do
		local bx = math.floor( tonumber( cell.bx ) or 0 )
		local by = math.floor( tonumber( cell.by ) or 0 )
		local bz = math.floor( tonumber( cell.bz ) or 0 )
		changes[#changes + 1] = {
			bx = bx, by = by, bz = bz,
			stateId = MC.GetBlockState( bx, by, bz ),
			id = MC.GetBlock( bx, by, bz ),
			orient = MC.GetBlockOrient( bx, by, bz ) or 0,
		}
	end
	if SV.SendStateCorrections then
		SV.SendStateCorrections( ply, changes, SV.BlockRevision )
		return
	elseif SV.SendStateCorrection then
		for _, change in ipairs( changes ) do
			SV.SendStateCorrection( ply, change.bx, change.by, change.bz, change.stateId, SV.BlockRevision )
		end
		return
	end
	sendSetBulk( changes, ply )
end

local function sendFx( kind, bx, by, bz, id, orient, stateId, recipients )
	if recipients == nil and #player.GetAll() == 0 then return end
	orient = MC.NormalizeOrient( id, orient )
	net.Start( "mc_fx" )
		net.WriteUInt( kind, 2 ) -- 1=place, 2=break
		net.WriteInt( bx, Net.COORD_BITS )
		net.WriteInt( by, Net.COORD_BITS )
		net.WriteInt( bz, Net.COORD_BITS )
		net.WriteUInt( id, Net.ID_BITS )
		net.WriteUInt( orient or 0, Net.ORIENT_BITS )
		net.WriteUInt( math.max( 0, math.floor( tonumber( stateId ) or 0 ) ), Net.STATE_ID_BITS or Net.ID_BITS )
	if recipients ~= nil then
		net.Send( recipients )
	else
		net.Broadcast()
	end
end

local function broadcastFx( kind, bx, by, bz, id, orient, stateId )
	sendFx( kind, bx, by, bz, id, orient, stateId )
end

local function normalizeFxKind( kind )
	if kind == "place" then return 1 end
	if kind == "break" or kind == "destroy" then return 2 end
	kind = math.floor( tonumber( kind ) or 0 )
	if kind == 1 or kind == 2 then return kind end
	return nil
end

function SV.PlayBlockFx( kind, id, orient, bx, by, bz, recipients, stateId )
	kind = normalizeFxKind( kind )
	id = math.floor( tonumber( id ) or 0 )
	if not kind then return false, "invalid_kind" end
	if id == 0 or not MC.IsValidBlock( id ) then return false, "invalid_block" end
	bx = math.floor( tonumber( bx ) or 0 )
	by = math.floor( tonumber( by ) or 0 )
	bz = math.floor( tonumber( bz ) or 0 )
	sendFx( kind, bx, by, bz, id, orient, stateId, recipients )
	return true
end

local function callBlockHandler( id, name, ... )
	local b = MC.Blocks[id]
	local fn = b and b.handlers and b.handlers[name]
	if not fn then return nil end
	return fn( ... )
end

local function cellCollisionDependsOnNeighbours( bx, by, bz )
	local id = MC.GetBlock( bx, by, bz )
	return MC.BlockCollisionDependsOnNeighbours and MC.BlockCollisionDependsOnNeighbours( id ) == true
end

local function markNeighbourShapePhysDirty( bx, by, bz, priority, dirty )
	local seen = {}
	local function mark( x, y, z )
		if not cellCollisionDependsOnNeighbours( x, y, z ) then return end
		local key, bounds = MC.CellCollisionSubchunkBounds( x, y, z )
		if seen[key] then return end
		seen[key] = true
		local c = MC.GetChunkByKey( key )
		if c and c.count and c.count > 0 then
			SV.EnsureChunkEnt( c )
			SV.MarkPhysDirty( c.key, priority, { bounds } )
			if dirty then dirty[c.key] = true end
		end
	end

	mark( bx + 1, by, bz )
	mark( bx - 1, by, bz )
	mark( bx, by + 1, bz )
	mark( bx, by - 1, bz )
end

local function addDirtyBounds( dirtyBounds, key, bounds )
	if not dirtyBounds or not key or not bounds then return end
	local list = dirtyBounds[key]
	if not list then
		list = {}
		dirtyBounds[key] = list
	end
	for _, existing in ipairs( list ) do
		if existing[1] == bounds[1] and existing[2] == bounds[2] and existing[3] == bounds[3]
		and existing[4] == bounds[4] and existing[5] == bounds[5] and existing[6] == bounds[6] then
			return
		end
	end
	list[#list + 1] = bounds
end

local function collectCellPhysDirty( dirty, immediateDirty, dirtyBounds, bx, by, bz )
	local function mark( x, y, z )
		local key, bounds = MC.CellCollisionSubchunkBounds( x, y, z )
		dirty[key] = true
		addDirtyBounds( dirtyBounds, key, bounds )
		return key
	end
	local function markNeighbour( x, y, z )
		if cellCollisionDependsOnNeighbours( x, y, z ) then
			mark( x, y, z )
		end
	end

	local primaryKey = mark( bx, by, bz )
	if immediateDirty then immediateDirty[primaryKey] = dirtyBounds and dirtyBounds[primaryKey] or true end
	markNeighbour( bx + 1, by, bz )
	markNeighbour( bx - 1, by, bz )
	markNeighbour( bx, by + 1, bz )
	markNeighbour( bx, by - 1, bz )
end

local wouldTrapPlayer

local function normalizeWriteOptions( options )
	if istable( options ) then return options end
	if options ~= nil then return { actor = options } end
	return {}
end

local function stateFromLegacyWrite( id, orient )
	id = math.floor( tonumber( id ) or 0 )
	if id ~= 0 and not MC.IsValidBlock( id ) then return nil, "invalid_block" end
	local stateId, exact, err = MC.StateFromLegacy( id, id ~= 0 and MC.NormalizeOrient( id, orient ) or 0 )
	if not stateId then return nil, err or "invalid_state" end
	if exact ~= true then return nil, "state_not_legacy_projectable" end
	return stateId
end

-- a placed block must not overlap a living player's hull (don't trap / suffocate them)
wouldTrapPlayer = function( bx, by, bz, id, orient, stateId )
	return MC.PlacementOverlapsPlayerHull( bx, by, bz, id, orient, stateId )
end

-- Narrow host surface consumed by state/sv_block_transaction.lua. Keeping
-- these world-specific effects here lets the transaction module stay focused
-- without turning every local networking/physics helper into a public API.
SV.BlockTransactionHost = {
	normalizeWriteOptions = normalizeWriteOptions,
	stateFromLegacyWrite = stateFromLegacyWrite,
	wouldTrapPlayer = function( ... ) return wouldTrapPlayer( ... ) end,
	callBlockHandler = callBlockHandler,
	collectCellPhysDirty = collectCellPhysDirty,
	flushPhysDirtyKeys = flushPhysDirtyKeys,
	broadcastSet = broadcastSet,
	broadcastSetBulk = broadcastSetBulk,
	broadcastFx = broadcastFx,
}

function SV.PlacementWouldTrapPlayer( bx, by, bz, id, orient, stateId )
	return wouldTrapPlayer( bx, by, bz, id, orient, stateId )
end

local function validateReach( ply, bx, by, bz )
	local reach = C.Reach:GetFloat()
	if reach > 0 and IsValid( ply ) then
		if not MC.ReachAllowsEye( MC.API.Coords.EntityEyeWorldPos( ply ), bx, by, bz, reach ) then
			--notify( ply, "Too far (mc_reach)" )
			return false
		end
	end
	return true
end

local function validatePlacementPlan( ply, plan )
	if not plan or not plan.cells or #plan.cells == 0 then return false end
	if not cooldownOK( ply ) then return false end
	if not canEdit( ply ) then return false end
	if not SV.CellEditAllowed( ply, plan.bx, plan.by, plan.bz, true, { action = "place", newStateId = plan.stateId } ) then
		return false
	end
	if not validateReach( ply, plan.bx, plan.by, plan.bz ) then return false end

	local add = 0
	for _, cell in ipairs( plan.cells ) do
		if cell.stateId ~= nil and ( not MC.IsValidBlockState or not MC.IsValidBlockState( cell.stateId ) or cell.stateId == 0 ) then
			return false
		end
		if not worldBoundsOK( cell.bx, cell.by, cell.bz ) then
			notify( ply, message( "server.world_limit" ) )
			return false
		end
		local existingId = MC.GetBlock( cell.bx, cell.by, cell.bz )
		if cell.updateExisting then
			if existingId == 0 or existingId ~= cell.id then return false end
		else
			local stateId = cell.stateId or MC.StateFromLegacy( cell.id, cell.orient )
			if not MC.PlacementCanReplaceState( MC.GetBlockState( cell.bx, cell.by, cell.bz ), stateId ) then return false end
			if wouldTrapPlayer( cell.bx, cell.by, cell.bz, cell.id, cell.orient, cell.stateId ) then
				--notify( ply, "A player is in the way" )
				return false
			end
			if existingId == 0 then add = add + 1 end
		end
	end

	local maxBlocks = C.MaxBlocks:GetInt()
	if maxBlocks > 0 and SV.BlockCount + add > maxBlocks then
		notify( ply, message( "server.max_blocks" ) )
		return false
	end
	return true
end

local function validateBreakPlan( ply, plan, consumeCooldown )
	if not plan or not plan.cells or #plan.cells == 0 then return false, "no_break_plan" end
	if consumeCooldown ~= false and not cooldownOK( ply ) then return false, "edit_cooldown" end
	if not canEdit( ply ) then return false, "edit_denied" end
	if not SV.CellEditAllowed( ply, plan.bx, plan.by, plan.bz, false, { action = "break" } ) then
		return false, "cell_edit_denied"
	end
	if not validateReach( ply, plan.bx, plan.by, plan.bz ) then return false, "out_of_reach" end
	return true
end

function SV.ValidateBreakTarget( ply, bx, by, bz )
	local plan = MC.BuildBreakPlan and MC.BuildBreakPlan( bx, by, bz )
	-- Mining start is a read-only preflight. Consuming the world-write cooldown
	-- here makes hardness-0 blocks validate once and then fail SV.Break again in
	-- the same frame. The completed break below remains the only operation that
	-- consumes the cooldown.
	if not validateBreakPlan( ply, plan, false ) then return nil, "break_rejected" end
	return plan
end

function SV.PlaceState( ply, bx, by, bz, stateId, options )
	stateId = math.floor( tonumber( stateId ) or -1 )
	if stateId <= 0 or not MC.IsValidBlockState or not MC.IsValidBlockState( stateId ) then return false end
	-- Options must be read BEFORE the plan is built: state providers run inside
	-- BuildPlacementStatePlan, so secondaryUse has to be an input to it. Patching
	-- plan.cells afterwards is too late -- the merge decision is already baked in.
	options = normalizeWriteOptions( options )
	local plan = MC.BuildPlacementStatePlan
		and MC.BuildPlacementStatePlan( bx, by, bz, stateId, { secondaryUse = options.secondaryUse == true } )
	if not validatePlacementPlan( ply, plan ) then return false end
	if options.blockEntity ~= nil then plan.cells[1].blockEntity = options.blockEntity end
	local transactionOptions = {}
	for key, value in pairs( options ) do transactionOptions[key] = value end
	transactionOptions.actor = ply
	transactionOptions.priorityPhys = true
	transactionOptions.immediatePhys = true
	transactionOptions.fxIndex = 1
	transactionOptions.netMode = "bulk"
	local result = SV.ApplyBlockTransaction( plan.cells, transactionOptions )
	local placed = result.ok == true and result.changed > 0
	if placed and options.playerPlacementEvent ~= false and MC.RunEvent then
		MC.RunEvent( "MC.PlayerPlacedBlock", ply, plan.bx, plan.by, plan.bz, plan.stateId or stateId )
	end
	return placed, result
end

function SV.Place( ply, bx, by, bz, id, orient )
	if not MC.IsValidBlock( id ) then return false end
	local plan = MC.BuildPlacementPlan and MC.BuildPlacementPlan( bx, by, bz, id, orient )
	if not validatePlacementPlan( ply, plan ) then return false end
	local result = SV.ApplyBlockTransaction( plan.cells, {
		actor = ply,
		priorityPhys = true,
		immediatePhys = true,
		fxIndex = 1,
		netMode = "bulk",
	} )
	local placed = result.ok == true and result.changed > 0
	if placed and MC.RunEvent then MC.RunEvent( "MC.PlayerPlacedBlock", ply, plan.bx, plan.by, plan.bz, plan.stateId ) end
	return placed
end

function SV.Break( ply, bx, by, bz, options )
	options = istable( options ) and options or {}
	local plan = MC.BuildBreakPlan and MC.BuildBreakPlan( bx, by, bz )
	local allowed, reason = validateBreakPlan( ply, plan, true )
	if not allowed then return false, { ok = false, changed = 0, error = reason } end
	local result = SV.ApplyBlockTransaction( plan.cells, {
		actor = ply,
		priorityPhys = true,
		immediatePhys = true,
		fxIndex = 1,
		netMode = "bulk",
	} )
	local broke = result.ok == true and result.changed > 0
	if broke and MC.RunEvent then
		local first = result.changes and result.changes[1]
		MC.RunEvent( "MC.PlayerBrokeBlock", ply, plan.bx, plan.by, plan.bz,
			first and first.oldStateId or 0, {
				damageTool = options.damageTool ~= false,
				reason = tostring( options.reason or "mine" ),
			} )
	end
	return broke, result
end

function SV.SyncPlacementPlan( ply, bx, by, bz, id, orient )
	local plan = MC.BuildPlacementPlan and MC.BuildPlacementPlan( bx, by, bz, id, orient )
	if plan then
		SV.SyncCells( ply, plan.cells )
	else
		SV.SyncCell( ply, bx, by, bz )
	end
end

function SV.SyncBreakPlan( ply, bx, by, bz )
	local plan = MC.BuildBreakPlan and MC.BuildBreakPlan( bx, by, bz )
	if plan then
		SV.SyncCells( ply, plan.cells )
	else
		SV.SyncCell( ply, bx, by, bz )
	end
end

function SV.SetBlockState( bx, by, bz, stateId, options )
	options = normalizeWriteOptions( options )
	local transactionOptions = {}
	for key, value in pairs( options ) do transactionOptions[key] = value end
	transactionOptions.fx = options.fx ~= false
	transactionOptions.netMode = "single"
	return SV.ApplyBlockTransaction( {
		{ bx = bx, by = by, bz = bz, stateId = stateId, blockEntity = options.blockEntity },
	}, transactionOptions )
end

function SV.SyncPlacementStatePlan( ply, bx, by, bz, stateId, context )
	local plan = MC.BuildPlacementStatePlan and MC.BuildPlacementStatePlan( bx, by, bz, stateId, context )
	if plan then
		SV.SyncCells( ply, plan.cells )
	else
		SV.SyncCell( ply, bx, by, bz )
	end
end

function SV.SetBlock( bx, by, bz, id, orient, options )
	local stateId, err = stateFromLegacyWrite( id, orient )
	if not stateId then return false, err end
	local result = SV.SetBlockState( bx, by, bz, stateId, options )
	if result.ok ~= true then return false, result.error end
	if result.changed == 0 then return false, "unchanged" end
	return true
end

function SV.SetBlockSpec( bx, by, bz, spec, options )
	local stateId, err = MC.ParseBlockState( spec )
	if not stateId then return false, err or "invalid_state" end
	local result = SV.SetBlockState( bx, by, bz, stateId, options )
	if result.ok ~= true then return false, result.error end
	if result.changed == 0 then return false, "unchanged" end
	return true
end

function SV.SetBlocksBulk( cells, options )
	options = normalizeWriteOptions( options )
	if not istable( cells ) or #cells == 0 then return 0 end
	local transactionOptions = {}
	for key, value in pairs( options ) do transactionOptions[key] = value end
	transactionOptions.netMode = "bulk"
	local result = SV.ApplyBlockTransaction( cells, transactionOptions )
	if result.ok ~= true then return 0, result.error end
	return result.changed
end

function SV.RemoveBlock( bx, by, bz, options )
	return SV.SetBlock( bx, by, bz, 0, 0, options )
end

function SV.RemoveBlocksBulk( cells, options )
	options = normalizeWriteOptions( options )
	if not istable( cells ) or #cells == 0 then return 0 end
	local airStateId, err = stateFromLegacyWrite( 0, 0 )
	if not airStateId then return 0, err end
	local removals = {}
	for i = 1, #cells do
		local cell = cells[i]
		removals[i] = { bx = cell.bx, by = cell.by, bz = cell.bz, stateId = airStateId }
	end
	local transactionOptions = {}
	for key, value in pairs( options ) do transactionOptions[key] = value end
	transactionOptions.fxLimit = options.fxLimit ~= nil and options.fxLimit or BULK_BREAK_FX_LIMIT
	transactionOptions.netMode = "bulk"
	local result = SV.ApplyBlockTransaction( removals, transactionOptions )
	if result.ok ~= true then return 0, result.error end
	return result.changed
end

function SV.Use( ply, bx, by, bz, selectedBlockID, context )
	local id = MC.GetBlock( bx, by, bz )
	if id == 0 then return false end
	local b = MC.Blocks[id]
	if not b or not b.handlers or not b.handlers.OnUse then return false end
	-- SV.Validate consumes the shared world-write cooldown (ply.mcNextOp), and
	-- every caller treats a false return as "nothing happened, try the next
	-- gesture" -- for the hand SWEP that next gesture is block placement, in this
	-- same press. So a use attempt that declines must hand the cooldown back, or
	-- it silently kills the placement that follows.
	--
	-- This is what stopped "right-click TNT while holding a block" from placing:
	-- TntBlock#useItemOn only reacts to flint and steel / fire charge, so OnUse
	-- correctly declined -- but the cooldown was already gone, so PlaceState was
	-- rejected. Sneaking still worked because that path skips SV.Use entirely.
	-- The same trap as the SV.ValidateBreakTarget note above, one caller further on.
	local restoreNextOp = IsValid( ply ) and ply.mcNextOp or nil
	local function decline()
		if IsValid( ply ) then ply.mcNextOp = restoreNextOp end
		return false
	end
	if not SV.Validate( ply, bx, by, bz, false, { action = "use" } ) then return decline() end
	local used = b.handlers.OnUse( ply, bx, by, bz, MC.GetBlockOrient( bx, by, bz ), selectedBlockID, context ) == true
	if not used then return decline() end
	-- Stamped so the right-click fallback below can tell whether the held
	-- weapon already interacted on this press and must not interact again.
	if IsValid( ply ) then ply.MCBlockUseHandledAt = CurTime() end
	if MC.RunEvent then
		MC.RunEvent( "MC.PlayerUsedBlock", ply, bx, by, bz, MC.GetBlockState and MC.GetBlockState( bx, by, bz ) or 0 )
	end
	return true
end

-- Aimed-block interaction helper. E (+use) NO LONGER reaches this: the key is
-- reserved for the inventory bind, so the KeyPress hook and the client-side
-- mc_block_use_request send were removed. What remains is the authoritative
-- entry point for weapons/mods that decide on their own to interact with the
-- aimed block (MC.API Player.UseAimedBlock, net mc_block_use_request).
-- Callers still skip when the eye trace hits a foreign entity or the map
-- closer than the block — interacting through a prop or button is wrong.
-- Both distances are measured in engine space, which stays correct under a
-- world adapter: those only translate, never scale.
local USE_INTERACT_OWN_COLLISION = {
	mc_chunk = true,
	mc_chunk_phys = true,
	mc_collision_carrier = true,
}

local function useInteractObstructed( ply, aim )
	local tr = ply:GetEyeTrace()
	if not tr.Hit then return false end
	if IsValid( tr.Entity ) then
		if USE_INTERACT_OWN_COLLISION[tr.Entity:GetClass()] then return false end
	elseif not tr.HitWorld then
		return false
	end
	return tr.HitPos:Distance( ply:EyePos() ) < ( aim.Distance or math.huge )
end

-- For ordinary weapons nothing binds this any more. The inventory hand keeps
-- its +use bind entirely for opening the inventory; block interaction must go
-- through a weapon's own gesture (right-click) instead of the use key.
-- Upstream also registered a PlayerUse hook
-- returning false to win the press outright, because FindUseEntity falls back
-- to an ~80u radius/cone sweep and a chair or button near (but not under) the
-- crosshair activates on the same press. MC does not get to globally veto
-- other addons' PlayerUse, so that half is intentionally not ported and the
-- double-activation is accepted. See docs/main-sync-p0-baseline-2026-08-04.md.
-- _tools/test_player_use_isolation.js enforces this repo-wide.
-- Console diagnostic for "right-click does nothing on this block". Every exit
-- of the interaction path reports which gate stopped it, so a report of
-- "doesn't work with weapon X" can be resolved without guessing.
local DebugInteract = CreateConVar( "mc_debug_block_interact", "0", FCVAR_ARCHIVE,
	"Log why right-click block interaction did or did not fire (server console)" )

local function interactLog( fmt, ... )
	if not DebugInteract:GetBool() then return end
	MsgN( string.format( "[mc_block_interact] " .. fmt, ... ) )
end

function SV.TryUseAimedBlock( ply )
	if C.UseInteract and not C.UseInteract:GetBool() then
		interactLog( "skip: mc_use_interact is 0" )
		return
	end
	if not IsValid( ply ) or not ply:Alive() or ply:InVehicle() then
		interactLog( "skip: player invalid/dead/in vehicle" )
		return
	end
	local now = CurTime()
	if now < ( ply.MCNextBlockUseInteract or 0 ) then
		interactLog( "skip: rate limited (%.3fs left)", ( ply.MCNextBlockUseInteract or 0 ) - now )
		return
	end
	ply.MCNextBlockUseInteract = now + 0.05
	local aim = MC.PlayerBlockAim and MC.PlayerBlockAim( ply )
	if not aim then
		interactLog( "skip: no aimed block (out of reach or aiming at nothing)" )
		return
	end
	if useInteractObstructed( ply, aim ) then
		local tr = ply:GetEyeTrace()
		interactLog( "skip: obstructed by %s in front of block %d,%d,%d",
			IsValid( tr.Entity ) and tr.Entity:GetClass() or "world", aim.bx, aim.by, aim.bz )
		return
	end
	-- No selectedBlockID: this is a pure interaction, not a placement gesture.
	local used = SV.Use( ply, aim.bx, aim.by, aim.bz )
	interactLog( "SV.Use(%d,%d,%d) block=%s -> %s", aim.bx, aim.by, aim.bz,
		tostring( MC.GetBlock( aim.bx, aim.by, aim.bz ) ), tostring( used ) )
	return used
end

-- The KeyPress/+use block-interaction hook was removed on purpose: E is the
-- inventory key and must not double as a block-interaction key. Clean up the
-- stale registration for servers hot-reloading from an older build.
hook.Remove( "KeyPress", "mc_use_interact" )

-- Right-click is the Minecraft gesture for "interact with the aimed block", so
-- it replaces E as the weapon-agnostic entry point.
--
-- This is a genuine FALLBACK, not a parallel path. Weapons that run their own
-- interaction order (mc_item_hand, the MCITEM proxies, mc_creative_placer)
-- must keep owning the press, because they pass the held item's blockId into
-- SV.Use and consult handlers.CanUse -- interacting a second time with no
-- selection would toggle a door straight back shut and would use the wrong
-- item context. So the fallback is deferred to the end of the frame, after
-- SecondaryAttack has had its turn, and skips entirely if SV.Use already
-- succeeded for this player on this press. Only when the held weapon did
-- nothing does the aimed block get interacted with.
--
-- The explicit opt-out below is for weapons whose right-click is a deliberate
-- build gesture rather than "interact", which must not gain interaction at all.
local function weaponOwnsBlockInteraction( weapon )
	if not IsValid( weapon ) then return false end
	if weapon.MCOwnsBlockInteraction == true then return true end
	-- Inventory proxies (weapon_mcitem_*) route IN_ATTACK2 through the hand
	-- weapon's StartCommand preflight, which performs the same SV.Use call.
	if weapon.MCHandWeaponBridgeProxy == true then return true end
	return weapon.GetNW2Bool and weapon:GetNW2Bool( "MCITEM_InventoryProxy", false ) == true
end

hook.Add( "KeyPress", "mc_attack2_interact", function( ply, key )
	if key ~= IN_ATTACK2 then return end
	if not IsValid( ply ) then return end
	local weapon = ply:GetActiveWeapon()
	local weaponClass = IsValid( weapon ) and weapon:GetClass() or "none"
	if weaponOwnsBlockInteraction( weapon ) then
		interactLog( "skip: weapon %s owns block interaction (flag=%s bridgeProxy=%s nwProxy=%s)",
			weaponClass, tostring( weapon.MCOwnsBlockInteraction ),
			tostring( weapon.MCHandWeaponBridgeProxy ),
			tostring( weapon.GetNW2Bool and weapon:GetNW2Bool( "MCITEM_InventoryProxy", false ) ) )
		return
	end
	local pressedAt = CurTime()
	interactLog( "press: weapon=%s at %.3f", weaponClass, pressedAt )
	timer.Simple( 0, function()
		if not IsValid( ply ) then return end
		-- The held weapon already interacted on this press; nothing to add.
		if ( ply.MCBlockUseHandledAt or -1 ) >= pressedAt then
			interactLog( "skip: weapon %s already interacted on this press", weaponClass )
			return
		end
		SV.TryUseAimedBlock( ply )
	end )
end )

local function trimArg( s )
	return string.match( tostring( s or "" ), "^%s*(.-)%s*$" )
end

------------------------------------------------------------------- import tool
local function normalizeImportPath( path )
	path = trimArg( path or "" )
	path = string.gsub( path, "\\", "/" )
	path = string.gsub( path, "^/+", "" )
	if path == "" then return nil end
	if not string.StartWith( path, "mc_import/" ) then
		path = "mc_import/" .. path
	end
	if not string.EndsWith( string.lower( path ), ".json" ) then
		path = path .. ".json"
	end
	return path
end

local function clearWorldNoNet()
	JoltCollision.ClearWorld( MC.World )
	if SV.ClearBlockUpdates then SV.ClearBlockUpdates() end
	if SV.ChunkStore and SV.ChunkStore.Reset then SV.ChunkStore.Reset() end
	for _, c in pairs( MC.World ) do
		if IsValid( c.ent ) then c.ent:Remove() end
	end
	MC.World = {}
	MC.LoadedChunkKeys = {}
	SV.BlockCount = 0
	SV.PhysDirty = {}
	SV.PhysDirtyPriority = {}
	SV.PhysDirtyBulk = {}
	SV.PhysDirtyBulkOrder = {}
	SV.ServerCollisionActiveChunks = {}
	SV.ServerCollisionSignatures = {}
	SV.ServerCollisionLastSeen = {}
	SV.ServerCollisionLazyMode = false
	-- Explicit clears replace the world wholesale without per-cell reports.
	if SV.FlushLightingCaches then SV.FlushLightingCaches() end
end

local function captureWorldLoadStage()
	local previous = {
		world = MC.World,
		loadedChunkKeys = MC.LoadedChunkKeys,
		blockCount = SV.BlockCount,
		physDirty = SV.PhysDirty,
		physDirtyPriority = SV.PhysDirtyPriority,
		physDirtyBulk = SV.PhysDirtyBulk,
		physDirtyBulkOrder = SV.PhysDirtyBulkOrder,
		serverCollisionActiveChunks = SV.ServerCollisionActiveChunks,
		serverCollisionSignatures = SV.ServerCollisionSignatures,
		serverCollisionLastSeen = SV.ServerCollisionLastSeen,
		serverCollisionLazyMode = SV.ServerCollisionLazyMode,
		dirty = SV.Dirty,
		streamInterestDirty = SV.StreamInterestDirty,
		chunkStore = SV.ChunkStore,
	}
	if previous.chunkStore then
		-- Loading resets the store's tables, so retaining these references is
		-- sufficient; copying every cached chunk would double the live world.
		previous.chunkStoreState = {}
		for key, value in pairs( previous.chunkStore ) do previous.chunkStoreState[key] = value end
	end
	return previous
end

local function beginWorldLoadStage()
	local previous = captureWorldLoadStage()
	if SV.ChunkStore and SV.ChunkStore.Reset then SV.ChunkStore.Reset() end
	MC.World = {}
	MC.LoadedChunkKeys = {}
	SV.BlockCount = 0
	SV.PhysDirty = {}
	SV.PhysDirtyPriority = {}
	SV.PhysDirtyBulk = {}
	SV.PhysDirtyBulkOrder = {}
	SV.ServerCollisionActiveChunks = {}
	SV.ServerCollisionSignatures = {}
	SV.ServerCollisionLastSeen = {}
	SV.ServerCollisionLazyMode = false
	SV.StreamInterestDirty = false
	if SV.FlushLightingCaches then SV.FlushLightingCaches() end
	return previous
end

local function selectWorldLoadStage( previous )
	MC.World = previous.world
	MC.LoadedChunkKeys = previous.loadedChunkKeys
	SV.BlockCount = previous.blockCount
	SV.PhysDirty = previous.physDirty
	SV.PhysDirtyPriority = previous.physDirtyPriority
	SV.PhysDirtyBulk = previous.physDirtyBulk
	SV.PhysDirtyBulkOrder = previous.physDirtyBulkOrder
	SV.ServerCollisionActiveChunks = previous.serverCollisionActiveChunks
	SV.ServerCollisionSignatures = previous.serverCollisionSignatures
	SV.ServerCollisionLastSeen = previous.serverCollisionLastSeen
	SV.ServerCollisionLazyMode = previous.serverCollisionLazyMode
	SV.Dirty = previous.dirty
	SV.StreamInterestDirty = previous.streamInterestDirty
	SV.ChunkStore = previous.chunkStore
	if previous.chunkStore then
		for key in pairs( previous.chunkStore ) do previous.chunkStore[key] = nil end
		for key, value in pairs( previous.chunkStoreState ) do previous.chunkStore[key] = value end
	end
	-- Cached queries must follow the selected world, including the temporary
	-- return to the outgoing world for PreWorldLoad listeners.
	if SV.FlushLightingCaches then SV.FlushLightingCaches() end
end

local function restoreWorldLoadStage( previous )
	JoltCollision.ClearWorld( MC.World )
	for key, chunk in pairs( MC.World ) do
		if chunk ~= previous.world[key] and IsValid( chunk.ent ) then chunk.ent:Remove() end
	end
	selectWorldLoadStage( previous )
end

local function commitWorldLoadStage( previous, keepChunkStore )
	JoltCollision.ClearWorld( previous.world )
	if SV.ClearBlockUpdates then SV.ClearBlockUpdates() end
	if not keepChunkStore and SV.ChunkStore and SV.ChunkStore.Reset then SV.ChunkStore.Reset() end
	for _, chunk in pairs( previous.world or {} ) do
		if IsValid( chunk.ent ) then chunk.ent:Remove() end
	end
	for _, chunk in pairs( MC.World ) do
		if chunk.count and chunk.count > 0 then
			SV.EnsureChunkEnt( chunk )
			SV.MarkPhysDirty( chunk.key )
		end
	end
	if SV.RebuildRedstoneRuntime then SV.RebuildRedstoneRuntime() end
end

local function resyncAllClients()
	net.Start( "mc_clear" )
	net.Broadcast()
	for _, p in ipairs( player.GetAll() ) do
		SV.BeginSync( p )
	end
end

-- Narrow host surface for import/sv_world_sink.lua. Import format parsing and
-- staging live in separate modules; this file only exposes world lifecycle
-- operations that already belong to server authority.
SV.WorldImportHost = {
	beginWorldLoadStage = beginWorldLoadStage,
	restoreWorldLoadStage = restoreWorldLoadStage,
	commitWorldLoadStage = commitWorldLoadStage,
	resyncAllClients = resyncAllClients,
	worldBoundsOK = worldBoundsOK,
}

local function blockFromImport( cache, savedBlock )
	local key = tostring( savedBlock or "" )
	local cached = cache[key]
	if cached ~= nil then return cached end
	local resolved = MC.ResolveBlock( key )
	local id = resolved and resolved.id or 0
	cache[key] = id
	return id
end

local function importPaletteState( cache, palette, index )
	if not istable( palette ) then return nil, "missing_palette" end
	local spec = palette[math.floor( tonumber( index ) or 0 ) + 1]
	if not isstring( spec ) then return nil, "missing_palette_state" end
	cache._states = cache._states or {}
	local cached = cache._states[spec]
	if cached ~= nil then return cached ~= false and cached or nil end
	local stateId, err = MC.ParseBlockState( spec )
	cache._states[spec] = stateId or false
	return stateId, err
end

local function isSavedRecordList( records )
	if not istable( records ) then return false end
	local length, count = #records, 0
	for index in pairs( records ) do
		if type( index ) ~= "number" or index < 1 or index > length or index ~= math.floor( index ) then return false end
		count = count + 1
	end
	return count == length
end

local function loadSavedBlockEntities( chunk, envelopes )
	if envelopes == nil then return true end
	if not chunk or not isSavedRecordList( envelopes ) then return false, "invalid_block_entities" end
	local seen = {}
	for _, envelope in ipairs( envelopes ) do
		if not istable( envelope ) then return false, "invalid_block_entity_envelope" end
		local localIndex = tonumber( envelope.localIndex )
		if not localIndex or localIndex ~= math.floor( localIndex ) or not MC.LocalIndexInRange( localIndex )
			or seen[localIndex] then return false, "invalid_block_entity_index" end
		seen[localIndex] = true
		local lx, ly, lz = MC.DecodeLocal( localIndex )
		local stateId = MC.GetBlockState(
			chunk.cx * MC.CS + lx,
			chunk.cy * MC.CS + ly,
			chunk.cz * MC.CH + lz
		)
		local record, decodeError = MC.DecodeBlockEntityEnvelope( stateId, envelope )
		if not record then return false, decodeError end
		chunk.blockEntities = chunk.blockEntities or {}
		chunk.blockEntities[localIndex] = record
	end
	return true
end

local function loadSavedOpaqueBlockEntities( chunk, records )
	if records == nil then return true end
	if not chunk or not isSavedRecordList( records ) then return false, "invalid_opaque_block_entities" end
	local seen, totalBytes = {}, 0
	for _, record in ipairs( records ) do
		if not istable( record ) then return false, "invalid_opaque_block_entity" end
		local localIndex = tonumber( record.localIndex )
		if not localIndex or localIndex ~= math.floor( localIndex ) or not MC.LocalIndexInRange( localIndex )
			or seen[localIndex] then return false, "invalid_opaque_block_entity_index" end
		seen[localIndex] = true
		if not isstring( record.sourceType ) or record.sourceType == ""
		or record.encoding ~= "typed-nbt-json-v1" or not istable( record.data ) then
			return false, "invalid_opaque_block_entity_record"
		end
		local sourceDataVersion = tonumber( record.sourceDataVersion )
		if not sourceDataVersion or sourceDataVersion < 0 or sourceDataVersion ~= math.floor( sourceDataVersion ) then
			return false, "invalid_opaque_block_entity_version"
		end
		local json = util.TableToJSON( record.data, false )
		local bytes = json and #json or 0
		if bytes < 1 or bytes > 1048576 then return false, "opaque_block_entity_too_large" end
		totalBytes = totalBytes + bytes
		if totalBytes > 8388608 then return false, "opaque_chunk_budget_exceeded" end
		local lx, ly, lz = MC.DecodeLocal( localIndex )
		local stateId = MC.GetBlockState(
			chunk.cx * MC.CS + lx,
			chunk.cy * MC.CS + ly,
			chunk.cz * MC.CH + lz
		)
		if stateId == 0 then return false, "opaque_block_entity_without_state" end
		if chunk.blockEntities and chunk.blockEntities[localIndex] then
			return false, "opaque_block_entity_conflicts_active"
		end
		chunk.opaqueBlockEntities = chunk.opaqueBlockEntities or {}
		chunk.opaqueBlockEntities[localIndex] = record
	end
	return true
end

local function decodeLegacyLocal( li )
	local cs, cs2 = MC.CS, MC.CS * MC.CS
	local lz = math.floor( li / cs2 )
	local ly = math.floor( ( li - lz * cs2 ) / cs )
	local lx = li - lz * cs2 - ly * cs
	return lx, ly, lz
end

local function oldColumnCell( data, cx, cy, li )
	local lx, ly, lz = decodeLegacyLocal( li )
	local minZ = math.floor( tonumber( data.minZ ) or 0 )
	return cx * MC.CS + lx, cy * MC.CS + ly, minZ + lz
end

local function oldSliceCell( cx, cy, oldCz, li )
	local lx, ly, lz = decodeLegacyLocal( li )
	return cx * MC.CS + lx, cy * MC.CS + ly, oldCz * MC.CS + lz
end

local function importOneCell( data, cache, palette, legacyMode, cx, cy, cz, li, savedBlock, state, touched )
	li = math.floor( tonumber( li ) or -1 )
	local sourceHeight = legacyMode == "column" and MC.CH or legacyMode == "slice" and MC.CS or MC.CH
	if li < 0 or li >= MC.CS * MC.CS * sourceHeight then return 0, 1, 0 end
	local bx, by, bz
	if legacyMode == "column" then
		bx, by, bz = oldColumnCell( data, cx, cy, li )
	elseif legacyMode == "slice" then
		bx, by, bz = oldSliceCell( cx, cy, cz, li )
	else
		local lx, ly, lz = MC.DecodeLocal( li )
		bx, by, bz = cx * MC.CS + lx, cy * MC.CS + ly, cz * MC.CH + lz
	end

	local ncx, ncy, ncz, nli = MC.CellToChunk( bx, by, bz )
	if not MC.LocalIndexInRange( nli ) then return 0, 0, 0 end
	if not worldBoundsOK( bx, by, bz ) then return 0, 0, 1 end

	local stateId
	if data.v == 4 or data.v == 5 or data.v == 9 then
		stateId = importPaletteState( cache, palette, savedBlock )
	else
		local id = blockFromImport( cache, savedBlock )
		local orient = MC.StateToOrient( id, state )
		stateId = MC.StateFromLegacy( id, orient )
	end
	if not stateId or stateId == 0 or not MC.IsValidBlockState( stateId ) then return 0, 1, 0 end

	local c = MC.GetChunk( ncx, ncy, ncz )
	c = c or MC.EnsureChunk( ncx, ncy, ncz )
	local changed, oldStateId = MC.SetChunkLocalStateRaw( c, nli, stateId )
	if changed == nil then return 0, 1, 0 end
	if changed and oldStateId == 0 then
		SV.BlockCount = SV.BlockCount + 1
	end
	if changed then touched[c.key] = c end
	return 1, 0, 0
end

local function importCells( data, appendMode, deferResync )
	if not data or not data.chunks then return nil, "invalid_file" end
	local cache = {}
	local palette = data.p or data.palette
	local expectedBlocks = istable( data.stats ) and math.floor( tonumber( data.stats.blocks ) or 0 ) or 0
	local imported, skippedUnknown, skippedBounds = 0, 0, 0

	if not appendMode then
		clearWorldNoNet()
	end

	for _, ck in ipairs( data.chunks ) do
		local cx, cy, cz, cells, legacyMode
		if data.v == 5 or data.v == 9 then
			cx, cy, cz, cells = math.floor( tonumber( ck[1] ) or 0 ), math.floor( tonumber( ck[2] ) or 0 ), math.floor( tonumber( ck[3] ) or 0 ), ck[4]
		elseif data.v == 4 then
			cx, cy, cells, legacyMode = math.floor( tonumber( ck[1] ) or 0 ), math.floor( tonumber( ck[2] ) or 0 ), ck[3], "column"
		else
			cx, cy, cz, cells, legacyMode = math.floor( tonumber( ck[1] ) or 0 ), math.floor( tonumber( ck[2] ) or 0 ), math.floor( tonumber( ck[3] ) or 0 ), ck[4], "slice"
		end
		if istable( cells ) or isstring( cells ) then
			local touched = {}
			if isstring( cells ) then
				for liText, blockText, stateText in string.gmatch( cells, "([^:;]+):([^:;]*):?([^;]*);?" ) do
					local add, unk, bounds = importOneCell( data, cache, palette, legacyMode, cx, cy, cz, math.floor( tonumber( liText ) or -1 ), blockText, stateText ~= "" and stateText or nil, touched )
					imported = imported + add
					skippedUnknown = skippedUnknown + unk
					skippedBounds = skippedBounds + bounds
				end
			else
				local stride = ( data.v == 4 or data.v == 5 or data.v == 9 ) and 2 or 3
				for i = 1, #cells, stride do
					local add, unk, bounds = importOneCell( data, cache, palette, legacyMode, cx, cy, cz, math.floor( tonumber( cells[i] ) or -1 ), cells[i + 1], cells[i + 2], touched )
					imported = imported + add
					skippedUnknown = skippedUnknown + unk
					skippedBounds = skippedBounds + bounds
				end
			end
			for key, c in pairs( touched ) do
				MC.FinalizeChunkStateStorage( c )
				if c.count > 0 then
					SV.EnsureChunkEnt( c )
					SV.MarkPhysDirtyBulk( c.key )
				else
					JoltCollision.RemoveChunk( c.key )
					MC.World[key] = nil
				end
			end
		end
	end

	SV.Dirty = true
	if SV.FlushLightingCaches then SV.FlushLightingCaches() end
	if not appendMode and SV.AdvanceWorldGeneration then SV.AdvanceWorldGeneration( true ) end
	if not deferResync then
		resyncAllClients()
	end
	return {
		imported = imported,
		total = SV.BlockCount,
		expected = expectedBlocks,
		skippedUnknown = skippedUnknown,
		skippedBounds = skippedBounds,
		skippedLimit = 0,
	}
end

local function importPartFile( partPath, appendMode )
	if not file.Exists( partPath, "DATA" ) then
		return nil, "missing part garrysmod/data/" .. partPath
	end
	local raw = file.Read( partPath, "DATA" )
	local data = raw and util.JSONToTable( raw )
	if not data then
		return nil, "invalid part JSON: " .. partPath
	end
	return importCells( data, appendMode, true )
end

local function importManifest( data, manifestPath, appendMode )
	if not istable( data.parts ) then
		return importCells( data, appendMode )
	end

	if not appendMode then
		clearWorldNoNet()
	end

	local dir = string.GetPathFromFilename( manifestPath )
	local totalImported, totalUnknown, totalBounds, totalLimit = 0, 0, 0, 0
	local expected = istable( data.stats ) and math.floor( tonumber( data.stats.blocks ) or 0 ) or 0
	for _, part in ipairs( data.parts ) do
		local partPath = tostring( part or "" )
		if partPath == "" then continue end
		if not string.StartWith( partPath, "mc_import/" ) then
			partPath = dir .. partPath
		end
		local result, err = importPartFile( partPath, true )
		if not result then return nil, err end
		totalImported = totalImported + result.imported
		totalUnknown = totalUnknown + result.skippedUnknown
		totalBounds = totalBounds + result.skippedBounds
		totalLimit = totalLimit + result.skippedLimit
	end

	SV.Dirty = true
	if SV.FlushLightingCaches then SV.FlushLightingCaches() end
	if not appendMode and SV.AdvanceWorldGeneration then SV.AdvanceWorldGeneration( true ) end
	resyncAllClients()
	return {
		imported = totalImported,
		total = SV.BlockCount,
		expected = expected,
		skippedUnknown = totalUnknown,
		skippedBounds = totalBounds,
		skippedLimit = totalLimit,
	}
end

local function importFormatText( data )
	if data.format == "mc_world_import" then
		return "mc_world_import v=" .. tostring( data.formatVersion ) ..
			" chunks=" .. ( istable( data.chunks ) and #data.chunks or 0 )
	end
	if istable( data.parts ) then
		return "manifest parts=" .. #data.parts .. " v=" .. tostring( data.v )
	end
	return "single chunks=" .. ( istable( data.chunks ) and #data.chunks or 0 ) .. " v=" .. tostring( data.v )
end

local function importErrorText( ply, err )
	if err == "invalid_file" then
		return message( "server.invalid_file" )
	end
	return tostring( err )
end

local function runImport( ply, args )
	if IsValid( ply ) and not ply:IsAdmin() then return end
	local first = string.lower( tostring( args[1] or "" ) )
	local base = ( first == "/mc_import" or first == "!mc_import" or first == "mc_import" ) and 2 or 1
	local path = normalizeImportPath( args[base] )
	if not path then chat( ply, message( "server.import_usage" ) ) return end

	local mode = string.lower( tostring( args[base + 1] or "replace" ) )
	local appendMode = mode == "append"
	if mode ~= "replace" and mode ~= "append" then
		chat( ply, message( "server.import_usage" ) )
		return
	end
	local unknownPolicy = string.lower( tostring( args[base + 2] or "reject" ) )
	if unknownPolicy ~= "reject" and unknownPolicy ~= "preserve" then
		chat( ply, message( "server.import_usage" ) )
		return
	end

	if not file.Exists( path, "DATA" ) then
		chat( ply, message( "server.import_missing", { path = path } ) )
		return
	end

	local raw = file.Read( path, "DATA" )
	local data = raw and util.JSONToTable( raw )
	if not data then
		chat( ply, message( "server.import_bad_json", { path = path } ) )
		return
	end

	chat( ply, message( "server.import_format", { format = importFormatText( data ), bytes = #raw } ) )
	local result, err
	if data.format == "mc_world_import" and SV.ImportWorldBundle then
		result, err = SV.ImportWorldBundle( data, path, {
			mode = appendMode and "append" or "replace",
			unknownPolicy = unknownPolicy,
		} )
	else
		result, err = importManifest( data, path, appendMode )
	end
	if not result then chat( ply, message( "server.import_failed", { err = importErrorText( ply, err ) } ) ) return end
	local msg = message( "server.import_done", {
		blocks = result.imported,
		total = result.total,
		unknown = result.skippedUnknown,
		bounds = result.skippedBounds,
		max = result.skippedLimit,
	} )
	chat( ply, msg )
	if result.lossSummary then chat( ply, message( "server.import_verification", { summary = result.lossSummary } ) ) end
	if result.expected and result.expected > 0 and result.imported ~= result.expected then
		chat( ply, message( "server.import_count_mismatch", {
			expected = result.expected,
			imported = result.imported,
		} ) )
	end
	if result.skippedLimit > 0 then
		chat( ply, message( "server.import_truncated", {
			max = tostring( C.ImportMax and C.ImportMax:GetInt() or "?" ),
		} ) )
	end
	MsgN( "[MC] imported " .. path .. " (" .. ( appendMode and "append" or "replace" ) .. ")" )
end

hook.Add( "PlayerSay", "mc_import_command", function( ply, text )
	local args = string.Explode( "%s+", string.Trim( text ), true )
	if not args[1] then return end
	local cmd = string.lower( args[1] )
	if cmd == "/mc_import" or cmd == "!mc_import" then
		runImport( ply, args )
		return ""
	end
end )

concommand.Add( "mc_import", function( ply, _, args )
	runImport( ply, args )
end )

concommand.Add( "mc_import_probe", function( ply, _, args )
	if IsValid( ply ) and not ply:IsAdmin() then return end
	local path = normalizeImportPath( args[1] )
	if not path then chat( ply, message( "server.import_usage" ) ) return end
	if not file.Exists( path, "DATA" ) then
		chat( ply, message( "server.import_missing", { path = path } ) )
		return
	end
	local raw = file.Read( path, "DATA" )
	local data = raw and util.JSONToTable( raw )
	if not data then
		chat( ply, message( "server.import_probe_invalid", { bytes = tostring( raw and #raw or "nil" ) } ) )
		return
	end
	chat( ply, message( "server.import_probe", { path = path, format = importFormatText( data ), bytes = #raw } ) )
	if istable( data.parts ) and data.parts[1] then
		local dir = string.GetPathFromFilename( path )
		local partPath = tostring( data.parts[1] )
		if not string.StartWith( partPath, "mc_import/" ) then partPath = dir .. partPath end
		local partRaw = file.Read( partPath, "DATA" )
		local partData = partRaw and util.JSONToTable( partRaw )
		chat( ply, message( "server.import_probe", {
			path = partPath, format = partData and importFormatText( partData ) or "invalid",
			bytes = tostring( partRaw and #partRaw or "nil" ),
		} ) )
	end
end )

------------------------------------------------------------------ world streaming
function SV.BeginSync( ply )
	SV.ClearReliableNet( ply )
	if not SV.SendStateHello then
		ErrorNoHalt( "[MC] state transport unavailable; refusing legacy full-map sync\n" )
		return false
	end
	return SV.SendStateHello( ply )
end

local function restartPlayerFullSync( ply )
	if not IsValid( ply ) then return end
	net.Start( "mc_clear" )
	net.Send( ply )
	SV.BeginSync( ply )
end

net.Receive( "mc_http_failed", function( _, ply )
	if not IsValid( ply ) then return end
	local reason = string.sub( tostring( net.ReadString() or "" ), 1, 180 )
	if SV.PlayerHTTPDisabled[ply] then return end
	SV.PlayerHTTPDisabled[ply] = true
	MsgN( "[MC] HTTP chunk delivery disabled for " .. tostring( ply:Nick() ) .. ": " .. reason )
	restartPlayerFullSync( ply )
end )

local function clearServerCollisionChunk( key )
	JoltCollision.RemoveChunk( MC.CanonicalChunkKey( key ) )
	local chunk = MC.GetChunkByKey( key )
	if chunk and IsValid( chunk.ent ) then
		chunk.ent:Remove()
		chunk.ent = nil
	end
	SV.ServerCollisionSignatures[key] = nil
	SV.PhysDirty[key] = nil
	SV.PhysDirtyPriority[key] = nil
	if SV.PhysDirtyBulk then SV.PhysDirtyBulk[key] = nil end
end

local function clearAllServerCollision()
	JoltCollision.ClearWorld( MC.World )
	for key, chunk in pairs( MC.World or {} ) do
		if IsValid( chunk.ent ) then chunk.ent:Remove() end
		chunk.ent = nil
		SV.ServerCollisionSignatures[key] = nil
	end

	-- Remove any orphaned collision entities left by a prior hot reload.
	for _, ent in ipairs( ents.FindByClass( "mc_chunk" ) ) do
		if IsValid( ent ) then ent:Remove() end
	end
	for _, ent in ipairs( ents.FindByClass( "mc_chunk_phys" ) ) do
		if IsValid( ent ) then ent:Remove() end
	end

	SV.ServerCollisionActiveChunks = {}
	SV.ServerCollisionSignatures = {}
	SV.ServerCollisionLastSeen = {}
	SV.ServerCollisionLazyMode = false
	SV.PhysDirty = {}
	SV.PhysDirtyPriority = {}
	SV.PhysDirtyBulk = {}
	SV.PhysDirtyBulkOrder = {}
	SV.NextBulkCollisionRebuildAt = 0
	SV.ServerCollisionDisabledClean = true
end

local function queueLazyCollisionChunk( key )
	local store = SV.ChunkStore
	if not store or not store.IsLazyWorld or not store.IsLazyWorld() or not store.QueueChunkLoad then return end
	local storageKey = tostring( key )
	if store.LoadedKeys and store.LoadedKeys[storageKey] then return end
	store.QueueChunkLoad( key, true )
end

local function needsCollisionBuild( chunk )
	if JoltCollision.HasChunk( chunk.key ) then return false end
	return not IsValid( chunk.ent ) or ( nativeServerCollision() and not chunk.joltCollisionFallback )
end

local function refreshLazyServerCollision()
	local now = CurTime()
	local desired = collectServerCollisionInterest()
	local previous = SV.ServerCollisionActiveChunks or {}
	local lastSeen = SV.ServerCollisionLastSeen or {}
	local modeChanged = SV.ServerCollisionLazyMode ~= true
	SV.ServerCollisionLazyMode = true

	for key in pairs( desired ) do lastSeen[key] = now end
	if not modeChanged then
		for key in pairs( previous ) do
			if not desired[key] and now - ( lastSeen[key] or 0 ) < COLLISION_UNLOAD_DELAY then
				desired[key] = true
			end
		end
	end

	SV.ServerCollisionLastSeen = lastSeen
	SV.ServerCollisionActiveChunks = desired
	for key in pairs( desired ) do
		queueLazyCollisionChunk( key )
		local chunk = MC.GetChunkByKey( key )
		if chunk and chunk.count and chunk.count > 0 then
			local oldSignature = SV.ServerCollisionSignatures[key]
			SV.ServerCollisionSignatures[key] = "full"
			if needsCollisionBuild( chunk ) then
				SV.EnsureChunkEnt( chunk )
				SV.MarkPhysDirty( key, true )
			elseif oldSignature ~= "full" then
				SV.MarkPhysDirty( key, true )
			end
		elseif chunk then
			clearServerCollisionChunk( key )
		end
	end

	for key in pairs( previous ) do
		if not desired[key] then
			clearServerCollisionChunk( key )
			lastSeen[key] = nil
		end
	end
end

local function refreshFullServerCollision()
	SV.ServerCollisionLazyMode = false
	SV.ServerCollisionLastSeen = {}
	local desired = {}
	SV.ServerCollisionActiveChunks = desired
	for key, c in pairs( MC.World or {} ) do
		if c.count and c.count > 0 then
			desired[key] = true
			local oldSig = SV.ServerCollisionSignatures[key]
			SV.ServerCollisionSignatures[key] = "full"
			if needsCollisionBuild( c ) then
				SV.EnsureChunkEnt( c )
				SV.MarkPhysDirty( key, true )
			elseif oldSig ~= "full" then
				SV.MarkPhysDirty( key, true )
			end
		else
			clearServerCollisionChunk( key )
		end
	end
end

function SV.RefreshServerCollision( force )
	local tick = engine and engine.TickCount and engine.TickCount() or CurTime()
	if not force and SV.ServerCollisionRefreshTick == tick then return end
	SV.ServerCollisionRefreshTick = tick
	if not serverCollisionEnabled() then
		scannedCollisionWorld = nil
		if not SV.ServerCollisionDisabledClean then clearAllServerCollision() end
		return
	end
	SV.ServerCollisionDisabledClean = false
	if lazyServerCollisionEnabled() then
		scannedCollisionWorld = nil
		refreshLazyServerCollision()
	elseif force or scannedCollisionWorld ~= MC.World or not nativeServerCollision() then
		scannedCollisionWorld = MC.World
		refreshFullServerCollision()
	end
end

hook.Add( "MCWorldAdapterChanged", "mc_server_collision_frame", function()
	clearAllServerCollision()
	SV.RefreshServerCollision( true )
end )

function SV.RefreshChunkInterest()
	SV.RefreshServerCollision( true )
end

local function collectCollisionDebugBounds( maxBounds )
	local out = {}
	maxBounds = math.max( 1, math.floor( tonumber( maxBounds ) or 512 ) )
	for key, bounds in pairs( SV.ServerCollisionActiveChunks or {} ) do
		local cx, cy, cz = MC.ChunkKeyToCoords( key )
		if cx and bounds == true then
			out[#out + 1] = { cx, cy, cz, 0, 0, 0, MC.CS - 1, MC.CS - 1, MC.CH - 1 }
			if #out >= maxBounds then return out end
		elseif cx and istable( bounds ) then
			for _, b in ipairs( bounds ) do
				out[#out + 1] = { cx, cy, cz, b[1], b[2], b[3], b[4], b[5], b[6] }
				if #out >= maxBounds then return out end
			end
		end
	end
	return out
end

local function sendCollisionDebug( ply )
	if not IsValid( ply ) or not SV.CollisionDebugPlayers[ply] then return end
	local bounds = collectCollisionDebugBounds( 512 )
	net.Start( "mc_collision_debug" )
		net.WriteUInt( #bounds, 10 )
		for _, b in ipairs( bounds ) do
			net.WriteInt( b[1], Net.COORD_BITS )
			net.WriteInt( b[2], Net.COORD_BITS )
			net.WriteInt( b[3], Net.COORD_BITS )
			net.WriteUInt( math.Clamp( b[4], 0, 63 ), 6 )
			net.WriteUInt( math.Clamp( b[5], 0, 63 ), 6 )
			net.WriteUInt( math.Clamp( b[6], 0, 63 ), 6 )
			net.WriteUInt( math.Clamp( b[7], 0, 63 ), 6 )
			net.WriteUInt( math.Clamp( b[8], 0, 63 ), 6 )
			net.WriteUInt( math.Clamp( b[9], 0, 63 ), 6 )
		end
	net.Send( ply )
end

net.Receive( "mc_collision_debug_req", function( _, ply )
	if not IsValid( ply ) then return end
	SV.CollisionDebugPlayers[ply] = net.ReadBool() or nil
	if SV.CollisionDebugPlayers[ply] then
		SV.RefreshServerCollision( true )
		sendCollisionDebug( ply )
	end
end )

timer.Create( "mc_collision_debug_send", 0.1, 0, function()
	for ply in pairs( SV.CollisionDebugPlayers ) do
		if IsValid( ply ) then
			sendCollisionDebug( ply )
		else
			SV.CollisionDebugPlayers[ply] = nil
		end
	end
end )

hook.Remove( "SetupMove", "mc_server_collision_interest_move" )

timer.Create( "mc_interest_sync", INTEREST_TIMER_INTERVAL, 0, function()
	local changed = SV.StreamInterestDirty
	SV.StreamInterestDirty = false
	SV.RefreshServerCollision( changed )
end )

timer.Create( "mc_bulk_collision_rebuild", 0.05, 0, function()
	flushBulkCollisionQueue()
end )

if cvars and cvars.AddChangeCallback then
	cvars.AddChangeCallback( "mc_server_collision", function()
		SV.ServerCollisionRefreshTick = nil
		SV.ServerCollisionDisabledClean = false
		SV.RefreshServerCollision( true )
	end, "mc_server_collision_toggle" )
end

timer.Simple( 0, function()
	if not serverCollisionEnabled() then clearAllServerCollision() end
end )

timer.Create( "mc_block_tick", 1, 0, function()
	if not MC.HasBlockTickHandlers then return end
	for _, c in pairs( MC.World ) do
		if c.count and c.count > 0 then
			MC.ForEachBlock( c, function( bx, by, bz, _, _, _, id, orient )
				callBlockHandler( id, "OnTick", bx, by, bz, orient )
			end )
		end
	end
end )

------------------------------------------------------------------- persistence
local SAVE_DIR = "mc"
local AUTOSAVE_TIMER = "mc_autosave"
local AUTOSAVE_CVAR_CALLBACK = "mc_autosave_timer"

local function savePath()
	return SAVE_DIR .. "/" .. game.GetMap() .. ".dat"
end

local function normalizedSavePath( path )
	return string.lower( string.gsub( tostring( path or "" ), "\\", "/" ) )
end

local function isDefaultSavePath( path )
	return normalizedSavePath( path ) == normalizedSavePath( savePath() )
end

local function ensureSaveDir()
	file.CreateDir( SAVE_DIR )
end

function SV.DefaultSavePath()
	return savePath()
end

local function savedBlockCount( data )
	if not data or not istable( data.chunks ) then return 0, 0 end
	local blocks = 0
	for _, c in ipairs( data.chunks ) do
		local cells = c[4]
		if istable( cells ) then
			blocks = blocks + math.floor( #cells / 2 )
		elseif isstring( cells ) then
			for entry in string.gmatch( cells, "[^;]+" ) do
				if entry ~= "" then blocks = blocks + 1 end
			end
		end
	end
	return #data.chunks, blocks
end

local function reconcileBuiltBlockCount( data, context )
	local expectedBlocks = math.floor( tonumber( data and data.blockCount ) or -1 )
	if expectedBlocks < 0 then return nil, "save_missing_block_count" end
	if SV.BlockCount ~= expectedBlocks then
		local message = "[MC] repaired stale block count before " .. tostring( context or "save" ) .. ": "
			.. tostring( SV.BlockCount ) .. " -> " .. tostring( expectedBlocks ) .. "\n"
		if ErrorNoHalt then ErrorNoHalt( message ) else print( message ) end
		SV.BlockCount = expectedBlocks
	end
	return expectedBlocks
end

local function buildSaveData( slotName )
	if not SV.BuildStateSaveData then return nil, nil, "state_save_codec_unavailable" end
	return SV.BuildStateSaveData( slotName )
end
-- file.Write silently rejects non-whitelisted extensions, so save working files
-- must never use a .tmp/.bak suffix: stage them on whitelisted siblings.
local function savePathSibling( path, suffix )
	return string.gsub( tostring( path or "" ), "%.[^/%.]*$", "" ) .. suffix
end

local function overlaySavePath( path )
	return savePathSibling( path, "_edits.dat" )
end

local function saveLegacyToPath( path, slotName, entitySnapshots )
	if SV.ChunkStore and SV.ChunkStore.IsLazyWorld and SV.ChunkStore.IsLazyWorld() and SV.ChunkStore.SaveOverlay then
		local overlay = SV.ChunkStore.SaveOverlay()
		SV.AttachEntitySnapshotsToOverlay( overlay, entitySnapshots )
		local json = util.TableToJSON( overlay )
		if not json then return false, "overlay_json_failed" end
		ensureSaveDir()
		local targetOverlayPath = overlaySavePath( path )
		if normalizedSavePath( SV.ChunkStore.ManifestPath ) == normalizedSavePath( path ) and SV.ChunkStore.EditOverlayPath then
			targetOverlayPath = SV.ChunkStore.EditOverlayPath
		end
		local written, writeError = SV.WriteStateSaveFile( targetOverlayPath, json )
		if not written then return false, writeError or "overlay_write_failed" end
		MsgN( "[MC] saved lazy edit overlay / " .. SV.BlockCount .. " blocks" ..
			( slotName and ( " as \"" .. slotName .. "\" on map " .. game.GetMap() ) or "" ) )
		return true, path, overlay, 0, SV.BlockCount
	end

	local data, chunks, buildError = buildSaveData( slotName )
	if not data then return false, buildError or "save_encode_failed" end
	data.entitySnapshots = entitySnapshots
	local expectedBlocks, countError = reconcileBuiltBlockCount( data, "save" )
	if not expectedBlocks then return false, countError or "save_count_failed" end
	local json = util.TableToJSON( data )
	if not json then return false, "save_json_failed" end
	ensureSaveDir()
	local compressed = util.Compress( json )
	if not compressed then return false, "save_compress_failed" end
	-- Validate the encoded payload before writing. WriteStateSaveFile then
	-- requires exact byte-for-byte readback before replacing the prior file.
	local verified, verifyError
	if SV.VerifyStateSavePayload then
		verified, verifyError = SV.VerifyStateSavePayload( compressed, json, expectedBlocks, #chunks )
	end
	if verified ~= true then
		return false, verifyError or "save_verify_unavailable"
	end
	local written, writeError = SV.WriteStateSaveFile( path, compressed )
	if not written then return false, writeError or "save_write_failed" end
	MsgN( "[MC] saved " .. #chunks .. " chunks / " .. expectedBlocks .. " blocks" ..
		( slotName and ( " as \"" .. slotName .. "\" on map " .. game.GetMap() ) or "" ) )
	return true, path, data, #chunks, expectedBlocks
end

function SV.SaveToPath( path, slotName, options )
	if SV.SaveInProgress then return false, "save_in_progress" end
	local entitySnapshots, captureError = SV.CaptureEntitySnapshots( options )
	if not entitySnapshots then return false, captureError end
	SV.SaveInProgress = true
	local saveIsDefault = isDefaultSavePath( path )
	local called, ok, writtenPath, data, chunks, blocks = pcall( saveLegacyToPath, path, slotName, entitySnapshots )
	SV.SaveInProgress = false
	if not called then
		MC.Fault( "legacy_save_exception", "save %s raised: %s", tostring( path ), tostring( ok ) )
		return false, "legacy_save_exception"
	end
	if ok and saveIsDefault then SV.Dirty = false end
	if ok and MC.RunEvent then MC.RunEvent( "MC.WorldSaved", writtenPath or path, slotName ) end
	return ok, writtenPath, data, chunks, blocks
end

function SV.Save( slotName, options )
	if slotName ~= nil and string.Trim( tostring( slotName ) ) ~= "" and SV.SaveNamed then
		return SV.SaveNamed( slotName, nil, options )
	end
	return SV.SaveToPath( savePath(), nil, options )
end

local function savedHeightForData( data )
	local savedHeight = math.floor( tonumber( data.h ) or MC.CH )
	if savedHeight <= 0 then savedHeight = MC.CH end
	return savedHeight
end

local function savedChunkSizeForData( data )
	local savedChunkSize = math.floor( tonumber( data.cs ) or MC.CS )
	if savedChunkSize <= 0 then savedChunkSize = MC.CS end
	return savedChunkSize
end

local function readSaveJSON( path, realm )
	realm = realm == "GAME" and "GAME" or "DATA"
	local raw = file.Read( path, realm )
	if not raw or raw == "" then return nil, "empty_save" end
	if string.sub( raw, 1, 1 ) == "{" then
		return util.JSONToTable( raw ), nil
	end
	local json = util.Decompress( raw )
	if not json then return nil, "decompress_failed" end
	return util.JSONToTable( json ), nil
end

local function validateSavedRegistryMetadata( data )
	if MC.ValidateModRegistrySnapshot then
		local registryOK, registryError = MC.ValidateModRegistrySnapshot( data.registry )
		if registryOK ~= true then return false, registryError or "invalid_registry_snapshot" end
	end
	if data.registryHash == nil then return true end
	if not isstring( data.registryHash ) or data.registryHash == "" then return false, "invalid_registry_hash" end
	local scopedHash = data.registry ~= nil and MC.ModRegistrySnapshotHash
		and MC.ModRegistrySnapshotHash( data.registry ) or nil
	local effectiveHash = MC.GetEffectiveBlockStateRegistryHash and MC.GetEffectiveBlockStateRegistryHash() or nil
	local vanillaHash = MC.BlockStateRegistryMetadata and MC.BlockStateRegistryMetadata.schemaHash or nil
	if data.registryHash ~= scopedHash and data.registryHash ~= effectiveHash and data.registryHash ~= vanillaHash then
		return false, "registry_hash_mismatch"
	end
	return true
end

local function loadSaveChunks( data, cache, deferWorldEffects )
	cache = cache or {}
	local strict = data.v == 9 or data.v == 10
	local savedHeight = savedHeightForData( data )
	local savedChunkSize = savedChunkSizeForData( data )
	local palette = data.p or data.palette

	for _, ck in ipairs( data.chunks or {} ) do
		if strict and not istable( ck ) then return false, "invalid_chunk_record" end
		local cx, cy, cz, cells, legacyMode, blockEntities, opaqueBlockEntities
		if data.v == 5 or data.v == 9 or data.v == 10 then
			cx, cy, cz, cells, blockEntities, opaqueBlockEntities = ck[1], ck[2], ck[3], ck[4], ck[5], ck[6]
		elseif data.v == 4 then
			cx, cy, cells, legacyMode = ck[1], ck[2], ck[3], "column"
		else
			cx, cy, cz, cells, legacyMode = ck[1], ck[2], ck[3], ck[4], "slice"
		end
		if strict then
			cx, cy, cz = tonumber( cx ), tonumber( cy ), tonumber( cz )
			if not cx or not cy or not cz or cx ~= math.floor( cx ) or cy ~= math.floor( cy ) or cz ~= math.floor( cz ) then
				return false, "invalid_chunk_coords"
			end
		end
		local touched = {}
		local loadError
		local stride = ( data.v == 4 or data.v == 5 or data.v == 9 or data.v == 10 ) and 2 or ( ( data.v == 2 or data.v == 3 ) and 3 or 2 )
		local function loadOneCell( li, savedBlock, state )
			if loadError then return end
			li = math.floor( tonumber( li ) or -1 )
			if strict and not MC.LocalIndexInRange( li ) then loadError = "invalid_local_index" return end
			local stateId, stateError
			if data.v == 4 or data.v == 5 or data.v == 9 or data.v == 10 then
				stateId, stateError = importPaletteState( cache, palette, savedBlock )
			else
				local resolved = data.v == 3 and MC.ResolveBlock( savedBlock ) or nil
				local id = resolved and resolved.id or math.floor( tonumber( savedBlock ) or 0 )
				local orient = state ~= nil and MC.StateToOrient( id, state ) or MC.DefaultOrient( id )
				stateId = MC.StateFromLegacy( id, orient )
			end
			if strict and ( not stateId or stateId == 0 or not MC.IsValidBlockState( stateId ) ) then
				loadError = stateError or "invalid_palette_state"
				return
			end
			local bx, by, bz
			if legacyMode == "column" then
				bx, by, bz = oldColumnCell( data, cx, cy, li )
			elseif legacyMode == "slice" then
				bx, by, bz = oldSliceCell( cx, cy, cz, li )
			else
				local lx, ly, lz = decodeLocalWithGeometry( li, savedChunkSize, savedHeight )
				if lx then
					bx, by, bz = cx * savedChunkSize + lx, cy * savedChunkSize + ly, cz * savedHeight + lz
				end
			end
			if strict and not bx then loadError = "invalid_cell_geometry" return end
			if bx then
				local ncx, ncy, ncz, nli = MC.CellToChunk( bx, by, bz )
				local c = MC.GetChunk( ncx, ncy, ncz )
				local existingState = c and MC.GetBlockState( bx, by, bz ) or 0
				if strict and existingState ~= 0 then loadError = "duplicate_cell" return end
				if MC.LocalIndexInRange( nli ) and stateId and stateId ~= 0 and MC.IsValidBlockState( stateId ) and existingState == 0 then
					c = c or MC.EnsureChunk( ncx, ncy, ncz )
					local changed, oldStateId = MC.SetChunkLocalStateRaw( c, nli, stateId )
					if strict and changed == nil then loadError = oldStateId or "state_write_failed" return end
					if changed then
						if oldStateId == 0 then SV.BlockCount = SV.BlockCount + 1 end
						touched[c.key] = c
					end
				end
			end
		end

		if isstring( cells ) then
			if strict then
				for entry in string.gmatch( cells, "[^;]+" ) do
					local liText, blockText = string.match( entry, "^(-?%d+):(-?%d+)$" )
					if not liText then loadError = "invalid_cell_record" break end
					loadOneCell( liText, blockText )
				end
			else
				for liText, blockText, stateText in string.gmatch( cells, "([^:;]+):([^:;]*):?([^;]*);?" ) do
					loadOneCell( liText, blockText, stateText ~= "" and stateText or nil )
				end
			end
		else
			if not istable( cells ) then
				if strict then loadError = "invalid_cells" end
			else
				if strict and #cells % stride ~= 0 then loadError = "invalid_cells" end
				for i = 1, #cells, stride do
					if loadError then break end
					loadOneCell( cells[i], cells[i + 1], stride == 3 and cells[i + 2] or nil )
				end
			end
		end
		if loadError then return false, loadError end
		if strict and blockEntities ~= nil then
			local chunk = MC.GetChunk( cx, cy, cz )
			local loadedEntities, entityError = loadSavedBlockEntities( chunk, blockEntities )
			if not loadedEntities then return false, entityError end
		end
		if strict and opaqueBlockEntities ~= nil then
			local chunk = MC.GetChunk( cx, cy, cz )
			local loadedOpaque, opaqueError = loadSavedOpaqueBlockEntities( chunk, opaqueBlockEntities )
			if not loadedOpaque then return false, opaqueError end
		end
		for key, c in pairs( touched ) do
			local finalized, finalizeError = MC.FinalizeChunkStateStorage( c )
			if not finalized then return false, finalizeError or "chunk_finalize_failed" end
			if c.count > 0 then
				if not deferWorldEffects then
					SV.EnsureChunkEnt( c )
					SV.MarkPhysDirty( c.key )
				end
			else
				JoltCollision.RemoveChunk( c.key )
				MC.World[key] = nil
			end
		end
	end
	return true
end

local function savePartPath( manifestPath, partPath )
	partPath = istable( partPath ) and partPath.path or partPath
	partPath = string.Trim( tostring( partPath or "" ) )
	if partPath == "" then return nil end
	partPath = string.gsub( partPath, "\\", "/" )
	partPath = string.gsub( partPath, "%.%.+", "_" )
	if string.StartWith( partPath, "mc/" ) then return partPath end
	return string.GetPathFromFilename( manifestPath ) .. partPath
end

local function loadSaveParts( data, manifestPath, cache, deferWorldEffects, realm )
	realm = realm == "GAME" and "GAME" or "DATA"
	for _, part in ipairs( data.parts or {} ) do
		local partPath = savePartPath( manifestPath, part )
		if not partPath then return false, "invalid_save_part" end
		if not file.Exists( partPath, realm ) then return false, "missing_save_part: " .. partPath end

		local partData = readSaveJSON( partPath, realm )
		if not partData or not istable( partData.chunks ) then
			return false, "invalid_save_part: " .. partPath
		end

		partData.v = partData.v or data.v or 5
		partData.cs = partData.cs or data.cs
		partData.h = partData.h or data.h
		partData.p = partData.p or data.p
		partData.palette = partData.palette or data.palette
		partData.source = partData.source or data.source
		partData.sourceDataVersion = partData.sourceDataVersion or data.sourceDataVersion
		partData.registryHash = partData.registryHash or data.registryHash
		partData.registry = partData.registry or data.registry
		local registryOK, registryError = validateSavedRegistryMetadata( partData )
		if not registryOK then return false, registryError end
		local loaded, loadError = loadSaveChunks( partData, cache, deferWorldEffects )
		if not loaded then return false, loadError end
	end
	return true
end

local function validateSavePartFiles( data, manifestPath, realm )
	realm = realm == "GAME" and "GAME" or "DATA"
	for _, part in ipairs( data.parts or {} ) do
		local partPath = savePartPath( manifestPath, part )
		if not partPath then return false, "invalid_save_part" end
		if not file.Exists( partPath, realm ) then return false, "missing_save_part: " .. partPath end
		local partData, partError = readSaveJSON( partPath, realm )
		if partError or not partData or not istable( partData.chunks ) then
			return false, "invalid_save_part: " .. partPath
		end
	end
	return true
end

local function hasMCB4SaveParts( data )
	if data and data.fastFormat == "MCB4" then return true end
	for _, part in ipairs( data and data.parts or {} ) do
		if istable( part ) and part.fastFormat == "MCB4" then return true end
	end
	return false
end

function SV.LoadFromPath( path, resyncClients, requestedName, realm )
	realm = realm == "GAME" and "GAME" or "DATA"
	if not file.Exists( path, realm ) then return false, "save_not_found" end

	local data, err = readSaveJSON( path, realm )
	if err then return false, err end
	if not istable( data ) or ( not istable( data.chunks ) and not istable( data.parts ) ) then return false, "invalid_save" end
	if data.format == "mc_world_import" then
		if not MC.Import or not MC.Import.ValidateSourceMetadata then return false, "import_format_unavailable" end
		local metadataOK, metadataError = MC.Import.ValidateSourceMetadata( data )
		if metadataOK ~= true then return false, metadataError or "invalid_import_metadata" end
		local loss = data.lossReport
		if not istable( loss ) or ( not MC.Import.HasOnlySkippedBlockEntityNBT( data )
			and ( loss.archiveRoundTripLossless ~= true or loss.substitutedOrDropped == true ) ) then
			return false, "import_save_contains_loss"
		end
	end
	if data.v == 9 or data.v == 10 then
		local expectedHash = MC.BlockStateRegistryMetadata and MC.BlockStateRegistryMetadata.schemaHash or nil
		if not isstring( data.schemaHash ) or data.schemaHash == "" then return false, "missing_schema_hash" end
		if expectedHash and data.schemaHash ~= expectedHash then return false, "schema_hash_mismatch" end
		if savedChunkSizeForData( data ) ~= MC.CS or savedHeightForData( data ) ~= MC.CH then
			return false, "state_geometry_mismatch"
		end
		local registryOK, registryError = validateSavedRegistryMetadata( data )
		if not registryOK then return false, registryError end
	end

	if data.bs and data.bs ~= MC.BS then
		MsgN( "[MC] WARNING: save BlockSize " .. data.bs .. " != current " .. MC.BS .. " (positions may be off)" )
	end
	local savedHeight = savedHeightForData( data )
	local savedChunkSize = savedChunkSizeForData( data )
	if data.v == 5 or data.v == 7 or data.v == 8 or data.v == 9 or data.v == 10 then
		if savedChunkSize ~= MC.CS or savedHeight ~= MC.CH then
			MsgN( "[MC] remapping save chunk geometry " .. savedChunkSize .. "x" .. savedChunkSize .. "x" .. savedHeight ..
				" -> " .. MC.CS .. "x" .. MC.CS .. "x" .. MC.CH )
		end
	end
	local isLazyPartManifest = ( data.v == 8 or data.v == 10 ) and istable( data.parts )
	local lazyStreaming = isLazyPartManifest
		and istable( data.chunkIndex )
		and MC.ChunkStreamingEnabled and MC.ChunkStreamingEnabled()
		and SV.ChunkStore and SV.ChunkStore.LoadLazyManifest

	-- Validate in a temporary world first. Only a successful load announces a
	-- replacement; listeners still see the outgoing world at that point.
	local function announcePreWorldLoad()
		if MC.RunEvent then MC.RunEvent( "MC.PreWorldLoad", path, requestedName ) end
	end
	local function announceWorldLoaded()
		-- Flush after committing the staged world, before listeners sample it.
		if SV.FlushLightingCaches then SV.FlushLightingCaches() end
		-- Workshop ownership must be fixed before public WorldLoaded listeners
		-- can mutate the freshly loaded world; those mutations then enter dirty
		-- tracking instead of being mistaken for package baseline data.
		if MC.Workshop and MC.Workshop.ActivateLoadedBase then
			MC.Workshop.ActivateLoadedBase( requestedName )
		end
		if MC.RunEvent then MC.RunEvent( "MC.WorldLoaded", path, requestedName, SV.BlockCount ) end
	end

	local eagerMCB4 = not lazyStreaming and data.v == 10 and hasMCB4SaveParts( data )
		and SV.ChunkStore and SV.ChunkStore.LoadAllChunksEager
	if not lazyStreaming and not eagerMCB4 and istable( data.parts ) then
		local validParts, partError = validateSavePartFiles( data, path, realm )
		if not validParts then return false, partError end
	end

	local previousWorld = beginWorldLoadStage()
	local entitySnapshots
	local function loadStagedWorld()
		if lazyStreaming or eagerMCB4 then
			local loaded, loadError = SV.ChunkStore.LoadLazyManifest( data, path, realm )
			if not loaded then return false, loadError or "manifest_load_failed" end
			local entityError
			entitySnapshots, entityError = SV.ResolveEntitySnapshots( data, path, realm )
			if not entitySnapshots then return false, entityError end
			if eagerMCB4 then return SV.ChunkStore.LoadAllChunksEager( true ) end
			return true
		end
		local cache = {}
		if istable( data.parts ) then
			return loadSaveParts( data, path, cache, true, realm )
		end
		return loadSaveChunks( data, cache, true )
	end
	local called, loaded, loadError = pcall( loadStagedWorld )
	if not called or loaded ~= true then
		restoreWorldLoadStage( previousWorld )
		if not called then
			MC.Fault( "world_load_exception", "load %s raised: %s", tostring( path ), tostring( loaded ) )
			return false, "world_load_exception"
		end
		return false, loadError or "world_load_failed"
	end

	if not entitySnapshots then
		local resolved, prepared, entityError = pcall( SV.ResolveEntitySnapshots, data, path, realm )
		if not resolved or not prepared then
			restoreWorldLoadStage( previousWorld )
			return false, entityError or tostring( prepared )
		end
		entitySnapshots = prepared
	end
	local stagedEntities, stageEntityError = SV.StageEntitySnapshots( entitySnapshots )
	if not stagedEntities then
		restoreWorldLoadStage( previousWorld )
		return false, stageEntityError
	end
	local loadedWorld = captureWorldLoadStage()
	selectWorldLoadStage( previousWorld )
	announcePreWorldLoad()
	selectWorldLoadStage( loadedWorld )
	commitWorldLoadStage( previousWorld, lazyStreaming or eagerMCB4 )
	if SV.AdvanceWorldGeneration then SV.AdvanceWorldGeneration( true ) end
	SV.CommitEntitySnapshots( stagedEntities )

	SV.Dirty = false
	MsgN( "[MC] loaded " .. SV.BlockCount .. " blocks" ..
		( requestedName and ( " from \"" .. requestedName .. "\"" ) or "" ) ..
		( data.map and ( " saved on map " .. tostring( data.map ) ) or "" ) )
	announceWorldLoaded()
	if resyncClients then resyncAllClients() end
	return true
end

function SV.Load()
	return SV.LoadFromPath( savePath(), false )
end

local function autosaveConVar()
	if C.Autosave then return C.Autosave end
	C.Autosave = GetConVar( "mc_autosave" )
	return C.Autosave
end

local function autosaveSeconds()
	local cv = autosaveConVar()
	if not cv then return 0 end
	return math.max( 0, tonumber( cv:GetFloat() ) or 0 )
end

local function runAutosave()
	if not SV.Dirty then return end
	local ok, err = SV.Save()
	if ok == false then MsgN( "[MC] autosave failed: " .. tostring( err ) ) end
end

function SV.ConfigureAutosave()
	timer.Remove( AUTOSAVE_TIMER )

	local secs = autosaveSeconds()
	if secs <= 0 then
		MsgN( "[MC] autosave disabled" )
		return false
	end

	timer.Create( AUTOSAVE_TIMER, secs, 0, runAutosave )
	MsgN( "[MC] autosave every " .. tostring( secs ) .. "s" )
	return true
end

if cvars and cvars.AddChangeCallback then
	cvars.AddChangeCallback( "mc_autosave", function()
		if SV.ConfigureAutosave then SV.ConfigureAutosave() end
	end, AUTOSAVE_CVAR_CALLBACK )
end

------------------------------------------------------------------------ hooks
hook.Add( "InitPostEntity", "mc_load", function()
	SV.Load()
	SV.ConfigureAutosave()
end )

hook.Add( "PlayerInitialSpawn", "mc_sync", function( ply )
	timer.Simple( 0.5, function()
		if IsValid( ply ) then SV.BeginSync( ply ) end
	end )
end )

hook.Add( "PlayerDisconnected", "mc_sync_clean", function( ply )
	SV.ReliableNetQueues[ply] = nil
	SV.PlayerHTTPDisabled[ply] = nil
end )

hook.Add( "ShutDown", "mc_save", function()
	if SV.Dirty then SV.Save() end
end )

------------------------------------------------------------------- block select
-- clients call: mc_block_sel <id> [orient]; orient -1 keeps placement automatic
concommand.Add( "mc_block_sel", function( ply, _, args )
	local id = tonumber( args[1] )
	if IsValid( ply ) and MC.IsValidBlock( id ) then
		local orient = tonumber( args[2] )
		if SV.SelectCreativeLegacy then
			SV.SelectCreativeLegacy( ply, id, orient )
			return
		end
		ply:SetNWInt( "mc_block", id )
		ply:SetNWInt( "mc_block_orient", orient and orient >= 0 and MC.NormalizeOrient( id, orient ) or -1 )
	end
end )

------------------------------------------------------------------- admin commands
concommand.Add( "mc_save_diag", function( ply )
	if IsValid( ply ) and not ply:IsAdmin() then return end
	local memChunks = 0
	for _, c in pairs( MC.World ) do
		if c.count and c.count > 0 then memChunks = memChunks + 1 end
	end
	local raw = file.Read( savePath(), "DATA" )
	local json = raw and util.Decompress( raw )
	local data = json and util.JSONToTable( json )
	local diskChunks, diskBlocks = savedBlockCount( data )
	local msg = "[MC] save diag memory chunks=" .. memChunks .. " blocks=" .. SV.BlockCount ..
		" disk chunks=" .. diskChunks .. " blocks=" .. diskBlocks ..
		" h=" .. tostring( data and data.h or "nil" ) ..
		" dirty=" .. tostring( SV.Dirty )
	if SV.Dirty and ( diskChunks ~= memChunks or diskBlocks ~= SV.BlockCount ) then
		msg = msg .. " (run mc_save to write memory to disk)"
	end
	MsgN( msg )
	if IsValid( ply ) then ply:PrintMessage( HUD_PRINTCONSOLE, msg ) end
end )

function SV.ClearWorld()
	JoltCollision.ClearWorld( MC.World )
	if SV.ClearBlockUpdates then SV.ClearBlockUpdates() end
	for _, c in pairs( MC.World ) do
		if IsValid( c.ent ) then c.ent:Remove() end
	end
	MC.World = {}
	SV.BlockCount = 0
	SV.PhysDirty = {}
	SV.PhysDirtyPriority = {}
	SV.PhysDirtyBulk = {}
	SV.PhysDirtyBulkOrder = {}
	SV.ServerCollisionActiveChunks = {}
	SV.ServerCollisionSignatures = {}
	SV.ServerCollisionLastSeen = {}
	SV.ServerCollisionLazyMode = false
	SV.ReliableNetQueues = {}
	if SV.FlushLightingCaches then SV.FlushLightingCaches() end
	if SV.AdvanceWorldGeneration then SV.AdvanceWorldGeneration( true ) end
	SV.Dirty = true
	if MC.Workshop and MC.Workshop.DeactivateServerBase then MC.Workshop.DeactivateServerBase() end
	for _, target in ipairs( player.GetAll() ) do SV.BeginSync( target ) end
	MsgN( "[MC] world cleared" )
	if MC.RunEvent then MC.RunEvent( "MC.WorldCleared" ) end
end

concommand.Add( "mc_clear", function( ply )
	if IsValid( ply ) and not ply:IsAdmin() then return end
	SV.ClearWorld()
end )

concommand.Add( "mc_resync", function( ply )
	if IsValid( ply ) and not ply:IsAdmin() then return end
	local targets = IsValid( ply ) and { ply } or player.GetAll()
	for _, p in ipairs( targets ) do
		net.Start( "mc_clear" )
		net.Send( p )
		SV.BeginSync( p )
	end
	MsgN( "[MC] resync requested for " .. #targets .. " player(s)" )
end )

-- diagnostics: run `mc_diag` (aim roughly at a build). Prints to your console.
concommand.Add( "mc_diag", function( ply )
	if not IsValid( ply ) then return end

	local function out( s )
		ply:PrintMessage( HUD_PRINTCONSOLE, "[MC] " .. s )
		MsgN( "[MC diag] " .. s )
	end

	-- 1) what did the eye trace actually hit? (is the block collision being struck?)
	local tr = ply:GetEyeTrace()
	local he = tr.Entity
	local entdesc = tr.HitWorld and "worldspawn(map)" or
		( IsValid( he ) and ( he:GetClass() .. "[" .. he:EntIndex() .. "]" ) or "none" )
	out( "--- trace ---" )
	out( "hit=" .. tostring( tr.Hit ) .. "  hitworld=" .. tostring( tr.HitWorld ) .. "  ent=" .. entdesc )
	out( "hitpos=" .. tostring( tr.HitPos ) .. "  normal=" .. tostring( tr.HitNormal ) )

	local bx, by, bz = MC.WorldToCell( tr.HitPos - tr.HitNormal * 0.5 )
	local px, py, pz = MC.WorldToCell( tr.HitPos + tr.HitNormal * 0.5 )
	out( "break cell = " .. bx .. "," .. by .. "," .. bz .. "  (id " .. MC.GetBlock( bx, by, bz ) .. ")" )
	out( "place cell = " .. px .. "," .. py .. "," .. pz .. "  (id " .. MC.GetBlock( px, py, pz ) .. ")" )

	-- 2) alignment dump of EVERY placed chunk (independent of aim). DRIFT must be 0:
	--    DRIFT > 0 means the entity moved off its chunk origin -> collision no longer
	--    matches the mesh.
	out( "--- chunks (total blocks " .. SV.BlockCount .. ") ---" )
	local n = 0
	for key, c in pairs( MC.World ) do
		if c.count > 0 then
			n = n + 1
			local minBZ, maxBZ
			for li in pairs( c.blocks ) do
				local _, _, lz = MC.DecodeLocal( li )
				local bz = c.cz * MC.CH + lz
				minBZ = minBZ and math.min( minBZ, bz ) or bz
				maxBZ = maxBZ and math.max( maxBZ, bz ) or bz
			end
			local e = c.ent
			if JoltCollision.HasChunk( key ) then
				out( key .. "  count=" .. c.count .. "  collision=jolt" )
			elseif not IsValid( e ) then
				out( key .. "  count=" .. c.count .. "  bz=" .. tostring( minBZ ) .. ".." .. tostring( maxBZ ) .. "  *** ENT INVALID ***" )
			else
				local phys = e:GetPhysicsObject()
				local exp  = MC.ChunkWorldOrigin( c.cx, c.cy, c.cz )
				local pos  = e:GetPos()
				out( key .. "  count=" .. c.count ..
					"  bz=" .. tostring( minBZ ) .. ".." .. tostring( maxBZ ) ..
					"  solid=" .. e:GetSolid() .. "/" .. SOLID_VPHYSICS ..
					"  mtype=" .. e:GetMoveType() ..
					"  phys=" .. tostring( IsValid( phys ) ) ..
					( IsValid( phys ) and ( "  vol=" .. math.Round( phys:GetVolume() ) ) or "" ) )
				out( "     pos=" .. tostring( pos ) .. "  expected=" .. tostring( exp ) ..
					"  DRIFT=" .. string.format( "%.2f", ( pos - exp ):Length() ) )
				-- list real block cells so we can compare against the trace's break/place cell
				local cells, m = {}, 0
				for li in pairs( c.blocks ) do
					m = m + 1
					if m <= 8 then
						local lx, ly, lz = MC.DecodeLocal( li )
						cells[m] = ( c.cx * MC.CS + lx ) .. "," .. ( c.cy * MC.CS + ly ) .. "," .. ( c.cz * MC.CH + lz )
					end
				end
				if m > 8 then cells[#cells + 1] = "(+" .. ( m - 8 ) .. " more)" end
				out( "     block cells: " .. table.concat( cells, "  " ) )
			end
		end
	end
	if n == 0 then out( "(no placed chunks)" ) end
end )

-- force a collision rebuild on every existing chunk (admin); use after updating code
concommand.Add( "mc_rebuild", function( ply )
	if IsValid( ply ) and not ply:IsAdmin() then return end
	if not serverCollisionEnabled() then
		MsgN( "[MC] server collision is disabled (mc_server_collision 0)" )
		MC.Messages.Reply( ply, "server.collision_disabled" )
		return
	end
	local n = 0
	for key, c in pairs( MC.World ) do
		if c.count > 0 then
			SV.EnsureChunkEnt( c, true )
			SV.MarkPhysDirtyBulk( key )
			n = n + 1
		end
	end
	MC.Messages.Console( "server.rebuilt", { count = n } )
	if IsValid( ply ) then MC.Messages.Notify( ply, "server.rebuilt", { count = n } ) end
end )
