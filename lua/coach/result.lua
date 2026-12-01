local M = {}

local pairs_by_open = { ["("] = ")", ["["] = "]", ["{"] = "}", ["<"] = ">" }
local quotes = { ['"'] = true, ["'"] = true, ["`"] = true }

local function balanced(text, open, close)
  local depth = 0
  for char in text:gmatch "." do
    if char == open then
      depth = depth + 1
    elseif char == close then
      depth = depth - 1
      if depth < 0 then return false end
    end
  end
  return depth == 0
end

local function is_word_char(char) return char ~= "" and char:match "[%w_]" ~= nil end

local function is_blank(char) return char == "" or char:match "%s" ~= nil end

function M.object(old, start, stop, suffix)
  local removed = old:sub(start, stop)
  local before, after = old:sub(start - 1, start - 1), old:sub(stop + 1, stop + 1)
  if pairs_by_open[before] == after and after ~= "" and balanced(removed, before, after) then return "i" .. before end
  if quotes[before] and before == after and not removed:find(before, 1, true) then return "i" .. before end
  if suffix == 0 and start > 1 and #removed >= 2 then return "$" end
  local word_edges = not is_word_char(before) and not is_word_char(after)
  if removed:match "^[%w_]+$" and word_edges then return "iw" end
  if removed:match "^[%w_]+%s+$" and not is_word_char(before) then return "aw" end
  if removed:match "^%S+$" and is_blank(before) and is_blank(after) then return "iW" end
end

function M.detect(old, new)
  if old == new then return nil end
  local limit = math.min(#old, #new)
  local prefix = 0
  while prefix < limit and old:byte(prefix + 1) == new:byte(prefix + 1) do
    prefix = prefix + 1
  end
  local suffix = 0
  while suffix < limit - prefix and old:byte(#old - suffix) == new:byte(#new - suffix) do
    suffix = suffix + 1
  end
  local start, stop = prefix + 1, #old - suffix
  if stop < start then return nil end
  local object = M.object(old, start, stop, suffix)
  if not object then return nil end
  local inserted = #new - suffix > prefix
  return { object = object, op = inserted and "c" or "d", removed = old:sub(start, stop) }
end

return M
