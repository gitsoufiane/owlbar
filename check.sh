#!/bin/sh
# Builds the app and runs its self-test, then removes the local build artifact.
set -eu
trap 'rm -rf SwiftStats/Owlbar.app' EXIT
bash SwiftStats/build.sh
