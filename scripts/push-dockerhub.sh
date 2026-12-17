#!/usr/bin/env bash
# Tag and push ReHarmony standard Docker images to Docker Hub.
# Usage:
#   docker login
#   ./scripts/push-dockerhub.sh <dockerhub-namespace>/reharmony [runtime|full|all]
set -euo pipefail

REPO="${1:?Usage: $0 <dockerhub-namespace>/reharmony [runtime|full|all]}"
MODE="${2:-all}"

push_tag() {
  local src="$1"
  local dst="$2"
  echo "=== Tagging ${src} -> ${dst} ==="
  docker tag "$src" "$dst"
  echo "=== Pushing ${dst} ==="
  docker push "$dst"
}

case "$MODE" in
  runtime)
    push_tag "reharmony:runtime" "${REPO}:runtime"
    ;;
  full)
    push_tag "reharmony:7.0.0" "${REPO}:7.0.0"
    push_tag "reharmony:7.0.0" "${REPO}:latest"
    ;;
  all)
    push_tag "reharmony:runtime" "${REPO}:runtime"
    push_tag "reharmony:7.0.0" "${REPO}:7.0.0"
    push_tag "reharmony:7.0.0" "${REPO}:latest"
    ;;
  *)
    echo "Usage: $0 <dockerhub-namespace>/reharmony [runtime|full|all]" >&2
    exit 2
    ;;
esac

echo "=== Done! Pull & run anywhere with: ==="
echo "docker run -d --device /dev/kvm --gpus all -p 10010:10000 -v ./hm-data:/data/instances ${REPO}:7.0.0"
