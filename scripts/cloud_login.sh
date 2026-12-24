#!/bin/bash
set -e


# Doppler login/setup
if command -v doppler &> /dev/null; then
  if doppler whoami &> /dev/null; then
    echo "Already logged in to Doppler."
  else
    echo "INFO: Logging into Doppler..."
    doppler login --no-check-version --no-timeout --yes
    echo "INFO: Setting up Doppler..."
    doppler setup --no-interactive --project huddle-concept --config dev
  fi
else
  echo "Doppler CLI not found. Skipping Doppler login."
fi


echo
# Cloudflare Wrangler login
# Check if wrangler is installed
if ! command -v wrangler &> /dev/null; then
  echo "Wrangler CLI not found. Installing globally with npm..."
  npm install -g wrangler
fi

script -q -c "npx wrangler login --browser=false --callback-host=0.0.0.0 --callback-port=8976 | stdbuf -oL sed 's/0\\.0\\.0\\.0/localhost/g'" /dev/null




echo
# Setup Wrangler configuration with environment variables
echo "Setting up Wrangler configuration..."
doppler run --project huddle-concept --config dev -- ./scripts/setup-wrangler-config.sh dev

# Tailscale login. Joining the tailnet is what gives the agent a non-loopback
# card URL and what makes the container reachable by the LiteLLM proxy, which
# dials the card. --hostname sets the name it joins under, and that name is what
# the agent advertises, so it is the repo name.
if command -v tailscale &> /dev/null; then
  if ! pgrep -x tailscaled > /dev/null; then
    echo "INFO: Starting Tailscale daemon..."
    sudo start-stop-daemon --start --background --oknodo --pidfile /var/run/tailscaled.pid --make-pidfile --exec /usr/sbin/tailscaled -- --state=/var/lib/tailscale/tailscaled.state
    sleep 2
  fi
  if ! sudo tailscale status &> /dev/null; then
    echo "INFO: Logging into Tailscale..."
    # Mint a short-lived tagged+ephemeral key with the tailnet OAuth client
    # (TS_OAUTH_CLIENT_ID / TS_OAUTH_CLIENT_SECRET live in Doppler common/dev),
    # so devcontainers join as tag:dev with key expiry already off.
    TS_OAUTH_CLIENT_ID="${TS_OAUTH_CLIENT_ID:-$(doppler secrets get TS_OAUTH_CLIENT_ID --plain -p common -c dev 2>/dev/null || true)}"
    TS_OAUTH_CLIENT_SECRET="${TS_OAUTH_CLIENT_SECRET:-$(doppler secrets get TS_OAUTH_CLIENT_SECRET --plain -p common -c dev 2>/dev/null || true)}"
    TS_AUTHKEY=""
    if [ -n "$TS_OAUTH_CLIENT_ID" ] && [ -n "$TS_OAUTH_CLIENT_SECRET" ]; then
      # OAuth clients cannot use basic auth on the REST API (404); exchange the
      # id/secret for a short-lived bearer token first (form-encoded).
      TS_TOKEN=$(curl -sS -m 20 -X POST https://api.tailscale.com/api/v2/oauth/token \
        -d "client_id=$TS_OAUTH_CLIENT_ID" \
        -d "client_secret=$TS_OAUTH_CLIENT_SECRET" \
        -d "grant_type=client_credentials" \
        | python3 -c 'import sys,json;print(json.load(sys.stdin).get("access_token",""))' 2>/dev/null || true)
      if [ -n "$TS_TOKEN" ]; then
        TS_AUTHKEY=$(curl -sS -m 20 -X POST https://api.tailscale.com/api/v2/tailnet/-/keys \
          -H "Authorization: Bearer $TS_TOKEN" -H 'Content-Type: application/json' \
          -d '{"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":true,"preauthorized":true,"tags":["tag:dev"]}}}}' \
          | python3 -c 'import sys,json;print(json.load(sys.stdin).get("key",""))' 2>/dev/null || true)
      fi
    fi
    if [ -n "$TS_AUTHKEY" ]; then
      echo "INFO: tailscale login with OAuth-minted key (tag:dev, ephemeral)"
      sudo tailscale up --hostname=huddle-concept --auth-key="$TS_AUTHKEY"
    else
      echo "WARN: no OAuth key (TS_OAUTH_CLIENT_* in Doppler common/dev) - interactive login"
      sudo tailscale up --hostname=huddle-concept
    fi
  else
    echo "OK: Already logged in to Tailscale."
  fi
else
  echo "WARN: tailscale is not installed. Build the container first - post-create"
  echo "      installs it - then re-run this script."
fi

echo "Cloud login script finished."
