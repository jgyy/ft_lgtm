#!/bin/bash
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
STACK=lgtm-tunnel
INSTANCE=${TUNNEL_INSTANCE:-t3.micro}
KEYS=$HOME/.config/lgtm-tunnel
LINK=lgtm0
CONF=/etc/wireguard/$LINK.conf
SWARM=4001
export AWS_REGION=${AWS_REGION:-ap-southeast-1} AWS_PAGER=""

die() { echo "$*" >&2; exit 1; }

tools() {
  local dir
  if ! command -v wg-quick >/dev/null || ! command -v unzip >/dev/null; then
    echo "installing wireguard-tools"
    sudo apt-get update -q
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -yq wireguard-tools unzip
  fi
  if ! command -v aws >/dev/null; then
    echo "installing the AWS CLI"
    dir=$(mktemp -d)
    curl -fsSL -o "$dir/aws.zip" "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip"
    unzip -q "$dir/aws.zip" -d "$dir/files"
    sudo "$dir/files/aws/install"
    rm -rf "$dir"
  fi
}

logged_in() { aws sts get-caller-identity >/dev/null 2>&1; }

login() {
  ! logged_in || return 0
  if [ ! -t 0 ]; then
    echo "not logged in to AWS, open a shell with make vm-ssh and run: aws login --remote --region $AWS_REGION" >&2
    return 1
  fi
  echo "the tunnel needs an AWS login, press Enter at the prompt to go without"
  aws login --remote --region "$AWS_REGION" && logged_in
}

stack() {
  aws cloudformation describe-stacks --stack-name "$STACK" --output text --query "Stacks[0].$1" 2>/dev/null
}

address() { stack "Outputs[?OutputKey=='Address'].OutputValue"; }

make_keys() {
  local side
  mkdir -p "$KEYS"
  chmod 700 "$KEYS"
  for side in server client; do
    [ -f "$KEYS/$side" ] || (umask 077 && wg genkey >"$KEYS/$side")
  done
}

create_server() {
  make_keys
  echo "creating the server on AWS ($INSTANCE in $AWS_REGION)"
  aws cloudformation deploy --stack-name "$STACK" --template-file "$REPO/misc/tunnel.yaml" \
    --parameter-overrides "InstanceType=$INSTANCE" \
    "ServerKey=$(cat "$KEYS/server")" "ClientPublicKey=$(wg pubkey <"$KEYS/client")"
}

client_conf() {
  cat <<CONF
[Interface]
Address = 10.99.0.2/32
PrivateKey = $(cat "$KEYS/client")
Table = off
PostUp = sysctl -w net.ipv4.conf.%i.rp_filter=2
PostUp = ip route add default dev %i table $SWARM
PostUp = ip rule add fwmark $SWARM table $SWARM
PostUp = iptables -t mangle -A PREROUTING -i %i -p tcp --dport $SWARM -j CONNMARK --set-mark $SWARM
PostUp = iptables -t mangle -A PREROUTING -i %i -p udp --dport $SWARM -j CONNMARK --set-mark $SWARM
PostUp = iptables -t mangle -A PREROUTING -i %i -m connmark ! --mark $SWARM -j DROP
PostUp = iptables -t mangle -A PREROUTING ! -i %i -m connmark --mark $SWARM -j CONNMARK --restore-mark
PostDown = iptables -t mangle -D PREROUTING -i %i -p tcp --dport $SWARM -j CONNMARK --set-mark $SWARM
PostDown = iptables -t mangle -D PREROUTING -i %i -p udp --dport $SWARM -j CONNMARK --set-mark $SWARM
PostDown = iptables -t mangle -D PREROUTING -i %i -m connmark ! --mark $SWARM -j DROP
PostDown = iptables -t mangle -D PREROUTING ! -i %i -m connmark --mark $SWARM -j CONNMARK --restore-mark
PostDown = ip rule del fwmark $SWARM table $SWARM

[Peer]
PublicKey = $(wg pubkey <"$KEYS/server")
Endpoint = $1:51820
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
CONF
}

connect() {
  client_conf "$1" | sudo install -m 600 /dev/stdin "$CONF"
  sudo systemctl enable -q "wg-quick@$LINK"
  sudo systemctl restart "wg-quick@$LINK"
}

endpoint() { sudo wg show "$LINK" endpoints 2>/dev/null | awk '{sub(/:.*/, "", $2); print $2}' || true; }

connected() { [ "$(sudo wg show "$LINK" latest-handshakes 2>/dev/null | awk '{print $2}')" -gt 0 ] 2>/dev/null; }

announce() {
  [ "$(kubectl exec ipfs-0 -- ipfs config Addresses.AppendAnnounce | tr -d ' \n')" != "$1" ] || return 0
  kubectl exec ipfs-0 -- ipfs config --json Addresses.AppendAnnounce "$1" &&
    kubectl rollout restart statefulset ipfs &&
    kubectl rollout status statefulset ipfs --timeout=300s &&
    republish
}

republish() {
  echo "announcing the stored CIDs again"
  kubectl exec ipfs-0 -- sh -c 'ipfs pin ls -t recursive -q | ipfs provide once -r'
}

addresses() {
  printf '["/ip4/%s/tcp/4001","/ip4/%s/udp/4001/quic-v1","/ip4/%s/udp/4001/quic-v1/webtransport","/ip4/%s/udp/4001/webrtc-direct"]' "$1" "$1" "$1" "$1"
}

answers() {
  grep -aq /multistream/ < <(timeout 5 bash -c "exec 3<>/dev/tcp/$1/$SWARM
    printf '\\x13/multistream/1.0.0\\n' >&3; head -c 20 <&3" 2>/dev/null)
}

wait_for() {
  local n=0
  until "${@:2}"; do
    n=$((n + 1))
    [ $n -lt 100 ] || die "$1"
    sleep 3
  done
}

open_tunnel() {
  local ip
  if ! stack StackStatus >/dev/null; then
    create_server
  elif [ ! -f "$KEYS/server" ] || [ ! -f "$KEYS/client" ]; then
    die "the server exists but its keys are not in $KEYS, delete it with: make tunnel-down"
  fi
  ip=$(address)
  [[ $ip =~ ^[0-9.]+$ ]] || die "the stack $STACK has no address, delete it with: make tunnel-down"
  connect "$ip"
  echo "waiting for the server at $ip"
  wait_for "no WireGuard handshake with $ip, see: sudo wg show" connected
}

up() {
  local ip
  kubectl get statefulset ipfs >/dev/null 2>&1 || die "no IPFS node yet, create the cluster with: make"
  if ! connected || ! answers "$(endpoint)"; then
    tools
    if ! login; then
      [ "${1:-}" = optional ] || die "no tunnel without an AWS login"
      echo "no tunnel: the IPFS node works, but only inside this network; add the tunnel with: make tunnel"
      return
    fi
    open_tunnel
  fi
  ip=$(endpoint)
  announce "$(addresses "$ip")"
  wait_for "$ip:$SWARM does not reach the IPFS node" answers "$ip"
  echo "the IPFS node is public at $ip:$SWARM"
  echo "the server costs money while it exists, these delete it: make tunnel-down, clean, vm-stop, vm-destroy"
}

down() {
  if [ -f "$CONF" ] || sudo test -f "$CONF"; then
    sudo systemctl disable -q --now "wg-quick@$LINK"
    sudo rm -f "$CONF"
  fi
  if [ -d "$KEYS" ] || { logged_in && stack StackStatus >/dev/null; }; then
    tools
    login || die "the server on AWS still exists and costs money, log in and run: make tunnel-down"
    echo "deleting the server on AWS"
    aws cloudformation delete-stack --stack-name "$STACK"
    aws cloudformation wait stack-delete-complete --stack-name "$STACK"
    rm -rf "$KEYS"
    echo "the server is deleted"
  else
    echo "no tunnel to delete"
  fi
  ! kubectl get statefulset ipfs >/dev/null 2>&1 || announce '[]' ||
    echo "the IPFS node may still announce an old address, once it is running repeat: make tunnel-down"
}

status() {
  local ip
  if connected; then
    echo "tunnel: up"
    sudo wg show "$LINK" | grep -E 'endpoint|handshake|transfer'
    ip=$(endpoint)
    if answers "$ip"; then echo "$ip:$SWARM reaches the IPFS node"; else echo "$ip:$SWARM does not answer"; fi
  else
    echo "tunnel: down"
  fi
  kubectl exec ipfs-0 -- ipfs swarm addrs autonat
  echo "inbound peers: $(kubectl exec ipfs-0 -- ipfs swarm peers --direction | grep -c inbound || true)"
  echo "server on AWS: $(stack StackStatus || echo "none, or not logged in")"
}

systemd-detect-virt -q --vm 2>/dev/null ||
  die "run this inside the VM: make vm-ssh, then make tunnel"
case ${1:-} in
  up | down | status) "$@" ;;
  *) die "usage: $0 up|down|status" ;;
esac
