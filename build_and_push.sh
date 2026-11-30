#!/bin/bash
set -euo pipefail

# Build with BuildKit via buildx (the legacy `docker build` builder is
# deprecated), then tag, load and push in a single step.
docker buildx build \
  --tag qwtflive/updater:latest \
  --load \
  --push \
  .
