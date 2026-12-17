-- journal.lua's record of shell commands (monitoring.shellCommands).
--   luajit shell-commands.lua <journal.lua> <expected sessions> <record>...
-- Each record is what the shells' hooks gave logger --journald, one FIELD=value
-- per line. Checks the records against the expected sessions, then what the
-- redaction replaces and leaves.
dofile(arg[1])

local failures = {}
local function check(ok, message)
  if not ok then
    table.insert(failures, message)
  end
end

local function ship(record)
  local keep, _, out = journal_to_otlp("journal", 0, record)
  return keep == 1 and out or nil
end

-- The sessions: one "<shell>|<working directory's name>|<body>" per record.
local want = {}
for line in io.lines(arg[2]) do
  table.insert(want, line)
end
local got = {}
for i = 3, #arg do
  local record = {}
  for line in io.lines(arg[i]) do
    local key, value = line:match("^([A-Z_]+)=(.*)$")
    check(key and record[key] == nil, arg[i] .. ": not one field per line: " .. line)
    if key then
      record[key] = value
    end
  end
  local out = ship(record)
  check(out, arg[i] .. " was dropped")
  if out then
    check(out["syslog.identifier"] == "shell-command", arg[i] .. ": syslog.identifier")
    check(out.severity_text == "INFO", arg[i] .. ": severity")
    check(tostring(out["shell.pid"]):match("^%d+$"), arg[i] .. ": shell.pid")
    table.insert(got, out["shell.name"] .. "|" .. out["shell.cwd"]:match("[^/]*$") .. "|" .. out.body)
  end
end
table.sort(want)
table.sort(got)
check(table.concat(got, "\n") == table.concat(want, "\n"), "the sessions' records:\n" .. table.concat(got, "\n"))

-- Tokens are built here, so this file holds none in a known shape.
local github = "gh" .. "p_" .. string.rep("a1", 18)
local gitlab = "gl" .. "pat-" .. string.rep("b2", 10)
local jwt = "ey" .. "J" .. string.rep("c", 20) .. "." .. string.rep("d", 20) .. "." .. string.rep("e", 20)
local same = {}
local cases = {
  { "export API_TOKEN=abc123", "export API_TOKEN=[REDACTED]" },
  { "PGPASSWORD='two words' psql -h db.example.org", "PGPASSWORD=[REDACTED] psql -h db.example.org" },
  { 'MYSQL_PWD="two words" mysql', "MYSQL_PWD=[REDACTED] mysql" },
  { "mysql --password=abc db", "mysql --password=[REDACTED] db" },
  { "--token abc", "--token [REDACTED]" },
  { "vault login --token abc && ls", "vault login --token [REDACTED] && ls" },
  { "app --client-secret 'two words' --verbose", "app --client-secret [REDACTED] --verbose" },
  {
    "kubectl create secret generic app --from-literal=password=abc",
    "kubectl create secret generic app --from-literal=password=[REDACTED]",
  },
  {
    "curl -H 'Authorization: Bearer abc' https://example.org",
    "curl -H 'Authorization: [REDACTED]' https://example.org",
  },
  { 'curl -H "X-Api-Key: abc" https://example.org', 'curl -H "X-Api-Key: [REDACTED]" https://example.org' },
  {
    "git clone https://someone:abc@example.org/repo.git",
    "git clone https://someone:[REDACTED]@example.org/repo.git",
  },
  { "curl -u someone:abc https://example.org", "curl -u someone:[REDACTED] https://example.org" },
  { "echo " .. github .. " | gh auth login --with-token", "echo [REDACTED] | gh auth login --with-token" },
  { "git push https://example.org/" .. gitlab, "git push https://example.org/[REDACTED]" },
  { "curl -b session=" .. jwt, "curl -b session=[REDACTED]" },
  {
    "cat > key <<'EOF'\\n-----BEGIN OPENSSH PRIVATE KEY-----\\nabc\\n-----END OPENSSH PRIVATE KEY-----\\nEOF",
    "cat > key <<'EOF'\\n[REDACTED]\\nEOF",
  },
  { [[curl -d '{"password":"hunter2"}' https://example.org]], [[curl -d '{"password":"[REDACTED]"}' https://example.org]] },
  {
    [[curl -d '{"user": "someone", "api_key": "abc", "n": 1}']],
    [[curl -d '{"user": "someone", "api_key": "[REDACTED]", "n": 1}']],
  },
  { [[curl -d '{"password":"a\"b c","x":1}']], [[curl -d '{"password":"[REDACTED]","x":1}']] },
  { [[curl -d '{"client_secret": 1234, "id": 5}']], [[curl -d '{"client_secret": [REDACTED], "id": 5}']] },
  { [[curl -d '{"credentials": {"password": "x"}}']], [[curl -d '{"credentials": {"password": "[REDACTED]"}}']] },
  { [==[curl -d '{"password":"abc]==], [==[curl -d '{"password":"[REDACTED]]==] },
  -- JSON in a double-quoted shell word, an escaped quote in its value.
  { [[curl -d "{\"token\":\"abc\",\"x\":1}"]], [[curl -d "{\"token\":\"[REDACTED]\",\"x\":1}"]] },
  { [[curl -d "{\"secret\":\"a\\\"b\"}"]], [[curl -d "{\"secret\":\"[REDACTED]\"}"]] },
  -- A value ending in an escaped backslash, then the next member: in JSON,
  -- and with the JSON's quotes and backslashes escaped in a shell word.
  {
    [[curl -d '{"token":"x\\","password":"hunter2"}']],
    [[curl -d '{"token":"[REDACTED]","password":"[REDACTED]"}']],
  },
  {
    [[curl -d "{\"token\":\"x\\\\\",\"password\":\"hunter2\"}"]],
    [[curl -d "{\"token\":\"[REDACTED]\",\"password\":\"[REDACTED]\"}"]],
  },
  -- An escaped backslash and then an escaped quote, inside the value.
  { [[curl -d "{\"secret\":\"a\\\\\\\"b\",\"x\":1}"]], [[curl -d "{\"secret\":\"[REDACTED]\",\"x\":1}"]] },
  -- Left as typed.
  { [[curl -d '{"name":"x","author":"y"}' https://example.org]], same },
  { "echo $API_TOKEN", same },
  { "docker login --password-stdin -u someone", same },
  { "docker run -u 1000:1000 example", same },
  { "sops --age-key-file /run/key decrypt secrets.yaml", same },
  { "git commit --author 'A <a@example.org>' -m 'two words'", same },
  { "curl -H 'Content-Type: application/json' https://example.org", same },
  { "kubectl -n sk-prod get pods", same },
  { "ssh git@example.org", same },
}
-- A name=value thousands deep, which once overflowed the stack.
local chain = string.rep("a=", 5000)
table.insert(cases, { chain .. "password=x", chain .. "password=[REDACTED]" })
table.insert(cases, { "echo " .. chain .. "b", same })
-- A line of a megabyte, as a pasted heredoc makes, in runs that once took
-- time in the square of their length (the check runs under a timeout).
local runs = string.rep("a", 300000) .. " " .. string.rep("a.", 150000) .. " " .. string.rep("ab", 150000) .. "://"
table.insert(cases, { "echo " .. runs .. " API_TOKEN=x", "echo " .. runs .. " API_TOKEN=[REDACTED]" })
local function short(text)
  return #text > 200 and text:sub(1, 100) .. " ... " .. text:sub(-100) or text
end
for _, case in ipairs(cases) do
  local typed, shipped = case[1], case[2] == same and case[1] or case[2]
  local body = ship({ MESSAGE = typed, SYSLOG_IDENTIFIER = "shell-command" }).body
  check(body == shipped, "typed: " .. short(typed) .. "\n  shipped: " .. short(body) .. "\n  want:    " .. short(shipped))
end
-- Only a shell's records.
local other = ship({ MESSAGE = "export API_TOKEN=abc123", SYSLOG_IDENTIFIER = "example" }).body
check(other == "export API_TOKEN=abc123", "a record not from a shell was redacted: " .. other)

if #failures > 0 then
  print(table.concat(failures, "\n"))
  os.exit(1)
end
