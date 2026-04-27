--[[
stash.lua
Stash clipboard plugin for Micro Editor

Stash is a plugin that allows you to build a more extensive clipboard that can contain frequently used functions, strings, text fragments, etc.
It is characterized by simplicity of operation, modernity and reliability.

To learn more about how the script works, use `h>` on the command bar in the editor.
]]--

VERSION = "1.0.0"

local config = import("micro/config")
local buffer = import("micro/buffer")
local micro = import("micro")

local HOME = os.getenv("HOME") or "."
local ROOT_DIR = HOME .. "/.cache/micro/stash-plugin"
local SNIP_DIR = ROOT_DIR .. "/snippets"
local EDIT_DIR = ROOT_DIR .. "/editing"

local function trim(s)
	s = tostring(s or "")
	s = s:gsub("^%s+", "")
	s = s:gsub("%s+$", "")
	return s
end

local function shellQuote(s)
	return "'" .. tostring(s):gsub("'", "'\"'\"'") .. "'"
end

local function pathJoin(a, b)
	a = tostring(a or "")
	b = tostring(b or "")
	a = a:gsub("/+$", "")
	b = b:gsub("^/", "")
	return a .. "/" .. b
end

local function ensureDir(path)
	os.execute("mkdir -p -- " .. shellQuote(path))
end

local function ensureStorage()
	ensureDir(SNIP_DIR)
	ensureDir(EDIT_DIR)
end

local function normalizeName(name)
	name = trim(name)
	name = name:gsub("[\r\n\t]", " ")
	name = name:gsub("[\\/]+", "_")
	name = name:gsub("%z", "")
	name = trim(name)
	if name == "" then
		return nil
	end
	return name
end

local function snippetPath(name)
	local n = normalizeName(name)
	if not n then
		return nil
	end
	return pathJoin(SNIP_DIR, n .. ".txt")
end

local function editPath(name)
	local n = normalizeName(name)
	if not n then
		return nil
	end
	return pathJoin(EDIT_DIR, n .. ".txt")
end

local function readFile(path)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local data = f:read("*a")
	f:close()
	return data or ""
end

local function writeFile(path, data)
	local f, err = io.open(path, "wb")
	if not f then
		return nil, err
	end
	local ok, werr = f:write(data or "")
	f:close()
	if not ok then
		return nil, werr
	end
	return true
end

local function removeFile(path)
	os.remove(path)
end

local function copyFile(src, dst)
	local data = readFile(src)
	if data == nil then
		return nil, "missing source"
	end
	return writeFile(dst, data)
end

local function listTxtFiles(dir)
	local cmd = "find " .. shellQuote(dir) .. " -maxdepth 1 -type f -name '*.txt' 2>/dev/null | sort"
	local p = io.popen(cmd, "r")
	if not p then
		return {}
	end

	local out = {}
	for line in p:lines() do
		local base = line:match("([^/]+)%.txt$")
		if base and base ~= "" then
			out[#out + 1] = base
		end
	end
	p:close()
	table.sort(out)
	return out
end

local function splitLines(text)
	text = tostring(text or "")
	local lines = {}
	if text == "" then
		lines[1] = ""
		return lines
	end

	local start = 1
	while true do
		local s, e = text:find("\n", start, true)
		if not s then
			lines[#lines + 1] = text:sub(start)
			break
		end
		lines[#lines + 1] = text:sub(start, s - 1)
		start = e + 1
	end
	return lines
end

local function countLines(text)
	local n = 1
	for _ in tostring(text or ""):gmatch("\n") do
		n = n + 1
	end
	return n
end

local function previewText(text, maxLines, maxChars)
	text = tostring(text or "")
	maxLines = maxLines or 3
	maxChars = maxChars or 180

	local lines = splitLines(text)
	local out = {}

	for i = 1, math.min(#lines, maxLines) do
		local line = lines[i]
		if line == "" then
			line = "∅"
		end
		if #line > maxChars then
			line = line:sub(1, maxChars - 1) .. "…"
		end
		out[#out + 1] = "    " .. line
	end

	if #lines > maxLines then
		out[#out + 1] = "    …"
	end

	return table.concat(out, "\n")
end

local function getSelectionOrLine(bp)
	local c = bp.Cursor
	if c:HasSelection() then
		local a = c.CurSelection[1]
		local b = c.CurSelection[2]
		if a.Y > b.Y or (a.Y == b.Y and a.X > b.X) then
			a, b = b, a
		end
		return a, b, true
	end

	local y = c.Loc.Y
	local line = bp.Buf:Line(y) or ""
	return buffer.Loc(0, y), buffer.Loc(#line, y), false
end

local function getText(bp, a, b)
	if a.Y == b.Y then
		local line = bp.Buf:Line(a.Y) or ""
		return line:sub(a.X + 1, b.X)
	end

	local out = {}
	out[#out + 1] = (bp.Buf:Line(a.Y) or ""):sub(a.X + 1)
	for y = a.Y + 1, b.Y - 1 do
		out[#out + 1] = bp.Buf:Line(y) or ""
	end
	out[#out + 1] = (bp.Buf:Line(b.Y) or ""):sub(1, b.X)
	return table.concat(out, "\n")
end

local function setBufferReadOnly(buf)
	pcall(function()
		buf:SetOptionNative("readonly", true)
	end)
	pcall(function()
		buf:SetOptionNative("modifiable", false)
	end)
end

local function openSplit(bp, buf)
	if bp.HSplitBuf then
		bp:HSplitBuf(buf)
		return
	end
	if bp.VSplitBuf then
		bp:VSplitBuf(buf)
		return
	end
	micro.InfoBar():Error("Split API not available in this Micro build.")
end

local function makeDisplayBuffer(title, text)
	local buf = buffer.NewBuffer(text or "", title or "stash")
	setBufferReadOnly(buf)
	return buf
end

local function filesDiffer(aPath, bPath)
	local a = readFile(aPath)
	local b = readFile(bPath)
	if a == nil then
		return false
	end
	if b == nil then
		return true
	end
	return a ~= b
end

local function syncEditedSnippet(name)
	local base = snippetPath(name)
	local edit = editPath(name)
	if not base or not edit then
		return
	end
	if readFile(edit) == nil then
		return
	end
	if filesDiffer(edit, base) then
		copyFile(edit, base)
	end
end

local function syncAllEdits()
	for _, baseName in ipairs(listTxtFiles(EDIT_DIR)) do
		syncEditedSnippet(baseName)
	end
end

local function snippetExists(name)
	local path = snippetPath(name)
	if not path then
		return false
	end
	local f = io.open(path, "rb")
	if f then
		f:close()
		return true
	end
	return false
end

local function saveSnippet(name, text, allowOverwrite)
	ensureStorage()
	local n = normalizeName(name)
	if not n then
		return nil, "Invalid snippet name."
	end

	text = tostring(text or "")
	if trim(text) == "" then
		return nil, "Snippet cannot be empty."
	end

	local base = snippetPath(n)
	local edit = editPath(n)

	if (not allowOverwrite) and snippetExists(n) then
		return nil, "Snippet already exists: " .. n .. " (use e> name or r> name first)."
	end

	local ok, err = writeFile(base, text)
	if not ok then
		return nil, err or "Write failed."
	end
	pcall(function()
		writeFile(edit, text)
	end)
	return true
end

local function removeSnippet(name)
	local n = normalizeName(name)
	if not n then
		return nil, "Invalid snippet name."
	end
	removeFile(snippetPath(n))
	removeFile(editPath(n))
	return true
end

local function readArgName(args)
	local out = {}
	for i = 1, #args do
		if args[i] ~= nil then
			out[#out + 1] = tostring(args[i])
		end
	end
	return trim(table.concat(out, " "))
end

local function openHelpBuffer(bp)
	local lines = {
		"# Stash plugin for Micro",
		"Author: Kamil BuriXon Burek",
		"Version: " .. VERSION,
		"",
		"## What this plugin stores",
		"",
		"Stash saves text snippets on disk in cache directory ($HOME/.cache/micro/).",
		"Each snippet has two copies:",
		"- the base snippet in `snippets/`, which is the version used by `p>`",
		"- the editable working copy in `editing/`, which is opened by `e>`",
		"",
		"## Commands",
		"",
		"### `s> name`",
		"Save the current selection into a new snippet.",
		"If nothing is selected, the whole current line is saved.",
		"The snippet must not be empty and the name must not already exist.",
		"",
		"### `p> name`",
		"Paste an existing snippet into the buffer.",
		"If text is selected, the selection is replaced.",
		"If there is no selection, the snippet is inserted at the cursor position.",
		"This command refuses missing names and never creates a new snippet.",
		"",
		"### `e> name`",
		"Open the editable working copy for a snippet.",
		"You can edit non-existent snippets - they will then be created.",
		"Edit it, save it in Micro, then `p> name` will use the updated contents.",
		"",
		"### `r> name`",
		"Remove one snippet from both storage locations.",
		"",
		"### `l>`",
		"Show only the list of saved snippets.",
		"No help text is shown there.",
		"",
		"### `h>`",
		"Show this help screen.",
		"",
		"## Notes",
		"",
		"- Snippet names may contain spaces.",
		"- Existing snippets cannot be overwritten with `s>`.",
		"- The list view includes a short note telling you to use `e> name` to edit.",
		"- The editable copy is synchronized back to the base snippet by content, not by timestamp.",
	}
	local buf = makeDisplayBuffer("stash-help.md", table.concat(lines, "\n"))
	openSplit(bp, buf)
end

local function openListBuffer(bp, filter)
	syncAllEdits()

	local wanted = normalizeName(filter or "")
	local lines = {}

	lines[#lines + 1] = "# Stash list"
	lines[#lines + 1] = "# This is only a list. To edit a snippet use: `e> name`"
	lines[#lines + 1] = ""
	lines[#lines + 1] = "Snippets:"
	lines[#lines + 1] = ""

	if wanted and wanted ~= "" then
		local exactPath = snippetPath(wanted)
		local exactText = exactPath and readFile(exactPath) or nil
		if exactText then
			lines[#lines + 1] = "  " .. wanted
			lines[#lines + 1] = ""
			lines[#lines + 1] = "Base: " .. exactPath
			lines[#lines + 1] = "Edit: " .. editPath(wanted)
			lines[#lines + 1] = ""
			lines[#lines + 1] = exactText
		else
			lines[#lines + 1] = "  No snippet named: " .. wanted
		end
	else
		local names = listTxtFiles(SNIP_DIR)
		if #names == 0 then
			lines[#lines + 1] = "  No snippets saved yet."
		else
			for _, name in ipairs(names) do
				local base = snippetPath(name)
				local edit = editPath(name)
				local text = readFile(base) or ""
				local bytes = #text
				local lcount = countLines(text)
				local edited = false
				if readFile(edit) and filesDiffer(edit, base) then
					edited = true
				end

				lines[#lines + 1] = string.format("  %s%s  [%d lines, %d bytes]%s", name, edited and " *" or "", lcount, bytes, edited and "  edited copy differs" or "")
				lines[#lines + 1] = previewText(text, 3, 120)
				lines[#lines + 1] = ""
			end
		end
	end

	local buf = makeDisplayBuffer("stash-list.txt", table.concat(lines, "\n"))
	openSplit(bp, buf)
end

local function openEditBuffer(bp, name)
	ensureStorage()
	local n = normalizeName(name)
	if not n then
		micro.InfoBar():Error("Invalid snippet name.")
		return
	end

	local base = snippetPath(n)
	local edit = editPath(n)

	if readFile(base) then
		copyFile(base, edit)
	else
		writeFile(edit, "")
	end

	local buf, err = buffer.NewBufferFromFile(edit)
	if not buf then
		micro.InfoBar():Error("Could not open edit buffer.")
		if err then
			micro.InfoBar():Error(tostring(err))
		end
		return
	end

	openSplit(bp, buf)
end

local function pasteSnippet(bp, name)
	ensureStorage()
	local n = normalizeName(name)
	if not n then
		micro.InfoBar():Error("Invalid snippet name.")
		return
	end

	syncEditedSnippet(n)

	local text = readFile(snippetPath(n))
	if text == nil then
		micro.InfoBar():Error("Snippet not found: " .. n)
		return
	end

	local a, b, hasSel = getSelectionOrLine(bp)
	if hasSel then
		bp.Buf:Replace(a, b, text)
	else
		bp.Buf:Insert(a, text)
	end
end

local function saveCurrent(bp, name)
	local a, b = getSelectionOrLine(bp)
	local text = getText(bp, a, b)
	if trim(text) == "" then
		micro.InfoBar():Error("Nothing to save. Select some text or keep the current line non-empty.")
		return
	end

	local ok, err = saveSnippet(name, text, false)
	if not ok then
		micro.InfoBar():Error(err or "Could not save snippet.")
		return
	end

	micro.InfoBar():Message("Saved snippet: " .. normalizeName(name))
end

local function removeOne(bp, args)
	local name = readArgName(args)
	if name == "" then
		micro.InfoBar():Error("Usage: r> name")
		return
	end

	local ok, err = removeSnippet(name)
	if not ok then
		micro.InfoBar():Error(err or "Could not remove snippet.")
		return
	end

	micro.InfoBar():Message("Removed snippet: " .. normalizeName(name))
end

function sgt(bp, args)
	ensureStorage()
	local name = readArgName(args)
	if name == "" then
		micro.InfoBar():Error("Usage: s> name")
		return
	end
	saveCurrent(bp, name)
end

function pgt(bp, args)
	ensureStorage()
	local name = readArgName(args)
	if name == "" then
		micro.InfoBar():Error("Usage: p> name")
		return
	end
	pasteSnippet(bp, name)
end

function lgt(bp, args)
	ensureStorage()
	openListBuffer(bp, "")
end

function egt(bp, args)
	ensureStorage()
	local name = readArgName(args)
	if name == "" then
		micro.InfoBar():Error("Usage: e> name")
		return
	end
	openEditBuffer(bp, name)
end

function rgt(bp, args)
	ensureStorage()
	removeOne(bp, args)
end

function hgt(bp, args)
	ensureStorage()
	openHelpBuffer(bp)
end

function init()
	ensureStorage()
	config.MakeCommand("s>", sgt, config.NoComplete)
	config.MakeCommand("p>", pgt, config.NoComplete)
	config.MakeCommand("l>", lgt, config.NoComplete)
	config.MakeCommand("e>", egt, config.NoComplete)
	config.MakeCommand("r>", rgt, config.NoComplete)
	config.MakeCommand("h>", hgt, config.NoComplete)
end
