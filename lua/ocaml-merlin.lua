-- OCaml / OxCaml editor support through Merlin, without an LSP server.
--
-- ocaml-lsp-server can't read OxCaml's compiled files, and Merlin's own Vim
-- plugin needs the python3 provider (disabled in init.lua). So this talks to
-- `ocamlmerlin single <command>` directly. It only does anything when
-- `ocamlmerlin` is on PATH, e.g. when nvim is started inside a project's nix
-- dev shell (or a direnv-loaded one).
--
-- In OCaml buffers:
--   K / <leader>lh  type and documentation of the thing under the cursor
--   <leader>ld      go to definition (implementation, .ml)
--   <leader>lD      go to declaration (signature, .mli)
--   diagnostics     type errors and warnings, refreshed as you edit
--   completion      nvim-cmp source "merlin" (triggers after `.`)
--   <leader>lp      on a value: pick a function that takes its type, inserts
--                   ` |> Function` after the value
--   :MerlinSearch   find functions by type, e.g. `:MerlinSearch string list -> _`

local M = {}

local ns = vim.api.nvim_create_namespace("ocaml-merlin")
local filetypes = { ocaml = true, ocamlinterface = true }

local function available(bufnr)
	return filetypes[vim.bo[bufnr].filetype] == true and vim.fn.executable("ocamlmerlin") == 1
end

-- Merlin positions are "line:col", with 1-based lines and 0-based columns,
-- the same as nvim_win_get_cursor.
local function cursor_position()
	local row, col = unpack(vim.api.nvim_win_get_cursor(0))
	return string.format("%d:%d", row, col)
end

-- Runs `ocamlmerlin single <command> <args> -filename <file>`, with the
-- buffer's current contents on stdin (so unsaved changes are seen).
-- Calls on_result(value) on the main loop when Merlin answers normally,
-- otherwise on_error(message).
local function run(bufnr, command, args, on_result, on_error)
	on_error = on_error or function(message)
		vim.notify("merlin: " .. message, vim.log.levels.WARN)
	end

	local filename = vim.api.nvim_buf_get_name(bufnr)
	if filename == "" then
		return on_error("buffer has no file name")
	end

	local cmd = { "ocamlmerlin", "single", command }
	vim.list_extend(cmd, args)
	vim.list_extend(cmd, { "-filename", filename })

	local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n") .. "\n"

	vim.system(cmd, { stdin = text, text = true, cwd = vim.fs.dirname(filename) }, function(res)
		vim.schedule(function()
			if res.code ~= 0 then
				return on_error("ocamlmerlin exited with " .. res.code .. ": " .. (res.stderr or ""))
			end
			local ok, reply = pcall(vim.json.decode, res.stdout)
			if not ok or type(reply) ~= "table" then
				return on_error("could not parse ocamlmerlin output")
			end
			if reply.class ~= "return" then
				return on_error(type(reply.value) == "string" and reply.value or vim.inspect(reply.value))
			end
			on_result(reply.value)
		end)
	end)
end

-- Merlin's documentation keeps the comment's indentation, which markdown
-- would render as a code block.
local function doc_lines(doc)
	return vim.tbl_map(function(l)
		return (l:gsub("^%s+", ""))
	end, vim.split(doc, "\n"))
end

-- Hover --------------------------------------------------------------------

-- `document` answers with one of these instead of documentation when there
-- is nothing to show.
local function is_doc_failure(doc)
	return type(doc) ~= "string"
		or doc == ""
		or doc:match("^No documentation")
		or doc:match("^Not a valid identifier")
		or doc:match("^Not in environment")
		or doc:match("^Not found")
end

function M.hover()
	local bufnr = vim.api.nvim_get_current_buf()
	local pos = cursor_position()

	run(bufnr, "type-enclosing", { "-position", pos }, function(enclosings)
		-- The innermost expression around the cursor comes first.
		local first = enclosings[1]
		if not first or type(first.type) ~= "string" then
			return vim.notify("merlin: no type here")
		end

		local function show(doc)
			local lines = { "```ocaml" }
			vim.list_extend(lines, vim.split(first.type, "\n"))
			table.insert(lines, "```")
			if not is_doc_failure(doc) then
				table.insert(lines, "")
				vim.list_extend(lines, doc_lines(doc))
			end
			vim.lsp.util.open_floating_preview(lines, "markdown", {
				border = "rounded",
				focus_id = "ocaml-merlin-hover",
			})
		end

		run(bufnr, "document", { "-position", pos }, show, function()
			show(nil)
		end)
	end)
end

-- Go to definition ---------------------------------------------------------

-- look_for is "ml" (where it's implemented) or "mli" (where it's declared,
-- which for library functions is the signature with its documentation).
function M.locate(look_for)
	local bufnr = vim.api.nvim_get_current_buf()

	run(bufnr, "locate", { "-position", cursor_position(), "-look-for", look_for }, function(loc)
		if type(loc) ~= "table" or not loc.pos then
			return vim.notify("merlin: " .. tostring(loc))
		end
		-- Remember where we came from, so <C-o> jumps back.
		vim.cmd("normal! m'")
		if loc.file and loc.file ~= vim.api.nvim_buf_get_name(bufnr) then
			vim.cmd.edit(vim.fn.fnameescape(loc.file))
		end
		vim.api.nvim_win_set_cursor(0, { loc.pos.line, loc.pos.col })
	end)
end

-- Search by type -----------------------------------------------------------

-- Finds functions by type, e.g. `string list -> _` or `'a list -> int`.
-- `_` matches anything. Results are fuzzy, best matches first, and go into
-- the quickfix list; standard library entries jump to their .mli signature.
function M.search(query)
	local bufnr = vim.api.nvim_get_current_buf()
	if not available(bufnr) then
		return vim.notify("merlin: run :MerlinSearch from an OCaml file in the project", vim.log.levels.WARN)
	end

	local args = { "-position", cursor_position(), "-query", query, "-limit", "100" }
	run(bufnr, "search-by-type", args, function(results)
		-- Merlin gives library files by base name only (e.g. "list.mli"); the
		-- standard library's ones live in `ocamlc -where`.
		local stdlib = vim.trim(vim.fn.system({ "ocamlc", "-where" }))

		local items = {}
		for _, r in ipairs(results) do
			local item = { text = r.name .. " : " .. (r.type:gsub("\n%s*", " ")) }
			local path = type(r.file) == "string" and vim.fs.joinpath(stdlib, r.file)
			if path and vim.uv.fs_stat(path) then
				item.filename = path
				item.lnum = r.start.line
				item.col = r.start.col + 1
			end
			table.insert(items, item)
		end

		if #items == 0 then
			return vim.notify("merlin: nothing matches " .. query)
		end
		vim.fn.setqflist({}, " ", { title = "MerlinSearch " .. query, items = items })
		vim.cmd("botright copen")
	end)
end

-- Diagnostics --------------------------------------------------------------

local latest_request = {}

function M.check(bufnr)
	if not vim.api.nvim_buf_is_valid(bufnr) or not available(bufnr) then
		return
	end

	-- Requests can finish out of order; only the newest one gets to publish.
	local id = (latest_request[bufnr] or 0) + 1
	latest_request[bufnr] = id

	run(bufnr, "errors", {}, function(errors)
		if latest_request[bufnr] ~= id or not vim.api.nvim_buf_is_valid(bufnr) then
			return
		end

		local last_line = vim.api.nvim_buf_line_count(bufnr) - 1
		local function line(l)
			return math.min(math.max(l - 1, 0), last_line)
		end

		local diagnostics = {}
		for _, e in ipairs(errors) do
			local d = {
				message = e.message,
				source = "merlin",
				severity = e.type == "warning" and vim.diagnostic.severity.WARN or vim.diagnostic.severity.ERROR,
				lnum = 0,
				col = 0,
			}
			-- Some errors (e.g. "No config found ... Try calling 'dune build'")
			-- have no position; they stay on the first line.
			if e.start and e["end"] then
				d.lnum = line(e.start.line)
				d.col = math.max(e.start.col, 0)
				d.end_lnum = line(e["end"].line)
				d.end_col = math.max(e["end"].col, 0)
			end
			table.insert(diagnostics, d)
		end
		vim.diagnostic.set(ns, bufnr, diagnostics)
	end, function() end)
end

local timers = {}

-- Re-check shortly after edits stop, instead of on every keystroke.
local function check_soon(bufnr)
	local timer = timers[bufnr]
	if not timer then
		timer = vim.uv.new_timer()
		timers[bufnr] = timer
	end
	timer:stop()
	timer:start(300, 0, function()
		vim.schedule(function()
			M.check(bufnr)
		end)
	end)
end

-- Completion (nvim-cmp source) ---------------------------------------------

local source = {}

function source.new()
	return setmetatable({}, { __index = source })
end

function source:get_debug_name()
	return "merlin"
end

function source:is_available()
	return available(vim.api.nvim_get_current_buf())
end

function source:get_trigger_characters()
	return { "." }
end

-- OCaml identifiers may contain ' (e.g. x').
function source:get_keyword_pattern()
	return [[\h[[:alnum:]_']*]]
end

function source:complete(params, callback)
	local bufnr = vim.api.nvim_get_current_buf()
	-- The whole dotted path before the cursor, e.g. "List.fil", so Merlin
	-- knows which module to complete in.
	local prefix = params.context.cursor_before_line:match("[%w_'.]*$") or ""

	local cmp = require("cmp")
	local kind = cmp.lsp.CompletionItemKind
	local kinds = {
		Value = kind.Value,
		Constructor = kind.EnumMember,
		Variant = kind.EnumMember,
		Label = kind.Field,
		Module = kind.Module,
		Signature = kind.Interface,
		Type = kind.TypeParameter,
		Method = kind.Method,
		["#"] = kind.Method,
		Exn = kind.Constructor,
		Class = kind.Class,
	}

	run(bufnr, "complete-prefix", { "-position", cursor_position(), "-prefix", prefix, "-doc", "y" }, function(value)
		local items = {}
		for _, e in ipairs(value.entries or {}) do
			local item_kind = kinds[e.kind]
			-- Values that take arguments read better as functions.
			if e.kind == "Value" and e.desc:find("->") then
				item_kind = kind.Function
			end
			local doc = "```ocaml\n" .. e.desc .. "\n```"
			if e.info and e.info ~= "" then
				doc = doc .. "\n\n" .. table.concat(doc_lines(e.info), "\n")
			end
			table.insert(items, {
				label = e.name,
				kind = item_kind,
				detail = e.desc,
				documentation = { kind = "markdown", value = doc },
				deprecated = e.deprecated,
			})
		end
		callback({ items = items, isIncomplete = true })
	end, function()
		callback({ items = {}, isIncomplete = true })
	end)
end

-- Pipe completion ------------------------------------------------------------

-- <leader>lp on a value: look up its type, then pop up the functions that
-- take that type (via search-by-type). Picking one appends ` |> Function`
-- right after the value. This works when the value is the function's last
-- argument, e.g. `sep |> String.concat ", "` won't, `lines |> List.length` will.

-- What the pipe completion is for; set just before the popup opens and
-- cleared when leaving insert mode. The source is only ever used through
-- the one-off config in M.pipe, so it is never asked otherwise.
local pipe_request = nil

local pipe_source = {}

function pipe_source.new()
	return setmetatable({}, { __index = pipe_source })
end

function pipe_source:get_debug_name()
	return "merlin_pipe"
end

function pipe_source:is_available()
	return pipe_request ~= nil
end

-- Nothing before the cursor counts as typed text; otherwise cmp would filter
-- the entries by the value's name (e.g. "lines") and hide them all.
function pipe_source:get_keyword_pattern()
	return [[\%(\)]]
end

function pipe_source:complete(params, callback)
	local request = pipe_request
	if not request then
		return callback({ items = {} })
	end

	local query = request.type .. " -> _"
	local args = { "-position", request.position, "-query", query, "-limit", "60", "-with-doc", "true" }
	-- Insert exactly at the cursor, replacing nothing (the value stays).
	local at = { line = params.context.cursor.line, character = params.context.cursor.character }
	local cmp = require("cmp")

	run(request.bufnr, "search-by-type", args, function(results)
		local items = {}
		local seen = {}
		for _, r in ipairs(results) do
			local key = r.name .. " : " .. r.type
			-- Skip compiler internals (never what you want here) and repeats.
			if not r.name:match("^Camlinternal") and not seen[key] then
				seen[key] = true
				local doc = "```ocaml\n" .. r.type .. "\n```"
				if type(r.doc) == "string" and r.doc ~= "" then
					doc = doc .. "\n\n" .. table.concat(doc_lines(r.doc), "\n")
				end
				table.insert(items, {
					label = r.name,
					kind = cmp.lsp.CompletionItemKind.Function,
					detail = r.type,
					documentation = { kind = "markdown", value = doc },
					-- Keep Merlin's ranking (best match first).
					sortText = string.format("%04d", #items),
					textEdit = { newText = " |> " .. r.name, range = { start = at, ["end"] = at } },
					-- What cmp previews in the buffer while moving through the
					-- list; by default it would trim the leading space.
					word = " |> " .. r.name,
				})
			end
		end
		if #items == 0 then
			vim.notify("merlin: no functions take " .. request.type)
		end
		callback({ items = items })
	end, function(message)
		vim.notify("merlin: " .. message, vim.log.levels.WARN)
		callback({ items = {} })
	end)
end

function M.pipe()
	local ok, cmp = pcall(require, "cmp")
	if not ok then
		return vim.notify("merlin: pipe completion needs nvim-cmp", vim.log.levels.WARN)
	end

	local bufnr = vim.api.nvim_get_current_buf()
	local position = cursor_position()

	run(bufnr, "type-enclosing", { "-position", position }, function(enclosings)
		-- The innermost expression around the cursor, e.g. the identifier.
		local value = enclosings[1]
		if not value or type(value.type) ~= "string" then
			return vim.notify("merlin: no value here")
		end

		pipe_request = {
			bufnr = bufnr,
			position = position,
			type = (value.type:gsub("%s+", " ")),
		}

		-- Put the cursor right after the value, in insert mode, then open the
		-- popup with only the pipe source.
		local row, col = value["end"].line, value["end"].col
		vim.api.nvim_create_autocmd("InsertEnter", {
			buffer = bufnr,
			once = true,
			callback = function()
				vim.schedule(function()
					cmp.complete({
						config = {
							sources = { { name = "merlin_pipe" } },
							-- Keep Merlin's ranking instead of e.g. shortest name first.
							sorting = { comparators = { cmp.config.compare.order } },
						},
					})
				end)
			end,
		})
		vim.api.nvim_create_autocmd("InsertLeave", {
			buffer = bufnr,
			once = true,
			callback = function()
				pipe_request = nil
			end,
		})
		local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1] or ""
		if col >= #line then
			vim.api.nvim_win_set_cursor(0, { row, #line })
			vim.cmd("startinsert!")
		else
			vim.api.nvim_win_set_cursor(0, { row, col })
			vim.cmd("startinsert")
		end
	end)
end

-- Setup --------------------------------------------------------------------

function M.setup()
	-- Neovim's built-in OCaml ftplugin maps <LocalLeader>t/c/C/s/S in OCaml
	-- buffers. maplocalleader is Space here, so those would shadow global
	-- <leader> mappings (e.g. <leader>t for Trouble). Its <LocalLeader>t type
	-- lookup needs .annot files anyway; K above replaces it.
	vim.g.no_ocaml_maps = 1

	local ok, cmp = pcall(require, "cmp")
	if ok then
		cmp.register_source("merlin", source.new())
		cmp.register_source("merlin_pipe", pipe_source.new())
	end

	vim.api.nvim_create_user_command("MerlinSearch", function(opts)
		M.search(opts.args)
	end, { nargs = "+", desc = "Search functions by type, e.g. :MerlinSearch string list -> _" })

	local group = vim.api.nvim_create_augroup("OcamlMerlin", { clear = true })

	vim.api.nvim_create_autocmd("FileType", {
		group = group,
		pattern = { "ocaml", "ocamlinterface" },
		callback = function(args)
			local bufnr = args.buf
			if vim.fn.executable("ocamlmerlin") ~= 1 then
				return
			end

			local function map(lhs, rhs, desc)
				vim.keymap.set("n", lhs, rhs, { buffer = bufnr, desc = desc })
			end
			map("K", M.hover, "Merlin type and documentation")
			map("<leader>lh", M.hover, "Merlin type and documentation")
			map("<leader>ld", function()
				M.locate("ml")
			end, "Merlin go to definition")
			map("<leader>lD", function()
				M.locate("mli")
			end, "Merlin go to declaration (.mli)")
			map("<leader>lp", M.pipe, "Merlin: pipe value into a function that takes its type")

			vim.api.nvim_create_autocmd({ "BufEnter", "BufWritePost", "InsertLeave", "TextChanged" }, {
				group = group,
				buffer = bufnr,
				callback = function()
					check_soon(bufnr)
				end,
			})
			vim.api.nvim_create_autocmd("BufWipeout", {
				group = group,
				buffer = bufnr,
				callback = function()
					if timers[bufnr] then
						timers[bufnr]:close()
						timers[bufnr] = nil
					end
					latest_request[bufnr] = nil
				end,
			})

			M.check(bufnr)
		end,
	})
end

return M
