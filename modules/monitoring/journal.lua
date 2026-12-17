-- Journal entries to OTLP log records: the message as the body, the syslog
-- priority as the severity, and the fields that say where an entry came from
-- as attributes. Container output (Docker's journald log driver) is dropped,
-- and a line typed at a shell has what looks like a secret redacted.
local severities = {
  [0] = { 21, "FATAL" },
  [1] = { 21, "FATAL" },
  [2] = { 21, "FATAL" },
  [3] = { 17, "ERROR" },
  [4] = { 13, "WARN" },
  [5] = { 9, "INFO" },
  [6] = { 9, "INFO" },
  [7] = { 5, "DEBUG" },
}

local fields = {
  _SYSTEMD_UNIT = "systemd.unit",
  SYSLOG_IDENTIFIER = "syslog.identifier",
  _TRANSPORT = "journal.transport",
  _BOOT_ID = "journal.boot_id",
  _PID = "process.pid",
  _UID = "process.uid",
  _COMM = "process.command",
  _EXE = "process.executable",
  _AUDIT_SESSION = "audit.session",
  _AUDIT_LOGINUID = "audit.loginuid",
  _AUDIT_TYPE_NAME = "audit.type",
  _AUDIT_ID = "audit.id",
  SHELL_NAME = "shell.name",
  SHELL_PID = "shell.pid",
  SHELL_CWD = "shell.cwd",
}

-- A command line a person typed (monitoring.shellCommands) with what looks
-- like a secret replaced: the value of a name or option that sounds like one
-- (API_TOKEN=x, --password x, 'Authorization: Bearer x', a JSON member
-- {"password":"x"}), a URL's or curl -u's password, a private key, and long
-- tokens of known shapes. It's a guess: it misses a secret it can't tell
-- from an argument, such as sshpass -p x, and replaces some that aren't,
-- such as sort --key 2. Every pattern starts at the start of a word or at a
-- quote, and nothing recurses, so a long line (a pasted heredoc) takes time
-- in proportion to its length.
local redacted = "[REDACTED]"

local function secret_name(name)
  name = name:lower()
  if name:find("file") or name:find("path") or name:find("dir") or name:find("stdin") or name:find("author$") then
    return false
  end
  for _, word in ipairs({ "pass", "pwd", "secret", "token", "auth", "cred", "key$" }) do
    if name:find(word) then
      return true
    end
  end
  return false
end

-- name=value, and a name=value inside a value (--from-literal=password=x),
-- however deep: from the first name on, the value's own names are read
-- left to right until one sounds like a secret.
local function assignments(s)
  local function quoted(name)
    if secret_name(name) then
      return name .. "=" .. redacted
    end
  end
  s = s:gsub("%f[%w_%.%-]([%w_%.%-]+)=(%b'')", quoted)
  s = s:gsub('%f[%w_%.%-]([%w_%.%-]+)=(%b"")', quoted)
  return (
    s:gsub("%f[%w_%.%-]([%w_%.%-]+)=([^%s;&|'\"]*)", function(first, value)
      local name, pos = first, 1
      while not secret_name(name) do
        local _, stop, inner = value:find("%f[%w_%.%-]([%w_%.%-]+)=", pos)
        if not stop then
          return nil
        end
        name, pos = inner, stop + 1
      end
      return first .. "=" .. value:sub(1, pos - 1) .. redacted
    end)
  )
end

-- The closing quote of a JSON string whose value starts at pos: for ", the
-- next one after an even number of backslashes; for \" (JSON inside a
-- double-quoted shell word, where each of the JSON's backslashes is two),
-- the next one after 4k+1: \" closes, \\\" is an escaped quote in the JSON,
-- \\\\\" an escaped backslash and then the close. nil when there's none, as
-- when the line ends inside the string.
local function closing(s, pos, quote)
  while true do
    local at = s:find('"', pos, true)
    if not at then
      return nil
    end
    local slashes = at - 1
    while slashes >= pos and s:sub(slashes, slashes) == "\\" do
      slashes = slashes - 1
    end
    slashes = at - 1 - slashes
    if quote == '"' and slashes % 2 == 0 then
      return at
    end
    if quote == '\\"' and slashes % 4 == 1 then
      return at - 1
    end
    pos = at + 1
  end
end

-- "name": value in JSON, and \"name\": value as inside a double-quoted shell
-- word: a string to its closing quote, or a number, true, false or null.
-- Not an object or an array: the names in it say what's secret.
local function json_members(s)
  local parts, pos = {}, 1
  while true do
    local _, stop, quote, name = s:find('(\\?")([%w_%.%-]+)%1%s*:%s*', pos)
    if not stop then
      break
    end
    table.insert(parts, s:sub(pos, stop))
    pos = stop + 1
    if secret_name(name) then
      if s:sub(pos, pos + #quote - 1) == quote then
        local close = closing(s, pos + #quote, quote)
        table.insert(parts, quote .. redacted .. (close and quote or ""))
        pos = close and close + #quote or #s + 1
      else
        local bare = s:match("^[%w%.%+%-]+", pos)
        if bare then
          table.insert(parts, redacted)
          pos = pos + #bare
        end
      end
    end
  end
  table.insert(parts, s:sub(pos))
  return table.concat(parts)
end

-- Each starts where a run of the characters a token is made of starts.
local key_shapes = {
  "%f[%w_%-]gh[pousr]_%w+",
  "%f[%w_%-]github_pat_[%w_]+",
  "%f[%w_%-]glpat%-[%w_%-]+",
  "%f[%w_%-]xox[abeprs]%-[%w%-]+",
  "%f[%w_%-]AKIA[%u%d]+",
  "%f[%w_%-]sk%-[%w_%-]+",
  "%f[%w_%-]AGE%-SECRET%-KEY%-1[%u%d]+",
  "%f[%w_%-]eyJ[%w_%-]+%.[%w_%-]+%.[%w_%-]+",
}

-- A private key, from its BEGIN line to its END line or the end of the line.
local function private_keys(s)
  local parts, pos = {}, 1
  while true do
    local start, stop = s:find("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-", pos)
    if not start then
      break
    end
    table.insert(parts, s:sub(pos, start - 1) .. redacted)
    local _, finish = s:find("%-%-%-%-%-END [%u ]*PRIVATE KEY%-%-%-%-%-", stop + 1)
    pos = (finish or #s) + 1
  end
  table.insert(parts, s:sub(pos))
  return table.concat(parts)
end

local function redact(s)
  -- A space first, so %f[%S] finds an option at the start too.
  s = " " .. s
  s = private_keys(s)
  s = s:gsub("(%f[%w+.%-][%w+.%-]+://[^/%s:@'\"]*:)[^/%s@'\"]+@", "%1" .. redacted .. "@")
  s = json_members(s)
  -- A header, quoted as a whole.
  s = s:gsub("(['\"])([%w_%-]+)(:%s*)[^'\"]*%1", function(quote, name, colon)
    if secret_name(name) then
      return quote .. name .. colon .. redacted .. quote
    end
  end)
  -- curl -u user:password; not a uid:gid, as docker's.
  s = s:gsub("(%f[%S]%-%-?u[se]*r?[=%s]%s*['\"]?[^%s:'\"]+:)([^%s'\"]+)", function(user, password)
    if not password:match("^%d+$") then
      return user .. redacted
    end
  end)
  s = assignments(s)
  -- --password x; not --password-stdin -u x.
  for _, value in ipairs({ "%b''", '%b""', "[^%s;&|'\"%-][^%s;&|'\"]*" }) do
    s = s:gsub("(%f[%S]%-%-?[%w_%.%-]+)(%s+)" .. value, function(name, space)
      if secret_name(name) then
        return name .. space .. redacted
      end
    end)
  end
  for _, shape in ipairs(key_shapes) do
    s = s:gsub(shape, function(key)
      if #key >= 20 then
        return redacted
      end
    end)
  end
  return s:sub(2)
end

function journal_to_otlp(tag, ts, record)
  if record.CONTAINER_ID ~= nil then
    return -1, ts, record
  end
  local sev = severities[tonumber(record.PRIORITY or 6)] or severities[6]
  local out = {
    body = record.MESSAGE or "",
    severity_number = sev[1],
    severity_text = sev[2],
  }
  for key, name in pairs(fields) do
    if record[key] ~= nil then
      out[name] = record[key]
    end
  end
  if record.SYSLOG_IDENTIFIER == "shell-command" then
    out.body = redact(out.body)
  end
  if record._TRANSPORT == "audit" then
    -- An audit record's command line is the audited process's, not a logger's.
    out["process.command_line"] = record._CMDLINE
    for key, value in pairs(record) do
      local field = key:match("^_AUDIT_FIELD_(.+)$")
      if field then
        -- The kernel quotes string fields (key="root-exec"); "(null)" is no key.
        value = value:match('^"(.*)"$') or value
        if value ~= "(null)" then
          out["audit." .. field:lower()] = value
        end
      end
    end
  end
  return 1, ts, out
end
