local moves = require "coach.moves"
local result = require "coach.result"
local K = moves.keys
local uv = vim.uv or vim.loop

local M = {}

local config = {
  learn_after = 5,
  learn_days = 2,
  relapse_after = 5,
  burst_idle_ms = 2000,
  result_margin = 3,
  max_line_bytes = 2000,
  idle_ms = 1500,
  cooldown_s = 180,
  daily_cap = { pause = 8, now = 25, strict = 25 },
  warmup_s = 60,
  intro_after_s = 300,
  intro_retry_days = 2,
  explorer_keys = 6,
  jump_back_window_s = 300,
  notify_timeout_ms = 9000,
  notify_min_width = 40,
  notify_max_width = 0.4,
  notify_padding = 4,
  peek_key = "<leader>uP",
  data_path = vim.fn.stdpath "data" .. "/coach.json",
  ignore_filetypes = { "neo-tree", "TelescopePrompt", "lazy", "mason", "oil", "snacks_dashboard" },
}

local modes = { pause = true, now = true, strict = true }

local special = {
  ["<BS>"] = K.bs,
  ["<C-W>"] = K.ctrl_w,
  ["<C-D>"] = K.ctrl_d,
  ["<C-U>"] = K.ctrl_u,
  ["<C-O>"] = K.ctrl_o,
  ["<C-A>"] = K.ctrl_a,
  ["<C-V>"] = K.ctrl_v,
  ["<C-^>"] = K.ctrl_caret,
  ["<C-6>"] = K.ctrl_caret,
  ["<C-H>"] = K.ctrl_h,
  ["<NL>"] = K.ctrl_j,
  ["<C-J>"] = K.ctrl_j,
  ["<C-K>"] = K.ctrl_k,
  ["<C-L>"] = K.ctrl_l,
  ["<Up>"] = K.up,
  ["<Down>"] = K.down,
  ["<Left>"] = K.left,
  ["<Right>"] = K.right,
  ["<Space>"] = " ",
  ["<lt>"] = "<",
  ["<Bslash>"] = "\\",
  ["<Bar>"] = "|",
}

local items, order = {}, {}
local state = { items = {}, lessons = {}, day = { date = "", shown = 0, intro = "" }, quiet_until = "", mode = "pause" }
local streams = { n = "", i = "" }
local queue = {}
local insert_cmd, edit_cmd, last_edit = "", "", nil
local explorer_keys, left_filetype, jump_from, search_cword = 0, "", nil, ""
local burst = nil
local last_key_ms, last_shown_s, started_s = 0, 0, os.time()
local started = false

local function today() return os.date "%Y-%m-%d" end

local function item_state(id)
  local st = state.items[id]
  if not st then
    st = { shown = 0, last_shown = 0, uses = 0, use_days = 0, last_use_date = "", triggers = 0, wasted = 0, relapses = 0, learned_times = 0, relapse_times = 0 }
    state.items[id] = st
  end
  if st.learned ~= nil then
    st.learned_times = math.max(st.learned_times or 0, st.learned and 1 or 0)
    st.learned = nil
  end
  return st
end

local function is_learned(st) return (st.learned_times or 0) > (st.relapse_times or 0) end

local function round(st) return (st.learned_times or 0) + (st.relapse_times or 0) end

local function read_disk()
  local fd = io.open(config.data_path, "r")
  if not fd then return nil end
  local raw = fd:read "*a"
  fd:close()
  local ok, decoded = pcall(vim.json.decode, raw)
  if ok and type(decoded) == "table" then return decoded end
end

local function merge_from(disk)
  if not disk then return end
  for id, other in pairs(disk.items or {}) do
    local st = item_state(id)
    if other.learned ~= nil then
      other.learned_times = math.max(other.learned_times or 0, other.learned and 1 or 0)
      other.learned = nil
    end
    if round(other) > round(st) then
      state.items[id] = vim.deepcopy(other)
    elseif round(other) == round(st) then
      for _, field in ipairs { "shown", "last_shown", "uses", "use_days", "triggers", "wasted", "relapses" } do
        st[field] = math.max(st[field] or 0, other[field] or 0)
      end
      if (other.last_use_date or "") > st.last_use_date then st.last_use_date = other.last_use_date end
    end
  end
  for id, lesson in pairs(disk.lessons or {}) do
    state.lessons[id] = state.lessons[id] or lesson
  end
  local day = disk.day or {}
  if day.date == state.day.date then
    state.day.shown = math.max(state.day.shown, day.shown or 0)
    if (day.intro or "") > state.day.intro then state.day.intro = day.intro end
  elseif (day.date or "") > state.day.date then
    state.day = { date = day.date, shown = day.shown or 0, intro = day.intro or "" }
  end
  if (disk.quiet_until or "") > state.quiet_until then state.quiet_until = disk.quiet_until end
end

local function write_disk()
  vim.fn.mkdir(vim.fn.fnamemodify(config.data_path, ":h"), "p")
  local fd = io.open(config.data_path, "w")
  if not fd then return end
  fd:write(vim.json.encode(state))
  fd:close()
end

local function save()
  local mode, quiet_until = state.mode, state.quiet_until
  merge_from(read_disk())
  state.mode, state.quiet_until = mode, quiet_until
  write_disk()
end

local function roll_day()
  if state.day.date ~= today() then state.day = { date = today(), shown = 0, intro = state.day.intro or "" } end
end

local function quiet() return vim.g.coach_disabled == true or state.quiet_until >= today() end

local function wrap(text, width)
  local out = {}
  for _, paragraph in ipairs(vim.split(text, "\n", { plain = true })) do
    local line = ""
    for word in paragraph:gmatch "%S+" do
      if line ~= "" and vim.fn.strdisplaywidth(line .. " " .. word) > width then
        table.insert(out, line)
        line = word
      else
        line = line == "" and word or (line .. " " .. word)
      end
    end
    table.insert(out, line)
  end
  return table.concat(out, "\n")
end

local function notify(text, level, timeout)
  local width = math.max(config.notify_min_width, math.floor(vim.o.columns * config.notify_max_width)) - config.notify_padding
  vim.notify(wrap(text, width), level or vim.log.levels.INFO, { title = "Coach", timeout = timeout or config.notify_timeout_ms })
end

local function pattern_for(keys)
  local out, pos = {}, 1
  while pos <= #keys do
    local name = keys:match("^<[^>]+>", pos)
    if name then
      table.insert(out, vim.pesc(special[name] or "\127"))
      pos = pos + #name
    else
      table.insert(out, vim.pesc(keys:sub(pos, pos)))
      pos = pos + 1
    end
  end
  return table.concat(out)
end

local function register(item)
  if items[item.id] then return items[item.id] end
  items[item.id] = item
  table.insert(order, item.id)
  return item
end

local function lesson_item(id, lesson)
  return {
    id = id,
    area = "editing",
    from_hardtime = true,
    keys = lesson.better,
    name = "use " .. lesson.better .. " instead of " .. lesson.worse,
    tip = "Faster: " .. lesson.better .. " does what " .. lesson.worse .. " did, in fewer keys.",
    saves = math.max(1, #lesson.worse - #lesson.better),
    use = { n = { "[^ ]" .. pattern_for(lesson.better) .. "$" } },
  }
end

local function apply_hardtime_mode()
  local ok, hardtime_config = pcall(require, "hardtime.config")
  if not ok then return end
  hardtime_config.config.restriction_mode = (state.mode == "strict" and not quiet()) and "block" or "hint"
end

local function queued(kind, id)
  for _, entry in ipairs(queue) do
    if entry.kind == kind and entry.item.id == id then return true end
  end
  return false
end

local function enqueue(kind, item, text)
  if queued(kind, item.id) then return end
  if kind == "win" or kind == "learned" or kind == "relapse" then
    table.insert(queue, 1, { kind = kind, item = item, text = text })
  else
    table.insert(queue, { kind = kind, item = item, text = text })
  end
  if state.mode ~= "pause" then vim.schedule(function() pcall(M.tick) end) end
end

local function fire(item, opts)
  opts = opts or {}
  local st = item_state(item.id)
  st.triggers = st.triggers + 1
  st.wasted = (st.wasted or 0) + (opts.wasted or item.saves or 3)
  if is_learned(st) then
    st.relapses = (st.relapses or 0) + 1
    if st.relapses < config.relapse_after then return end
    st.relapse_times = (st.relapse_times or 0) + 1
    st.relapses, st.uses, st.use_days, st.last_use_date, st.last_shown = 0, 0, 0, "", 0
    enqueue("relapse", item)
  end
  if os.time() - st.last_shown < 20 * 3600 then return end
  enqueue("tip", item, opts.text)
end

local function fire_event(name)
  for _, id in ipairs(order) do
    if items[id].event == name then fire(items[id]) end
  end
end

local function credit(item)
  local st = item_state(item.id)
  if is_learned(st) then
    st.relapses = math.max(0, (st.relapses or 0) - 1)
    return
  end
  if st.shown == 0 then return end
  st.uses = st.uses + 1
  if st.last_use_date ~= today() then
    st.last_use_date = today()
    st.use_days = st.use_days + 1
  end
  if st.uses == 1 then
    enqueue("win", item)
  elseif st.uses >= config.learn_after and st.use_days >= config.learn_days then
    st.learned_times = (st.learned_times or 0) + 1
    st.relapses = 0
    enqueue("learned", item)
  end
  save()
end

local function matches(patterns, text)
  for _, pattern in ipairs(patterns or {}) do
    if text:find(pattern) then return true end
  end
  return false
end

local function tracked_buffer()
  if vim.bo.buftype ~= "" then return false end
  if vim.api.nvim_win_get_config(0).relative ~= "" then return false end
  return not vim.tbl_contains(config.ignore_filetypes, vim.bo.filetype)
end

local function stream_for(mode)
  local first = mode:sub(1, 1)
  if first == "n" or first == "v" or first == "V" or first == K.ctrl_v then return "n" end
  if first == "i" then return "i" end
end

local function tokens(typed)
  local name, out, pos = vim.fn.keytrans(typed), {}, 1
  while pos <= #name do
    local chunk = name:match("^<[^>]+>", pos) or name:sub(pos, pos)
    pos = pos + #chunk
    if #chunk == 1 then
      table.insert(out, chunk)
    elseif special[chunk] then
      table.insert(out, special[chunk])
    elseif not (chunk:find "Mouse" or chunk:find "ScrollWheel") then
      table.insert(out, "\127")
    end
  end
  return out
end

local function take(stream, tok)
  streams[stream] = (streams[stream] .. tok):sub(-40)
  local text = "\0" .. streams[stream]
  if stream == "n" and text:find "g[dDy]$" then jump_from = { buf = vim.api.nvim_get_current_buf(), at = os.time() } end
  for _, id in ipairs(order) do
    local item = items[id]
    if item.use and matches(item.use[stream], text) then credit(item) end
    if item.trigger and matches(item.trigger[stream], text) and (not item.guard or item.guard(text)) then
      fire(item)
      streams[stream] = ""
      return
    end
  end
end

local function finish_burst()
  local b = burst
  burst = nil
  if not b or not vim.api.nvim_buf_is_valid(b.buf) then return end
  if vim.api.nvim_buf_get_changedtick(b.buf) ~= b.last_tick then
    b.changed, b.keys_used = true, b.keys
  end
  if not b.line or not b.changed or vim.api.nvim_buf_line_count(b.buf) ~= b.lines then return end
  local now_line = vim.api.nvim_buf_get_lines(b.buf, b.lnum - 1, b.lnum, false)[1] or ""
  local found = result.detect(b.line, now_line)
  local item = found and items["result:" .. found.object]
  if not item then return end
  local line_end = found.object == "$"
  local used_it = line_end and (b.typed:find "[DC]" or b.typed:find "[cd]%$") or b.typed:find("[cdyv]" .. vim.pesc(found.object))
  if used_it then return end
  local best = line_end and 1 or 3
  if b.keys_used < best + config.result_margin then return end
  local move = line_end and (found.op == "c" and "C" or "D") or (found.op .. found.object)
  local verb = found.op == "c" and "changed" or "deleted"
  local where = item.where ~= "" and (", " .. item.where) or ""
  local text = string.format("You %s %s using %d keys. %s does it in %d%s.", verb, item.label, b.keys_used, move, best, where)
  for index = #queue, 1, -1 do
    local queued_id = queue[index].item.id
    if queue[index].kind == "tip" and (queued_id == "x_spam" or queued_id == "backspace_spam") then table.remove(queue, index) end
  end
  fire(item, { text = text, wasted = b.keys_used - best })
end

local function track_burst(mode, stream, toks)
  local buf = vim.api.nvim_get_current_buf()
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  if burst and (burst.buf ~= buf or burst.lnum ~= lnum) then finish_burst() end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  if burst and tick ~= burst.last_tick then
    burst.changed, burst.keys_used, burst.last_tick = true, burst.keys, tick
  end
  if not burst or (not burst.changed and mode == "n") then
    burst = {
      buf = buf,
      lnum = lnum,
      line = vim.fn.col "$" <= config.max_line_bytes and vim.api.nvim_get_current_line() or nil,
      lines = vim.api.nvim_buf_line_count(buf),
      last_tick = tick,
      keys = 0,
      keys_used = 0,
      changed = false,
      typed = "",
    }
  end
  if stream == "n" then burst.typed = (burst.typed .. table.concat(toks)):sub(-80) end
  for _, tok in ipairs(toks) do
    local printable = #tok == 1 and tok:byte() >= 32 and tok:byte() ~= 127
    if stream == "n" or not printable then burst.keys = burst.keys + 1 end
  end
end

local function handle(typed)
  if vim.fn.reg_recording() ~= "" or vim.fn.reg_executing() ~= "" then return end
  if vim.bo.filetype == "neo-tree" then
    explorer_keys = explorer_keys + 1
    return
  end
  if not tracked_buffer() then return end
  local mode = vim.api.nvim_get_mode().mode
  local stream = stream_for(mode)
  if not stream then return end
  local toks = tokens(typed)
  if #toks == 0 then return end
  last_key_ms = uv.now()
  if stream == "n" then
    local chunk = table.concat(toks)
    insert_cmd = mode:sub(1, 2) == "no" and insert_cmd .. chunk or chunk
  end
  track_burst(mode, stream, toks)
  for _, tok in ipairs(toks) do
    take(stream, tok)
  end
end

function M.hardtime_hint(text)
  local key = text:match "^You pressed the (%S+) key too soon"
  if key then
    for _, id in ipairs(order) do
      if items[id].hardtime and vim.tbl_contains(items[id].hardtime, key) then fire(items[id]) end
    end
    if state.mode == "strict" and not quiet() and #queue == 0 then
      notify("Blocked: " .. key .. " pressed too many times in a row. Use a count or a search.", vim.log.levels.WARN, 3000)
    end
    return
  end
  local better, worse = text:match "^Use (.-) instead of (.+)$"
  if not better then return end
  better = vim.split(better, " or ", { plain = true })[1]
  local id = "hardtime:" .. better .. ":" .. worse
  local lesson = { better = better, worse = worse }
  state.lessons[id] = state.lessons[id] or lesson
  fire(register(lesson_item(id, lesson)))
end

local function on_insert_leave()
  if not tracked_buffer() then return end
  local cmd = edit_cmd
  vim.schedule(function()
    local text = vim.fn.getreg "."
    if cmd == "" or cmd:find "%." or #text < 2 then
      last_edit = nil
      return
    end
    local record = cmd .. "\0" .. text
    if record == last_edit then fire_event "repeat_edit" end
    last_edit = record
  end)
end

local function renames_symbols()
  return #vim.lsp.get_clients { bufnr = 0, method = "textDocument/rename" } > 0
end

local function on_cmdline_leave()
  if vim.v.event.abort then return end
  local kind, line = vim.fn.getcmdtype(), vim.fn.getcmdline()
  if kind == ":" then
    local word = line:match "^%%s/\\<([%a_][%w_]*)\\>/" or line:match "^%%s/([%a_][%w_]*)/"
    if word and renames_symbols() then
      fire_event "symbol_substitute"
    elseif line:match "^%%s/.+/.*/[gi]*c[gi]*$" then
      fire_event "confirm_substitute"
    elseif line:match "^e%s+%S" or line:match "^edit%s+%S" then
      fire_event "edit_by_path"
    end
    return
  end
  if (kind ~= "/" and kind ~= "?") or not tracked_buffer() then return end
  local cword = search_cword
  if #line >= 3 and (line == cword or line == "\\<" .. cword .. "\\>") then
    fire_event "search_cword"
    return
  end
  vim.schedule(function()
    local ok, count = pcall(vim.fn.searchcount, { pattern = line, maxcount = 1, timeout = 100 })
    if ok and count.total == 0 then fire_event "search_missing" end
  end)
end

local function on_buf_enter()
  if vim.bo.buftype ~= "" or vim.bo.filetype == "neo-tree" then return end
  if left_filetype == "neo-tree" and explorer_keys >= config.explorer_keys then fire_event "explorer_hunt" end
  explorer_keys = 0
  local buf = vim.api.nvim_get_current_buf()
  if jump_from and jump_from.buf == buf then
    local returned_by_hand = os.time() - jump_from.at <= config.jump_back_window_s and not streams.n:find(K.ctrl_o .. "$")
    if returned_by_hand then fire_event "back_after_jump" end
    jump_from = nil
  end
end

local function waste_by_area()
  local totals = {}
  for id, item in pairs(items) do
    local st = state.items[id]
    if st and item.area then totals[item.area] = (totals[item.area] or 0) + (st.wasted or 0) end
  end
  return totals
end

local function next_intro()
  local cutoff = os.time() - config.intro_retry_days * 86400
  local totals = waste_by_area()
  local best, best_score
  for index, intro in ipairs(moves.intros) do
    local st = item_state(intro.id)
    if not is_learned(st) and st.uses == 0 and st.shown < 2 and st.last_shown < cutoff then
      local score = (totals[intro.area] or 0) * 1000 - index
      if not best or score > best_score then
        best, best_score = intro, score
      end
    end
  end
  return best
end

local function message(entry)
  local item = entry.item
  if entry.kind == "tip" then return entry.text or item.tip end
  if entry.kind == "relapse" then return "The old habit is back: " .. item.name .. ". It is on your practice list again." end
  if entry.kind == "intro" then return "Move of the day: " .. item.keys .. "\n" .. item.tip end
  if entry.kind == "win" then return "Nice, you used it: " .. item.name .. ". A few more times and it is yours." end
  return "Learned: " .. item.name .. " (" .. item.keys .. "). Type :Coach to see your list."
end

local function ready_to_show()
  if quiet() then return false end
  if state.mode ~= "pause" then return true end
  if os.time() - started_s < config.warmup_s then return false end
  if uv.now() - last_key_ms < config.idle_ms then return false end
  if vim.api.nvim_get_mode().mode ~= "n" then return false end
  return vim.api.nvim_win_get_config(0).relative == ""
end

function M.tick()
  roll_day()
  if #queue == 0 and state.day.intro ~= today() and os.time() - started_s >= config.intro_after_s then
    local intro = next_intro()
    if intro then enqueue("intro", intro) end
    state.day.intro = today()
  end
  if burst and uv.now() - last_key_ms >= config.burst_idle_ms and vim.api.nvim_get_mode().mode == "n" then finish_burst() end
  if #queue == 0 or not ready_to_show() then return end
  local pick = 1
  if queue[1].kind == "tip" or queue[1].kind == "intro" then
    local most = -1
    for index, candidate in ipairs(queue) do
      local wasted = item_state(candidate.item.id).wasted or 0
      if wasted > most then
        pick, most = index, wasted
      end
    end
  end
  local entry = queue[pick]
  if entry.kind == "tip" or entry.kind == "intro" then
    local cooled = state.mode ~= "pause" or os.time() - last_shown_s >= config.cooldown_s
    if not cooled or state.day.shown >= (config.daily_cap[state.mode] or 8) then return end
    local st = item_state(entry.item.id)
    st.shown = st.shown + 1
    st.last_shown = os.time()
    state.day.shown = state.day.shown + 1
    last_shown_s = os.time()
  end
  table.remove(queue, pick)
  local level = state.mode == "pause" and vim.log.levels.INFO or vim.log.levels.WARN
  notify(message(entry), level)
  save()
end

local function row(item, right)
  return string.format("  %-20s %-46s %-10s %s", item.keys, item.name, item.area or "", right or "")
end

local function panel_lines()
  local practicing, learned, habits = {}, {}, {}
  for _, id in ipairs(order) do
    local item, st = items[id], item_state(id)
    if is_learned(st) then
      table.insert(learned, row(item))
    elseif st.shown > 0 then
      table.insert(practicing, row(item, string.format("%d of %d uses", math.min(st.uses, config.learn_after), config.learn_after)))
    end
    if (item.trigger or item.event or item.hardtime or item.from_hardtime or item.object) and st.triggers > 0 then
      table.insert(habits, { item = item, count = st.triggers, wasted = st.wasted or 0 })
    end
  end
  table.sort(habits, function(a, b) return a.wasted > b.wasted end)
  local lines = { "Practicing" }
  vim.list_extend(lines, #practicing > 0 and practicing or { "  nothing yet, tips show up as you work" })
  vim.list_extend(lines, { "", "Learned" })
  vim.list_extend(lines, #learned > 0 and learned or { "  nothing yet" })
  local upcoming = next_intro()
  if upcoming then vim.list_extend(lines, { "", "Next move of the day", row(upcoming) }) end
  vim.list_extend(lines, { "", "Old habits, costliest first" })
  for i = 1, math.min(#habits, 10) do
    table.insert(lines, row(habits[i].item, string.format("about %d extra keys", habits[i].wasted)))
  end
  if #habits == 0 then table.insert(lines, "  none yet") end
  local mode_line = {
    pause = "Tips wait until you pause.",
    now = "Tips show the moment it happens.",
    strict = "Tips show the moment it happens, and repeated h j k l presses are blocked.",
  }
  local status = quiet() and "Quiet until tomorrow. :Coach on turns tips back on." or ":Coach quiet silences tips until tomorrow."
  vim.list_extend(lines, {
    "",
    "Mode: " .. state.mode .. ". " .. mode_line[state.mode] .. " Change it with :Coach mode pause, now or strict.",
    status,
    "Press q to close.",
  })
  return lines
end

function M.open()
  local lines = panel_lines()
  local width = 0
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line))
  end
  width = math.min(width + 2, vim.o.columns - 4)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  local height = math.min(#lines, vim.o.lines - 4)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " Coach ",
    title_pos = "center",
  })
  vim.wo[win].wrap = true
  for _, key in ipairs { "q", "<Esc>" } do
    vim.keymap.set("n", key, function() vim.api.nvim_win_close(win, true) end, { buffer = buf, nowait = true })
  end
end

function M.peek()
  local ok, precognition = pcall(require, "precognition")
  if ok then precognition.peek() end
end


local function command(args)
  local sub, value = args.fargs[1], args.fargs[2]
  if sub == "quiet" then
    state.quiet_until = today()
    apply_hardtime_mode()
    save()
    notify "Coach is quiet until tomorrow."
  elseif sub == "on" then
    state.quiet_until = ""
    apply_hardtime_mode()
    save()
    notify "Coach tips are back on."
  elseif sub == "mode" then
    if not modes[value or ""] then
      notify("Mode is " .. state.mode .. ". Pick one: :Coach mode pause, now or strict.")
      return
    end
    state.mode = value
    apply_hardtime_mode()
    save()
    notify("Coach mode: " .. value .. ".")
  elseif sub == "peek" then
    M.peek()
  elseif sub == "reset" then
    state = { items = {}, lessons = {}, day = { date = today(), shown = 0, intro = "" }, quiet_until = "", mode = state.mode }
    queue = {}
    write_disk()
    notify "Coach progress cleared."
  else
    M.open()
  end
end

function M.status() return { state = state, queue = queue, streams = streams } end

local function setup_helpers()
  local has_hardtime, hardtime = pcall(require, "hardtime")
  if has_hardtime then
    hardtime.setup {
      restriction_mode = (state.mode == "strict" and not quiet()) and "block" or "hint",
      disable_mouse = false,
      max_count = 4,
      disabled_keys = { ["<Up>"] = false, ["<Down>"] = false, ["<Left>"] = false, ["<Right>"] = false },
      callback = function(text) pcall(M.hardtime_hint, text) end,
    }
  end
  local has_precognition, precognition = pcall(require, "precognition")
  if has_precognition then precognition.setup { startVisible = false, showBlankVirtLine = false } end
  if config.peek_key and vim.fn.maparg(vim.keycode(config.peek_key), "n") == "" then
    vim.keymap.set("n", config.peek_key, M.peek, { desc = "Show motion hints until the cursor moves" })
  end
end

function M.setup(opts)
  if started then return end
  started = true
  config = vim.tbl_deep_extend("force", config, vim.g.coach_opts or {}, opts or {})
  for _, list in ipairs { moves.habits, moves.objects, moves.intros } do
    for _, item in ipairs(list) do
      register(item)
    end
  end
  merge_from(read_disk())
  local disk = read_disk()
  if disk and modes[disk.mode or ""] then state.mode = disk.mode end
  for id, lesson in pairs(state.lessons) do
    register(lesson_item(id, lesson))
  end
  roll_day()
  started_s = os.time()
  setup_helpers()

  vim.on_key(function(_, typed)
    if typed and typed ~= "" then pcall(handle, typed) end
  end, vim.api.nvim_create_namespace "coach")

  local group = vim.api.nvim_create_augroup("coach", { clear = true })
  local function on(event, callback) vim.api.nvim_create_autocmd(event, { group = group, callback = function() pcall(callback) end }) end
  on("InsertEnter", function() edit_cmd = insert_cmd end)
  on("InsertLeave", on_insert_leave)
  on("CmdlineEnter", function() search_cword = vim.fn.expand "<cword>" end)
  on("CmdlineLeave", on_cmdline_leave)
  on("BufLeave", function() left_filetype = vim.bo.filetype end)
  on("BufEnter", on_buf_enter)
  on("VimLeavePre", save)

  vim.api.nvim_create_user_command("Coach", command, {
    nargs = "*",
    complete = function(_, line)
      if line:match "mode%s+%S*$" then return { "pause", "now", "strict" } end
      return { "mode", "quiet", "on", "peek", "reset" }
    end,
  })

  local timer = uv.new_timer()
  timer:start(1000, 1000, vim.schedule_wrap(function() pcall(M.tick) end))
end

return M
