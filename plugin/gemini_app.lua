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
-- How long to wait for the sign-in URL, in polls, and for any command to end.
local URL_WAIT_ROUNDS = 100
local POLL_MS = 100
local WAIT_MS = 600000
local MODELS = {
  { prefixes = { "gemini-neon" }, tier = "strong", context_window = 512000 },
  { prefixes = { "gemini-carbon" }, tier = "strong", context_window = 512000 },
  { prefixes = { "gemini-helium-low" }, tier = "weak", context_window = 128000 },
  { prefixes = { "gemini-helium" }, tier = "medium", context_window = 256000 },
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
  local source = (debug.info and debug.info(1, "s")) or debug.getinfo(1, "S").source -- luacheck: ignore
  source = source:match('^%[string "(.-)"%]$') or source:gsub("^[=@]", "")
  return maki.fs.dirname(maki.fs.dirname(source))
end

local function data_dir()
  return maki.fs.joinpath(maki.env.state_dir(), "plugins", "gemini-app")
end

-- Starts a gateway script command, or returns nil with the reason.
local function spawn(args, handlers)
  local opts = { scope = "plugin", env = { GATEWAY_DATA_DIR = data_dir() } }
  for name, value in pairs(handlers) do
    opts[name] = value
  end
  local id, err = maki.fn.jobstart({ "node", maki.fs.joinpath(package_root(), SCRIPT), table.unpack(args) }, opts)
  if not id then
    return nil, "cannot run node: " .. tostring(err) .. ". Install Node 22 or newer."
  end
  return id
end

-- Starts a command that ends by itself and collects what it prints. A job
-- that has exited leaves maki's store, so its result is kept here as it
-- arrives rather than fetched afterwards.
local function launch(args, on_stdout)
  local job = { out = {}, errs = {} }
  local id, err = spawn(args, {
    on_stdout = function(_, line)
      job.out[#job.out + 1] = line
      if on_stdout then
        on_stdout(line)
      end
    end,
    on_stderr = function(_, line)
      job.errs[#job.errs + 1] = line
      maki.log.warn("maki-gemini-app: gateway: " .. line)
    end,
    on_exit = function(_, code)
      job.exit_code = code
    end,
  })
  if not id then
    return nil, err
  end
  function job:wait()
    for _ = 1, math.floor(WAIT_MS / POLL_MS) do
      if self.exit_code then
        break
      end
      maki.async.sleep(POLL_MS)
    end
    return self
  end
  return job
end

-- A command reports its outcome as a JSON line, printed last: a table, true
-- for a command with nothing to pass on, or nil with a message.
local function report(job, err)
  if not job then
    return nil, err
  end
  if not job.exit_code then
    return nil, "the gateway command did not finish"
  end
  local line = job.out[#job.out] or ""
  if job.exit_code == 0 then
    return line ~= "" and maki.json.decode(line) or true
  end
  local data = maki.json.decode(job.errs[#job.errs] or "")
  return nil,
    (type(data) == "table" and type(data.code) == "string" and data.code)
      or (line ~= "" and line)
      or ("the command exited with code " .. tostring(job.exit_code))
end

-- Runs a command to the end.
local function run(args)
  local job, err = launch(args)
  return report(job and job:wait(), err)
end

local ready = false
local failure
local gateway_job
local stopping
-- Another maki owns the gateway; its instance serves this one on the same port.
local shared

local function start_gateway()
  if gateway_job or shared then
    return
  end
  ready, failure, stopping, shared = false, nil, false, false
  local id, err = spawn({ "start" }, {
    on_stdout = function(_, line)
      if line:find("gateway.started", 1, true) then
        ready = true
      end
    end,
    on_stderr = function(_, line)
      local ok, data = pcall(maki.json.decode, line)
      local code = ok and type(data) == "table" and type(data.code) == "string" and data.code
      if code == "STATE_IN_USE" then
        -- Same data dir, same key: the first maki's gateway serves this one too.
        shared = true
        ready = true
      end
      failure = failure or (not shared and (code or line))
      maki.log.warn("maki-gemini-app: gateway: " .. line)
    end,
    on_exit = function(_, code)
      gateway_job = nil
      if not stopping and not shared then
        ready = false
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

local function read_state()
  local text, err = maki.fs.read(maki.fs.joinpath(data_dir(), "state.json"))
  return text and maki.json.decode(text), err
end

-- The gateway keeps each account's rolling quota in its state file, and
-- refreshes it while it runs.
local function fetch_usage(_ctx)
  local state, err = read_state()
  if not state then
    return nil, err
  end
  local accounts = list(state.accounts)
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

local function account_names(accounts)
  local names = {}
  for index, account in ipairs(accounts) do
    names[index] = value_of(account.label) or account.id
  end
  return names
end

local function signed_in(ctx, creds, accounts)
  local ok, set_err = maki.provider.auth.set(ctx.slug, { key = creds.key })
  if not ok then
    error("cannot store the Gemini App key: " .. tostring(set_err))
  end
  start_gateway()
  ctx.print(
    ("Signed in to Gemini as %s. Pick a model with /model."):format(table.concat(account_names(accounts), ", "))
  )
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
    -- A sign-in can finish without maki seeing it, as when it completes in
    -- the browser while a prompt is open. The account is in place already.
    local accounts = list((read_state() or {}).accounts)
    if #accounts > 0 then
      signed_in(ctx, creds, accounts)
      return
    end
  end

  local known = account_names(list((read_state() or {}).accounts))
  if creds.key and #known > 0 then
    ctx.print(
      ("Already signed in as %s. Finishing another sign-in adds that account.\n"):format(table.concat(known, ", "))
    )
  end

  -- maki cannot write to a job's stdin, so a pasted redirect URL goes through a file.
  local callback = maki.fs.joinpath(data_dir(), "callback-url")
  local url
  local job, err = launch({ "login", callback }, function(line)
    url = url or line:match("https://accounts%.google%.com/%S+")
  end)
  if not job then
    ctx.print(err)
    return
  end
  for _ = 1, URL_WAIT_ROUNDS do
    if url or job.exit_code then
      break
    end
    maki.async.sleep(POLL_MS)
  end
  if not url then
    local _, why = report(job)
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
  local signed, why = report(job:wait())
  maki.fs.rm(callback, { force = true })
  if type(signed) ~= "table" then
    ctx.print("Sign-in did not finish: " .. tostring(why))
    return
  end
  local accounts = list(signed.accounts)
  if #accounts == 0 then
    ctx.print("Sign-in did not finish: the gateway holds no account")
    return
  end
  signed_in(ctx, creds, accounts)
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
