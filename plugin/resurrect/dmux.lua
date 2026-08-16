local wezterm = require("wezterm") --[[@as Wezterm]] --- this type cast invokes the LSP module for Wezterm
local pane_tree_mod = require("resurrect.pane_tree")
local utils = require("resurrect.utils")

-- This module is deliberately inert at load time.  The dmux owner coordinates
-- leases, manifest publication, bootstrap requests, and recovery journals; Lua
-- only captures a complete in-process candidate and performs one mux mutation
-- at a time when the coordinator asks it to.
local pub = {}
local OWNER_DOMAINS = { ["local"] = true, unix = true, dmux = true }

---@param message string
local function fail(message)
	error("resurrect.dmux: " .. message, 0)
end

---@param value any
---@param name string
---@return string
local function require_nonempty_string(value, name)
	if type(value) ~= "string" or value == "" then
		fail(name .. " must be a non-empty string")
	end
	return value
end

---@param value any
---@param name string
---@return integer
local function require_integer(value, name)
	if type(value) ~= "number" or value % 1 ~= 0 then
		fail(name .. " must be an integer")
	end
	return value
end

local function copy_array(values)
	local result = {}
	for i, value in ipairs(values or {}) do
		result[i] = value
	end
	return result
end

local function copy_pane_info(info)
	return {
		left = info.left,
		top = info.top,
		width = info.width,
		height = info.height,
		is_active = info.is_active,
		is_zoomed = info.is_zoomed,
		pane = info.pane,
	}
end

local function pane_count(tree)
	if tree == nil then
		return 0
	end
	return 1 + pane_count(tree.right) + pane_count(tree.bottom)
end

local function tree_is_zoomed(tree)
	if tree == nil then
		return false
	end
	return tree.is_zoomed == true or tree_is_zoomed(tree.right) or tree_is_zoomed(tree.bottom)
end

local function tree_has_only_domain(tree, owner_domain)
	if tree == nil then
		return true
	end
	return tree.domain == owner_domain
		and tree_has_only_domain(tree.right, owner_domain)
		and tree_has_only_domain(tree.bottom, owner_domain)
end

-- Capture one native window while filtering before pane_tree serialization.
-- That ordering is important: pane_tree capture can read scrollback/process
-- state, so an imported pane must never even enter that code path.
local function capture_owner_window(window, owner_domain)
	local window_state = {
		title = window:get_title(),
		tabs = {},
	}
	local first_owner_tab = nil

	for _, tab_info in ipairs(window:tabs_with_info()) do
		local owner_panes = {}
		for _, pane_info in ipairs(tab_info.tab:panes_with_info()) do
			local pane = pane_info.pane
			if pane and pane:get_domain_name() == owner_domain then
				table.insert(owner_panes, copy_pane_info(pane_info))
			end
		end

		-- A tab imported from another domain is not converted into a local tab.
		if #owner_panes > 0 then
			local expected_panes = #owner_panes
			local tree = pane_tree_mod.create_pane_tree(owner_panes)
			if pane_count(tree) ~= expected_panes then
				fail("owner-domain pane filtering could not preserve a tab's pane tree")
			end
			if not tree_has_only_domain(tree, owner_domain) then
				fail("owner-domain pane capture produced a non-owner or unspawnable node")
			end

			table.insert(window_state.tabs, {
				title = tab_info.tab:get_title(),
				is_active = tab_info.is_active,
				is_zoomed = tree_is_zoomed(tree),
				pane_tree = tree,
			})
			first_owner_tab = first_owner_tab or tab_info.tab
		end
	end

	-- A wholly imported remote window is not an owner Space.
	if first_owner_tab == nil then
		return nil
	end
	window_state.size = first_owner_tab:get_size()
	return window_state
end

local function validate_space_descriptor(space, index)
	if type(space) ~= "table" then
		fail("spaces[" .. index .. "] must be a table")
	end
	require_nonempty_string(space.space_uid, "spaces[" .. index .. "].space_uid")
	require_integer(space.space_no, "spaces[" .. index .. "].space_no")
	if space.space_no < 1 then
		fail("spaces[" .. index .. "].space_no must be positive")
	end
	require_nonempty_string(space.opaque_key, "spaces[" .. index .. "].opaque_key")
	require_nonempty_string(space.logical_name, "spaces[" .. index .. "].logical_name")
end

local function build_manifest(opts)
	if type(opts) ~= "table" then
		fail("build_manifest options must be a table")
	end

	local manifest_id = require_nonempty_string(opts.manifest_id, "manifest_id")
	local backend_instance_uid = require_nonempty_string(opts.backend_instance_uid, "backend_instance_uid")
	local registry_revision = require_integer(opts.registry_revision, "registry_revision")
	if registry_revision < 0 then
		fail("registry_revision must not be negative")
	end
	local generated_at = require_nonempty_string(opts.generated_at, "generated_at")
	local owner_domain = require_nonempty_string(opts.owner_domain, "owner_domain")
	if not OWNER_DOMAINS[owner_domain] then
		fail("owner_domain must be local, unix, or dmux")
	end
	if type(opts.spaces) ~= "table" then
		fail("spaces must be a table")
	end

	local descriptors = {}
	local seen_uids = {}
	local seen_keys = {}
	for i, space in ipairs(opts.spaces) do
		validate_space_descriptor(space, i)
		if seen_uids[space.space_uid] then
			fail("duplicate space_uid " .. space.space_uid)
		end
		if seen_keys[space.opaque_key] then
			fail("duplicate opaque_key " .. space.opaque_key)
		end
		seen_uids[space.space_uid] = true
		seen_keys[space.opaque_key] = true
		table.insert(descriptors, space)
	end
	table.sort(descriptors, function(a, b)
		if a.space_no == b.space_no then
			return a.space_uid < b.space_uid
		end
		return a.space_no < b.space_no
	end)

	local windows_by_workspace = {}
	for _, window in ipairs(wezterm.mux.all_windows()) do
		local workspace = window:get_workspace()
		windows_by_workspace[workspace] = windows_by_workspace[workspace] or {}
		table.insert(windows_by_workspace[workspace], window)
	end

	local manifest = {
		schema_version = 1,
		state = "complete",
		manifest_id = manifest_id,
		backend_instance_uid = backend_instance_uid,
		registry_revision = registry_revision,
		generated_at = generated_at,
		spaces = {},
	}

	for _, descriptor in ipairs(descriptors) do
		local captured = nil
		for _, window in ipairs(windows_by_workspace[descriptor.opaque_key] or {}) do
			local owner_window_state = capture_owner_window(window, owner_domain)
			if owner_window_state then
				if captured then
					fail("managed Space " .. descriptor.space_uid .. " has more than one owner-domain window")
				end
				captured = owner_window_state
			end
		end

		-- The fenced plan is already the registry's exact active/healthy set.
		-- Omitting a missing or remote-only managed Space would publish a
		-- deceptively "complete" partial snapshot, so fail the whole candidate.
		-- Imported panes inside a mixed owner window were filtered above.
		if not captured then
			fail("managed Space " .. descriptor.space_uid .. " has no owner-domain window")
		end
		table.insert(manifest.spaces, {
			space_uid = descriptor.space_uid,
			space_no = descriptor.space_no,
			opaque_key = descriptor.opaque_key,
			logical_name = descriptor.logical_name,
			window_state = captured,
		})
	end

	return manifest
end

---Build a complete, all-or-nothing publication candidate from the live mux.
---The caller must already hold the snapshot fence and supply only registry
---metadata; this function performs no file, registry, lease, or event writes.
---@param opts {manifest_id: string, backend_instance_uid: string, registry_revision: integer, generated_at: string, owner_domain: string, spaces: table[]}
---@return table|nil manifest
---@return string|nil error
function pub.build_manifest(opts)
	local ok, manifest = pcall(build_manifest, opts)
	if not ok then
		return nil, tostring(manifest)
	end
	return manifest, nil
end

local function span_height(node)
	if node == nil then
		return 0
	end
	return (node.height or 0) + span_height(node.bottom)
end

local function copy_process(process)
	if process == nil then
		return nil
	end
	return utils.deepcopy(process)
end

local function validate_tree_node(node, path)
	if type(node) ~= "table" then
		fail("missing pane tree at " .. path)
	end
	if type(node.width) ~= "number" or node.width <= 0 then
		fail("invalid pane width at " .. path)
	end
	if type(node.height) ~= "number" or node.height <= 0 then
		fail("invalid pane height at " .. path)
	end
end

local function flatten_manifest(manifest)
	if type(manifest) ~= "table" then
		fail("manifest must be a table")
	end
	if manifest.schema_version ~= 1 then
		fail("unsupported manifest schema_version " .. tostring(manifest.schema_version))
	end
	if manifest.state ~= "complete" then
		fail("only complete manifests can be flattened")
	end
	require_nonempty_string(manifest.manifest_id, "manifest.manifest_id")
	require_nonempty_string(manifest.backend_instance_uid, "manifest.backend_instance_uid")
	require_integer(manifest.registry_revision, "manifest.registry_revision")
	if type(manifest.spaces) ~= "table" then
		fail("manifest.spaces must be a table")
	end

	local spaces = copy_array(manifest.spaces)
	table.sort(spaces, function(a, b)
		if a.space_no == b.space_no then
			return a.space_uid < b.space_uid
		end
		return a.space_no < b.space_no
	end)

	local nodes = {}
	local seen_space_uids = {}
	for space_index, space in ipairs(spaces) do
		validate_space_descriptor(space, space_index)
		if seen_space_uids[space.space_uid] then
			fail("duplicate space_uid " .. space.space_uid)
		end
		seen_space_uids[space.space_uid] = true
		if type(space.window_state) ~= "table" or type(space.window_state.tabs) ~= "table" then
			fail("Space " .. space.space_uid .. " has no one-window state")
		end
		if #space.window_state.tabs == 0 then
			fail("Space " .. space.space_uid .. " has no Groups")
		end

		for group_index, tab_state in ipairs(space.window_state.tabs) do
			if type(tab_state) ~= "table" then
				fail("invalid Group " .. group_index .. " in Space " .. space.space_uid)
			end
			local root = tab_state.pane_tree
			local root_path = "/spaces/" .. space.space_uid .. "/groups/" .. tostring(group_index) .. "/splits/L"
			validate_tree_node(root, root_path)

			local function append_node(tree_node, split_path, operation, parent_path, direction)
				local manifest_node_path = "/spaces/"
					.. space.space_uid
					.. "/groups/"
					.. tostring(group_index)
					.. "/splits/"
					.. split_path
				validate_tree_node(tree_node, manifest_node_path)
				table.insert(nodes, {
					manifest_node_path = manifest_node_path,
					parent_path = parent_path,
					operation = operation,
					space_uid = space.space_uid,
					space_no = space.space_no,
					opaque_key = space.opaque_key,
					logical_name = space.logical_name,
					group_index = group_index,
					direction = direction,
					cwd = tree_node.cwd or "",
					group_title = tab_state.title or "",
					window_title = space.window_state.title or "",
					text = tree_node.text,
					process = copy_process(tree_node.process),
					is_active = tree_node.is_active == true,
					is_zoomed = tree_node.is_zoomed == true or tab_state.is_zoomed == true,
					group_is_active = tab_state.is_active == true,
					width = tree_node.width,
					height = tree_node.height,
				})
				return manifest_node_path
			end

			local root_operation = group_index == 1 and "space_root" or "group_root"
			append_node(root, "L", root_operation, nil, nil)

			local function append_children(tree_node, split_path)
				local right = tree_node.right
				local bottom = tree_node.bottom
				local parent_path = "/spaces/"
					.. space.space_uid
					.. "/groups/"
					.. tostring(group_index)
					.. "/splits/"
					.. split_path

				local function append_right()
					append_node(right, split_path .. "R", "split", parent_path, "Right")
				end

				local function append_bottom()
					append_node(bottom, split_path .. "B", "split", parent_path, "Bottom")
				end

				-- Match tab_state.restore_tab's guillotine-cut ordering so a grid
				-- restores with the same geometry rather than merely the same count.
				if right and bottom then
					if span_height(right) > tree_node.height then
						append_right()
						append_bottom()
					else
						append_bottom()
						append_right()
					end
				elseif right then
					append_right()
				elseif bottom then
					append_bottom()
				end

				if right then
					append_children(right, split_path .. "R")
				end
				if bottom then
					append_children(bottom, split_path .. "B")
				end
			end

			append_children(root, "L")
		end
	end

	return nodes
end

---Flatten a complete manifest into deterministic, journal-addressable create
---commands.  Root Split paths are L; each right/bottom edge appends R/B.
---@param manifest table
---@return table[]|nil nodes
---@return string|nil error
function pub.flatten_manifest(manifest)
	local ok, nodes = pcall(flatten_manifest, manifest)
	if not ok then
		return nil, tostring(nodes)
	end
	return nodes, nil
end

---Seed a generation-local restore context from the coordinator's complete
---plan.  Building the map before any create makes same-direction subtree
---spans available when the first child is split.  Existing mux objects are
---preserved so replaying Prepare in the same live generation stays idempotent.
---@param nodes table[]
---@param context? table
---@return table|nil context
---@return string|nil error
function pub.prepare_restore(nodes, context)
	local ok, prepared = pcall(function()
		if type(nodes) ~= "table" then
			fail("prepare_restore nodes must be a table")
		end
		context = context or {}
		if type(context) ~= "table" then
			fail("prepare_restore context must be a table")
		end
		if context.objects ~= nil and type(context.objects) ~= "table" then
			fail("context.objects must be a table")
		end

		local node_map = {}
		for i, node in ipairs(nodes) do
			if type(node) ~= "table" then
				fail("prepare_restore nodes[" .. i .. "] must be a table")
			end
			local path = require_nonempty_string(node.manifest_node_path, "prepare_restore node path")
			if node_map[path] then
				fail("duplicate restore node path " .. path)
			end
			validate_tree_node(node, path)
			node_map[path] = node
		end
		context.nodes = node_map
		context.objects = context.objects or {}
		return context
	end)
	if not ok then
		return nil, tostring(prepared)
	end
	return prepared, nil
end

local function checked_bootstrap_argv(context)
	if type(context) ~= "table" or type(context.bootstrap_argv) ~= "table" or #context.bootstrap_argv == 0 then
		fail("execute_restore_node requires non-empty context.bootstrap_argv")
	end
	local argv = {}
	for i, arg in ipairs(context.bootstrap_argv) do
		if type(arg) ~= "string" or arg == "" then
			fail("bootstrap_argv[" .. i .. "] must be a non-empty string")
		end
		argv[i] = arg
	end
	return argv
end

local function spawn_args_for(node, argv)
	local args = { args = argv }
	if type(node.cwd) == "string" and node.cwd ~= "" then
		args.cwd = node.cwd
	end
	return args
end

---@param node table
---@param context table
---@return table
local function remember_restore_node(node, context)
	require_nonempty_string(node.manifest_node_path, "restore node manifest_node_path")
	if type(context.nodes) ~= "table" then
		fail("execute_restore_node requires a prepared context.nodes map")
	end
	local planned = context.nodes[node.manifest_node_path]
	if planned == nil then
		fail("restore node " .. node.manifest_node_path .. " was not present in Prepare")
	end
	---@cast planned table
	for _, field in ipairs({
		"operation",
		"parent_path",
		"direction",
		"space_uid",
		"space_no",
		"opaque_key",
		"logical_name",
		"group_index",
		"cwd",
		"window_title",
		"group_title",
		"group_is_active",
		"is_active",
		"is_zoomed",
		"width",
		"height",
		"text",
	}) do
		if planned[field] ~= node[field] then
			fail("restore node " .. node.manifest_node_path .. " does not match prepared field " .. field)
		end
	end
	if context.objects == nil then
		context.objects = {}
	elseif type(context.objects) ~= "table" then
		fail("context.objects must be a table")
	end
	return planned
end

---@param nodes table<string, table>
---@param node table
---@param suffix string
---@param dimension string
---@return number
local function flat_span(nodes, node, suffix, dimension)
	local value = node[dimension]
	if type(value) ~= "number" or value <= 0 then
		fail("restore node " .. node.manifest_node_path .. " has invalid " .. dimension)
	end
	local child = nodes[node.manifest_node_path .. suffix]
	if child == nil then
		return value
	end
	return value + flat_span(nodes, child, suffix, dimension)
end

---@param node table
---@param context table
---@return number
local function relative_split_size(node, context)
	local parent_path = require_nonempty_string(node.parent_path, "split.parent_path")
	local parent = context.nodes[parent_path]
	if parent == nil then
		fail("split parent " .. parent_path .. " is not present in context.nodes")
	end
	---@cast parent table

	local dimension
	local suffix
	if node.direction == "Right" then
		dimension = "width"
		suffix = "R"
	elseif node.direction == "Bottom" then
		dimension = "height"
		suffix = "B"
	else
		fail("split direction must be Right or Bottom")
	end

	local parent_size = parent[dimension]
	if type(parent_size) ~= "number" or parent_size <= 0 then
		fail("split parent " .. parent_path .. " has invalid " .. dimension)
	end
	local child_span = flat_span(context.nodes, node, suffix, dimension)
	return child_span / (parent_size + child_span)
end

local function set_root_titles(node, result)
	if result.window and node.window_title ~= nil then
		result.window:set_title(node.window_title)
	end
	local group_title = node.group_title
	if group_title == nil then
		group_title = node.title -- compatibility with pre-contract callers
	end
	if result.tab and group_title ~= nil then
		result.tab:set_title(group_title)
	end
end

---@param node table
---@return string
local function space_root_path(node)
	local prefix = node.manifest_node_path:match("^(.-/groups/)%d+/splits/L$")
	if prefix == nil then
		fail("group_root has an invalid manifest_node_path")
	end
	return prefix .. "1/splits/L"
end

---@param node table
---@param context table
---@return table
local function execute_restore_node(node, context)
	if type(node) ~= "table" then
		fail("restore node must be a table")
	end
	local argv = checked_bootstrap_argv(context)
	node = remember_restore_node(node, context)
	local objects = context.objects
	if type(objects) ~= "table" then
		fail("execute_restore_node requires context.objects")
	end
	local existing = objects[node.manifest_node_path]
	if existing then
		if existing.pane == nil then
			fail("remembered restore node " .. node.manifest_node_path .. " has no pane")
		end
		if node.operation == "space_root" or node.operation == "group_root" then
			set_root_titles(node, existing)
		end
		return existing
	end
	local result = {}

	if node.operation == "space_root" then
		require_nonempty_string(node.opaque_key, "space_root.opaque_key")
		local args = spawn_args_for(node, argv)
		args.workspace = node.opaque_key
		result.tab, result.pane, result.window = wezterm.mux.spawn_window(args)
		objects[node.manifest_node_path] = result
		set_root_titles(node, result)
	elseif node.operation == "group_root" then
		local root = objects[space_root_path(node)]
		local window = root and root.window
		if window == nil or type(window.spawn_tab) ~= "function" then
			fail("group_root requires its Space root window in context.objects")
		end
		---@cast window table
		local returned_window
		result.tab, result.pane, returned_window = window:spawn_tab(spawn_args_for(node, argv))
		result.window = returned_window or window
		objects[node.manifest_node_path] = result
		set_root_titles(node, result)
	elseif node.operation == "split" then
		local parent = objects[node.parent_path]
		local parent_pane = parent and parent.pane
		if parent_pane == nil or type(parent_pane.split) ~= "function" then
			fail("split requires its parent pane in context.objects")
		end
		---@cast parent_pane table
		local args = spawn_args_for(node, argv)
		args.direction = node.direction
		args.size = relative_split_size(node, context)
		result.window = parent.window
		result.tab = parent.tab
		result.pane = parent_pane:split(args)
		objects[node.manifest_node_path] = result
	else
		fail("unknown restore operation " .. tostring(node.operation))
	end

	if result.pane == nil then
		fail(node.operation .. " did not return a pane")
	end
	return result
end

---Execute exactly one native restore node.  The coordinator supplies the
---already-journaled bootstrap argv and the parent mux object from a previously
---completed node; this function never selects a workspace or runs a command
---outside that argv.
---@param node table
---@param context {bootstrap_argv: string[], nodes: table<string, table>?, objects: table<string, table>?}
---@return table|nil result
---@return string|nil error
function pub.execute_restore_node(node, context)
	local ok, result = pcall(execute_restore_node, node, context)
	if not ok then
		return nil, tostring(result)
	end
	return result, nil
end

return pub
