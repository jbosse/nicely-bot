[![Test](https://github.com/jbosse/nicely-bot/actions/workflows/elixir.yml/badge.svg)](https://github.com/jbosse/nicely-bot/actions/workflows/elixir.yml)

# NicelyBot
Add `.env` file with the following entries set:
```
export CRUX_GATEWAY_TOKEN="mytoken"
export CRUX_GATEWAY_URL="wss://gateway.discord.gg"
export DATABASE_URL="postgres://usr:pwd@server:5432/db"
export DISCORD_APP_ID="12345"
export DISCORD_INVITE_URL="https://discord.com/api/oauth2/authorize?client_id=12345&permissions=2147821632&scope=bot%20applications.commands"
export TENOR_API_KEY="apikey"
export TENOR_APT_URL="https://g.tenor.com/v1/"
export VERSION="DEV"
```

Then run `source .env` to load the `.env` variables.

To start your Phoenix server:

  * Run `mix setup` to install and setup dependencies
  * Start Phoenix endpoint with `mix phx.server` or inside IEx with `iex -S mix phx.server`

Now you can visit [`localhost:4000`](http://localhost:4000) from your browser.

Ready to run in production? Please [check our deployment guides](https://hexdocs.pm/phoenix/deployment.html).

## Deploying (Dokku, Dockerfile)

The app is built as a Mix release from the `Dockerfile` (multi-arch, runs on `linux/arm64`).
Dokku runs `/app/bin/migrate` before each deploy (see `app.json`) and starts `/app/bin/server`.

Required config (`dokku config:set`): `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST`,
`CRUX_GATEWAY_TOKEN`, `CRUX_GATEWAY_URL`, `DISCORD_APP_ID`, `DISCORD_INVITE_URL`, `TENOR_API_KEY`.
`PORT` is set by Dokku. All of these are read at runtime in `config/runtime.exs`.

## Discord setup

The bot uses Discord API v10 for both the gateway and REST. The `-p <search>` gif lookup reads
message text, so the **Message Content Intent** must be enabled for the application in the
Discord developer portal (Bot → Privileged Gateway Intents). Without it the bot logs an error
and keeps running with slash commands only.
