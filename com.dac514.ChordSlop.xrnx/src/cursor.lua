--[[
  Pattern cursor movement for the arrow keys in the ChordSlop window. Pure
  Lua: the player reads the song into plain numbers, this module computes the
  new position, and the player writes it back.

  Up and Down move by lines with the same edge rules as the edit step in
  `src/record.lua`. Left and Right move by whole columns (a tool cannot select
  sub-columns), note columns first, then effect columns, and go on into the
  neighbour track.
]]

local M = {}

---Line after moving the cursor by `delta` lines.
---Past a pattern edge: with `wrap` on, wrap in the same pattern. With `wrap`
---off, go into the previous or next pattern of the sequence; with no such
---pattern, stay at the edge.
---@param line integer
---@param delta integer
---@param pattern_lines integer
---@param wrap boolean `transport.wrapped_pattern_edit`
---@param prev_lines integer? Line count of the previous pattern in the sequence; nil when there is none.
---@param has_next boolean Whether a next pattern exists in the sequence.
---@return integer line, integer sequence_delta
function M.move_line(line, delta, pattern_lines, wrap, prev_lines, has_next)
  local target = line + delta
  if target >= 1 and target <= pattern_lines then
    return target, 0
  end
  if wrap then
    return ((target - 1) % pattern_lines) + 1, 0
  end
  if target < 1 then
    if prev_lines then
      return math.max(1, prev_lines + target), -1
    end
    return 1, 0
  end
  if has_next then
    return target - pattern_lines, 1
  end
  return pattern_lines, 0
end

---@class CursorTrack
---@field notes integer Visible note columns (0 for group, send and master tracks).
---@field effects integer Visible effect columns.

---@param track CursorTrack
---@return integer
local function columns(track)
  return track.notes + track.effects
end

---Column after moving the cursor by `delta` columns. Each track's columns are
---its note columns, then its effect columns. Past the last column of a track
---the cursor goes to the first column of the next one, and past the last
---track it wraps to the first (and the other way round). Tracks without any
---visible column are skipped.
---@param tracks CursorTrack[]
---@param track integer Selected track.
---@param note_column integer Selected note column; 0 when an effect column is selected.
---@param effect_column integer Selected effect column; 0 when a note column is selected.
---@param delta integer
---@return integer track, integer note_column, integer effect_column Exactly one of the two columns is above 0.
function M.move_column(tracks, track, note_column, effect_column, delta)
  local total = 0
  for _, t in ipairs(tracks) do
    total = total + columns(t)
  end
  if total == 0 or not tracks[track] then
    return track, note_column, effect_column
  end
  local current = tracks[track]
  local pos
  if note_column >= 1 and current.notes > 0 then
    pos = math.min(note_column, current.notes)
  else
    pos = current.notes + math.max(1, effect_column)
  end
  if columns(current) == 0 then
    -- start just outside the empty track, so one step lands on a neighbour
    pos = delta > 0 and 0 or 1
  else
    pos = math.max(1, math.min(pos, columns(current)))
  end
  pos = pos + delta
  while pos < 1 or pos > columns(tracks[track]) do
    if pos < 1 then
      track = track > 1 and track - 1 or #tracks
      pos = pos + columns(tracks[track])
    else
      pos = pos - columns(tracks[track])
      track = track < #tracks and track + 1 or 1
    end
  end
  local notes = tracks[track].notes
  if pos <= notes then
    return track, pos, 0
  end
  return track, 0, pos - notes
end

return M
