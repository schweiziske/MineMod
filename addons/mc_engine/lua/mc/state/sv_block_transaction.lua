--[[----------------------------------------------------------------------------
	MC : authoritative server block-state transactions.

	World entry points live in sv_world.lua. This module owns normalization,
	preflight, atomic state/Block Entity commit, lifecycle dispatch and batched
	side effects so the world file does not become another monolith.
------------------------------------------------------------------------------]]

MC = MC or {}
MC.SV = MC.SV or {}

local SV = MC.SV
local Host = SV.BlockTransactionHost
if not Host then error( "MC block transaction host is unavailable" ) end

local function failure( code, index )
	return { ok = false, changed = 0, error = code, index = index }
end

local function legacyProjectionForWrite( stateId, requireExact )
	if not MC.IsValidBlockState or not MC.IsValidBlockState( stateId ) then return nil, nil, "invalid_state" end
	local id, orient, exact, err = MC.LegacyFromState( stateId )
	if requireExact and ( exact ~= true or id == nil ) then return nil, nil, err or "state_not_network_projectable" end
	return id or 0, orient or 0, nil, exact == true
end

local function blockEntityAtCell( bx, by, bz )
	return MC.GetBlockEntity and MC.GetBlockEntity( bx, by, bz ) or nil
end

local function copyValue( value, seen )
	if type( value ) ~= "table" then return value end
	seen = seen or {}
	if seen[value] then return seen[value] end
	local out = {}
	seen[value] = out
	for key, item in pairs( value ) do out[copyValue( key, seen )] = copyValue( item, seen ) end
	return out
end

local function prepareBlockEntity( info, requested )
	local expected = MC.BlockEntityTypeForState and MC.BlockEntityTypeForState( info.stateId ) or nil
	local oldRecord = info.oldBlockEntity
	if requested == false then
		if expected then return nil, "block_entity_required" end
		return nil
	end
	if istable( requested ) then
		local ok, err = MC.ValidateBlockEntityRecord( info.stateId, requested )
		if ok ~= true then return nil, err or "invalid_block_entity" end
		return copyValue( requested )
	end
	if oldRecord and oldRecord.type == expected then return oldRecord end
	if not expected then return nil end

	local definition = MC.BlockEntityTypes and MC.BlockEntityTypes[expected]
	if not definition then return nil, "unknown_block_entity_type" end
	if not definition.CreateDefault then return nil, "block_entity_required" end
	local created, record = pcall( definition.CreateDefault, info.stateId )
	if not created then return nil, "block_entity_create_default_failed" end
	if record and record.type == nil then record.type = expected end
	if record and record.codecVersion == nil then record.codecVersion = definition.codecVersion end
	local ok, err = MC.ValidateBlockEntityRecord( info.stateId, record )
	if ok ~= true then return nil, err or "invalid_block_entity" end
	return record
end

local function setCellBlockEntity( bx, by, bz, record )
	local cx, cy, cz, li = MC.CellToChunk( bx, by, bz )
	local chunk = MC.GetChunk( cx, cy, cz )
	if record then
		chunk = chunk or MC.EnsureChunk( cx, cy, cz )
		chunk.blockEntities = chunk.blockEntities or {}
		chunk.blockEntities[li] = record
	elseif chunk and chunk.blockEntities then
		chunk.blockEntities[li] = nil
		if next( chunk.blockEntities ) == nil then chunk.blockEntities = nil end
	end
end

local function recordBlockEntityOverlay( info )
	local store = SV.ChunkStore
	if not info.blockEntityChanged or not store or not store.RecordBlockEntityEdit then return end
	local saved, saveError = store.RecordBlockEntityEdit(
		info.bx, info.by, info.bz, info.newBlockEntity, info.stateId )
	if saved == true then return end
	local message = "[MC] lazy Block Entity overlay record failed: " .. tostring( saveError or "unknown" ) .. "\n"
	if ErrorNoHalt then ErrorNoHalt( message ) else print( message ) end
end

local function lifecycleKind( oldStateId, stateId )
	if oldStateId == 0 then return "placed" end
	if stateId == 0 then return "removed" end
	local oldSchema = MC.BlockStateSchemaForState( oldStateId )
	local newSchema = MC.BlockStateSchemaForState( stateId )
	if not oldSchema or not newSchema or oldSchema.name ~= newSchema.name then return "replaced" end
	return "state_changed"
end

-- Which lifecycle kinds sound like BlockItem#place, which plays the NEW block's
-- SoundType place sound and says nothing about what was there before.
--
-- "replaced" is a placement whose target happened to be occupied: overwriting a
-- block, or -- now that fluids are replaceable -- placing into water or lava.
-- Only "placed" was listed at the FX site below, so a block put down in water
-- was silent while the same block on dry land was not.
--
-- The hydration transaction further down keeps its own looser test on purpose:
-- it serves the cluster and preset tools, which commit whole structures and use
-- fxPreferPlaced to pick a representative cell, so it is not a placement gesture.
local function placementFxKind( kind )
	return kind == "placed" or kind == "replaced"
end

local function collisionChanged( info )
	if info.oldStateId == info.stateId then return false end
	local oldShape = MC.ResolveBlockStateCollision
		and MC.ResolveBlockStateCollision( info.oldStateId, info.bx, info.by, info.bz ) or nil
	local newShape = MC.ResolveBlockStateCollision
		and MC.ResolveBlockStateCollision( info.stateId, info.bx, info.by, info.bz ) or nil
	local oldHas = oldShape and oldShape.hasCollision == true
		or not oldShape and MC.BlockHasCollision and MC.BlockHasCollision( info.old ) == true or false
	local newHas = newShape and newShape.hasCollision == true
		or not newShape and MC.BlockHasCollision and MC.BlockHasCollision( info.id ) == true or false
	if oldHas ~= newHas then return true end
	if not oldHas then return false end
	if oldShape and newShape then return oldShape ~= newShape end
	-- Unknown colliding shapes stay conservative.
	return true
end

local function callLifecycleHandler( info, actor, revision )
	local context = {
		actor = actor,
		bx = info.bx, by = info.by, bz = info.bz,
		kind = info.kind,
		oldStateId = info.oldStateId,
		newStateId = info.stateId,
		oldBlockId = info.old,
		newBlockId = info.id,
		oldOrient = info.oldOrient,
		newOrient = info.orient,
		oldBlockEntity = info.oldBlockEntity and copyValue( info.oldBlockEntity ) or nil,
		newBlockEntity = info.newBlockEntity and copyValue( info.newBlockEntity ) or nil,
		movedFromX = info.movedFromX,
		movedFromY = info.movedFromY,
		movedFromZ = info.movedFromZ,
		revision = revision,
	}
	local oldHandlers = MC.Blocks[info.old] and MC.Blocks[info.old].handlers or nil
	local newHandlers = MC.Blocks[info.id] and MC.Blocks[info.id].handlers or nil

	if info.kind == "placed" then
		if newHandlers and newHandlers.OnPlaced then
			newHandlers.OnPlaced( context, info.stateId )
		elseif info.id ~= 0 then
			Host.callBlockHandler( info.id, "OnPlace", actor, info.bx, info.by, info.bz, info.orient )
		end
	elseif info.kind == "removed" then
		if oldHandlers and oldHandlers.OnRemoved then
			oldHandlers.OnRemoved( context, info.oldStateId )
		elseif info.old ~= 0 then
			Host.callBlockHandler( info.old, "OnBreak", actor, info.bx, info.by, info.bz, info.oldOrient )
		end
	elseif info.kind == "replaced" then
		local replacementHandler = oldHandlers and oldHandlers.OnReplaced or newHandlers and newHandlers.OnReplaced
		if replacementHandler then
			replacementHandler( context, info.oldStateId, info.stateId )
		else
			Host.callBlockHandler( info.old, "OnBreak", actor, info.bx, info.by, info.bz, info.oldOrient )
			Host.callBlockHandler( info.id, "OnPlace", actor, info.bx, info.by, info.bz, info.orient )
		end
	elseif newHandlers and newHandlers.OnStateChanged then
		newHandlers.OnStateChanged( context, info.oldStateId, info.stateId )
	end
	if info.movedFromX ~= nil and newHandlers and newHandlers.OnMoved then
		newHandlers.OnMoved( context, info.stateId )
	end
end

-- Public event: one MC.BlocksChanged per committed transaction. The change
-- list is rebuilt as plain data (never the internal info tables) and only
-- when someone is actually listening, so bulk commits stay free by default.
local function fireBlocksChangedEvent( finalized, revision, actor )
	if not MC.EventHasListeners or not MC.EventHasListeners( "MC.BlocksChanged" ) then return end
	local eventChanges = {}
	for i, info in ipairs( finalized ) do
		eventChanges[i] = {
			bx = info.bx, by = info.by, bz = info.bz,
			stateId = info.stateId,
			oldStateId = info.oldStateId,
			kind = info.kind,
		}
	end
	MC.RunEvent( "MC.BlocksChanged", eventChanges, revision, actor )
end

local function restoreTransactionStates( written, oldChunks )
	for i = #written, 1, -1 do
		local info = written[i]
		MC.SetBlockStateRaw( info.bx, info.by, info.bz, info.oldStateId )
		setCellBlockEntity( info.bx, info.by, info.bz, info.oldBlockEntity )
	end
	for key, oldChunk in pairs( oldChunks or {} ) do
		local chunk = MC.GetChunkByKey( key )
		if chunk and oldChunk and IsValid( oldChunk.ent ) then chunk.ent = oldChunk.ent end
	end
end

-- Every cell is normalized and checked before the first raw write. Duplicate
-- coordinates are last-write-wins unless rejectDuplicateCells is requested.
function SV.ApplyBlockTransaction( cells, options )
	options = Host.normalizeWriteOptions( options )
	if not istable( cells ) or #cells == 0 then
		return { ok = true, changed = 0, revision = SV.BlockRevision or 0, changes = {} }
	end
	if not MC.SetBlockStateRaw or not MC.GetBlockState then return failure( "state_storage_unavailable" ) end
	local byKey, ordered = {}, {}
	for i = 1, #cells do
		local cell = cells[i]
		if not istable( cell ) then return failure( "invalid_change", i ) end
		local bx = math.floor( tonumber( cell.bx ) or 0 )
		local by = math.floor( tonumber( cell.by ) or 0 )
		local bz = math.floor( tonumber( cell.bz ) or 0 )
		local stateId, err
		if cell.stateId ~= nil then
			stateId = math.floor( tonumber( cell.stateId ) or -1 )
		elseif cell.id ~= nil then
			stateId, err = Host.stateFromLegacyWrite( cell.id, cell.orient )
		else
			return failure( "missing_state", i )
		end
		if not stateId then return failure( err or "invalid_state", i ) end
		-- Full stateId is authoritative on the Phase 4 transport. A legacy view is
		-- still derived for existing collision/FX/handler code, but no state is
		-- rejected merely because that view loses properties.
		local id, orient, projectionErr = legacyProjectionForWrite( stateId, false )
		if id == nil then return failure( projectionErr or "state_not_network_projectable", i ) end
		local key = MC.CellKey( bx, by, bz )
		local info = byKey[key]
		if info then
			if options.rejectDuplicateCells then return failure( "duplicate_cell", i ) end
		else
			info = { key = key, bx = bx, by = by, bz = bz }
			byKey[key] = info
			ordered[#ordered + 1] = info
		end
		info.stateId = stateId
		info.id = id
		info.orient = orient
		info.blockEntityRequest = cell.blockEntity
		if cell.movedFromX ~= nil or cell.movedFromY ~= nil or cell.movedFromZ ~= nil then
			local movedFromX = tonumber( cell.movedFromX )
			local movedFromY = tonumber( cell.movedFromY )
			local movedFromZ = tonumber( cell.movedFromZ )
			if not movedFromX or not movedFromY or not movedFromZ then return failure( "invalid_move_source", i ) end
			info.movedFromX = math.floor( movedFromX )
			info.movedFromY = math.floor( movedFromY )
			info.movedFromZ = math.floor( movedFromZ )
		else
			info.movedFromX, info.movedFromY, info.movedFromZ = nil, nil, nil
		end
		info.sourceIndex = i
	end

	local finalized, touchedChunkKeys, oldChunks = {}, {}, {}
	local blockDelta = 0
	for _, info in ipairs( ordered ) do
		info.oldStateId = MC.GetBlockState( info.bx, info.by, info.bz )
		if info.oldStateId == nil then return failure( "invalid_old_state", info.sourceIndex ) end
		-- The old state is never transmitted as authoritative state data. Use its
		-- best legacy view for FX/handlers so an imported full state can still be
		-- removed or replaced while the old network protocol is active.
		local oldId, oldOrient, oldProjectionErr = legacyProjectionForWrite( info.oldStateId, false )
		if oldId == nil then return failure( oldProjectionErr or "old_state_not_network_projectable", info.sourceIndex ) end
		info.old, info.oldOrient = oldId, oldOrient
		info.oldBlockEntity = blockEntityAtCell( info.bx, info.by, info.bz )
		info.newBlockEntity, info.blockEntityError = prepareBlockEntity( info, info.blockEntityRequest )
		if info.blockEntityError then return failure( info.blockEntityError, info.sourceIndex ) end
		local blockEntityChanged = info.newBlockEntity ~= info.oldBlockEntity
		info.blockEntityChanged = blockEntityChanged
		if blockEntityChanged and options.network ~= false and info.newBlockEntity and MC.PrepareBlockEntityWireEnvelope then
			local wire, wireError = MC.PrepareBlockEntityWireEnvelope( info.stateId, info.newBlockEntity )
			if not wire and wireError ~= "server_only" then
				return failure( wireError or "block_entity_wire_encode_failed", info.sourceIndex )
			end
			info.blockEntityWire = wire
		end
		local entityType = info.newBlockEntity and info.newBlockEntity.type or info.oldBlockEntity and info.oldBlockEntity.type
		info.blockEntityDefinition = entityType and MC.BlockEntityTypes and MC.BlockEntityTypes[entityType] or nil
		if options.preventPlayerOverlap and info.id ~= 0 and info.stateId ~= info.oldStateId
		and Host.wouldTrapPlayer( info.bx, info.by, info.bz, info.id, info.orient, info.stateId ) then
			return failure( "player_overlap", info.sourceIndex )
		end
		if options.validateChange then
			local ok, validateErr = options.validateChange( info, info.sourceIndex )
			if ok ~= true then return failure( validateErr or "change_rejected", info.sourceIndex ) end
		end

		if info.stateId ~= info.oldStateId or blockEntityChanged then
			info.kind = info.stateId ~= info.oldStateId and lifecycleKind( info.oldStateId, info.stateId ) or "block_entity_changed"
			if info.oldStateId == 0 and info.stateId ~= 0 then blockDelta = blockDelta + 1 end
			if info.oldStateId ~= 0 and info.stateId == 0 then blockDelta = blockDelta - 1 end
			local cx, cy, cz = MC.CellToChunk( info.bx, info.by, info.bz )
			local chunkKey = MC.ChunkKey( cx, cy, cz )
			info.chunkKey = chunkKey
			touchedChunkKeys[chunkKey] = true
			oldChunks[chunkKey] = oldChunks[chunkKey] or MC.GetChunkByKey( chunkKey )
			finalized[#finalized + 1] = info
		end
	end

	if #finalized == 0 then
		return { ok = true, changed = 0, revision = SV.BlockRevision or 0, changes = {} }
	end

	local written, stateTouchedChunkKeys = {}, {}
	for _, info in ipairs( finalized ) do
		if info.stateId ~= info.oldStateId then
			written[#written + 1] = info
			local cx, cy, cz, li = MC.CellToChunk( info.bx, info.by, info.bz )
			local chunk = MC.GetChunk( cx, cy, cz )
			local created = chunk == nil
			if not chunk then chunk = MC.EnsureChunk( cx, cy, cz ) end
			local ok, changed, rawErr = pcall( MC.SetChunkLocalStateRaw, chunk, li, info.stateId )
			if not ok or changed ~= true then
				restoreTransactionStates( written, oldChunks )
				return failure( ok and ( rawErr or "raw_write_failed" ) or "raw_write_error", info.sourceIndex )
			end
			info.chunk, info.created, info.emptied = chunk, created, chunk.count <= 0
			stateTouchedChunkKeys[info.chunkKey] = true
		end
	end

	for _, info in ipairs( finalized ) do setCellBlockEntity( info.bx, info.by, info.bz, info.newBlockEntity ) end
	for key in pairs( stateTouchedChunkKeys ) do
		local chunk = MC.GetChunkByKey( key )
		if chunk then
			MC.FinalizeChunkStateStorage( chunk )
			if chunk.count <= 0 then MC.World[key] = nil end
		end
	end

	-- A very small number of game-layer actions need to commit another
	-- authoritative store together with this block write.  Run that commit only
	-- after every raw world write has succeeded, but before revision changes,
	-- persistence overlays, networking, FX, lifecycle handlers or public events
	-- can observe the new state.  Returning anything other than true restores
	-- the old world state and makes the whole transaction fail.
	--
	-- This is deliberately an internal transaction option, not part of MC.API:
	-- external addons still cannot submit arbitrary world mutations or callbacks.
	local beforePublishResult
	if isfunction( options.beforePublish ) then
		local called, accepted, resultOrError = pcall( options.beforePublish, finalized )
		if not called or accepted ~= true then
			restoreTransactionStates( written, oldChunks )
			return failure(
				called and ( resultOrError or "before_publish_rejected" )
					or "before_publish_error"
			)
		end
		beforePublishResult = resultOrError
	end

	SV.BlockCount = math.max( 0, SV.BlockCount + blockDelta )
	local generationRotated = false
	if MC.Net and ( SV.BlockRevision or 0 ) >= MC.Net.MAX_REVISION and SV.AdvanceWorldGeneration then
		SV.AdvanceWorldGeneration( true )
		generationRotated = true
	end
	SV.BlockRevision = ( SV.BlockRevision or 0 ) + 1
	local revision = SV.BlockRevision
	for _, info in ipairs( finalized ) do
		if info.blockEntityChanged and info.newBlockEntity then info.newBlockEntity.revision = revision end
	end
	-- Synchronous, pre-handler: block handlers and event listeners of this
	-- transaction must already see fresh server lighting.
	if SV.InvalidateLightingCells then SV.InvalidateLightingCells( finalized ) end
	local actor = options.actor
	local priorityPhys = options.priorityPhys == true
	local dirty, immediateDirty, dirtyBounds = {}, {}, {}
	local networkChanges = {}
	for _, info in ipairs( finalized ) do
		if info.stateId ~= info.oldStateId then
			if SV.ChunkStore and SV.ChunkStore.RecordEdit then
				SV.ChunkStore.RecordEdit( info.bx, info.by, info.bz, info.id, info.orient, info.stateId )
			end
			if options.compareCollision ~= true or collisionChanged( info ) then
				Host.collectCellPhysDirty( dirty, immediateDirty, dirtyBounds, info.bx, info.by, info.bz )
			end
		elseif info.blockEntityDefinition and info.blockEntityDefinition.affectsCollision then
			Host.collectCellPhysDirty( dirty, immediateDirty, dirtyBounds, info.bx, info.by, info.bz )
		end
		recordBlockEntityOverlay( info )
		networkChanges[#networkChanges + 1] = {
			bx = info.bx, by = info.by, bz = info.bz,
			stateId = info.stateId,
			blockEntityChanged = info.blockEntityChanged,
			oldBlockEntity = info.oldBlockEntity and copyValue( info.oldBlockEntity ) or nil,
			blockEntity = info.blockEntityChanged and info.newBlockEntity and copyValue( info.newBlockEntity ) or nil,
			blockEntityWire = info.blockEntityChanged and info.blockEntityWire or nil,
			removeBlockEntity = info.oldBlockEntity ~= nil and info.newBlockEntity == nil,
		}
	end

	for key in pairs( touchedChunkKeys ) do
		local oldChunk = oldChunks[key]
		local chunk = MC.GetChunkByKey( key )
		if chunk and oldChunk and chunk ~= oldChunk and not IsValid( chunk.ent ) and IsValid( oldChunk.ent ) then
			chunk.ent = oldChunk.ent
		end
		if not chunk or not chunk.count or chunk.count <= 0 then
			SV.PhysDirty[key] = nil
			SV.PhysDirtyPriority[key] = nil
			if SV.PhysDirtyBulk then SV.PhysDirtyBulk[key] = nil end
			MC.JoltCollision.RemoveChunk( key )
			local ent = oldChunk and oldChunk.ent
			if IsValid( ent ) then ent:Remove() end
		end
	end
	for key in pairs( dirty ) do
		local chunk = MC.GetChunkByKey( key )
		if chunk and chunk.count and chunk.count > 0 then
			if istable( options.physCollector ) then
				options.physCollector[key] = true
			else
				SV.EnsureChunkEnt( chunk )
				if options.deferPhys then SV.MarkPhysDirtyBulk( key )
				else SV.MarkPhysDirty( key, priorityPhys, dirtyBounds[key] ) end
			end
		end
	end
	if options.immediatePhys == true then Host.flushPhysDirtyKeys( immediateDirty ) end

	if generationRotated and SV.BeginSync then
		for _, ply in ipairs( player.GetAll() ) do SV.BeginSync( ply ) end
	elseif options.network ~= false and #networkChanges > 0 then
		local netOptions = {
			explosionMeshThrottle = options.explosionMeshThrottle == true,
			netPaced = options.netPaced == true,
			cellsPerMessage = options.cellsPerMessage,
			stateStream = options.stateStream == true,
			stateGroupId = options.stateGroupId,
		}
		if SV.BroadcastStateTransaction then
			local sent, networkError = SV.BroadcastStateTransaction( networkChanges, revision, netOptions )
			if sent == false then
				local message = "[MC] state transaction network publication failed: " .. tostring( networkError ) .. "\n"
				if ErrorNoHalt then ErrorNoHalt( message ) else print( message ) end
			end
		else
			-- Loader/runtime-test compatibility only. Production loads the Phase 4
			-- transport before transactions become callable.
			local legacyChanges = {}
			for _, change in ipairs( networkChanges ) do
				local id, orient = legacyProjectionForWrite( change.stateId, false )
				legacyChanges[#legacyChanges + 1] = {
					bx = change.bx, by = change.by, bz = change.bz,
					id = id or 0, orient = orient or 0,
				}
			end
			if #legacyChanges == 1 and options.netMode ~= "bulk" then
				local change = legacyChanges[1]
				Host.broadcastSet( change.bx, change.by, change.bz, change.id, change.orient )
			else
				Host.broadcastSetBulk( legacyChanges, netOptions )
			end
		end
	end

	local shouldFx = options.fx
	if shouldFx == nil then shouldFx = IsValid( actor ) end
	local fxIndex = math.max( 1, math.floor( tonumber( options.fxIndex ) or 1 ) )
	local fxInfo = finalized[fxIndex] or finalized[1]
	local fxLimit = options.fxLimit ~= nil and math.max( 0, math.floor( tonumber( options.fxLimit ) or 0 ) ) or nil
	local fxSent = 0
	SV.Dirty = true
	for _, info in ipairs( finalized ) do
		local playFx = shouldFx and ( options.fxAll == true or info == fxInfo )
		if fxLimit ~= nil then playFx = shouldFx and fxSent < fxLimit and info.kind == "removed" end
		if playFx then
			if info.kind == "removed" and info.old ~= 0 then Host.broadcastFx( 2, info.bx, info.by, info.bz, info.old, info.oldOrient, info.oldStateId )
			elseif placementFxKind( info.kind ) and info.id ~= 0 then Host.broadcastFx( 1, info.bx, info.by, info.bz, info.id, info.orient, info.stateId ) end
			fxSent = fxSent + 1
		end
		if options.handlers ~= false and info.kind ~= "block_entity_changed" then
			local ok, handlerError = pcall( callLifecycleHandler, info, actor, revision )
			if not ok then
				local message = "[MC] block lifecycle handler failed: " .. tostring( handlerError ) .. "\n"
				if ErrorNoHalt then ErrorNoHalt( message ) else print( message ) end
			end
		end
	end

	if options.blockUpdates ~= false and SV.EnqueueTransactionNeighbours then
		local ok, updateError = pcall(
			SV.EnqueueTransactionNeighbours,
			finalized,
			revision,
			options.updateDepth
		)
		if not ok then
			local message = "[MC] block update enqueue failed: " .. tostring( updateError ) .. "\n"
			if ErrorNoHalt then ErrorNoHalt( message ) else print( message ) end
		end
	end

	fireBlocksChangedEvent( finalized, revision, actor )
	return {
		ok = true,
		changed = #finalized,
		revision = revision,
		changes = finalized,
		beforePublishResult = beforePublishResult,
	}
end

local function hydrateChunkForMutation( key )
	local store = SV.ChunkStore
	if not store or not store.IsLazyWorld or not store.IsLazyWorld() then
		return true, MC.GetChunkByKey( key )
	end
	local stringKey = tostring( key )
	if store.LoadedKeys and store.LoadedKeys[stringKey] then
		return true, MC.GetChunkByKey( key )
	end
	local hasBase = store.HasBaseChunk and store.HasBaseChunk( key ) or false
	local hasEdits = store.HasChunkEdits and store.HasChunkEdits( key ) or false
	if not hasBase and not hasEdits then return true, MC.GetChunkByKey( key ) end
	if not store.HydrateChunkNow then return false, "lazy_chunk_hydrator_unavailable" end
	store.LastError = nil
	local chunk = store.HydrateChunkNow( key, false )
	if store.LastError then return false, store.LastError end
	return true, chunk or MC.GetChunkByKey( key )
end

local function addHydrationPhysNeighbours( keys, cx, cy, cz )
	keys[MC.ChunkKey( cx, cy, cz )] = true
	keys[MC.ChunkKey( cx - 1, cy, cz )] = true
	keys[MC.ChunkKey( cx + 1, cy, cz )] = true
	keys[MC.ChunkKey( cx, cy - 1, cz )] = true
	keys[MC.ChunkKey( cx, cy + 1, cz )] = true
end

local function rollbackHydrationWrites( written, plans )
	for index = #written, 1, -1 do
		local info = written[index]
		local chunk = info.plan and info.plan.chunk
		if chunk and info.stateId ~= info.oldStateId then
			pcall( MC.SetChunkLocalStateRaw, chunk, info.li, info.oldStateId, info.stateId )
		end
		setCellBlockEntity( info.bx, info.by, info.bz, info.oldBlockEntity )
	end
	for _, plan in ipairs( plans or {} ) do
		local chunk = plan.chunk
		if chunk then
			MC.FinalizeChunkStateStorage( chunk )
			if ( chunk.count or 0 ) <= 0 then
				MC.JoltCollision.RemoveChunk( plan.key )
				MC.World[plan.key] = nil
				if IsValid( chunk.ent ) then chunk.ent:Remove() end
			end
		end
	end
end

-- Storage-level heterogeneous transaction used by large preset placement.
-- Cells are preflighted atomically, grouped by Chunk, written with one Chunk
-- finalization each, then published as one compressed partial-world hydration.
function SV.ApplyBlockHydrationTransaction( cells, options )
	options = Host.normalizeWriteOptions( options )
	if not istable( cells ) or #cells == 0 then
		return { ok = true, changed = 0, revision = SV.BlockRevision or 0, changes = {} }
	end
	if options.network ~= false and not SV.QueueStateChunkHydration then
		return failure( "chunk_hydration_transport_unavailable" )
	end
	if not MC.SetChunkLocalStateRaw or not MC.GetChunkBlockStateByLocalIndex then
		return failure( "state_storage_unavailable" )
	end

	local byCell, ordered = {}, {}
	local plansByKey, plans = {}, {}
	for index = 1, #cells do
		local cell = cells[index]
		if not istable( cell ) then return failure( "invalid_change", index ) end
		local bx = math.floor( tonumber( cell.bx ) or 0 )
		local by = math.floor( tonumber( cell.by ) or 0 )
		local bz = math.floor( tonumber( cell.bz ) or 0 )
		local stateId, stateError
		if cell.stateId ~= nil then
			stateId = math.floor( tonumber( cell.stateId ) or -1 )
		elseif cell.id ~= nil then
			stateId, stateError = Host.stateFromLegacyWrite( cell.id, cell.orient )
		else
			return failure( "missing_state", index )
		end
		if not stateId or not MC.IsValidBlockState or not MC.IsValidBlockState( stateId ) then
			return failure( stateError or "invalid_state", index )
		end

		local cellKey = MC.CellKey( bx, by, bz )
		local info = byCell[cellKey]
		if info then
			if options.rejectDuplicateCells then return failure( "duplicate_cell", index ) end
		else
			local cx, cy, cz, li = MC.CellToChunk( bx, by, bz )
			local chunkKey = MC.ChunkKey( cx, cy, cz )
			local plan = plansByKey[chunkKey]
			if not plan then
				plan = { key = chunkKey, cx = cx, cy = cy, cz = cz, items = {}, finalized = {} }
				plansByKey[chunkKey] = plan
				plans[#plans + 1] = plan
			end
			info = { key = cellKey, bx = bx, by = by, bz = bz, li = li, plan = plan }
			byCell[cellKey] = info
			ordered[#ordered + 1] = info
			plan.items[#plan.items + 1] = info
		end
		info.stateId = stateId
		info.blockEntityRequest = cell.blockEntity
		info.sourceIndex = index
	end

	for _, plan in ipairs( plans ) do
		local hydrated, chunkOrError = hydrateChunkForMutation( plan.key )
		if not hydrated then return failure( chunkOrError or "chunk_hydration_failed" ) end
		plan.chunk = chunkOrError or MC.GetChunkByKey( plan.key )
	end

	local finalized = {}
	local blockDelta = 0
	for _, info in ipairs( ordered ) do
		local chunk = info.plan.chunk
		info.oldStateId = chunk and MC.GetChunkBlockStateByLocalIndex( chunk, info.li ) or 0
		if info.oldStateId == nil then return failure( "invalid_old_state", info.sourceIndex ) end
		local id, orient, projectionError = legacyProjectionForWrite( info.stateId, false )
		if id == nil then return failure( projectionError or "state_not_network_projectable", info.sourceIndex ) end
		local oldId, oldOrient, oldProjectionError = legacyProjectionForWrite( info.oldStateId, false )
		if oldId == nil then return failure( oldProjectionError or "old_state_not_network_projectable", info.sourceIndex ) end
		info.id, info.orient = id, orient
		info.old, info.oldOrient = oldId, oldOrient
		info.oldBlockEntity = blockEntityAtCell( info.bx, info.by, info.bz )
		info.newBlockEntity, info.blockEntityError = prepareBlockEntity( info, info.blockEntityRequest )
		if info.blockEntityError then return failure( info.blockEntityError, info.sourceIndex ) end
		info.blockEntityChanged = info.newBlockEntity ~= info.oldBlockEntity
		if options.validateChange then
			local valid, validationError = options.validateChange( info, info.sourceIndex )
			if valid ~= true then return failure( validationError or "change_rejected", info.sourceIndex ) end
		end
		if info.stateId ~= info.oldStateId or info.blockEntityChanged then
			info.kind = info.stateId ~= info.oldStateId
				and lifecycleKind( info.oldStateId, info.stateId ) or "block_entity_changed"
			if info.oldStateId == 0 and info.stateId ~= 0 then blockDelta = blockDelta + 1 end
			if info.oldStateId ~= 0 and info.stateId == 0 then blockDelta = blockDelta - 1 end
			finalized[#finalized + 1] = info
			info.plan.finalized[#info.plan.finalized + 1] = info
		end
	end

	local maxBlockCount = math.max( 0, math.floor( tonumber( options.maxBlockCount ) or 0 ) )
	if maxBlockCount > 0 and ( SV.BlockCount or 0 ) + blockDelta > maxBlockCount then
		return failure( "block_limit" )
	end
	if #finalized == 0 then
		return { ok = true, changed = 0, revision = SV.BlockRevision or 0, changes = {} }
	end

	local written = {}
	for _, plan in ipairs( plans ) do
		if #plan.finalized > 0 then
			local chunk = plan.chunk
			if not chunk then
				chunk = MC.EnsureChunk( plan.cx, plan.cy, plan.cz )
				plan.chunk = chunk
				plan.created = true
			end
			for _, info in ipairs( plan.finalized ) do
				written[#written + 1] = info
				if info.stateId ~= info.oldStateId then
					local called, changed, oldOrError = pcall(
						MC.SetChunkLocalStateRaw, chunk, info.li, info.stateId, info.oldStateId )
					if not called or changed ~= true then
						rollbackHydrationWrites( written, plans )
						return failure( called and ( oldOrError or "raw_write_failed" ) or "raw_write_error", info.sourceIndex )
					end
				end
				setCellBlockEntity( info.bx, info.by, info.bz, info.newBlockEntity )
			end
		end
	end

	local patchRefs, physKeys = {}, {}
	for _, plan in ipairs( plans ) do
		if #plan.finalized > 0 then
			local chunk = plan.chunk
			MC.FinalizeChunkStateStorage( chunk )
			local statePairs = {}
			for _, info in ipairs( plan.finalized ) do
				if info.stateId ~= info.oldStateId then
					statePairs[#statePairs + 1] = info.li
					statePairs[#statePairs + 1] = info.stateId
				end
			end
			if SV.ChunkStore and SV.ChunkStore.RecordChunkStateMap and #statePairs > 0 then
				SV.ChunkStore.RecordChunkStateMap( plan.key, statePairs )
			end
			if chunk.count and chunk.count > 0 then
				SV.EnsureChunkEnt( chunk )
			else
				MC.JoltCollision.RemoveChunk( plan.key )
				MC.World[plan.key] = nil
				if IsValid( chunk.ent ) then chunk.ent:Remove() end
				plan.chunk = nil
				SV.PhysDirty[plan.key] = nil
				SV.PhysDirtyPriority[plan.key] = nil
				if SV.PhysDirtyBulk then SV.PhysDirtyBulk[plan.key] = nil end
			end
			addHydrationPhysNeighbours( physKeys, plan.cx, plan.cy, plan.cz )
			patchRefs[#patchRefs + 1] = {
				patchRef = true,
				cx = plan.cx, cy = plan.cy, cz = plan.cz,
				chunk = plan.chunk,
			}
		end
	end

	SV.BlockCount = math.max( 0, ( SV.BlockCount or 0 ) + blockDelta )
	for key in pairs( physKeys ) do
		local chunk = MC.GetChunkByKey( key )
		if chunk and chunk.count and chunk.count > 0 then
			SV.EnsureChunkEnt( chunk )
			if SV.MarkPhysDirtyBulk then SV.MarkPhysDirtyBulk( key ) end
		end
	end
	if MC.ClearAllBlockConnectionMaskCaches then MC.ClearAllBlockConnectionMaskCaches() end
	SV.StreamInterestDirty = true
	SV.Dirty = true

	local generationRotated = false
	if MC.Net and ( SV.BlockRevision or 0 ) >= MC.Net.MAX_REVISION and SV.AdvanceWorldGeneration then
		SV.AdvanceWorldGeneration( true )
		generationRotated = true
	end
	SV.BlockRevision = ( SV.BlockRevision or 0 ) + 1
	local revision = SV.BlockRevision
	for _, info in ipairs( finalized ) do
		if info.blockEntityChanged and info.newBlockEntity then info.newBlockEntity.revision = revision end
		recordBlockEntityOverlay( info )
	end
	if SV.InvalidateLightingCells then SV.InvalidateLightingCells( finalized ) end

	local networkFallback
	if generationRotated and SV.BeginSync then
		for _, ply in ipairs( player.GetAll() ) do SV.BeginSync( ply ) end
	elseif options.network ~= false then
		local groupId = math.floor( tonumber( options.stateGroupId ) or revision ) % 4294967296
		if groupId == 0 then groupId = 1 end
		local queued, queueError = SV.QueueStateChunkHydration( patchRefs, revision, groupId, options.recipients )
		if queued ~= true then
			networkFallback = queueError or "chunk_hydration_queue_failed"
			if SV.BeginSync then for _, ply in ipairs( player.GetAll() ) do SV.BeginSync( ply ) end end
		end
	end

	local actor = options.actor
	local shouldFx = options.fx
	if shouldFx == nil then shouldFx = IsValid( actor ) end
	if shouldFx then
		local fxInfo = finalized[math.max( 1, math.floor( tonumber( options.fxIndex ) or 1 ) )] or finalized[1]
		if options.fxPreferPlaced == true and ( not fxInfo or fxInfo.id == 0 ) then
			for _, info in ipairs( finalized ) do if info.id ~= 0 then fxInfo = info break end end
		end
		if fxInfo then
			if fxInfo.kind == "removed" and fxInfo.old ~= 0 then
				Host.broadcastFx( 2, fxInfo.bx, fxInfo.by, fxInfo.bz, fxInfo.old, fxInfo.oldOrient, fxInfo.oldStateId )
			elseif fxInfo.id ~= 0 then
				Host.broadcastFx( 1, fxInfo.bx, fxInfo.by, fxInfo.bz, fxInfo.id, fxInfo.orient, fxInfo.stateId )
			end
		end
	end

	if options.handlers ~= false then
		for _, info in ipairs( finalized ) do
			if info.kind ~= "block_entity_changed" then
				local ok, handlerError = pcall( callLifecycleHandler, info, actor, revision )
				if not ok then
					local message = "[MC] block lifecycle handler failed: " .. tostring( handlerError ) .. "\n"
					if ErrorNoHalt then ErrorNoHalt( message ) else print( message ) end
				end
			end
		end
	end
	if options.blockUpdates ~= false and SV.EnqueueTransactionNeighbours then
		local ok, updateError = pcall( SV.EnqueueTransactionNeighbours, finalized, revision, options.updateDepth )
		if not ok then
			local message = "[MC] block update enqueue failed: " .. tostring( updateError ) .. "\n"
			if ErrorNoHalt then ErrorNoHalt( message ) else print( message ) end
		end
	end

	fireBlocksChangedEvent( finalized, revision, actor )
	return {
		ok = true,
		changed = #finalized,
		revision = revision,
		changes = finalized,
		chunks = #patchRefs,
		networkFallback = networkFallback,
	}
end
