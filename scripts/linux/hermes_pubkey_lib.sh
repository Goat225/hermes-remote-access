#!/usr/bin/env bash
# Shared OpenSSH public-key validator for the Linux setup scripts.
# Source this file and call: validate_hermes_pubkey "$HERMES_PUBKEY" || exit 1
validate_hermes_pubkey() {
  local key="${1:-}"
  if [[ -z "$key" ]]; then
    echo "ABORT: set HERMES_PUBKEY to the target account's OpenSSH public key" >&2
    return 1
  fi
  if [[ "$key" == *$'\n'* || "$key" == *$'\r'* ]]; then
    echo "ABORT: HERMES_PUBKEY must be a single line" >&2
    return 1
  fi
  if [[ ! "$key" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp[0-9]+|sk-(ssh-ed25519|ecdsa-sha2-nistp[0-9]+)@openssh\.com)\ [A-Za-z0-9+/=]+ ]]; then
    echo "ABORT: HERMES_PUBKEY does not look like an OpenSSH public key" >&2
    return 1
  fi
  return 0
}
