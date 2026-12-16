std = "lua54"
read_globals = { "maki" }
globals = { "bit32" }

-- Tests stub the maki global.
files["tests"] = { globals = { "maki" } }
