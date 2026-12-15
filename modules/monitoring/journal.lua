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
-- (API_TOKEN=x, --password x, 'Authorization: Bearer x'), a URL's or curl
-- -u's password, a private key, and long tokens of known shapes. It's a
-- guess: it misses a secret it can't tell from an argument, such as
-- sshpass -p x, and replaces some that aren't, such as sort --key 2.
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

-- name=value, and a name=value inside a value (--from-literal=password=x).
local function assignments(s)
  local function quoted(name)
    if secret_name(name) then
      return name .. "=" .. redacted
    end
  end
  s = s:gsub("([%w_%.%-]+)=(%b'')", quoted)
  s = s:gsub('([%w_%.%-]+)=(%b"")', quoted)
  s = s:gsub("([%w_%.%-]+)=([^%s;&|'\"]*)", function(name, value)
    if secret_name(name) then
      return name .. "=" .. redacted
    end
    return name .. "=" .. assignments(value)
  end)
  return s
end

local key_shapes = {
  "%f[%w]gh[pousr]_%w+",
  "%f[%w]github_pat_[%w_]+",
  "%f[%w]glpat%-[%w_%-]+",
  "%f[%w]xox[abeprs]%-[%w%-]+",
  "%f[%w]AKIA[%u%d]+",
  "%f[%w]sk%-[%w_%-]+",
  "%f[%w]AGE%-SECRET%-KEY%-1[%u%d]+",
  "%f[%w]eyJ[%w_%-]+%.[%w_%-]+%.[%w_%-]+",
}

local function redact(s)
  -- A space first, so %f[%S] finds an option at the start too.
  s = " " .. s
  s = s:gsub("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-.-%-%-%-%-%-END [%u ]*PRIVATE KEY%-%-%-%-%-", redacted)
  s = s:gsub("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-.*", redacted)
  s = s:gsub("(%a[%w+.%-]*://[^/%s:@'\"]*:)[^/%s@'\"]+@", "%1" .. redacted .. "@")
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
