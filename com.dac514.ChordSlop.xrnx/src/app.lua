--[[
  Application module. Owns everything the tool registers with Renoise (menu
  entries, key bindings, notifiers, timers, MIDI devices, dialogs) so that it
  can be started and stopped cleanly. That is what makes the dev bridge's soft
  reload safe: `APP.stop()` on the old module, re-require `src/`, `APP.start()`
  on the new one.

  Rules:
  * Register only through `App.reg.*` and `App.register_dialog`.
  * No side effects at module level; do them in `App.start()`.
  * `App.start()` can run while Renoise is still starting, when reading
    `renoise.app().theme` raises an error. Theme access happens in
    `App.show_dialog` instead, inside `pcall`.
  * Wrap callbacks that Renoise invokes with `App.guard` so errors reach the
    dev log.
]]

local colors = require "src.colors"
local input = require "src.input"
local player = require "src.player"

local App = {}

---@class ChordSlopPreferences : renoise.Document.DocumentNode
---@field midi_device renoise.Document.ObservableString
---@field midi_base_note renoise.Document.ObservableNumber
---@field midi_layout renoise.Document.ObservableNumber
---@field qwerty_enabled renoise.Document.ObservableBoolean
---@field animate renoise.Document.ObservableBoolean
---@field root_key renoise.Document.ObservableNumber
---@field mode renoise.Document.ObservableNumber
---@field transpose_pads renoise.Document.ObservableBoolean
---@field pad_roots renoise.Document.ObservableNumberList
---@field pad_types renoise.Document.ObservableNumberList
---@field pad_inversions renoise.Document.ObservableNumberList
---@field pad_octaves renoise.Document.ObservableNumberList
---@field pad_basses renoise.Document.ObservableNumberList
---@field voicing renoise.Document.ObservableNumber
---@field presets renoise.Document.DocumentList

App.name = "ChordSlop"
App.menu_entry = "Main Menu:Tools:" .. App.name .. "..."
App.keybinding = "Global:Tools:Show " .. App.name

---@class AppDialogEntry
---@field dialog renoise.Dialog
---@field vb renoise.ViewBuilder
---@field root renoise.Views.View

---Registered dialogs by name. Read by the dev bridge's `views` command.
---@type table<string, AppDialogEntry>
App.dialogs = {}

---The open dialog's controller (see `src/ui.lua`), nil while closed.
---@type UiController?
App.ctl = nil

---Log sink. The dev bridge replaces it to capture messages into its ring buffer.
---@type fun(kind: string, text: string)
App.log_sink = function(kind, text)
  print(("[%s] %s"):format(kind, text))
end

---Replace the log sink (used by the dev bridge).
---@param sink fun(kind: string, text: string)
function App.set_log_sink(sink)
  App.log_sink = sink
end

---@param text string
function App.log(text)
  App.log_sink("app", text)
end

---@return ChordSlopPreferences
function App.prefs()
  return renoise.tool().preferences --[[@as ChordSlopPreferences]]
end

---Wrap a callback so that errors are logged before being re-raised.
---@generic F : function
---@param fn F
---@return F
function App.guard(fn)
  return function(...)
    local n = select("#", ...)
    local args = { ... }
    local results = {
      xpcall(function()
        return fn(unpack(args, 1, n))
      end, function(err)
        return debug.traceback(tostring(err), 2)
      end),
    }
    if not results[1] then
      local message = results[2] and tostring(results[2]) or "unknown error"
      App.log_sink("error", message)
      error(message, 0)
    end
    return unpack(results, 2)
  end
end

-- Registration ---------------------------------------------------------------

---Registration helpers. Everything registered here is undone by `App.stop()`.
local reg = {
  ---@type string[]
  menus = {},
  ---@type string[]
  keys = {},
  ---@type { observable: renoise.Document.Observable, fn: function }[]
  notifiers = {},
  ---@type function[]
  timers = {},
  ---@type renoise.Midi.MidiInputDevice[]
  midi_devices = {},
}
App.reg = reg

---@param entry ToolMenuEntry
function reg.menu(entry)
  local tool = renoise.tool()
  if tool:has_menu_entry(entry.name) then
    tool:remove_menu_entry(entry.name)
  end
  tool:add_menu_entry(entry)
  table.insert(reg.menus, entry.name)
end

---@param binding ToolKeybindingEntry
function reg.key(binding)
  local tool = renoise.tool()
  if tool:has_keybinding(binding.name) then
    tool:remove_keybinding(binding.name)
  end
  tool:add_keybinding(binding)
  table.insert(reg.keys, binding.name)
end

---@param observable renoise.Document.Observable
---@param fn function
function reg.notifier(observable, fn)
  if observable:has_notifier(fn) then
    return -- already registered and tracked; safe to call again on refresh
  end
  observable:add_notifier(fn)
  table.insert(reg.notifiers, { observable = observable, fn = fn })
end

---@param fn function
---@param interval_ms integer
function reg.timer(fn, interval_ms)
  local tool = renoise.tool()
  if tool:has_timer(fn) then
    tool:remove_timer(fn)
  end
  tool:add_timer(fn, interval_ms)
  if not table.find(reg.timers, fn) then
    table.insert(reg.timers, fn)
  end
end

---Stop a timer started with `reg.timer` (one-shot timers, animation).
---@param fn function
function reg.untimer(fn)
  local tool = renoise.tool()
  if tool:has_timer(fn) then
    tool:remove_timer(fn)
  end
  local at = table.find(reg.timers, fn)
  if at then
    table.remove(reg.timers, at --[[@as integer]])
  end
end

---Open a MIDI input device. Closed by `reg.close_midi()` and `App.stop()`.
---@param name string
---@param callback fun(message: integer[])
---@return renoise.Midi.MidiInputDevice
function reg.midi(name, callback)
  local device = renoise.Midi.create_input_device(name, App.guard(callback))
  table.insert(reg.midi_devices, device)
  return device
end

function reg.close_midi()
  for _, device in ipairs(reg.midi_devices) do
    pcall(function()
      if device.is_open then
        device:close()
      end
    end)
  end
  reg.midi_devices = {}
end

-- Deferral -------------------------------------------------------------------

---@type fun()[]
local deferred = {}

local function run_deferred()
  renoise.tool().app_idle_observable:remove_notifier(run_deferred)
  local queue = deferred
  deferred = {}
  for _, fn in ipairs(queue) do
    pcall(App.guard(fn)) -- guard logs the error, pcall keeps the queue going
  end
end

---Queue `fn` (once) for the next idle tick, after Renoise has finished the
---current operation. Song list notifiers fire *during* the edit: inside them
---the list is updated but patterns, sequence and selection are not, and the
---song must not be modified. Observe the dependent object when it has an
---observable; otherwise defer the work with this.
---@param fn fun()
function App.defer(fn)
  if table.find(deferred, fn) then
    return
  end
  table.insert(deferred, fn)
  local idle = renoise.tool().app_idle_observable
  if not idle:has_notifier(run_deferred) then
    idle:add_notifier(run_deferred)
  end
end

-- MIDI -----------------------------------------------------------------------

---Route raw MIDI to the open dialog's pads.
---@param message integer[]
function App.on_midi(message)
  local ctl = App.ctl
  if not ctl then
    return
  end
  local event = input.decode(message)
  if not event then
    return
  end
  if event.kind == "note_on" and ctl.learn_armed then
    ctl.learned(event.note)
    return
  end
  local prefs = App.prefs()
  local pad = input.midi_pad(event.note, prefs.midi_base_note.value, prefs.midi_layout.value)
  if not pad then
    return
  end
  if event.kind == "note_on" then
    ctl.press(pad, event.velocity, true)
  else
    ctl.release(pad)
  end
end

---Switch the MIDI input device ("" = none). Devices that are not currently
---available are skipped, so an unplugged controller is not an error.
---@param name string
function App.set_midi_device(name)
  reg.close_midi()
  if name == nil or name == "" then
    return
  end
  if not table.find(renoise.Midi.available_input_devices(), name) then
    App.log("MIDI input not available: " .. name)
    return
  end
  reg.midi(name, App.on_midi)
  App.log("MIDI input: " .. name)
end

-- Dialogs --------------------------------------------------------------------

---@param name string
---@param dialog renoise.Dialog
---@param vb renoise.ViewBuilder
---@param root renoise.Views.View
function App.register_dialog(name, dialog, vb, root)
  App.dialogs[name] = { dialog = dialog, vb = vb, root = root }
end

---Called on a new song: the old song's notes are gone, so forget held pads
---without sending note-offs, then close every dialog.
function App.close_dialogs()
  player.clear()
  for name, entry in pairs(App.dialogs) do
    if entry.dialog.visible then
      entry.dialog:close()
    end
    App.dialogs[name] = nil
  end
  App.on_dialog_closed()
end

---Dialog key handler. With *QWERTY pads* on, the computer keyboard drives
---ChordSlop: piano keys play pads, Esc toggles edit mode, the arrow keys move
---the pattern cursor and Tab/Shift+Tab work as Right/Left, so step editing
---works without leaving the dialog (Renoise passes returned keys to global
---shortcuts only, never to the pattern editor). With it off, Esc closes the
---dialog. Everything else is handed back to Renoise so its global shortcuts
---keep working.
---@param dialog renoise.Dialog
---@param key KeyEvent
---@return KeyEvent?
function App.key_handler(dialog, key)
  local qwerty = App.prefs().qwerty_enabled.value
  if not qwerty and key.name == "esc" then
    App.on_dialog_closed()
    dialog:close()
    return nil
  end
  local action = qwerty and input.nav_action(key)
  if action then
    -- act on the press and on arrow/Tab repeats; swallow releases either way
    if key.state ~= "released" and not (key.repeated and action == "toggle_edit") then
      if action == "toggle_edit" then
        player.toggle_edit_mode()
      else
        player.move_cursor(action)
      end
    end
    return nil
  end
  if key.repeated then
    -- repeats are on for navigation only: one chord per pad press, and no
    -- repeated Renoise shortcuts (a held Space must not toggle playback)
    return nil
  end
  local ctl = App.ctl
  if ctl and qwerty and input.qwerty_handles(key) then
    local pad = input.qwerty_pad(key.note)
    if pad then
      if key.state == "released" then
        ctl.release(pad)
      else
        ctl.press(pad, nil, false)
      end
    end
    return nil
  end
  return key
end

---Dialog focus handler: losing focus releases held pads so nothing sticks.
---@param _ renoise.Dialog
---@param focused boolean
function App.focus_handler(_, focused)
  if not focused then
    player.release_all()
  end
end

---Polls the dialog: Renoise has no close notifier, and a closed window must
---release held notes and the MIDI device.
function App.watch_dialog()
  local entry = App.dialogs.main
  if not entry or not entry.dialog.visible then
    App.on_dialog_closed()
  end
end

---The guarded timer callback; one instance so `reg.untimer` can find it.
App.watch_timer = App.guard(App.watch_dialog)

---Cleanup once the main dialog is gone (window close, Esc with QWERTY pads
---off, new song, stop).
function App.on_dialog_closed()
  player.release_all()
  reg.close_midi()
  reg.untimer(App.watch_timer)
  local ctl = App.ctl
  if ctl and ctl.destroy then
    ctl.destroy()
  end
  App.ctl = nil
  App.dialogs.main = nil
end

---Show the main dialog, creating it if needed.
function App.show_dialog()
  local existing = App.dialogs.main
  if existing and existing.dialog.visible then
    existing.dialog:show()
    return
  end
  -- The theme is readable only once Renoise is fully up; fall back to defaults.
  ---@type RGB?
  local button_back
  pcall(function()
    button_back = renoise.app().theme:color "button_back"
  end)
  local palette = colors.palette(button_back)

  local ui = require "src.ui"
  local vb, root, ctl = ui.build(App, palette)
  App.ctl = ctl
  local dialog = renoise.app():show_custom_dialog(
    App.name,
    root,
    App.guard(App.key_handler),
    { send_key_repeat = true, send_key_release = true },
    App.guard(App.focus_handler)
  )
  App.register_dialog("main", dialog, vb, root)
  App.set_midi_device(App.prefs().midi_device.value)
  reg.timer(App.watch_timer, 200)
end

-- Lifecycle ------------------------------------------------------------------

function App.start()
  reg.menu {
    name = App.menu_entry,
    invoke = App.guard(App.show_dialog),
  }
  reg.key {
    name = App.keybinding,
    invoke = App.guard(App.show_dialog),
  }
  -- Close dialogs when the song changes so no view keeps stale song references.
  reg.notifier(renoise.tool().app_new_document_observable, App.close_dialogs)
  App.log "started"
end

function App.stop()
  player.release_all()
  reg.close_midi()
  App.close_dialogs()
  local tool = renoise.tool()
  for _, name in ipairs(reg.menus) do
    if tool:has_menu_entry(name) then
      tool:remove_menu_entry(name)
    end
  end
  for _, name in ipairs(reg.keys) do
    if tool:has_keybinding(name) then
      tool:remove_keybinding(name)
    end
  end
  for _, n in ipairs(reg.notifiers) do
    -- The observable may belong to a song that no longer exists.
    pcall(function()
      if n.observable:has_notifier(n.fn) then
        n.observable:remove_notifier(n.fn)
      end
    end)
  end
  for _, fn in ipairs(reg.timers) do
    if tool:has_timer(fn) then
      tool:remove_timer(fn)
    end
  end
  deferred = {}
  if tool.app_idle_observable:has_notifier(run_deferred) then
    tool.app_idle_observable:remove_notifier(run_deferred)
  end
  reg.menus, reg.keys, reg.notifiers, reg.timers = {}, {}, {}, {}
  App.log "stopped"
end

return App
