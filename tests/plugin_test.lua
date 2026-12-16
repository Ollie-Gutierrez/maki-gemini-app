-- Run with `lua tests/plugin_test.lua`. maki and the gateway are stubbed, so
-- this covers how the plugin reads the gateway's state, reports its errors,
-- and runs a sign-in.
local root = (arg[0]:match("^(.*)/") or ".") .. "/.."
package.path = root .. "/lua/?.lua;" .. package.path
-- maki.NIL is a userdata: truthy, and not a table. A thread stands in for it.
local NIL = coroutine.create(function() end)
-- The stubbed JSON decoder answers from these tables, so fixtures stay Lua.
local decoded
local registered
local state
local documents = {
  ['{"key":"gsk_new"}'] = { key = "gsk_new" },
  ['{"event":"maki.error","code":"STATE_LOCKED"}'] = { event = "maki.error", code = "STATE_LOCKED" },
  ['{"event":"login.done","accounts":[{"id":"a1","label":"me@example.com"}]}'] = {
    event = "login.done",
    accounts = { { id = "a1", label = "me@example.com" } },
  },
}
-- Each job pops the next event whenever the plugin sleeps, so a test scripts
-- what the gateway prints and when it exits.
local events
local started
local stored
local written

maki = {
  async = {
    sleep = function()
      (table.remove(events, 1) or function() end)()
    end,
  },
  env = {
    state_dir = function()
      return "/state"
    end,
  },
  fn = {
    jobstart = function(argv, opts)
      started = { argv = argv, opts = opts }
      return 7
    end,
  },
  fs = {
    joinpath = function(...)
      return table.concat({ ... }, "/")
    end,
    dirname = function(path)
      return (path:match("^(.*)/[^/]*"))
    end,
    read = function(path)
      assert(path == "/state/plugins/gemini-app/state.json", path)
      return state and "{}" or nil, state and nil or "no state file"
    end,
    write = function(_, text)
      written = text
    end,
    rm = function()
      return true
    end,
  },
  json = {
    decode = function(text)
      return documents[text] or decoded
    end,
  },
  log = { warn = function() end },
  provider = {
    register = function(spec)
      registered = spec
    end,
    http_error = function(res)
      return res
    end,
    auth = {
      get = function()
        return stored
      end,
      set = function(_, creds)
        stored = creds
        return true
      end,
    },
  },
}

dofile(root .. "/plugin/gemini_app.lua")
local ctx = { slug = "gemini-app" }

-- One account: rows without an account name, and the plan.
decoded = {
  accounts = {
    {
      id = "a1",
      label = "person@example.com",
      subscription = { tier = "pro" },
      quota = {
        usageRows = {
          { label = "Neon weekly", providerPercent = 0.25, providerTimestamp = "2026-12-21T00:00:00Z" },
          { label = "Hydrogen weekly", providerPercent = 12.4, providerTimestamp = NIL },
          { label = NIL, providerPercent = 51 },
        },
      },
    },
  },
}
state = true
local usage, err = registered.fetch_usage(ctx)
assert(usage, err)
assert(usage.plan == "pro")
local limits = usage.limits
assert(#limits == 3, "expected 3 limits, got " .. #limits)
assert(
  limits[1].label == "Neon weekly" and limits[1].percentage == 0 and limits[1].reset_at == 1797811200000,
  limits[1].reset_at
)
assert(limits[2].percentage == 12 and limits[2].reset_at == nil and limits[2].detail == nil)
assert(limits[3].label == "Usage" and limits[3].percentage == 51)

-- Several accounts name the account on every row, and report no single plan.
decoded.accounts[1].quota = NIL
decoded.accounts[2] = {
  id = "a2",
  label = NIL,
  quota = { usageRows = { { label = "Neon weekly", providerPercent = 7, providerTimestamp = NIL } } },
}
usage, err = registered.fetch_usage(ctx)
assert(usage, err)
assert(usage.plan == nil)
assert(#usage.limits == 1 and usage.limits[1].detail == "a2", usage.limits[1].detail)

-- No state yet is an error with the file's reason.
state = nil
usage, err = registered.fetch_usage(ctx)
assert(usage == nil and err == "no state file", tostring(err))

-- A spent gateway fails the turn at once, in plain words.
local mapped = registered.map_error(ctx, 503, "NO_AVAILABLE_ACCOUNTS")
assert(mapped.status == 400 and mapped.message:find("quota is used up", 1, true))
assert(registered.map_error(ctx, 503, "something else") == nil)
assert(registered.map_error(ctx, 400, "NO_AVAILABLE_ACCOUNTS") == nil)

local printed = {}
local login_ctx = {
  slug = "gemini-app",
  print = function(text)
    printed[#printed + 1] = text
  end,
  open_url = function() end,
  prompt = function()
    return ""
  end,
}
local function gateway(text)
  return function()
    started.opts.on_stdout(7, text)
  end
end
local function exits(code, text)
  return function()
    if text then
      started.opts.on_stderr(7, text)
    end
    started.opts.on_exit(7, code)
  end
end

-- Sign-in: the key is minted, the URL arrives, and the flow ends while maki
-- sits at its prompt. The plugin must still see the result.
events = {
  gateway('{"key":"gsk_new"}'),
  exits(0),
  gateway("  https://accounts.google.com/o/oauth2/auth?state=s"),
  gateway('{"event":"login.done","accounts":[{"id":"a1","label":"me@example.com"}]}'),
  exits(0),
}
registered.login(login_ctx)
assert(stored and stored.key == "gsk_new", "key not stored")
assert(printed[#printed]:find("me@example.com", 1, true), printed[#printed])

-- A pasted redirect URL reaches the gateway through the callback file.
stored = nil
events = {
  gateway('{"key":"gsk_new"}'),
  exits(0),
  gateway("  https://accounts.google.com/o/oauth2/auth?state=s"),
  gateway('{"event":"login.done","accounts":[{"id":"a1","label":"me@example.com"}]}'),
  exits(0),
}
login_ctx.prompt = function()
  return "http://localhost:18765/?code=1&state=s"
end
registered.login(login_ctx)
assert(written == "http://localhost:18765/?code=1&state=s\n", written)
assert(stored and stored.key == "gsk_new", "key not stored")

-- An account already signed in at the gateway, with no key on maki's side,
-- is picked up without a browser.
stored = nil
events = { gateway('{"key":"gsk_new"}'), exits(0) }
printed = {}
state = true
registered.login(login_ctx)
assert(stored and stored.key == "gsk_new", "key not stored")
assert(printed[1]:find("Signed in to Gemini as person@example.com, a2", 1, true), printed[1])

-- A command that fails explains itself from what the gateway printed.
stored = nil
events = { exits(1, '{"event":"maki.error","code":"STATE_LOCKED"}') }
printed = {}
registered.login(login_ctx)
assert(stored == nil and printed[1]:find("STATE_LOCKED", 1, true), printed[1])

print("ok usage, errors and sign-in")
