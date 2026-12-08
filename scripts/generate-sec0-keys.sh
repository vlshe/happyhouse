#!/usr/bin/env bash
# Print new random values for the Secret Zero variables.
# Copy the output into .env. The script does not write a file.
set -euo pipefail

echo "# --- Secret Zero variables ---"
echo "export SEC0_POSTGRES_PASSWORD=\"$(openssl rand -hex 16)\""
echo "export SEC0_POSTGRES_INFISICAL_PASSWORD=\"$(openssl rand -hex 16)\""
echo "export SEC0_REDIS_PASSWORD=\"$(openssl rand -hex 16)\""
echo "export SEC0_INFISICAL_ENCRYPTION_KEY=\"$(openssl rand -hex 16)\""
echo "export SEC0_INFISICAL_AUTH_SECRET=\"$(openssl rand -base64 32)\""

echo "# --- Manual step: copy these two values from the Infisical UI ---"
echo "export SEC0_INFISICAL_CLIENT_ID=\"\""
echo "export SEC0_INFISICAL_CLIENT_SECRET=\"\""
