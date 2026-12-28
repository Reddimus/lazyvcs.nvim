#!/usr/bin/env bash
set -Eeuo pipefail

# The hosted runner also configures vendor feeds. An outage there should
# not prevent installing tools from Ubuntu's signed package indexes.
options=(-o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Acquire::Retries=2)
if [[ -s /etc/apt/sources.list.d/ubuntu.sources ]]; then
	options+=(-o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources -o Dir::Etc::sourceparts=-)
fi
sudo apt-get "${options[@]}" update
sudo apt-get "${options[@]}" install -y --no-install-recommends "$@"
