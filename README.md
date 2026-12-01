# vis-plug 🍜

A minimal plugin-manager for [vis](https://github.com/martanne/vis)

`vis-plug` plugins are defined by a Lua file in a git repository and can be both a [plugin](https://github.com/martanne/vis/wiki/Plugins) or a [theme](https://github.com/martanne/vis/wiki/Themes).

[Configure](#Configure) plugins in your `visrc` and use [Commands](#Commands) to install and more.

Plugins are installed using `git` (shallow clones, in the background) to a cache folder and required on `init`.

Browse available plugins and themes at [vis-plugins](https://erf.github.io/vis-plugins).

## Install

### Manual

Clone `vis-plug` to your vis plugins folder:

```sh
git clone https://github.com/erf/vis-plug "${XDG_CONFIG_HOME:-$HOME/.config}/vis/plugins/vis-plug"
```

Then require it in your `visrc` (after `require('vis')`, which a `visrc` usually starts with):

```lua
require('vis')

local plug = require('plugins/vis-plug')
```

### Bootstrap

Or add the following to your `visrc` to automatically clone `vis-plug` on first run and require it:

```lua
require('vis')

local plug_path = (os.getenv('XDG_CONFIG_HOME') or os.getenv('HOME') .. '/.config') .. '/vis/plugins/vis-plug'
if not pcall(require, 'plugins/vis-plug') then
	os.execute('git clone --quiet https://github.com/erf/vis-plug "' .. plug_path .. '"')
end
local plug = require('plugins/vis-plug')
```

## Configure

Configure plugins in your `visrc` as a list of tables given to the `plug.init` method.

Example:

```lua
local plug = require('plugins/vis-plug') -- or use the bootstrap above

-- configure plugins in an array of tables with git urls and options
-- (the entries below show different options, use one entry per plugin)
local plugins = {

	-- load a plugin from a git repo (https://github.com/ is optional, loads 'init.lua' by default)
	{ 'erf/vis-cursors' },

	-- first parameter is a shorthand for 'url'
	{ url = 'erf/vis-cursors' },

	-- specify an alias to later use to access plugin variables (see example below)
	{ 'erf/vis-cursors', alias = 'cursors' },

	-- specify which lua file to load and a ref (commit, branch or tag) to check out
	{ 'erf/vis-cursors', file = 'init', ref = 'main' },

	-- set 'theme' to the theme file for themes; the first theme is set on INIT
	{ 'samlwood/vis-gruvbox', theme = 'gruvbox' },
}

-- require and optionally install plugins on init
plug.init(plugins, true)

-- access plugins via alias
plug.plugins.cursors.maxsize = 2000
```

Each plugin table can have the following options:

- `url` - the git repo url (`https://github.com/` or `https://` can be omitted)
- `file` - relative path to the lua file, without `.lua` (optional, defaults to `init`)
- `ref` - check out a specific commit, branch or tag (optional). Branches and tags are cloned shallow, a commit needs a full clone. A changed `ref` is applied on start (with [install on init](#install-on-init)), by `:plug-install` and by `:plug-update`. Plugins pinned to a commit or tag are not pulled by `:plug-update`
- `alias` - access plugins via `plug.plugins.{alias}` (optional)
- `theme` - the theme file for themes, without `.lua`; the theme is set on the `INIT` event (optional, see [Themes](#themes))

### Plugin names

A plugin's **name** is the last part of its url, e.g. `vis-cursors` for `erf/vis-cursors`. It is the folder the plugin is cloned to (`{plugins|themes}/vis-cursors`) and what `:plug-checkout` takes (the url works too). `:plug-list` shows each name next to its url.

Two plugins with the same name would share a folder, so only the first is used and vis-plug warns about it on start.

An `alias` is only used to access the plugin from Lua, see above.

### Install on init

Pass _true_ as second argument to `plug.init` (as in the example above) to install missing plugins on init, and check out the configured `ref` of installed plugins.

### Install path

Plugins are installed (cloned) to the following path (in this order):

`(VIS_PLUG_HOME|(XDG_CACHE_HOME|HOME/.cache)/vis-plug)/{plugins|themes}`

Use `plug.path` to set a custom install path:

```lua
plug.path('/Users/user/my-plugins')
```

### Themes

Install themes by setting `theme` to the theme file, relative to the repo and without `.lua`:

```lua
local plugins = {
	{ 'timoha/vis-acme', theme = 'acme' },
	{ 'jceb/dotfiles', theme = 'editors/.config/vis/themes/papercolor' },
}
```

The first theme in the config table is set on the `INIT` event. vis-plug warns on start if a theme file is not found.

`theme = true, file = 'acme'` works too.

## Commands

We support the following `vis` commands:

`:plug` - open the plugin manager in a split using the current window layout. For a side-by-side split, run `:vnew`, close the empty window with `:q`, then run `:plug`.

In the split, press `i` to install missing plugins, `c` to check for updates, `u` to update all plugins, `r` to refresh the list, or `q` to close it. Results appear above the plugin list. Restart vis to load installed or updated plugins.

`:plug-list` - list plugins and themes

`:plug-install` - install missing plugins (git clone)

`:plug-update` - update plugins (git pull) and check out their configured `ref`; plugins pinned to a commit or tag are not pulled

`:plug-outdated` - list plugins with updates and how many commits they are behind (git fetch)

`:plug-upgrade` - upgrade vis-plug using git pull (if vis-plug was installed with git clone)

`:plug-purge` - list plugins and themes not in config (`:plug-purge!` to delete them). To remove a plugin, delete it from the config and run `:plug-purge!`

`:plug-checkout {name} {commit|branch|tag}` - check out a specific version of a plugin (fetches full history if needed). If the plugin has a `ref` in the config, it is checked out again on the next start or `:plug-update`; set the `ref` to keep a version

`:plug-help` - list vis-plug commands (these)

## Tests

Run `lua test/run.lua` (requires `git`). The tests install plugins from local git repos in a temp folder, so they don't need network access.
