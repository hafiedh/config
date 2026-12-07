-- Extract one or more fields (dot/bracket paths) from JSON log line(s).
-- Paths are comma/space separated: `req, resp` returns both fields as one JSON
-- object. When a selected value is a JSON string (e.g. Loki's `line`), it is
-- expanded so the structure is readable instead of a single escaped blob.
local M = {}

local last_path = nil

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function decode_json(text)
  local ok, value = pcall(vim.json.decode, text)
  if not ok then
    return false, nil
  end
  return true, value
end

-- Resolve helper binaries once per session (also keeps PATH lookup out of the
-- hot path when extracting a range).
local exe_cache = {}
local function exe(name)
  if exe_cache[name] == nil then
    local path = vim.fn.exepath(name)
    exe_cache[name] = path ~= "" and path or false
  end
  return exe_cache[name] or nil
end

local MAX_CANDIDATES = 64

--- Parse a log line: skip any "file:12:" / "[INFO]" / timestamp prefix before
--- the JSON. Every `{` / `[` on the line is a candidate, in order, but the
--- scan is capped so a broken multi-megabyte line cannot freeze the editor.
local function decode_line(line)
  line = trim(line)
  if line == "" then
    return false, "empty line"
  end

  local positions = {}
  local index = 1
  while #positions < MAX_CANDIDATES do
    local start = line:find("[{%[]", index)
    if not start then
      break
    end

    positions[#positions + 1] = start
    local candidate = line:sub(start)
    local ok, value = decode_json(candidate)
    if ok then
      return true, value, candidate
    end

    index = start + 1
  end

  if #positions == 0 then
    return false, "no JSON object in line"
  end

  local repair = exe("jsonrepair")
  if repair then
    -- Repair the leading candidate, plus the first `{` when it differs (e.g.
    -- "[INFO] {...}" where the bracket is not JSON). Skip bare fragments like
    -- a lone "{" that jsonrepair would happily turn into "{}".
    local candidates = { positions[1] }
    local first_brace = line:find("{", 1, true)
    if first_brace and first_brace ~= positions[1] then
      candidates[#candidates + 1] = first_brace
    end

    for _, start in ipairs(candidates) do
      local fragment = line:sub(start)
      if fragment:find(":", 1, true) or fragment:find(",", 1, true) then
        local repaired = vim.fn.system({ repair }, fragment)
        if vim.v.shell_error == 0 then
          local ok, value = decode_json(repaired)
          if ok then
            return true, value, repaired
          end
        end
      end
    end
  end

  return false, "invalid JSON (run <leader>jj first)"
end

local function decode_json_string(value)
  if type(value) ~= "string" then
    return value
  end

  local trimmed = trim(value)
  if not trimmed:match("^[%{%[]") then
    return value
  end

  local ok, decoded = decode_json(trimmed)
  if not ok then
    return value
  end

  return decoded
end

--- Split a path like `a.b[0]["c.d"]` into segments.
local function parse_path(path)
  local segments = {}
  local i, len = 1, #path

  while i <= len do
    local char = path:sub(i, i)

    if char == "." then
      i = i + 1
    elseif char == "[" then
      local j = i + 1
      local quote = path:sub(j, j)

      if quote == '"' or quote == "'" then
        local buf = {}
        j = j + 1
        while j <= len and path:sub(j, j) ~= quote do
          local ch = path:sub(j, j)
          if ch == "\\" then
            buf[#buf + 1] = path:sub(j + 1, j + 1)
            j = j + 2
          else
            buf[#buf + 1] = ch
            j = j + 1
          end
        end

        if j > len then
          return nil, "unterminated quoted key in path"
        end
        j = j + 1
        if path:sub(j, j) ~= "]" then
          return nil, "missing ']' after quoted key in path"
        end

        segments[#segments + 1] = table.concat(buf)
        i = j + 1
      else
        local close = path:find("]", j, true)
        if not close then
          return nil, "missing ']' in path"
        end

        local raw = path:sub(j, close - 1)
        if raw == "" then
          return nil, "empty '[]' in path"
        end

        segments[#segments + 1] = raw
        i = close + 1
      end
    else
      local stop = len
      local dot = path:find(".", i, true)
      if dot and dot - 1 < stop then
        stop = dot - 1
      end
      local bracket = path:find("[", i, true)
      if bracket and bracket - 1 < stop then
        stop = bracket - 1
      end

      segments[#segments + 1] = path:sub(i, stop)
      i = stop + 1
    end
  end

  return segments
end

--- Split a path list on top-level commas/whitespace (`req, resp` or `req resp`).
--- Commas and spaces inside `["..."]` keys stay part of the path.
local function split_paths(input)
  local paths, buf = {}, {}
  local quote, depth = nil, 0

  local function flush()
    local path = trim(table.concat(buf))
    if path ~= "" then
      paths[#paths + 1] = path
    end
    buf = {}
  end

  local i, len = 1, #input
  while i <= len do
    local char = input:sub(i, i)

    if quote then
      buf[#buf + 1] = char
      if char == "\\" and i < len then
        buf[#buf + 1] = input:sub(i + 1, i + 1)
        i = i + 2
      else
        if char == quote then
          quote = nil
        end
        i = i + 1
      end
    elseif char == '"' or char == "'" then
      quote = char
      buf[#buf + 1] = char
      i = i + 1
    elseif char == "[" then
      depth = depth + 1
      buf[#buf + 1] = char
      i = i + 1
    elseif char == "]" then
      if depth > 0 then
        depth = depth - 1
      end
      buf[#buf + 1] = char
      i = i + 1
    elseif depth == 0 and (char == "," or char:match("%s")) then
      flush()
      i = i + 1
    else
      buf[#buf + 1] = char
      i = i + 1
    end
  end

  flush()
  return paths
end

local function type_name(value)
  if value == vim.NIL then
    return "null"
  end
  return type(value)
end

--- Walk a parsed path against a decoded value. Returns the value plus a jq
--- plan (so exact number literals survive) and the steps that crossed a
--- JSON-encoded string such as Loki's `line`.
local function walk(root, path)
  local segments, parse_err = parse_path(path)
  if not segments then
    return nil, nil, nil, parse_err
  end

  local plan, hops = {}, {}
  local current = root

  for index, segment in ipairs(segments) do
    if type(current) ~= "table" then
      return nil, nil, nil,
        ("cannot descend into %s at '%s'"):format(type_name(current), segment)
    end

    local step = { key = segment, index = false }
    local value = current[segment]
    if value == nil and segment:match("^%d+$") then
      local number = tonumber(segment)
      if (vim.islist or vim.tbl_islist)(current) then
        value = current[number + 1] -- array paths are 0-based, like JSON
        step.key = number
        step.index = true
      else
        value = current[number]
      end
    end
    if value == nil then
      return nil, nil, nil, ("field '%s' not found"):format(segment)
    end

    plan[#plan + 1] = step

    if index < #segments and type(value) == "string" then
      local decoded = decode_json_string(value)
      if decoded ~= value then
        hops[index] = true
        value = decoded
      end
    end

    current = value
  end

  return current, plan, hops
end

local MAX_PRETTY_DEPTH = 100

local function lua_pretty(value, indent, depth)
  indent = indent or ""
  depth = depth or 0

  if depth > MAX_PRETTY_DEPTH then
    return '"<max depth>"'
  end

  local kind = type(value)

  if value == vim.NIL then
    return "null"
  elseif kind == "string" or kind == "number" or kind == "boolean" then
    return vim.json.encode(value)
  elseif kind ~= "table" then
    return tostring(value)
  end

  if next(value) == nil then
    return vim.json.encode(value) -- "{}" or "[]"
  end

  local inner = indent .. "  "
  local parts = {}
  local is_list = (vim.islist or vim.tbl_islist)(value)

  if is_list then
    for _, item in ipairs(value) do
      parts[#parts + 1] = inner .. lua_pretty(item, inner, depth + 1)
    end
    return "[\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "]"
  end

  local keys = {}
  for key in pairs(value) do
    keys[#keys + 1] = key
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)

  for _, key in ipairs(keys) do
    parts[#parts + 1] = inner
      .. vim.json.encode(tostring(key))
      .. ": "
      .. lua_pretty(value[key], inner, depth + 1)
  end
  return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
end

--- jq keeps the original key order and number precision, unlike decode + encode.
local function jq_pretty(json_text)
  local jq = exe("jq")
  if not jq then
    return nil
  end

  local out = vim.fn.system({ jq, "." }, json_text)
  if vim.v.shell_error ~= 0 then
    return nil
  end

  return (out:gsub("\n$", ""))
end

local function format_value(value)
  if value == vim.NIL then
    return "null"
  end

  if type(value) == "string" then
    local trimmed = trim(value)
    if trimmed:match("^[%{%[]") then
      local pretty = jq_pretty(trimmed)
      if pretty then
        return pretty
      end
      local ok, decoded = decode_json(trimmed)
      if ok then
        return lua_pretty(decoded)
      end
    end
    return value
  end

  if type(value) == "table" then
    local ok, encoded = pcall(vim.json.encode, value)
    if ok then
      return jq_pretty(encoded) or lua_pretty(value)
    end
    return lua_pretty(value)
  end

  return tostring(value)
end

--- Build a jq path from the walk plan. Every key is JSON-quoted, so a field
--- name can never break out of the filter expression.
local function jq_filter(plan, hops)
  local parts = {}
  for index, step in ipairs(plan) do
    if step.index then
      parts[#parts + 1] = ("[%d]"):format(step.key)
    else
      parts[#parts + 1] = ("[%s]"):format(vim.json.encode(step.key))
    end
    if hops[index] then
      parts[#parts + 1] = "|fromjson"
    end
  end
  return "." .. table.concat(parts)
end

--- Extract with jq from the raw line: int64 ids / nanosecond timestamps keep
--- their exact digits instead of being rounded through a Lua double.
local function jq_extract(raw_text, plan, hops)
  local jq = exe("jq")
  if not jq then
    return nil
  end

  local out = vim.fn.system({ jq, "-c", jq_filter(plan, hops) }, raw_text)
  if vim.v.shell_error ~= 0 then
    return nil
  end

  return (out:gsub("\n$", ""))
end

local function format_token(token)
  local first = token:sub(1, 1)

  if first == '"' then
    local ok, decoded = decode_json(token)
    if ok then
      return format_value(decoded)
    end
    return token
  end

  if first == "{" or first == "[" then
    return jq_pretty(token) or token
  end

  return token -- number/boolean/null literal, precision preserved
end

-- Expand only strings that hold a JSON object/array; other strings (plain
-- values, numbers as text) are left untouched.
local EXPAND_DEF =
  [[def jsonfield_expand: if type == "string" and test("^\\s*[\\[{]") then (try fromjson catch .) else . end; ]]

--- Extract several paths at once as a single JSON object, keyed by path.
local function jq_multi_extract(raw_text, entries)
  local jq = exe("jq")
  if not jq then
    return nil
  end

  local fields = {}
  for _, entry in ipairs(entries) do
    fields[#fields + 1] = ("%s: ((%s) | jsonfield_expand)"):format(
      vim.json.encode(entry.label),
      jq_filter(entry.plan, entry.hops)
    )
  end

  local filter = EXPAND_DEF .. "{" .. table.concat(fields, ", ") .. "}"
  local out = vim.fn.system({ jq, "-c", filter }, raw_text)
  if vim.v.shell_error ~= 0 then
    return nil
  end

  return (out:gsub("\n$", ""))
end

--- Fallback when jq is unavailable: same shape, built in Lua.
local function multi_from_values(entries)
  local value = {}
  for _, entry in ipairs(entries) do
    value[entry.label] = decode_json_string(entry.value)
  end
  return lua_pretty(value)
end

local function extract(raw_text, root, path)
  local value, plan, hops, err = walk(root, path)
  if value == nil then
    return nil, err
  end

  local token = jq_extract(raw_text, plan, hops)
  if token then
    return format_token(token)
  end

  return format_value(value)
end

local function open_result(text, json_result)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = json_result and "json" or "text"

  vim.cmd("botright vsplit")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)

  if vim.o.columns >= 160 then
    vim.api.nvim_win_set_width(win, math.floor(vim.o.columns * 0.5))
  end

  return buf
end

local function copy_to_clipboard(text)
  local ok = pcall(vim.fn.setreg, "+", text)
  if ok and vim.fn.getreg("+") == text then
    vim.notify("JsonField: copied to clipboard")
  else
    vim.notify("JsonField: clipboard unavailable", vim.log.levels.WARN)
  end
end

local function show_available_fields(lines)
  local first = nil
  for _, line in ipairs(lines) do
    if trim(line) ~= "" then
      first = line
      break
    end
  end

  local ok, root = decode_line(first or "")
  if not ok or type(root) ~= "table" then
    vim.notify("JsonField: no JSON object on this line", vim.log.levels.WARN)
    return
  end

  local keys = vim.tbl_keys(root)
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)

  vim.notify("JsonField fields: " .. table.concat(keys, ", "), vim.log.levels.INFO)
end

--- Entry point used by :JsonField and <leader>jf.
--- @param line1 integer first line of the range (1-based)
--- @param line2 integer last line of the range
--- @param bang boolean|nil copy the result to the system clipboard
function M.run(line1, line2, bang)
  local lines = vim.api.nvim_buf_get_lines(0, line1 - 1, line2, false)

  vim.ui.input({ prompt = "JSON field path(s): ", default = last_path or "" }, function(input)
    if input == nil then
      return
    end

    local path = trim(input)
    local paths = split_paths(path)
    if #paths == 0 then
      show_available_fields(lines)
      return
    end

    last_path = path

    local results, failures = {}, {}
    for offset, line in ipairs(lines) do
      if trim(line) ~= "" then
        local lnum = line1 + offset - 1
        local ok, root, raw = decode_line(line)
        if not ok then
          failures[#failures + 1] = ("line %d: %s"):format(lnum, root)
        elseif #paths == 1 then
          local result, err = extract(raw, root, paths[1])
          if result == nil then
            failures[#failures + 1] = ("line %d: %s"):format(lnum, err)
          else
            results[#results + 1] = result
          end
        else
          local entries = {}
          for _, one in ipairs(paths) do
            local value, plan, hops, err = walk(root, one)
            if value == nil then
              failures[#failures + 1] = ("line %d: %s: %s"):format(lnum, one, err)
            else
              entries[#entries + 1] = { label = one, plan = plan, hops = hops, value = value }
            end
          end

          if #entries > 0 then
            local token = jq_multi_extract(raw, entries)
            results[#results + 1] = token and format_token(token) or multi_from_values(entries)
          end
        end
      end
    end

    if #results == 0 then
      local reason = "nothing to extract"
      if #failures > 0 then
        reason = table.concat(vim.list_slice(failures, 1, 3), "; ")
        if #failures > 3 then
          reason = reason .. (" (and %d more)"):format(#failures - 3)
        end
      end
      vim.notify("JsonField: " .. reason, vim.log.levels.ERROR)
      return
    end

    if #failures > 0 then
      vim.notify(
        ("JsonField: %d lookup(s) skipped - %s"):format(#failures, failures[1]),
        vim.log.levels.WARN
      )
    end

    local multiline = false
    for _, result in ipairs(results) do
      if result:find("\n", 1, true) then
        multiline = true
        break
      end
    end

    local text = table.concat(results, multiline and "\n\n" or "\n")

    if bang then
      copy_to_clipboard(text)
    end

    local json_result = false
    if #results == 1 then
      local trimmed = trim(text)
      local ok = decode_json(trimmed)
      json_result = trimmed:match("^[%{%[]") ~= nil and ok
    end

    open_result(text, json_result)
  end)
end

vim.api.nvim_create_user_command("JsonField", function(opts)
  M.run(opts.line1, opts.line2, opts.bang)
end, {
  range = true,
  bang = true,
  desc = "Extract JSON field(s) from the current line/range (expands JSON strings)",
})

return M
