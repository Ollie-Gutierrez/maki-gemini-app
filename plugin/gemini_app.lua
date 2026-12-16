-- Google Gemini App subscriptions (Google AI Pro and Ultra) for maki, over the
-- gemini-app2api gateway, which runs as a maki job and speaks the app's own
-- protocol to Google. maki talks to it in OpenAI chat completions format.

local epoch_ms = require("gemini_app.rfc3339")

local SLUG = "gemini-app"
local DISPLAY_NAME = "Gemini App"
local GATEWAY_URL = "http://127.0.0.1:18989/v1"
local SCRIPT = "node/gateway.mjs"
local NOT_LOGGED_IN = "not signed in to Gemini: run `maki auth login gemini-app`"
-- maki replaces the message of a 401 with its own generic login hint.
local NEEDS_LOGIN = 403
local UNREACHABLE = 503
local KEY_REJECTED = 401
local STARTING = "the Gemini App gateway is starting"
local NO_ACCOUNTS = "NO_AVAILABLE_ACCOUNTS"
-- The gateway has already tried every account by the time it reports that, so
-- a retry in maki only stalls the turn.
local NOT_RETRYABLE = 400
local START_WAIT_ROUNDS = 50
local URL_WAIT_ROUNDS = 100
local POLL_MS = 100
local WAIT_MS = 600000
local TAIL = 1024
local MODELS = {
  { prefixes = { "gemini-neon" }, tier = "strong", context_window = 512000 },
  { prefixes = { "gemini-carbon" }, tier = "strong", context_window = 512000 },
  { prefixes = { "gemini-hydrogen" }, tier = "medium", context_window = 512000 },
  { prefixes = { "gemini-flash-lite" }, tier = "weak", context_window = 128000 },
}

-- A deliberate failure reaches the user as its message alone, where a raised
-- error would read as a broken hook with a stack trace.
local function fail(status, message)
  return nil, maki.provider.http_error({ status = status, body = message })
end

-- JSON null arrives as maki.NIL, which is truthy, so an absent value is told
-- apart by its type.
local function list(value)
  return type(value) == "table" and value or {}
end

local function value_of(value)
  return (type(value) == "string" or type(value) == "number") and value or nil
end

local function package_root()
  local source = debug.info(1, "s")
  source = source:match('^%[string "(.-)"%]$') or source:gsub("^[=@]", "")
  return maki.fs.dirname(maki.fs.dirname(source))
end

local function data_dir()
  return maki.fs.joinpath(maki.env.state_dir(), "plugins", "gemini-app")
end

local function last_line(text)
  return (text or ""):match("([^\n]*)\n*$") or ""
end

-- Starts a gateway script command and returns its job, or nil with the reason.
local function start(args, handlers)
  local opts = { scope = "plugin", env = { GATEWAY_DATA_DIR = data_dir() }, tail = TAIL }
  for name, value in pairs(handlers or {}) do
    opts[name] = value
  end
  local id, err = maki.fn.jobstart({ "node", maki.fs.joinpath(package_root(), SCRIPT), table.unpack(args) }, opts)
  if not id then
    return nil, "cannot run node: " .. tostring(err) .. ". Install Node 22 or newer."
  end
  return id
end

-- A command reports its outcome as a JSON line, printed last: a table, true
-- for a command with nothing to pass on, or nil with a message.
local function report(result, err)
  if not result then
    return nil, err or "the gateway command did not finish"
  end
  local line = last_line(result.stdout)
  if result.exit_code == 0 then
    return line ~= "" and maki.json.decode(line) or true
  end
  local data = maki.json.decode(last_line(result.stderr))
  return nil, (type(data) == "table" and type(data.code) == "string" and data.code)
    or (line ~= "" and line)
    or ("the command exited with code " .. tostring(result.exit_code))
end

-- Runs a command to the end.
local function run(args, handlers)
  local id, err = start(args, handlers)
  return report(id and maki.fn.jobwait(id, WAIT_MS), err)
end

local ready = false
local failure
local gateway_job
local stopping

local function start_gateway()
  if gateway_job then
    return
  end
  ready, failure, stopping = false, nil, false
  local id, err = start({ "start" }, {
    on_stdout = function(_, line)
      if line:find("gateway.started", 1, true) then
        ready = true
      end
    end,
    on_stderr = function(_, line)
      local ok, data = pcall(maki.json.decode, line)
      failure = (ok and type(data) == "table" and type(data.code) == "string" and data.code) or line
      maki.log.warn("maki-gemini-app: gateway: " .. line)
    end,
    on_exit = function(_, code)
      gateway_job = nil
      ready = false
      if not stopping then
        failure = failure or ("the gateway exited with code " .. tostring(code))
      end
    end,
  })
  if not id then
    failure = err
    return
  end
  gateway_job = id
end

local function stop_gateway()
  stopping = true
  if gateway_job then
    maki.fn.jobstop(gateway_job)
    gateway_job = nil
  end
end

local function gateway_error()
  return fail(UNREACHABLE, failure and ("Gemini App gateway: " .. failure) or STARTING)
end

local function auth(ctx, purpose)
  local creds = maki.provider.auth.get(ctx.slug)
  if not creds or not creds.key then
    return fail(NEEDS_LOGIN, NOT_LOGGED_IN)
  end
  if purpose == "refresh" then
    return fail(KEY_REJECTED, "the Gemini App gateway rejected its key: run `maki auth login gemini-app`")
  end
  if not ready then
    start_gateway()
    -- The gateway takes well under a second to come up, so wait for it once.
    for _ = 1, START_WAIT_ROUNDS do
      if ready or failure then
        break
      end
      maki.async.sleep(POLL_MS)
    end
    if not ready then
      return gateway_error()
    end
  end
  return { headers = { authorization = "Bearer " .. creds.key } }
end

local function map_error(_, status, message)
  if status == 503 and message:find(NO_ACCOUNTS, 1, true) then
    return {
      status = NOT_RETRYABLE,
      message = "no Gemini account can serve this request: run `maki auth login gemini-app`, or its quota is used up",
    }
  end
end

-- The gateway keeps each account's rolling quota in its state file, and
-- refreshes it while it runs.
local function fetch_usage(ctx)
  local text, err = maki.fs.read(maki.fs.joinpath(data_dir(), "state.json"))
  if not text then
    return nil, err
  end
  local accounts = list(maki.json.decode(text).accounts)
  local limits, plan = {}, nil
  for _, account in ipairs(accounts) do
    local name = value_of(account.label) or account.id
    if #accounts == 1 and type(account.subscription) == "table" then
      plan = value_of(account.subscription.tier)
    end
    for _, row in ipairs(list(list(account.quota).usageRows)) do
      if type(row.providerPercent) == "number" then
        table.insert(limits, {
          label = value_of(row.label) or "Usage",
          percentage = math.floor(row.providerPercent + 0.5),
          reset_at = epoch_ms(row.providerTimestamp),
          -- Several accounts report the same windows, so each row names its own.
          detail = #accounts > 1 and name or nil,
        })
      end
    end
  end
  return { plan = plan, limits = limits }
end

local function login(ctx)
  local creds = maki.provider.auth.get(ctx.slug) or {}
  if not creds.key then
    local data, err = run({ "key" })
    if type(data) ~= "table" or type(data.key) ~= "string" then
      ctx.print("Cannot create the gateway key: " .. tostring(err))
      return
    end
    creds.key = data.key
  end

  -- maki cannot write to a job's stdin, so a pasted redirect URL goes through a file.
  local callback = maki.fs.joinpath(data_dir(), "callback-url")
  local url
  local id, start_err = start({ "login", callback }, {
    on_stdout = function(_, line)
      url = url or line:match("https://accounts%.google%.com/%S+")
    end,
  })
  if not id then
    ctx.print(start_err)
    return
  end
  for _ = 1, URL_WAIT_ROUNDS do
    if url or not maki.fn.jobinfo(id) then
      break
    end
    maki.async.sleep(POLL_MS)
  end
  if not url then
    local _, why = report(maki.fn.jobwait(id, WAIT_MS))
    ctx.print("Cannot start the sign-in: " .. tostring(why))
    return
  end
  ctx.print("Sign in with Google in your browser:\n\n  " .. url .. "\n")
  ctx.print("Completing the sign-in also accepts the Gemini app terms of service for that account.\n")
  ctx.open_url(url)
  local pasted = ctx.prompt({ label = "Press Enter when the browser has finished, or paste the redirect URL: " }) or ""
  local redirect = pasted:match("https?://%S+")
  if redirect then
    maki.fs.write(callback, redirect .. "\n")
  end
  local signed, why = report(maki.fn.jobwait(id, WAIT_MS))
  maki.fs.rm(callback, { force = true })
  if type(signed) ~= "table" then
    ctx.print("Sign-in did not finish: " .. tostring(why))
    return
  end
  local accounts = list(signed.accounts)
  local account = accounts[#accounts]
  local ok, set_err = maki.provider.auth.set(ctx.slug, { key = creds.key })
  if not ok then
    error("cannot store the Gemini App key: " .. tostring(set_err))
  end
  start_gateway()
  ctx.print(("Signed in to Gemini%s. Pick a model with /model."):format(
    type(account) == "table" and value_of(account.label) and (" as " .. account.label) or ""
  ))
end

local function logout(ctx)
  stop_gateway()
  -- shortcut: maki's key stays in the gateway state, where it is useless without a sign-in.
  local _, err = run({ "logout" })
  maki.provider.auth.clear(ctx.slug)
  if err then
    ctx.print("Gemini key removed, but the sign-in could not be cleared: " .. tostring(err))
  else
    ctx.print("Gemini sign-in removed")
  end
end

maki.provider.register({
  slug = SLUG,
  display_name = DISPLAY_NAME,
  codec = "openai",
  family = "gemini",
  base_url = GATEWAY_URL,
  default_model = "gemini-neon",
  context_window = 512000,
  max_output_tokens = 16384,
  models = MODELS,
  auth = auth,
  map_error = map_error,
  fetch_usage = fetch_usage,
  login = login,
  logout = logout,
})

if value_of((maki.provider.auth.get(SLUG) or {}).key) then
  start_gateway()
end
