# maki-gemini-app

Use a Google AI Pro or Ultra subscription in [maki](https://github.com/tontinton/maki) through the Gemini app, the way [gemini-app2api](https://github.com/ShawTim/gemini-app2api) does. The package adds a `gemini-app` provider: Google OAuth sign-in, the app's own `ProcessQuery` protocol, and its quota. No Google CLI is involved.

## Requirements

- maki 0.7.0 or newer
- Node.js 22 or newer on `PATH`
- `flock` on `PATH` (from util-linux, on Linux)
- A Google account with Gemini access

## Install

```
maki.pack.add({ "https://github.com/Ollie-Gutierrez/maki-gemini-app" })
```

or clone and symlink it into `<maki-data>/site/pack/<group>/start/maki-gemini-app/`. Then:

```
maki auth login gemini-app
```

A browser opens the Google sign-in. On the same machine it finishes on its own; over SSH, copy the redirect URL from the browser's address bar and paste it into maki. Completing the sign-in also accepts the Gemini app terms of service for that account. Pick a model with `/model` under `gemini-app/`.

- `maki auth logout gemini-app` removes the sign-in and maki's key.
- Signing in again adds another account. The gateway spreads requests over every account and moves on when one runs out of quota.
- `/usage` shows each account's rolling quota, refreshed every ten minutes while maki runs.

## How requests flow

The plugin runs `node/gateway.mjs` as a maki job. That script starts the vendored gemini-app2api gateway on `127.0.0.1:18989`, and the provider talks to it in OpenAI chat completions format; the gateway speaks the app's protobuf protocol to Google.

The script calls the same functions as the gateway's own CLI, and exists for two reasons: the CLI hardcodes `/usr/bin/flock`, which Nix-style systems do not have, and it reads the sign-in callback from a terminal, which a maki job does not have.

State lives in `<maki-state>/plugins/gemini-app` with mode 0700. The key maki uses is in maki's own credential store.

The models are `gemini-neon` (default), `gemini-carbon`, `gemini-hydrogen` and `gemini-flash-lite`.

## Not included

- Image, music and video generation.
- Settings for the gateway: it runs with its defaults on its standard ports, so it clashes with a gateway you run yourself.

## Development

The Lua tests need a Lua 5.4 interpreter and stub maki:

```
lua tests/plugin_test.lua
```

To pull a newer gateway from a checkout, with Node on `PATH`:

```
tools/vendor.sh /path/to/gemini-app2api
```

`vendor/UPSTREAM` records the commit in use. `vendor/` is upstream's MIT-licensed code, unmodified.

Not affiliated with or endorsed by Google. Use it only with an account you are authorized to use.

## License

MIT. The vendored gateway in `vendor/` is MIT-licensed by its own authors; see `vendor/LICENSE`.
