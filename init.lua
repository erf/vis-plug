-- vis.events and the rest of the Lua API come from the 'vis' module, which a
-- visrc should require first
if not vis.events then
	error("vis-plug: add require('vis') at the top of your visrc")
end

local M = {}

-- the required plugins are stored here
M.plugins = {}

-- the plugins configurations set in visrc.lua
local plugins_conf = {}

-- the dir where we store plugins on disk
local plugins_path = nil

-- we store commands in a list of tables {name, func, desc}
local command_list = {}

-- problems found on init (load errors, name conflicts), reported on INIT
local init_errors = {}

-- the dir this file was loaded from, used by plug-upgrade and plug-purge
local vis_plug_dir = debug.getinfo(1, 'S').source:match('^@(.*)/[^/]*$')

-- add a searcher to find plugins by filename, not module path
table.insert(package.searchers, function(name)
	local file, err = package.searchpath(name, package.path, '', '') -- don't replace . with /
	if not file then
		return err
	end
	local loader, load_err = loadfile(file)
	if not loader then
		return load_err
	end
	return loader, file
end)

-- set custom path and add it first to package.path for require
M.path = function(path)
	plugins_path = path
	package.path = path .. '/?.lua;' .. path .. '/?/init.lua;' .. package.path
end

-- e.g. /Users/some-user/.cache/vis-plug
local get_plugins_path = function()
	local VIS_PLUG_HOME = os.getenv('VIS_PLUG_HOME')
	if VIS_PLUG_HOME then
		return VIS_PLUG_HOME
	end
	local cache = os.getenv('XDG_CACHE_HOME') or (os.getenv('HOME') .. '/.cache')
	return cache .. '/vis-plug'
end

-- set default install path for plugins
M.path(get_plugins_path())

-- quote a string for safe use as a single shell argument
local sh_quote = function(str)
	return "'" .. str:gsub("'", "'\\''") .. "'"
end

-- execute a command and return result string
-- git must never prompt for credentials: the prompt goes to the terminal vis is
-- drawing and would hang vis, so fail right away instead
local execute = function(command)
	local file = io.popen('export GIT_TERMINAL_PROMPT=0\n' .. command)
	if not file then
		return nil
	end
	local result = file:read("*a")
	result = result:gsub('(.-)%s*$', '%1') -- strip trailing spaces
	local success, message, code = file:close()
	return result, success, message, code
end

-- run shell commands in parallel, wait for all to finish and return the output
local run_parallel = function(commands)
	local jobs = {}
	for _, command in ipairs(commands) do
		table.insert(jobs, '(\n' .. command .. '\n) &')
	end
	table.insert(jobs, 'wait')
	return execute(table.concat(jobs, '\n'))
end

-- check if file exists
local file_exists = function(path)
	local file = io.open(path)
	if not file then
		return false
	end
	file:close()
	return true
end

-- format rows (lists of strings) as aligned columns, indented by two spaces
-- returns a list of lines
local format_lines = function(rows)
	local widths = {}
	for _, row in ipairs(rows) do
		for i, cell in ipairs(row) do
			widths[i] = math.max(widths[i] or 0, #cell)
		end
	end
	local lines = {}
	for _, row in ipairs(rows) do
		local cells = {}
		for i, cell in ipairs(row) do
			cells[i] = cell .. string.rep(' ', widths[i] - #cell)
		end
		local line = '  ' .. table.concat(cells, '  ')
		table.insert(lines, (line:gsub('%s+$', '')))
	end
	return lines
end

-- format sections {title, rows} as 'Title (count)' followed by the rows; columns
-- line up across sections, sections are separated by a blank line and empty
-- sections are skipped. Optional row.details goes under the row and leaves a
-- blank line before the next row.
local format_sections = function(sections)
	local all = {}
	for _, section in ipairs(sections) do
		for _, row in ipairs(section[2]) do
			table.insert(all, row)
		end
	end
	local lines = format_lines(all)
	local out, i = {}, 0
	for _, section in ipairs(sections) do
		local title, rows = section[1], section[2]
		if #rows > 0 then
			if #out > 0 then
				table.insert(out, '')
			end
			table.insert(out, title .. ' (' .. #rows .. ')')
			for index, row in ipairs(rows) do
				i = i + 1
				table.insert(out, lines[i])
				if row.details then
					table.insert(out, '    ' .. row.details:gsub('\n', '\n    '))
					if index < #rows then
						table.insert(out, '')
					end
				end
			end
		end
	end
	return table.concat(out, '\n')
end

-- show text in the message window, followed by a blank line to separate it
-- from later output (single line results use vis:info instead)
local show = function(text)
	vis:message(text .. '\n')
end

-- e.g. '1 plugin', '2 plugins'
local plural = function(count, word)
	return count .. ' ' .. word .. (count == 1 and '' or 's')
end

-- get plugin name from repo url
-- E.g. https://github.com/erf/{vis-highlight}.git -> vis-highlight
local get_name_from_url = function(url)
	return url:gsub('/+$', ''):gsub('%.git$', ''):match('([^/:]+)$')
end

-- separate folders in $VIS_PLUG_HOME/{plugins|themes}
local get_folder = function(theme)
	if theme then
		return '/themes'
	else
		return '/plugins'
	end
end

-- E.g. '~/$VIS_PLUG_HOME/plugins/'
local get_base_path = function(theme)
	return plugins_path .. get_folder(theme)
end

-- get path to file
local get_file_path = function(plug)
	return plug.path .. '/' .. plug.file .. '.lua'
end

-- '{http[s]://github.com}/erf/vis-cursors.git'
local is_github_url = function(url)
	return url:find('^http[s]?://github.com.+') ~= nil
end

-- return true if has the protocol part of the url
-- '{https://}github.com/erf/vis-cursors.git'
local is_host_url = function(url)
	return url:find('^.+://') ~= nil
end

-- return true if has a host but no protocol
-- '{github.com/}erf/vis-cursors.git'
local is_no_host_url = function(url)
	return url:find('^%w+%.%w+[^/]') ~= nil
end

-- [user@]server:project.git
local is_short_ssh_url = function(url)
	return url:find('^.+@.+:.+')
end

-- remove protocol from url to make it shorter for output
local get_short_url = function(url)
	if is_github_url(url) then
		return url:match('^.+://.-/(.*)')
	elseif is_host_url(url) then
		return url:match('^.+://(.*)')
	elseif is_short_ssh_url(url) then
		return url -- TODO shorten?
	else
		return url
	end
end

-- given a github short hand url, return the full url
-- E.g. 'erf/vis-cursors' -> 'https://github.com/erf/vis-cursors.git'
local get_full_url = function(url)
	if is_host_url(url) then
		return url
	elseif is_no_host_url(url) then
		return 'https://' .. url
	elseif is_short_ssh_url(url) then
		return url
	else
		return 'https://github.com/' .. url
	end
end

-- find the plug in conf by name (e.g. vis-cursors) or url (e.g. erf/vis-cursors)
local get_plug_by_name = function(name)
	if name == nil then
		return nil
	end
	for _, plug in ipairs(plugins_conf) do
		if plug.name == name or get_short_url(plug.url) == name or plug.url == name then
			return plug
		end
	end
end

-- iterate the plugins conf and call an operation per plugin
local for_each_plugin = function(func, args)
	for _, plug in ipairs(plugins_conf) do
		func(plug, args)
	end
end

-- prepare the plug configuration
local plug_init = function(plug, args)
	-- theme = 'gruvbox' is short for theme = true, file = 'gruvbox'
	if type(plug.theme) == 'string' then
		plug.file = plug.theme
		plug.theme = true
	end
	plug.file = plug.file or ''
	plug.url = get_full_url(plug.url or plug[1])
	plug.name = get_name_from_url(plug.url)
	plug.path = get_base_path(plug.theme) .. '/' .. plug.name
end

local git_cmd = function(plug)
	return 'git -C ' .. sh_quote(plug.path)
end

-- shell command to shallow clone a plugin, checking out its ref if given
-- branches and tags are cloned shallow, commits fall back to a full clone,
-- as do repos on servers that don't support shallow clones
local clone_command = function(plug)
	local url, path = sh_quote(plug.url), sh_quote(plug.path)
	local full = 'git clone --quiet --recurse-submodules'
	local shallow = full .. ' --depth 1 --shallow-submodules'
	if not plug.ref then
		return string.format('%s %s %s 2>/dev/null || %s %s %s 2>/dev/null',
			shallow, url, path, full, url, path)
	end
	local ref = sh_quote(plug.ref)
	return string.format('%s --branch %s %s %s 2>/dev/null || ' ..
		'{ %s %s %s 2>/dev/null && %s checkout --quiet %s 2>/dev/null; }',
		shallow, ref, url, path, full, url, path, git_cmd(plug), ref)
end

-- shell command to checkout a specific commit, branch or tag
-- if the ref is not found locally (e.g. shallow clone), fetch everything and retry
local checkout_command = function(plug)
	local git, ref = git_cmd(plug), sh_quote(plug.ref)
	return string.format('%s checkout --quiet %s 2>/dev/null || { ' ..
		'%s remote set-branches origin "*" 2>/dev/null; ' ..
		'%s fetch --quiet --tags --unshallow 2>/dev/null || %s fetch --quiet --tags 2>/dev/null; ' ..
		'%s checkout --quiet %s 2>/dev/null; }',
		git, ref, git, git, git, git, ref)
end

-- checkout specific commit, branch or tag, return true on success
local checkout = function(plug)
	if not plug.ref then
		return true
	end
	local _, success = execute(checkout_command(plug))
	return success
end

-- run a shell command (made by make_command) for each installed plugin in
-- parallel, return a table of {plug = output}; commands should print one line
local run_for_installed = function(make_command)
	local commands = {}
	for i, plug in ipairs(plugins_conf) do
		if not plug.conflict and file_exists(plug.path) then
			table.insert(commands, string.format('out=$(\n%s\n)\necho %d":$out"', make_command(plug), i))
		end
	end
	local results = {}
	if #commands == 0 then
		return results
	end
	for line in (run_parallel(commands) or ''):gmatch('[^\n]+') do
		local i, out = line:match('^(%d+):(.*)$')
		local plug = plugins_conf[tonumber(i or '')]
		if plug then
			results[plug] = out
		end
	end
	return results
end

-- describe the checked out version: the branch, or the tag or commit when pinned
local version_command = function(plug)
	local git = git_cmd(plug)
	return string.format('if %s symbolic-ref -q HEAD >/dev/null; then %s symbolic-ref --short HEAD; ' ..
		'else echo "$(%s describe --tags --exact-match 2>/dev/null || %s rev-parse --short HEAD) (pinned)"; fi',
		git, git, git, git)
end

local plug_require = function(plug, args)
	if plug.conflict or not file_exists(plug.path) then
		return
	end
	-- themes are set on INIT, check that the theme file exists
	if plug.theme then
		if plug.file == '' then
			table.insert(init_errors, 'theme ' .. plug.name .. " has no file, set theme = '{file}'")
		elseif not file_exists(get_file_path(plug)) then
			table.insert(init_errors, 'theme file not found: ' .. plug.name .. '/' .. plug.file .. '.lua')
		end
		return
	end
	local name = 'plugins/' .. plug.name
	if plug.file ~= '' then
		name = name .. '/' .. plug.file
	end
	local ok, plugin = pcall(require, name)
	if not ok then
		table.insert(init_errors, 'failed to load ' .. plug.name .. ': ' .. tostring(plugin))
		return
	end
	if plug.alias then
		M.plugins[plug.alias] = plugin
	end
end

-- plugins with the same name would share a folder, so only the first is used
-- and later ones are marked as conflicts and skipped
local check_name_conflicts = function()
	local seen = {}
	for _, plug in ipairs(plugins_conf) do
		local other = seen[plug.path]
		if other then
			plug.conflict = true
			table.insert(init_errors, string.format('%s and %s have the same name (%s), using the first',
				get_short_url(other.url), get_short_url(plug.url), plug.name))
		else
			seen[plug.path] = plug
		end
	end
end

local install_plugins = function(silent)
	-- clone missing plugins, checkout ref of installed plugins
	local clones, queued, checkouts = {}, {}, {}
	for _, plug in ipairs(plugins_conf) do
		local installed = file_exists(plug.path)
		if not plug.conflict and not installed then
			table.insert(clones, clone_command(plug))
			table.insert(queued, plug)
		elseif not plug.conflict and plug.ref then
			table.insert(checkouts, checkout_command(plug))
		end
	end

	if #checkouts > 0 then
		run_parallel(checkouts)
	end

	if #clones == 0 then
		if not silent then
			vis:info('Nothing to install')
		end
		return
	end

	vis:info('Installing ' .. plural(#clones, 'plugin') .. '..')
	vis:redraw()
	-- create the plugins and themes folders, only when we have something to clone
	os.execute('mkdir -p ' .. sh_quote(get_base_path(false)) .. ' ' .. sh_quote(get_base_path(true)))
	run_parallel(clones)

	local installed = 0
	for _, plug in ipairs(queued) do
		if file_exists(plug.path) then
			installed = installed + 1
		end
	end
	local failed = #queued - installed
	if failed > 0 then
		vis:info(string.format('Installed %s, %d failed (see :plug-list)', plural(installed, 'plugin'), failed))
	else
		vis:info('Installed ' .. plural(installed, 'plugin'))
	end
end

-- fetch and print the count and revision range for incoming commits
-- use the same hashes for the count and log, even if a ref moves between them
local outdated_command = function(plug)
	local git = git_cmd(plug)
	return string.format('%s symbolic-ref -q HEAD >/dev/null 2>&1 || exit $?\n' ..
		'%s fetch --quiet 2>/dev/null || { echo fetch-failed; exit 0; }\n' ..
		'revs=$(%s rev-parse HEAD "@{u}" 2>/dev/null) || { echo no-upstream; exit 0; }\n' ..
		'set -- $revs\n' ..
		'count=$(%s rev-list --count "$1..$2" 2>/dev/null) || { echo count-failed; exit 0; }\n' ..
		'echo "$count:$1..$2"', git, git, git, git)
end

local preview_limit = 3

local commit_log = function(plug, range, summary_total)
	local more = summary_total and summary_total - preview_limit or 0
	local limit = more > 0 and ' --max-count=' .. preview_limit or ''
	local log, ok = execute(git_cmd(plug) .. ' --no-pager log --no-color --no-show-signature --format="%h  %s"' ..
		limit .. ' ' .. sh_quote(range) .. ' -- 2>/dev/null')
	if not ok then
		return 'Could not read commit log'
	end
	if more > 0 and log ~= '' then
		log = log .. '\n+' .. plural(more, 'more commit')
	end
	return log ~= '' and log or nil
end

local plug_outdated = function(selected)
	vis:info('Checking for outdated plugins..')
	vis:redraw()
	local results
	if selected then
		local result, ok, _, code = execute(outdated_command(selected))
		if not ok then
			vis:info(code == 1 and 'No upstream branch for ' .. selected.name
				or 'Could not check updates for ' .. selected.name)
			return
		end
		results = { [selected] = result }
	else
		results = run_for_installed(outdated_command)
	end
	local outdated, failed = {}, {}
	for _, plug in ipairs(plugins_conf) do
		local result = results[plug]
		local count, range = (result or ''):match('^(%d+):(%x+%.%.%x+)$')
		local behind = tonumber(count)
		if result == 'fetch-failed' then
			table.insert(failed, { plug.name, 'git fetch failed' })
		elseif result == 'no-upstream' then
			table.insert(failed, { plug.name, 'no upstream branch' })
		elseif result == 'count-failed' then
			table.insert(failed, { plug.name, 'could not count incoming commits' })
		elseif behind and behind > 0 then
			table.insert(outdated, { plug.name, plural(behind, 'commit') .. ' behind',
				details = commit_log(plug, range, not selected and behind or nil) })
		end
	end
	if #outdated == 0 and #failed == 0 then
		vis:info(selected and selected.name .. ' is up to date' or 'All plugins and themes are up to date')
		return
	end
	local message = format_sections({ { 'Outdated', outdated }, { 'Failed', failed } })
	if #outdated > 0 then
		message = message .. '\n\nRun :plug-update to update'
	end
	show(message)
end

-- shell command to checkout the ref (if any) and pull if on a branch
-- prints {hash before}:{hash after}:{branch|pinned|failed}:{tag or short hash}
local update_command = function(plug)
	local git = git_cmd(plug)
	local lines = { string.format('before=$(%s rev-parse HEAD 2>/dev/null)', git) }
	if plug.ref then
		table.insert(lines, checkout_command(plug))
	end
	table.insert(lines, string.format(
		'if %s symbolic-ref -q HEAD >/dev/null; then state=branch; ' ..
		'%s pull --quiet --recurse-submodules >/dev/null 2>&1 || state=failed; ' ..
		'else state=pinned; fi', git, git))
	table.insert(lines, string.format('echo "$before:$(%s rev-parse HEAD 2>/dev/null):$state:' ..
		'$(%s describe --tags --exact-match 2>/dev/null || %s rev-parse --short HEAD 2>/dev/null)"', git, git, git))
	return table.concat(lines, '\n')
end

local update_plugins = function()
	vis:info('Updating plugins..')
	vis:redraw()

	local results = run_for_installed(update_command)
	local updated, failed, pinned = {}, {}, {}
	for _, plug in ipairs(plugins_conf) do
		local before, after, state, version = (results[plug] or ''):match('^(%x*):(%x*):(%a+):(.*)$')
		if state == 'failed' then
			table.insert(failed, { plug.name, get_short_url(plug.url) })
		elseif state and before ~= after then
			table.insert(updated, { plug.name, before:sub(1, 7) .. ' → ' .. after:sub(1, 7),
				details = before ~= '' and after ~= '' and commit_log(plug, before .. '..' .. after) })
		elseif state == 'pinned' then
			table.insert(pinned, { plug.name, version })
		end
	end

	if #updated == 0 and #failed == 0 then
		local note = #pinned > 0 and ' (' .. #pinned .. ' pinned)' or ''
		vis:info('All plugins and themes are up to date' .. note)
		return
	end
	show(format_sections({ { 'Updated', updated }, { 'Failed', failed }, { 'Pinned, not updated', pinned } }))
end

-- require plugins (and optionally install and checkout)
M.init = function(plugins, install_on_init)
	plugins_conf = plugins or {}
	for_each_plugin(plug_init)
	check_name_conflicts()
	if install_on_init then
		install_plugins(true)
	end
	for_each_plugin(plug_require)
	return M
end

local command_install = function(argv, force, win, selection, range)
	install_plugins(false)
	return true
end

local command_checkout = function(argv, force, win, selection, range)
	local name = argv[1]
	local ref = argv[2]
	if name == nil or ref == nil then
		vis:info('Usage: :plug-checkout {name} {commit|branch|tag}')
		return true
	end
	local plug = get_plug_by_name(name)
	if not plug then
		vis:info('No plugin named ' .. name .. ' (see :plug-list)')
		return true
	end
	vis:info('Checking out ' .. ref .. ' in ' .. plug.name .. '..')
	vis:redraw()
	plug.ref = ref
	if checkout(plug) then
		vis:info('Checked out ' .. ref .. ' in ' .. plug.name)
	else
		vis:info('Could not check out ' .. ref .. ' in ' .. plug.name)
	end
	return true
end

local command_update = function(argv, force, win, selection, range)
	update_plugins()
	return true
end

-- upgrade vis-plug with git pull, only if its dir is the root of its own git clone
-- (not e.g. copied into a dotfiles repo, where git would pull the dotfiles repo)
local command_upgrade = function(argv, force, win, selection, range)
	if not vis_plug_dir then
		vis:info('Could not find the vis-plug folder')
		return true
	end
	vis:info('Upgrading vis-plug..')
	vis:redraw()
	local dir = sh_quote(vis_plug_dir)
	local git = 'git -C ' .. dir
	local result = execute(string.format(
		'[ "$(%s rev-parse --show-toplevel 2>/dev/null)" = "$(cd %s && pwd -P)" ] || { echo not-a-clone; exit; }\n' ..
		'before=$(%s rev-parse --short HEAD)\n' ..
		'%s pull --quiet --ff-only >/dev/null 2>&1 || { echo failed; exit; }\n' ..
		'echo "$before:$(%s rev-parse --short HEAD)"',
		git, dir, git, git, git))
	local before, after = (result or ''):match('^(%x+):(%x+)$')
	if result == 'not-a-clone' then
		vis:info('vis-plug is not a git clone, upgrade it manually')
	elseif not before then
		vis:info('Could not upgrade vis-plug (git pull failed)')
	elseif before == after then
		vis:info('vis-plug is already up to date')
	else
		vis:info('Upgraded vis-plug ' .. before .. ' → ' .. after .. ', restart vis to use it')
	end
	return true
end

-- find installed plugins and themes (git repos) which are not in the config
local get_orphans = function()
	local keep = {}
	for _, plug in ipairs(plugins_conf) do
		keep[plug.path] = true
	end
	if vis_plug_dir then
		keep[vis_plug_dir] = true
	end
	local find_command = string.format('find %s %s -mindepth 1 -maxdepth 1 -type d 2> /dev/null',
		sh_quote(get_base_path(false)), sh_quote(get_base_path(true)))
	local orphans = {}
	for dir in (execute(find_command) or ''):gmatch('[^\n]+') do
		if not keep[dir] and file_exists(dir .. '/.git') then
			table.insert(orphans, dir)
		end
	end
	table.sort(orphans)
	return orphans
end

-- list plugins not in the config, or delete them if forced with !
local command_purge = function(argv, force, win, selection, range)
	local orphans = get_orphans()
	if #orphans == 0 then
		vis:info('Nothing to purge')
		return true
	end
	-- show folders relative to the install path, e.g. plugins/vis-foo
	local rows = {}
	for _, dir in ipairs(orphans) do
		table.insert(rows, { dir:sub(#plugins_path + 2) })
	end
	if not force then
		show(format_sections({ { 'Not in config', rows } }) ..
			'\n\nRun :plug-purge! to delete them from ' .. plugins_path)
		return true
	end
	for _, dir in ipairs(orphans) do
		os.execute('rm -rf ' .. sh_quote(dir))
	end
	show(format_sections({ { 'Deleted', rows } }))
	return true
end

-- list plugins and themes as: name, source, version or status, (file)
local command_ls = function(argv, force, win, selection, range)
	if #plugins_conf == 0 then
		vis:info('No plugins or themes in config')
		return true
	end
	local versions = run_for_installed(version_command)
	local plugins, themes = {}, {}
	for _, plug in ipairs(plugins_conf) do
		local status = plug.conflict and 'skipped, same name as another plugin'
			or versions[plug] or 'not installed'
		local file = plug.file ~= '' and 'file: ' .. plug.file or ''
		table.insert(plug.theme and themes or plugins, { plug.name, get_short_url(plug.url), status, file })
	end
	show(format_sections({ { 'Plugins', plugins }, { 'Themes', themes } }))
	return true
end

local command_outdated = function(argv, force, win, selection, range)
	local name = argv[1]
	local plug
	if argv[2] then
		vis:info('Usage: :plug-outdated [name]')
		return true
	end
	if name then
		plug = get_plug_by_name(name)
		if not plug then
			vis:info('No plugin named ' .. name .. ' (see :plug-list)')
			return true
		end
		if plug.conflict then
			vis:info(plug.name .. ' was skipped because of a name conflict')
			return true
		end
		if not file_exists(plug.path) then
			vis:info(plug.name .. ' is not installed')
			return true
		end
	end
	plug_outdated(plug)
	return true
end

local command_help = function(argv, force, win, selection, range)
	local rows = {}
	for _, command in ipairs(command_list) do
		table.insert(rows, { ':' .. command.name, command.desc })
	end
	show(format_sections({ { 'vis-plug commands', rows } }))
	return true
end

-- we store commands in a list of tables {name, func, desc}
command_list = { {
	name = 'plug-list',
	desc = 'list plugins and themes',
	func = command_ls
}, {
	name = 'plug-install',
	desc = 'install missing plugins (git clone)',
	func = command_install
}, {
	name = 'plug-update',
	desc = 'update plugins (git pull) and show applied commits',
	func = command_update
}, {
	name = 'plug-outdated',
	desc = 'show up to ' .. preview_limit .. ' incoming commits per plugin, [name] shows all',
	func = command_outdated
}, {
	name = 'plug-upgrade',
	desc = 'upgrade vis-plug (git pull)',
	func = command_upgrade
}, {
	name = 'plug-purge',
	desc = 'list plugins not in config (! to delete them)',
	func = command_purge
}, {
	name = 'plug-checkout',
	desc = 'check out {name} {commit|branch|tag}',
	func = command_checkout
}, {
	name = 'plug-help',
	desc = 'list vis-plug commands',
	func = command_help
} }

-- initialize commands
for _, command in ipairs(command_list) do
	vis:command_register(command.name, command.func, command.desc)
end

-- set theme and report problems found on init on INIT event
vis.events.subscribe(vis.events.INIT, function()
	if #init_errors > 0 then
		local rows = {}
		for _, err in ipairs(init_errors) do
			table.insert(rows, { (err:gsub('\n%s*', ' ')) }) -- one line per problem
		end
		show(format_sections({ { 'vis-plug problems', rows } }))
	end
	for _, plug in ipairs(plugins_conf) do
		if plug.theme and not plug.conflict and file_exists(get_file_path(plug)) then
			vis:command('set theme ' .. plug.name .. '/' .. plug.file)
			return -- set first theme and return
		end
	end
end)

return M
