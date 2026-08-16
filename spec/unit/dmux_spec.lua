local helper = require("spec_helper")

local function local_pane(id, domain, cwd, text)
	local pane = {}
	function pane:get_domain_name()
		return domain
	end
	function pane:get_current_working_dir()
		return { file_path = cwd }
	end
	function pane:is_alt_screen_active()
		return false
	end
	function pane:get_dimensions()
		return { scrollback_rows = 1 }
	end
	function pane:get_lines_as_escapes()
		return text
	end
	function pane:pane_id()
		return id
	end
	return pane
end

local function remote_pane(domain)
	local pane = {}
	function pane:get_domain_name()
		return domain
	end
	setmetatable(pane, {
		__index = function(_, method)
			error("remote pane capture attempted via " .. tostring(method))
		end,
	})
	return pane
end

local function pane_info(pane, left, top, width, height, active, zoomed)
	return {
		pane = pane,
		left = left,
		top = top,
		width = width,
		height = height,
		is_active = active == true,
		is_zoomed = zoomed == true,
	}
end

local function tab(title, panes, size)
	local mux_tab = {}
	function mux_tab:panes_with_info()
		return panes
	end
	function mux_tab:get_title()
		return title
	end
	function mux_tab:get_size()
		return size or { cols = 80, rows = 24, pixel_width = 800, pixel_height = 600 }
	end
	return mux_tab
end

local function window(workspace, title, tabs)
	local mux_window = {}
	function mux_window:get_workspace()
		return workspace
	end
	function mux_window:get_title()
		return title
	end
	function mux_window:tabs_with_info()
		local result = {}
		for i, mux_tab in ipairs(tabs) do
			result[i] = { tab = mux_tab, is_active = i == 1 }
		end
		return result
	end
	return mux_window
end

local function manifest_options(spaces)
	return {
		manifest_id = "manifest-1",
		backend_instance_uid = "backend-1",
		registry_revision = 41,
		generated_at = "2026-08-16T18:00:00Z",
		owner_domain = "local",
		spaces = spaces,
	}
end

describe("resurrect.dmux manifest capture", function()
	it("builds one complete sorted candidate and excludes imported panes, tabs, and Spaces", function()
		local a_pane = local_pane(1, "local", "/work/a", "alpha")
		local b_pane = local_pane(2, "local", "/work/b", "bravo")
		local imported = remote_pane("ssh:remote")
		local windows = {
			window("opaque-b", "window b", {
				tab("local group", {
					pane_info(b_pane, 0, 0, 39, 23, true),
					pane_info(imported, 40, 0, 39, 23),
				}),
				tab("imported group", { pane_info(imported, 0, 0, 79, 23) }),
			}),
			window("opaque-remote", "remote window", {
				tab("remote", { pane_info(imported, 0, 0, 79, 23) }),
			}),
			window("opaque-a", "window a", {
				tab("a group", { pane_info(a_pane, 0, 0, 79, 23, true, true) }),
			}),
			window("unmanaged", "ignored", {
				tab("unmanaged", { pane_info(local_pane(3, "local", "/tmp", "ignored"), 0, 0, 79, 23) }),
			}),
		}
		local wz = helper.new_wezterm({ all_windows = windows })
		local dmux = helper.load("resurrect.dmux", wz)
		local candidate, err = dmux.build_manifest(manifest_options({
			{ space_uid = "space-b", space_no = 2, opaque_key = "opaque-b", logical_name = "bravo" },
			{ space_uid = "space-a", space_no = 1, opaque_key = "opaque-a", logical_name = "alpha" },
		}))

		assert.is_nil(err)
		assert.same({
			schema_version = 1,
			state = "complete",
			manifest_id = "manifest-1",
			backend_instance_uid = "backend-1",
			registry_revision = 41,
			generated_at = "2026-08-16T18:00:00Z",
		}, {
			schema_version = candidate.schema_version,
			state = candidate.state,
			manifest_id = candidate.manifest_id,
			backend_instance_uid = candidate.backend_instance_uid,
			registry_revision = candidate.registry_revision,
			generated_at = candidate.generated_at,
		})
		assert.are.equal(2, #candidate.spaces)
		assert.are.equal("space-a", candidate.spaces[1].space_uid)
		assert.are.equal("space-b", candidate.spaces[2].space_uid)
		assert.are.equal(1, #candidate.spaces[2].window_state.tabs)
		assert.are.equal("local group", candidate.spaces[2].window_state.tabs[1].title)
		assert.are.equal("local", candidate.spaces[2].window_state.tabs[1].pane_tree.domain)
		assert.is_nil(candidate.spaces[2].window_state.tabs[1].pane_tree.right)
		assert.are.equal("bravo", candidate.spaces[2].window_state.tabs[1].pane_tree.text)
	end)

	it("rejects an all-Space candidate that would omit a planned remote-only Space", function()
		local imported = remote_pane("ssh:remote")
		local wz = helper.new_wezterm({
			all_windows = {
				window("opaque-remote", "remote window", {
					tab("remote", { pane_info(imported, 0, 0, 79, 23) }),
				}),
			},
		})
		local dmux = helper.load("resurrect.dmux", wz)
		local candidate, err = dmux.build_manifest(manifest_options({
			{ space_uid = "space-remote", space_no = 3, opaque_key = "opaque-remote", logical_name = "remote" },
		}))

		assert.is_nil(candidate)
		assert.matches("has no owner%-domain window", err)
	end)

	it("returns no partial candidate when a managed Space has multiple owner windows", function()
		local one = local_pane(1, "local", "/one", "one")
		local two = local_pane(2, "local", "/two", "two")
		local wz = helper.new_wezterm({
			all_windows = {
				window("opaque-a", "first", { tab("one", { pane_info(one, 0, 0, 79, 23) }) }),
				window("opaque-a", "second", { tab("two", { pane_info(two, 0, 0, 79, 23) }) }),
			},
		})
		local dmux = helper.load("resurrect.dmux", wz)
		local candidate, err = dmux.build_manifest(manifest_options({
			{ space_uid = "space-a", space_no = 1, opaque_key = "opaque-a", logical_name = "alpha" },
		}))

		assert.is_nil(candidate)
		assert.matches("more than one owner%-domain window", err)
	end)

	it("refuses an imported domain as the snapshot owner", function()
		local dmux = helper.load("resurrect.dmux", helper.new_wezterm())
		local opts = manifest_options({})
		opts.owner_domain = "SSHMUX:archie"
		local candidate, err = dmux.build_manifest(opts)
		assert.is_nil(candidate)
		assert.matches("owner_domain must be local, unix, or dmux", err)
	end)
end)

local function sample_manifest()
	return {
		schema_version = 1,
		state = "complete",
		manifest_id = "manifest-1",
		backend_instance_uid = "backend-1",
		registry_revision = 41,
		generated_at = "2026-08-16T18:00:00Z",
		spaces = {
			{
				space_uid = "space-b",
				space_no = 2,
				opaque_key = "opaque-b",
				logical_name = "bravo",
				window_state = {
					title = "window b",
					size = { cols = 90, rows = 30 },
					tabs = {
						{ title = "b group", pane_tree = { width = 89, height = 29, cwd = "/b" } },
					},
				},
			},
			{
				space_uid = "space-a",
				space_no = 1,
				opaque_key = "opaque-a",
				logical_name = "alpha",
				window_state = {
					title = "window a",
					size = { cols = 80, rows = 24 },
					tabs = {
						{
							title = "group one",
							is_active = true,
							is_zoomed = true,
							pane_tree = {
								width = 39,
								height = 11,
								cwd = "/root",
								text = "root text",
								bottom = {
									width = 39,
									height = 11,
									cwd = "/bottom",
									bottom = { width = 39, height = 5, cwd = "/bottom-far" },
								},
								right = {
									width = 19,
									height = 11,
									cwd = "/right",
									process = { name = "nvim", argv = { "nvim", "file" } },
									right = { width = 19, height = 11, cwd = "/far", is_active = true },
								},
							},
						},
						{ title = "group two", pane_tree = { width = 79, height = 23, cwd = "/second" } },
					},
				},
			},
		},
	}
end

describe("resurrect.dmux restore plans", function()
	it("flattens Spaces, Groups, and Splits into stable journal paths without switching workspaces", function()
		local wz, rec = helper.new_wezterm()
		local dmux = helper.load("resurrect.dmux", wz)
		local manifest = sample_manifest()
		local nodes, err = dmux.flatten_manifest(manifest)

		assert.is_nil(err)
		local paths = {}
		local operations = {}
		for i, node in ipairs(nodes) do
			paths[i] = node.manifest_node_path
			operations[i] = node.operation
		end
		assert.same({
			"/spaces/space-a/groups/1/splits/L",
			"/spaces/space-a/groups/1/splits/LB",
			"/spaces/space-a/groups/1/splits/LR",
			"/spaces/space-a/groups/1/splits/LRR",
			"/spaces/space-a/groups/1/splits/LBB",
			"/spaces/space-a/groups/2/splits/L",
			"/spaces/space-b/groups/1/splits/L",
		}, paths)
		assert.same({ "space_root", "split", "split", "split", "split", "group_root", "space_root" }, operations)
		assert.are.equal("/spaces/space-a/groups/1/splits/L", nodes[2].parent_path)
		assert.are.equal("Bottom", nodes[2].direction)
		assert.are.equal(39, nodes[2].width)
		assert.are.equal(11, nodes[2].height)
		assert.are.equal("root text", nodes[1].text)
		assert.is_true(nodes[1].group_is_active)
		assert.same({ name = "nvim", argv = { "nvim", "file" } }, nodes[3].process)
		assert.are.equal("group two", nodes[6].group_title)
		assert.is_false(nodes[6].group_is_active)
		assert.is_nil(helper.find_call(rec, "set_active_workspace"))

		-- Returned commands are publication data, not aliases into the manifest.
		nodes[3].process.argv[1] = "changed"
		assert.are.equal("nvim", manifest.spaces[2].window_state.tabs[1].pane_tree.right.process.argv[1])

		local context, prepare_err = dmux.prepare_restore(nodes)
		assert.is_nil(prepare_err)
		assert.are.equal(nodes[4], context.nodes["/spaces/space-a/groups/1/splits/LRR"])
		context.objects.already_created = { pane = "mux-object" }
		local replayed_context, replay_err = dmux.prepare_restore(nodes, context)
		assert.is_nil(replay_err)
		assert.are.equal(context, replayed_context)
		assert.are.equal("mux-object", replayed_context.objects.already_created.pane)
	end)

	it("refuses partial manifests", function()
		local dmux = helper.load("resurrect.dmux", helper.new_wezterm())
		local manifest = sample_manifest()
		manifest.state = "preparing"
		local nodes, err = dmux.flatten_manifest(manifest)
		assert.is_nil(nodes)
		assert.matches("only complete manifests", err)
	end)
end)

describe("resurrect.dmux single-node execution", function()
	it("uses only coordinator bootstrap argv for each mux mutation and never switches", function()
		local spawned = {}
		local root_pane = { name = "root" }
		local root_tab = {}
		function root_tab:set_title(title)
			spawned.root_tab_title = title
		end
		local root_window = {}
		function root_window:set_title(title)
			spawned.window_title = title
		end
		local group_pane = { name = "group" }
		local group_tab = {}
		function group_tab:set_title(title)
			spawned.group_tab_title = title
		end
		function root_window:spawn_tab(args)
			spawned.group_args = args
			return group_tab, group_pane
		end
		local split_pane = { name = "split" }
		function root_pane:split(args)
			spawned.split_calls = (spawned.split_calls or 0) + 1
			spawned.split_args = args
			return split_pane
		end

		local wz, rec = helper.new_wezterm({
			spawn_window_result = { tab = root_tab, pane = root_pane, window = root_window },
		})
		local dmux = helper.load("resurrect.dmux", wz)
		local argv = { "/usr/bin/dmux-bootstrap", "request-1", "--", "zsh" }
		local root_node = {
			operation = "space_root",
			manifest_node_path = "/spaces/space-a/groups/1/splits/L",
			opaque_key = "opaque-a",
			cwd = "/root",
			group_title = "group one",
			window_title = "window a",
			text = "carried but not replayed",
			process = { argv = { "carried-but-not-launched" } },
			width = 39,
			height = 23,
		}
		local group_node = {
			operation = "group_root",
			manifest_node_path = "/spaces/space-a/groups/2/splits/L",
			cwd = "/group",
			group_title = "group two",
			width = 79,
			height = 23,
		}
		local split_node = {
			operation = "split",
			manifest_node_path = "/spaces/space-a/groups/1/splits/LR",
			parent_path = "/spaces/space-a/groups/1/splits/L",
			cwd = "/split",
			direction = "Right",
			width = 19,
			height = 23,
		}
		local far_node = {
			operation = "split",
			manifest_node_path = "/spaces/space-a/groups/1/splits/LRR",
			parent_path = split_node.manifest_node_path,
			direction = "Right",
			width = 19,
			height = 23,
		}
		local context = assert(dmux.prepare_restore({ root_node, group_node, split_node, far_node }))
		context.bootstrap_argv = argv
		local root_result, root_err = dmux.execute_restore_node(root_node, context)

		assert.is_nil(root_err)
		assert.are.equal(root_pane, root_result.pane)
		local spawn_window = helper.find_call(rec, "spawn_window")
		assert.same(argv, spawn_window.args.args)
		assert.are_not.equal(argv, spawn_window.args.args)
		assert.are.equal("opaque-a", spawn_window.args.workspace)
		assert.are.equal("/root", spawn_window.args.cwd)
		assert.are.equal("window a", spawned.window_title)
		assert.are.equal("group one", spawned.root_tab_title)

		local group_result, group_err = dmux.execute_restore_node(group_node, context)
		assert.is_nil(group_err)
		assert.are.equal(group_pane, group_result.pane)
		assert.same(argv, spawned.group_args.args)
		assert.are.equal("group two", spawned.group_tab_title)

		-- The recovery runner may pre-seed all flattened nodes.  That lets a
		-- same-direction chain allocate the whole child subtree, matching the
		-- normal resurrect restore instead of narrowing the far pane.
		local split_result, split_err = dmux.execute_restore_node(split_node, context)
		assert.is_nil(split_err)
		assert.are.equal(split_pane, split_result.pane)
		assert.same(argv, spawned.split_args.args)
		assert.are.equal("Right", spawned.split_args.direction)
		assert.near(38 / 77, spawned.split_args.size, 0.000001)
		assert.are.equal("split", context.nodes["/spaces/space-a/groups/1/splits/LR"].operation)
		assert.are.equal(split_pane, context.objects["/spaces/space-a/groups/1/splits/LR"].pane)

		local replay_result, replay_err = dmux.execute_restore_node(split_node, context)
		assert.is_nil(replay_err)
		assert.are.equal(split_result, replay_result)
		assert.are.equal(1, spawned.split_calls)
		assert.is_nil(helper.find_call(rec, "set_active_workspace"))
	end)

	it("refuses a create without bootstrap argv", function()
		local dmux = helper.load("resurrect.dmux", helper.new_wezterm())
		local result, err = dmux.execute_restore_node({
			operation = "space_root",
			manifest_node_path = "/spaces/space-a/groups/1/splits/L",
			opaque_key = "opaque-a",
			width = 80,
			height = 24,
		}, {})
		assert.is_nil(result)
		assert.matches("requires non%-empty context.bootstrap_argv", err)
	end)

	it("fails closed when the exact parent mux object is absent", function()
		local dmux = helper.load("resurrect.dmux", helper.new_wezterm())
		local root = {
			operation = "space_root",
			manifest_node_path = "/spaces/space-a/groups/1/splits/L",
			opaque_key = "opaque-a",
			width = 39,
			height = 23,
		}
		local group = {
			operation = "group_root",
			manifest_node_path = "/spaces/space-a/groups/2/splits/L",
			width = 39,
			height = 23,
		}
		local split = {
			operation = "split",
			manifest_node_path = "/spaces/space-a/groups/1/splits/LR",
			parent_path = root.manifest_node_path,
			direction = "Right",
			width = 19,
			height = 23,
		}
		local context = assert(dmux.prepare_restore({ root, group, split }))
		context.bootstrap_argv = { "/usr/bin/dmux-bootstrap", "request-1" }
		context.window = { spawn_tab = function() end }
		context.parent_pane = { split = function() end }

		local changed_group = {}
		for key, value in pairs(group) do
			changed_group[key] = value
		end
		changed_group.cwd = "/unprepared-cwd"
		local changed_result, changed_err = dmux.execute_restore_node(changed_group, context)
		assert.is_nil(changed_result)
		assert.matches("does not match prepared field cwd", changed_err)

		local unplanned_result, unplanned_err = dmux.execute_restore_node({
			operation = "split",
			manifest_node_path = "/spaces/space-a/groups/1/splits/LB",
			parent_path = root.manifest_node_path,
			direction = "Bottom",
			width = 39,
			height = 11,
		}, context)
		assert.is_nil(unplanned_result)
		assert.matches("was not present in Prepare", unplanned_err)

		local group_result, group_err = dmux.execute_restore_node(group, context)
		assert.is_nil(group_result)
		assert.matches("Space root window in context.objects", group_err)

		local split_result, split_err = dmux.execute_restore_node(split, context)
		assert.is_nil(split_result)
		assert.matches("parent pane in context.objects", split_err)
	end)
end)
