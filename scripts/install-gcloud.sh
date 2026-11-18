#!/usr/bin/env bash
# Installs the Google Cloud CLI and the GKE kubectl auth plugin on Ubuntu / Debian (incl. WSL).
# Run it as a script rather than pasting the commands: long pasted lines wrap in the terminal
# and break up flags like "gpg --dearmor".
#
#   bash scripts/install-gcloud.sh
set -euo pipefail

sudo apt-get update
sudo apt-get install -y apt-transport-https ca-certificates gnupg curl

curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg \
  | sudo gpg --dearmor --yes -o /usr/share/keyrings/cloud.google.gpg

echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" \
  | sudo tee /etc/apt/sources.list.d/google-cloud-sdk.list >/dev/null

sudo apt-get update
sudo apt-get install -y google-cloud-cli google-cloud-cli-gke-gcloud-auth-plugin

gcloud version
gke-gcloud-auth-plugin --version
