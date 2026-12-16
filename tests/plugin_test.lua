-- Run with `lua tests/plugin_test.lua`. maki and the gateway are stubbed, so
-- this covers how the plugin reads the gateway's state and reports errors.
local root = (arg[0]:match("^(.*)/") or ".") .. "/.."
package.path = root .. "/lua/?.lua;" .. package.path
-- maki.NIL is a userdata: truthy, and not a table. A thread stands in for it.
local NIL = coroutine.create(function() end)
-- The stubbed JSON decoder hands back this table, so fixtures stay plain Lua.
local decoded
local state

maki = {
  async = { sleep = function() end },
  env = { state_dir = function() return "/state" end },
  fs = {
    joinpath = function(...) return table.concat({ ... }, "/") end,
    read = function(path)
      assert(path == "/state/plugins/gemini-app/state.json", path)
      return state and "{}" or nil, state and nil or "no state file"
    end,
  },
  json = { decode = function() return decoded end },
  log = { warn = function() end },
  provider = {
    register = function(spec) registered = spec end,
    http_error = function(res) return res end,
    auth = { get = function() return nil end },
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
assert(limits[1].label == "Neon weekly" and limits[1].percentage == 0 and limits[1].reset_at == 1797811200000, limits[1].reset_at)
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

print("ok usage and errors")
