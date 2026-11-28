-- VJM1 payloads use Source units and little endian integers / IEEE float32.
-- Only import and dirty-chunk processing enter Lua. Traces run in VPhysics.
MC.JoltCollision = MC.JoltCollision or {}
local J = MC.JoltCollision
local loaded = pcall( require, "joltmap" )
local api = loaded and joltmap
J.Available = api and isfunction( api.Install ) and isfunction( api.ReplaceBatch )
	and isfunction( api.Available ) and api.Available() or false

local floor, char = math.floor, string.char
local function u32( n )
	return char( n % 256, floor( n / 256 ) % 256, floor( n / 65536 ) % 256, floor( n / 16777216 ) % 256 )
end

local zero = u32( 0 )
local function f32( value )
	if value == 0 then return zero end
	if not ( math.abs( value ) < 2 ^ 128 ) then return u32( 2139095040 ) end
	local fraction, exponent = math.frexp( math.abs( value ) )
	local bits
	if exponent < -125 then
		bits = floor( math.abs( value ) * 2 ^ 149 + 0.5 )
	else
		bits = ( exponent + 125 ) * 8388608 + floor( fraction * 16777216 + 0.5 )
	end
	return u32( bits + ( value < 0 and 2147483648 or 0 ) )
end

local function point( x, y, z )
	return f32( x ) .. f32( y ) .. f32( z )
end

local voxel = u32( 2147483649 )
local single = "VJM1" .. u32( 1 )
-- Classify a packed palette once. A section containing only solid states
-- yields 512 bytes directly, even when several different blocks fill it.
local function paletteBit( state, bx, by, bz )
	if state == 0 then return 0 end
	local schema = MC.BlockStateSchemaForState( state )
	if not schema then return nil end
	local visualRule = MC.BlockStateVisualResolvers[schema.name]
	local collisionRule = MC.BlockStateCollisionResolvers[schema.name]
	if ( visualRule and visualRule.positionDependent ) or ( collisionRule and collisionRule.positionDependent ) then return nil end
	local visual = MC.ResolveBlockStateVisual( state, bx, by, bz )
	if not visual or visual.cacheable == false or type( visual.hasCollision ) == "function"
	or type( visual.fullCube ) == "function" then return nil end
	if not MC.BlockVisualHasCollision( visual, bx, by, bz ) then return 0 end
	if MC.BlockVisualIsFullCube( visual, bx, by, bz ) then return 1 end
end

local airSection = string.rep( char( 0 ), 512 )
local solidSection = string.rep( char( 255 ), 512 )
local function packSection( section, bx, by, bz )
	if not section or section.count == 0 then return airSection end
	local bits = {}
	local hasAir, hasSolid = false, false
	for index = 1, section.paletteSize do
		if ( section.refCount[index-1] or 0 ) > 0 then
			local state = section.palette[index]
			local value = paletteBit( state, bx, by, bz )
			if value == nil then return nil end
			bits[state] = value
			if value == 0 then hasAir = true else hasSolid = true end
		end
	end
	if not hasSolid then return airSection end
	if not hasAir then return solidSection end
	local get = MC.StateSection.GetFast
	local bytes = {}
	for first = 0, 4095, 8 do
		local value = 0
		for i = 7, 0, -1 do value = 2*value + bits[get( section, first+i )] end
		bytes[#bytes+1] = char( value )
	end
	return table.concat( bytes )
end

function J.EncodeChunk( chunk, bounds )
	local scale = MC.API.Coords.BlockSize()
	local header = voxel .. u32( MC.CS ) .. u32( MC.CS ) .. u32( MC.CH ) .. f32( scale )
	if not bounds and chunk.stateStorageMigrated and chunk.stateSections and MC.CS == 16 and MC.CH == 32 then
		local x, y, z = chunk.cx*16, chunk.cy*16, chunk.cz*32
		local lower = packSection( chunk.stateSections[1], x, y, z )
		if lower then
			local upper = packSection( chunk.stateSections[2], x, y, z+16 )
			if upper then
				if lower == airSection and upper == airSection then return false end
				return header .. lower .. upper
			end
		end
	end
	local boxes, hulls, grid = MC.BuildChunkCollisionParts( chunk, bounds, true )
	if grid == false then return false end
	if grid then return header .. grid end
	local count = #boxes + #hulls
	if count == 0 then return false end
	local parts = { u32( count ) }
	for _, box in ipairs( boxes ) do
		parts[#parts + 1] = zero .. point( box[1]*scale, box[2]*scale, box[3]*scale )
			.. point( box[4]*scale, box[5]*scale, box[6]*scale )
	end
	for _, hull in ipairs( hulls ) do
		parts[#parts + 1] = u32( #hull )
		for _, p in ipairs( hull ) do
			parts[#parts + 1] = point( p[1]*scale, p[2]*scale, p[3]*scale )
		end
	end
	return table.concat( parts )
end

-- Each loaded world owns a separate registry, including staged imports.
local scenes = J.Scenes or {}
J.Scenes = scenes
local empty = false
local function sceneFor( world )
	local scene = scenes[world]
	if not scene then
		scene = { entries = {}, regions = {} }
		scenes[world] = scene
	end
	return scene
end

function J.HasChunk( key )
	local scene = scenes[MC.World]
	if not scene then return false end
	local entry = scene.entries[key]
	return entry == empty or ( entry ~= nil and IsValid( entry.region.phys ) )
end

local function destroyRegion( scene, region )
	for key in pairs( region.keys ) do scene.entries[key] = nil end
	scene.regions[region.id] = nil
	region.release( region )
end

function J.ClearWorld( world )
	local scene = scenes[world]
	if not scene then return end
	for _, region in pairs( scene.regions ) do destroyRegion( scene, region ) end
	scenes[world] = nil
end

local function removeEntry( scene, key, entry )
	if not entry then
		scene.entries[key] = nil
		return true
	end
	local region = entry.region
	if not IsValid( region.phys ) then
		destroyRegion( scene, region )
		return true
	end
	local ok, reason = api.ReplaceBatch( region.phys, entry.slot, nil )
	if not ok then return nil, reason end
	if region.count == 1 then
		destroyRegion( scene, region )
		return true
	end
	region.keys[key], scene.entries[key] = nil, nil
	region.count = region.count - 1
	return true
end

function J.Busy( reason )
	return reason == "map is busy or retiring" or reason == "proxy must be frozen in an idle environment"
end

function J.RemoveChunk( key )
	local scene = scenes[MC.World]
	if not scene then return true end
	local entry = scene.entries[key]
	local ok, reason = removeEntry( scene, key, entry )
	if not ok and not J.Busy( reason ) then
		MC.Fault( "jolt_chunk_release", "%s: %s", tostring( key ), reason )
		return nil, reason
	end
	if not ok and not entry.retiring then
		entry.retiring = true
		local world = MC.World
		timer.Simple( 0, function()
			if scenes[world] ~= scene or scene.entries[key] ~= entry or not entry.retiring then return end
			entry.retiring = false
			if world == MC.World then J.RemoveChunk( key ) end
		end )
	end
	return ok, reason
end

-- Reserve spatially ordered leaf slots, including empty chunks. Two empty
-- endpoint records give fences and other overhanging shapes room at the edge.
local placeholder = voxel .. u32( 1 ) .. u32( 1 ) .. u32( 1 ) .. f32( 1 ) .. char( 0 )
local function install( ent, base, side, layers )
	local w, h = MC.ChunkWorld, MC.ChunkWorldH
	local pad = MC.API.Coords.BlockSize()
	local mins = base - Vector( pad, pad, pad )
	local maxs = base + Vector( side*w + pad, side*w + pad, layers*h + pad )
	local parts = { "VJM1" .. u32( side*side*layers + 2 ) }
	for z = 0, layers - 1 do
		for y = 0, side - 1 do
			for x = 0, side - 1 do
				parts[#parts+1] = point( base.x + x*w, base.y + y*w, base.z + z*h ) .. placeholder
			end
		end
	end
	parts[#parts+1] = point( mins.x, mins.y, mins.z ) .. placeholder
	parts[#parts+1] = point( maxs.x-1, maxs.y-1, maxs.z-1 ) .. placeholder
	local corners = {}
	for _, x in ipairs( { mins.x-1, maxs.x+1 } ) do
		for _, y in ipairs( { mins.y-1, maxs.y+1 } ) do
			corners[#corners+1] = Vector( x, y, mins.z-1 )
			corners[#corners+1] = Vector( x, y, maxs.z+1 )
		end
	end
	ent:PhysicsInitConvex( corners )
	local phys = ent:GetPhysicsObject()
	if not IsValid( phys ) then return nil, "missing private convex" end
	phys:EnableMotion( false )
	ent:SetMoveType( MOVETYPE_VPHYSICS )
	ent:SetSolid( SOLID_VPHYSICS )
	ent:EnableCustomCollisions( true )
	ent:SetCollisionBounds( mins, maxs )
	local ok, reason = api.Install( phys, table.concat( parts ) )
	if not ok then return nil, reason end
	return phys
end

function J.Build( chunk, bounds, acquire, release )
	local scene = sceneFor( MC.World )
	local key = chunk.key
	local payload
	if J.ProvideChunk then
		local ok
		ok, payload = pcall( J.ProvideChunk, chunk, bounds )
		if not ok then return nil, tostring( payload ) end
		if payload ~= nil and payload ~= false and type( payload ) ~= "string" then
			return nil, "invalid Jolt chunk payload"
		end
	end
	if payload == nil then
		if not MC.BuildChunkCollisionParts then return nil, "chunk collision builder unavailable" end
		payload = J.EncodeChunk( chunk, bounds )
	end
	if payload == false then
		local ok, reason = J.RemoveChunk( key )
		if not ok then return nil, reason end
		scene.entries[key] = empty
		return true, nil, 0
	end

	local side, layers = 16, 8
	local x, y, z = (chunk.cx + side/2) % side, (chunk.cy + side/2) % side, (chunk.cz + layers/2) % layers
	local cx, cy, cz = chunk.cx-x, chunk.cy-y, chunk.cz-z
	local id = MC.ChunkKey( cx, cy, cz )
	local region = scene.regions[id]
	if region and not IsValid( region.phys ) then
		destroyRegion( scene, region )
		region = nil
	end
	if not region then
		region = { id = id, keys = {}, count = 0, release = release }
		local origin = MC.ChunkWorldOrigin( cx, cy, cz )
		local ent, relative = acquire( region, origin, chunk )
		if not ent then return nil, relative end
		region.ent, region.base = ent, relative
		local phys, reason = install( ent, relative, side, layers )
		if not phys then release( region ) return nil, reason end
		region.phys = phys
		scene.regions[id] = region
	end
	local slot = 1 + x + side*( y + side*z )
	local b = region.base
	local offset = point( b.x + x*MC.ChunkWorld, b.y + y*MC.ChunkWorld, b.z + z*MC.ChunkWorldH )
	local ok, reason = api.ReplaceBatch( region.phys, slot, single .. offset .. payload )
	if not ok then
		if region.count == 0 then destroyRegion( scene, region ) end
		return nil, reason
	end
	if not region.keys[key] then region.count = region.count + 1 end
	region.keys[key] = true
	scene.entries[key] = { region = region, slot = slot }
	return true, nil, 1
end
