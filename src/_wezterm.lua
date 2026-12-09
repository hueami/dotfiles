local wezterm = require 'wezterm'
local config = {}

if wezterm.config_builder then
  config = wezterm.config_builder()
end

-- Anzahl an verfügbaren Zeilen 
local scrollback_lines = 50000
config.scrollback_lines = scrollback_lines

-- Wayland-Skalierungsfehler umgehen:
config.enable_wayland = false

-- Font-Pfad explizit angeben
config.font_dirs = { os.getenv('HOME') .. '/.local/share/fonts' }

-- Schriftart und Shell
config.font = wezterm.font('MesloLGS NF')
config.font_size = 11.0
config.default_prog = { '/usr/bin/zsh', '-l' }

-- Theme
config.color_scheme = 'Selenized Light (Gogh)'

-- Plugin für Wiederherstellung der Sessions bei Crash/Reboot
local resurrect = wezterm.plugin.require("https://github.com/MLFlexer/resurrect.wezterm")
local pane_tree_mod = require("resurrect.pane_tree")
resurrect.state_manager.set_max_nlines(scrollback_lines)

-- Scrollback auch für die unix-Domain beim Speichern erfassen
local orig_create_pane_tree = pane_tree_mod.create_pane_tree
pane_tree_mod.create_pane_tree = function(panes)
  local saved_texts = {}
  for _, p in ipairs(panes) do
    local ok, pane_obj = pcall(function() return p.pane end)
    if ok and pane_obj and not pane_obj:is_alt_screen_active() then
      local nlines = math.min(pane_obj:get_dimensions().scrollback_rows, pane_tree_mod.max_nlines)
      saved_texts[p.left .. ":" .. p.top] = pane_obj:get_lines_as_escapes(nlines)
    end
  end

  local tree = orig_create_pane_tree(panes)

  local function attach_text(node)
    if not node then return end
    if not node.text or node.text == "" then
      node.text = saved_texts[node.left .. ":" .. node.top]
    end
    attach_text(node.right)
    attach_text(node.bottom)
  end
  attach_text(tree)

  return tree
end

-- Scrollback in unix-Mux-Panes wiederherstellen
local runtime_dir = os.getenv("XDG_RUNTIME_DIR") or "/tmp"
local restore_counter = 0

local function restore_pane_scrollback(pane_tree)
  if not pane_tree.pane or not pane_tree.text or pane_tree.text == "" then
    return
  end
  if pane_tree.domain == "local" then
    pcall(resurrect.tab_state.default_on_pane_restore, pane_tree)
    return
  end
  local clean_text = pane_tree.text:gsub("[\r\n]+$", "")
  if clean_text == "" then
    return
  end
  restore_counter = restore_counter + 1
  local tmp_file = string.format("%s/wezterm_sb_%d_%d.txt", runtime_dir, os.time(), restore_counter)
  local f = io.open(tmp_file, "w")
  if f then
    f:write(clean_text .. "\n")
    f:close()
    local target_pane = pane_tree.pane
    wezterm.time.call_after(1.0, function()
      pcall(function()
        target_pane:send_text(
          " printf '\\033[H\\033[2J' && /bin/cat '" .. tmp_file .. "' && rm -f '" .. tmp_file .. "'\r"
        )
      end)
    end)
  end
end

resurrect.state_manager.periodic_save({
  interval_seconds = 60,
  save_workspaces = true,
  save_windows = false,
  save_tabs = false,
})

-- 1. Mux-Server aktivieren und beim GUI-Start automatisch verbinden
config.unix_domains = {
  { name = "unix" },
}
config.default_gui_startup_args = { "connect", "unix" }

local restore_flag = runtime_dir .. "/wezterm_needs_restore"

-- 2a. Bei frischem Mux-Server-Start (z. B. nach Reboot) Markierung setzen
wezterm.on("mux-startup", function()
  local f = io.open(restore_flag, "w")
  if f then
    f:close()
  end
end)

-- 2b. Sobald das GUI-Fenster verbunden ist, einmalig aus resurrect wiederherstellen
wezterm.on("gui-attached", function(domain)
  local f = io.open(restore_flag, "r")
  if not f then
    return
  end
  f:close()
  os.remove(restore_flag)

  wezterm.time.call_after(0.5, function()
    local ok, state = pcall(resurrect.state_manager.load_state, "default", "workspace")
    if ok and state and state.window_states and #state.window_states > 0 then
      local windows = wezterm.mux.all_windows()
      if #windows > 0 then
        resurrect.workspace_state.restore_workspace(state, {
          window = windows[1],
          relative = true,
          restore_text = true,
          close_open_tabs = true,
          close_open_panes = true,
          on_pane_restore = restore_pane_scrollback,
        })
      end
    end
  end)
end)

-- Tastaturbelegungen
config.keys = {
  -- Strg + v zum Einfügen aus der Zwischenablage
  {
    key = "v",
    mods = "CTRL",
    action = wezterm.action.PasteFrom("Clipboard"),
  },
  -- Alt + s zum manuellen Speichern des aktuellen Workspaces
  {
    key = "s",
    mods = "ALT",
    action = wezterm.action_callback(function(win, pane)
      resurrect.state_manager.save_state(resurrect.workspace_state.get_workspace_state())
    end),
  },
  -- Alt + r zum manuellen Wiederherstellen
  {
    key = "r",
    mods = "ALT",
    action = wezterm.action_callback(function(win, pane)
      resurrect.fuzzy_loader.fuzzy_load(win, pane, function(id, label)
        local type = string.match(id, "^([^/]+)")
        id = string.match(id, "([^/]+)$")
        id = string.match(id, "(.+)%..+$")
        local opts = {
          window = pane:window(),
          pane = pane,
          relative = true,
          restore_text = true,
          oon_pane_restore = restore_pane_scrollback,
        }
        if type == "workspace" then
          local state = resurrect.state_manager.load_state(id, "workspace")
          resurrect.workspace_state.restore_workspace(state, opts)
        elseif type == "window" then
          local state = resurrect.state_manager.load_state(id, "window")
          resurrect.window_state.restore_window(pane:window(), state, opts)
        end
      end)
    end),
  },
}

return config
 