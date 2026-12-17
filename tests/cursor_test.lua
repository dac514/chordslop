local t = require "tests.helper"
local cursor = require "src.cursor"

-- move_line
local function ml(line, delta, lines, wrap, prev_lines, has_next)
  local l, d = cursor.move_line(line, delta, lines, wrap, prev_lines, has_next)
  return l .. "/" .. d
end
t.eq(ml(5, 1, 64, false, 64, true), "6/0", "down inside the pattern")
t.eq(ml(5, -1, 64, false, 64, true), "4/0", "up inside the pattern")
t.eq(ml(64, 1, 64, false, nil, true), "1/1", "down off the end goes to the next pattern")
t.eq(
  ml(1, -1, 64, false, 32, true),
  "32/-1",
  "up off the top goes to the previous pattern's last line"
)
t.eq(ml(64, 1, 64, true, 32, true), "1/0", "wrap: down off the end wraps")
t.eq(ml(1, -1, 64, true, 32, true), "64/0", "wrap: up off the top wraps")
t.eq(ml(64, 1, 64, false, 32, false), "64/0", "last pattern: down stays at the end")
t.eq(ml(1, -1, 64, false, nil, true), "1/0", "first pattern: up stays at the top")
t.eq(ml(1, -1, 1, true, nil, false), "1/0", "one-line pattern with wrap stays")
t.eq(ml(1, 1, 1, false, nil, false), "1/0", "one-line pattern without neighbours stays")

-- move_column
local function mc(tracks, track, note, fx, delta)
  local tr, n, f = cursor.move_column(tracks, track, note, fx, delta)
  return tr .. ":" .. n .. ":" .. f
end

-- two sequencer tracks (3 notes + 1 fx, 1 note + 0 fx), a group, master
local song = {
  { notes = 3, effects = 1 },
  { notes = 1, effects = 0 },
  { notes = 0, effects = 1 },
  { notes = 0, effects = 2 },
}
t.eq(mc(song, 1, 1, 0, 1), "1:2:0", "right to the next note column")
t.eq(mc(song, 1, 3, 0, 1), "1:0:1", "right from the last note column to the effect column")
t.eq(mc(song, 1, 0, 1, 1), "2:1:0", "right from the last column into the next track")
t.eq(mc(song, 2, 1, 0, 1), "3:0:1", "right into a track without note columns")
t.eq(mc(song, 4, 0, 2, 1), "1:1:0", "right from the last track wraps to the first")
t.eq(mc(song, 1, 1, 0, -1), "4:0:2", "left from the first track wraps to the last")
t.eq(mc(song, 2, 1, 0, -1), "1:0:1", "left into the previous track's effect column")
t.eq(mc(song, 1, 0, 1, -1), "1:3:0", "left from the effect column to the last note column")
t.eq(mc(song, 3, 0, 1, -1), "2:1:0", "left skips a track with no effect columns")
t.eq(mc(song, 4, 0, 2, -1), "4:0:1", "left between effect columns")

-- a column beyond the visible ones (columns just hidden) is clamped first
t.eq(mc(song, 1, 7, 0, -1), "1:2:0", "hidden note column is clamped")

-- a track with no visible column is skipped
local holes = {
  { notes = 1, effects = 0 },
  { notes = 0, effects = 0 },
  { notes = 2, effects = 0 },
}
t.eq(mc(holes, 1, 1, 0, 1), "3:1:0", "right skips an empty track")
t.eq(mc(holes, 3, 1, 0, -1), "1:1:0", "left skips an empty track")
t.eq(mc(holes, 2, 0, 0, 1), "3:1:0", "right from an empty track")
t.eq(mc(holes, 2, 0, 0, -1), "1:1:0", "left from an empty track")

-- degenerate input is left alone
t.eq(mc({}, 1, 1, 0, 1), "1:1:0", "no tracks")
t.eq(mc({ { notes = 0, effects = 0 } }, 1, 0, 0, 1), "1:0:0", "no columns anywhere")
t.eq(mc({ { notes = 2, effects = 0 } }, 1, 2, 0, 1), "1:1:0", "one track wraps onto itself")

t.done()
