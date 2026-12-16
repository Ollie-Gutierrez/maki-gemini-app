# maki-gemini-app

[![CI](https://github.com/Ollie-Gutierrez/maki-gemini-app/actions/workflows/ci.yml/badge.svg)](https://github.com/Ollie-Gutierrez/maki-gemini-app/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![maki >= 0.7.0](https://img.shields.io/badge/maki-%3E%3D%200.7.0-6366F1)](https://github.com/tontinton/maki)
[![Node >= 22](https://img.shields.io/badge/Node-%3E%3D%2022-339933)](https://nodejs.org/)

Use a Google AI Pro or Ultra subscription directly in [maki](https://github.com/tontinton/maki) through the Gemini app, the way [gemini-app2api](https://github.com/ShawTim/gemini-app2api) does: Google OAuth sign-in, the app's native `ProcessQuery` protocol, and its quota. No Google CLI involved.

## Requirements

- maki `0.7.0` or newer
- Node.js `22` or newer and `flock` (util-linux) on `PATH`
- A Google account with Gemini access

## Install

Add the plugin to `~/.config/maki/init.lua`:

```lua
maki.pack.add({
  { src = "https://github.com/Ollie-Gutierrez/maki-gemini-app", version = "master" },
})
```

Or install manually into `<maki-data>/site/pack/<group>/start/maki-gemini-app/` (typically `~/.local/share/maki/site/pack/<group>/start/maki-gemini-app/`).

## Usage

1. Authenticate from your terminal:

   ```sh
   maki auth login gemini-app
   ```

   Your browser opens the Google sign-in. On the same machine it completes on its own; over SSH, copy the `http://localhost:...` redirect URL from the browser address bar and paste it into the prompt. Completing the sign-in also accepts the Gemini app Terms of Service for that account.

2. Select a model with `/model` under the `gemini-app/` prefix: `gemini-neon` (default), `gemini-carbon`, `gemini-hydrogen`, or `gemini-flash-lite`.

3. Check each account's rolling quota with `/usage`. The gateway refreshes it every ten minutes while maki runs.

4. To sign out and remove stored credentials:

   ```sh
   maki auth logout gemini-app
   ```

   Signing in again adds another account. The gateway spreads requests across every signed-in account and fails over automatically when one runs out of quota.

## How it works

The plugin runs `node/gateway.mjs` as a maki job. The script starts the vendored gemini-app2api gateway on `127.0.0.1:18989`; the provider talks to it in OpenAI chat completions format, and the gateway speaks the Gemini app's protobuf protocol over HTTP/2 to Google. Credentials live in `<maki-state>/plugins/gemini-app/` with mode `0700`; maki's key is in maki's own credential store.

The script calls the same functions as the gateway's own CLI rather than shelling out to it, for two reasons: the CLI hardcodes `/usr/bin/flock`, which Nix-style systems don't provide, and it reads the sign-in callback from a terminal, which a maki job doesn't have.

### Not included

- Image, music, and video generation endpoints (`/v1/images|music|videos/generations`).
- The gateway admin console (`/admin`); serving its UI assets needs files this package doesn't ship, and requests to it return `ADMIN_ASSET_UNAVAILABLE`.
- Gateway settings: the gateway runs with its defaults and standard ports, so it will clash with a gateway you run yourself.

## Development

Enter the Nix dev shell (provides Node 24, Lua 5.4, `stylua`, `luacheck`, `biome`, `shellcheck`, `actionlint`, and `nixfmt`):

```sh
nix develop
lua tests/plugin_test.lua        # plugin logic, against a stubbed maki and gateway
node --check node/gateway.mjs    # the gateway script parses
stylua --check plugin/ lua/ tests/
luacheck plugin/ lua/ tests/
biome check node/
```

To pull a newer gateway from a gemini-app2api checkout:

```sh
tools/vendor.sh /path/to/gemini-app2api
```

`vendor/UPSTREAM` records the commit in use. Everything in `vendor/` is upstream's MIT-licensed code, unmodified.

## Credits

Everything that speaks to Google is [ShawTim/gemini-app2api](https://github.com/ShawTim/gemini-app2api) by ShawTim: the code under `vendor/` is that project's, unmodified (its MIT `LICENSE` ships alongside it, and `vendor/UPSTREAM` records the exact commit). "Vendor" is the standard name for third-party code carried in a tree rather than fetched at install time — it is a statement of where the code lives, not a claim to it. This package itself is only the maki provider in `plugin/`, the launcher in `node/gateway.mjs`, and the packaging around them.

## Disclaimer

Unofficial interoperability software. Not affiliated with or endorsed by Google. Sign in only with an account you are authorized to use.

## License

[MIT](LICENSE). The vendored gateway in `vendor/` remains [MIT-licensed](vendor/LICENSE) by its own authors.
