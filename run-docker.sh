#!/usr/bin/env bash
# run-docker.sh - builds the MAS ISO on Ubuntu (or any Linux) using Docker.
# Usage, from inside this folder:   bash run-docker.sh
# The ISO appears in the "out" folder.
set -e
cd "$(dirname "$0")"

if ! command -v docker >/dev/null 2>&1; then
  echo "Installing Docker (asks for your password)..."
  sudo apt update
  sudo apt install -y docker.io
fi

# bug 110: this used to run "pacman -Syu --needed archiso" here AND build-mas.sh ran the exact same
# "pacman -Syu --needed archiso" again right at its own start - a full system upgrade, twice, every
# time (slower, and a mirror hiccup on the second one could leave things in a half-upgraded state).
# build-mas.sh already does this step itself, so just hand it the container.
sudo docker run --rm --privileged -v "$PWD":/mas -w /mas archlinux:latest bash build-mas.sh

# the container ran as root: give the "out" folder back to you
if [ -d out ]; then sudo chown -R "$(id -u):$(id -g)" out; fi

echo
echo "Finished. Look in the 'out' folder for the .iso file."
