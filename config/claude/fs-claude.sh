# shellcheck shell=bash
# Packaged by modules/claude.nix, which adds the shebang and strict mode.

secrets="$HOME/secrets.env"
# The file is an arbitrary shell snippet: what it prints must not end up in the
# value, and an unset variable or a failing last command in it is no reason to
# give up. Only a missing value is.
# shellcheck source=/dev/null
base_url=$(set +eu; . "$secrets" >/dev/null; printf '%s' "${FULLSTACKS_ANTHROPIC_BASE_URL:?missing in $secrets}")
# shellcheck source=/dev/null
auth_token=$(set +eu; . "$secrets" >/dev/null; printf '%s' "${FULLSTACKS_ANTHROPIC_AUTH_TOKEN:?missing in $secrets}")

# A leftover API key would compete with the auth token.
unset ANTHROPIC_API_KEY
export ANTHROPIC_BASE_URL="$base_url" ANTHROPIC_AUTH_TOKEN="$auth_token"
exec claude "$@"
