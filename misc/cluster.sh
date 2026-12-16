#!/bin/bash
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
CLUSTER=lgtm
HOSTS="lgtm.local grafana.lgtm.local ipfs.lgtm.local"
K3D=v5.9.0
K3S=v1.37.3-k3s1
GO=1.26
IMAGE=lgtm-backend
SWARM=4001
HELLO='{"code":"package main\nimport \"fmt\"\nfunc main() { fmt.Println(\"Hello, world!\") }"}'
BIN=/usr/local/bin
ME=$(id -un)

die() { echo "$*" >&2; exit 1; }

fetch() {
  [ ! -x "$BIN/$1" ] || return 0
  echo "installing $1"
  sudo curl -fsSL -o "$BIN/$1" "$2"
  sudo chmod +x "$BIN/$1"
}

docker_group() {
  id -nG | grep -qw docker || exec sg docker -c "bash '$0' $1"
}

deploy() {
  local id
  docker build -t "$IMAGE" --build-arg "GO=$GO" --provenance=false "$REPO/backend"
  id=$(docker image inspect -f '{{.Id}}' "$IMAGE")
  [ "$(kubectl get deployment backend -o 'jsonpath={.spec.template.metadata.annotations.lgtm/image}' 2>/dev/null)" = "$id" ] ||
    k3d image import "$IMAGE" -c "$CLUSTER"
  kubectl apply -f "$REPO/k8s"
  kubectl patch deployment backend -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"lgtm/image\":\"$id\"}}}}}"
  kubectl rollout status deployment backend --timeout=300s
  kubectl rollout status statefulset ipfs --timeout=300s
}

probe() {
  case $1 in
    ipfs.*) echo "http://$1/ipfs/bafkqaaa" ;;
    *) echo "http://$1" ;;
  esac
}

post() {
  curl -sS -m 60 -H 'Content-Type: application/json' -d "$1" http://lgtm.local/api/execute
}

runs_code() { [[ $(post "$HELLO" 2>/dev/null) == *'"status":"ok"'* ]]; }

cid() { python3 -c 'import json, sys; print(json.load(sys.stdin).get("cid") or "")' 2>/dev/null || true; }

links() {
  echo
  echo "IPFS link in the VM: http://ipfs.lgtm.local/ipfs/$1/"
  echo "public IPFS links:   https://gateway.pinata.cloud/ipfs/$1/"
  echo "                     https://ipfs.io/ipfs/$1/"
  [ -e /sys/class/net/lgtm0 ] || echo "the public links need the tunnel, set it up with: make tunnel"
}

run() {
  local body=$HELLO reply id
  if [ -n "${FILE:-}" ]; then
    [ -f "$FILE" ] || die "$FILE is not a file"
    body=$(python3 -c 'import json, sys; print(json.dumps({"code": open(sys.argv[1]).read()}))' "$FILE")
  fi
  reply=$(post "$body")
  printf '%s\n' "$reply"
  id=$(cid <<<"$reply")
  [ -z "$id" ] || links "$id" >&2
}

up() {
  local arch host link n=0
  arch=$(dpkg --print-architecture)
  if ! docker buildx version >/dev/null 2>&1; then
    echo "installing docker"
    sudo apt-get update -q
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -yq docker.io docker-buildx
  fi
  id -nG "$ME" | grep -qw docker || sudo usermod -aG docker "$ME"
  fetch k3d "https://github.com/k3d-io/k3d/releases/download/$K3D/k3d-linux-$arch"
  fetch kubectl "https://dl.k8s.io/release/${K3S%-*}/bin/linux/$arch/kubectl"
  grep -q "$HOSTS" /etc/hosts || echo "127.0.0.1 $HOSTS" | sudo tee -a /etc/hosts >/dev/null
  docker_group up
  k3d cluster list "$CLUSTER" >/dev/null 2>&1 ||
    k3d cluster create "$CLUSTER" --image "rancher/k3s:$K3S" -p "80:80@loadbalancer" \
      -p "$SWARM:$SWARM@server:0:direct" -p "$SWARM:$SWARM/udp@server:0:direct"
  deploy
  for host in $HOSTS; do
    timeout 300 bash -c "until curl -fs -o /dev/null $(probe "$host"); do sleep 2; done" ||
      die "http://$host did not answer, see: kubectl get pods -A"
    echo "http://$host is up"
  done
  until runs_code; do
    n=$((n + 1))
    [ $n -lt 30 ] || die "http://lgtm.local/api/execute did not run a program, see: kubectl logs deployment/backend"
    sleep 2
  done
  echo "http://lgtm.local/api/execute runs code"
  link=http://ipfs.lgtm.local/ipfs/$(post "$HELLO" | cid)
  [ "$(curl -fsS -m 30 "$link/output.txt")" = "Hello, world!" ] ||
    die "$link does not hold the output, see: kubectl logs deployment/backend, kubectl logs statefulset/ipfs"
  echo "$link holds the code and its output"
}

down() {
  command -v k3d >/dev/null || return 0
  docker_group down
  k3d cluster delete "$CLUSTER"
}

status() {
  local host
  command -v k3d >/dev/null || die "no cluster yet, create it with: make"
  docker_group status
  k3d cluster list "$CLUSTER" 2>/dev/null || die "no cluster yet, create it with: make"
  echo
  kubectl get nodes -o wide
  echo
  kubectl get pods,services,ingress -A
  echo
  for host in $HOSTS; do
    echo "$(probe "$host") answers $(curl -s -m 5 -o /dev/null -w "%{http_code}" "$(probe "$host")")"
  done
}

backend_test() {
  command -v docker >/dev/null || die "no docker yet, install it with: make"
  docker_group test
  docker run --rm -v "$REPO/backend:/src:ro" -w /src \
    -v lgtm-gocache:/root/.cache/go-build -v lgtm-gomod:/go/pkg/mod \
    "golang:$GO" go test -count=1 -v ./...
}

systemd-detect-virt -q --vm 2>/dev/null ||
  die "run this inside the VM: make vm, then make vm-ssh CMD=make"
case ${1:-} in
  up | down | status | run) "$1" ;;
  test) backend_test ;;
  *) die "usage: $0 up|down|status|run|test" ;;
esac
