#!/bin/bash
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
CLUSTER=lgtm
HOSTS="lgtm.local grafana.lgtm.local ipfs.lgtm.local"
K3D=v5.9.0
K3S=v1.37.3-k3s1
GO=1.26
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

up() {
  local arch host
  arch=$(dpkg --print-architecture)
  if ! command -v docker >/dev/null; then
    echo "installing docker"
    sudo apt-get update -q
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -yq docker.io
  fi
  id -nG "$ME" | grep -qw docker || sudo usermod -aG docker "$ME"
  fetch k3d "https://github.com/k3d-io/k3d/releases/download/$K3D/k3d-linux-$arch"
  fetch kubectl "https://dl.k8s.io/release/${K3S%-*}/bin/linux/$arch/kubectl"
  grep -q "$HOSTS" /etc/hosts || echo "127.0.0.1 $HOSTS" | sudo tee -a /etc/hosts >/dev/null
  docker_group up
  k3d cluster list "$CLUSTER" >/dev/null 2>&1 ||
    k3d cluster create "$CLUSTER" --image "rancher/k3s:$K3S" -p "80:80@loadbalancer"
  kubectl apply -f "$REPO/k8s"
  for host in $HOSTS; do
    timeout 300 bash -c "until curl -fs -o /dev/null http://$host; do sleep 2; done" ||
      die "http://$host did not answer, see: kubectl get pods -A"
    echo "http://$host is up"
  done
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
    echo "http://$host answers $(curl -s -m 5 -o /dev/null -w "%{http_code}" "http://$host")"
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
  up | down | status) "$1" ;;
  test) backend_test ;;
  *) die "usage: $0 up|down|status|test" ;;
esac
