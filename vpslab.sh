#!/usr/bin/env bash
# vpslab.sh — local çok-VPS lab. Per-VPS SSH key, auto-connect, network mesh.
set -euo pipefail

PREFIX="vpslab"                       # docker network/label prefix
KEYDIR="$HOME/.ssh/vpslab"            # per-VPS key klasörü
BASE_PORT="${BASE_PORT:-2200}"
USER_NAME="vpsuser"

OS_LIST="ubuntu debian amazon alpine rocky"
image_for() {
  case "$1" in
    ubuntu) echo "ubuntu:24.04" ;;
    debian) echo "debian:12" ;;
    amazon) echo "amazonlinux:2023" ;;
    alpine) echo "alpine:3.20" ;;
    rocky)  echo "rockylinux:9" ;;
    *)      echo "" ;;
  esac
}

ssh_install_cmd() {
  case "$1" in
    ubuntu|debian)
      echo "apt-get update && apt-get install -y openssh-server sudo iproute2 iputils-ping iptables curl && mkdir -p /var/run/sshd" ;;
    amazon|rocky)
      echo "dnf install -y openssh-server sudo iproute iputils iptables curl && ssh-keygen -A" ;;
    alpine)
      echo "apk add --no-cache openssh sudo iproute2 iputils iptables curl && ssh-keygen -A" ;;
    *) echo "echo unsupported; exit 1" ;;
  esac
}

# ---------- helpers ----------
dexec()      { docker exec "$1" sh -c "$2"; }
net_docker() { echo "${PREFIX}-$1"; }
nodes_of()   { docker ps -a --filter "label=${PREFIX}.net=$1" --format '{{.Names}}'; }
main_of()    { docker ps -a --filter "label=${PREFIX}.net=$1" --filter "label=${PREFIX}.main=1" --format '{{.Names}}' | head -1; }
subnet_of()  { docker network inspect "$1" -f '{{(index .IPAM.Config 0).Subnet}}'; }
ip_of()      { docker inspect "$1" -f "{{(index .NetworkSettings.Networks \"$2\").IPAddress}}"; }

next_port() {
  local max=$((BASE_PORT - 1)) p
  for c in $(docker ps -aq --filter "label=${PREFIX}=1"); do
    p=$(docker port "$c" 22/tcp 2>/dev/null | head -1 | sed 's/.*://')
    [ -n "${p:-}" ] && [ "$p" -gt "$max" ] && max=$p
  done
  echo $((max + 1))
}

build_image() {
  local os="$1" img; img=$(image_for "$os")
  [ -z "$img" ] && { echo "Bilinmeyen OS: $os. Seçenek: $OS_LIST"; exit 1; }
  local tag="${PREFIX}/$os"
  docker image inspect "$tag" >/dev/null 2>&1 && return
  echo ">> build $tag ($img)"
  docker build -t "$tag" -f - . <<EOF
FROM $img
RUN $(ssh_install_cmd "$os")
RUN (id $USER_NAME || useradd -m -s /bin/bash $USER_NAME 2>/dev/null || adduser -D -s /bin/sh $USER_NAME) && \
    mkdir -p /home/$USER_NAME/.ssh && chmod 700 /home/$USER_NAME/.ssh && \
    chown -R $USER_NAME /home/$USER_NAME/.ssh && \
    echo '$USER_NAME ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/$USER_NAME
EXPOSE 22
CMD ["/usr/sbin/sshd","-D","-e"]
EOF
}

gen_key() {                            # gen_key <name>
  local name="$1"
  mkdir -p "$KEYDIR"; chmod 700 "$KEYDIR"
  [ -f "$KEYDIR/$name" ] || ssh-keygen -q -t ed25519 -N "" -C "$name" -f "$KEYDIR/$name"
}

inject_key() {                         # inject_key <name>
  local name="$1" pub; pub=$(cat "$KEYDIR/$name.pub")
  dexec "$name" "mkdir -p /home/$USER_NAME/.ssh && \
    echo '$pub' > /home/$USER_NAME/.ssh/authorized_keys && \
    chown -R $USER_NAME /home/$USER_NAME/.ssh && \
    chmod 700 /home/$USER_NAME/.ssh && chmod 600 /home/$USER_NAME/.ssh/authorized_keys"
}

# ---------- commands ----------
# up <os> <count> [net]
up() {
  local os="$1" count="${2:-1}" net="${3:-main}"
  local dnet; dnet=$(net_docker "$net")
  build_image "$os"
  docker network inspect "$dnet" >/dev/null 2>&1 || {
    echo ">> create network $dnet"; docker network create "$dnet" >/dev/null
  }
  local is_main=0
  [ -z "$(main_of "$net")" ] && is_main=1     # bu ağda main yoksa ilk node main olur

  local base; base=$(docker ps -aq --filter "label=${PREFIX}.os=$os" | wc -l | tr -d ' ')
  for i in $(seq 1 "$count"); do
    local idx=$((base + i))
    local name="${os}${idx}"
    local port; port=$(next_port)
    local mainflag=""
    if [ "$is_main" = 1 ] && [ "$i" = 1 ]; then mainflag="--label ${PREFIX}.main=1"; fi
    docker rm -f "$name" >/dev/null 2>&1 || true
    gen_key "$name"
    docker run -d --name "$name" --hostname "$name" \
      --network "$dnet" --cap-add NET_ADMIN -p "${port}:22" \
      --label "${PREFIX}=1" --label "${PREFIX}.net=$net" \
      --label "${PREFIX}.os=$os" $mainflag "${PREFIX}/$os" >/dev/null
    inject_key "$name"
    echo ">> $name  (net=$net, port=$port${mainflag:+, MAIN})  ->  ./vpslab.sh connect $name"
  done
}

# connect <name>
connect() {
  local name="$1" port
  [ -f "$KEYDIR/$name" ] || { echo "Key yok: $KEYDIR/$name (önce 'up')"; exit 1; }
  port=$(docker port "$name" 22/tcp 2>/dev/null | head -1 | sed 's/.*://')
  [ -z "$port" ] && { echo "$name çalışmıyor"; exit 1; }
  exec ssh -i "$KEYDIR/$name" -p "$port" \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    "$USER_NAME@localhost"
}

# link <netA> <netB> — mainleri dual-home + routing + /etc/hosts mesh
link() {
  local a="$1" b="$2"
  local neta dnetb; neta=$(net_docker "$a"); dnetb=$(net_docker "$b")
  local mainA mainB; mainA=$(main_of "$a"); mainB=$(main_of "$b")
  [ -z "$mainA" ] || [ -z "$mainB" ] && { echo "Ağ(lar) yok ya da main yok"; exit 1; }

  echo ">> $mainA <-> $mainB dual-home"
  docker network connect "$dnetb" "$mainA" 2>/dev/null || true
  docker network connect "$neta" "$mainB" 2>/dev/null || true

  for m in "$mainA" "$mainB"; do        # forward + NAT
    dexec "$m" "echo 1 > /proc/sys/net/ipv4/ip_forward; \
      iptables -t nat -C POSTROUTING -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -j MASQUERADE"
  done

  local subA subB ipA ipB
  subA=$(subnet_of "$neta"); subB=$(subnet_of "$dnetb")
  ipA=$(ip_of "$mainA" "$neta"); ipB=$(ip_of "$mainB" "$dnetb")

  for c in $(nodes_of "$a"); do [ "$c" = "$mainA" ] && continue; dexec "$c" "ip route replace $subB via $ipA"; done
  for c in $(nodes_of "$b"); do [ "$c" = "$mainB" ] && continue; dexec "$c" "ip route replace $subA via $ipB"; done

  echo ">> /etc/hosts mesh (isimle erişim)"
  for nb in $(nodes_of "$b"); do
    local nbip; nbip=$(ip_of "$nb" "$dnetb")
    for na in $(nodes_of "$a"); do dexec "$na" "grep -q ' $nb\$' /etc/hosts || echo '$nbip $nb' >> /etc/hosts"; done
  done
  for na in $(nodes_of "$a"); do
    local naip; naip=$(ip_of "$na" "$neta")
    for nb in $(nodes_of "$b"); do dexec "$nb" "grep -q ' $na\$' /etc/hosts || echo '$naip $na' >> /etc/hosts"; done
  done
  echo ">> linked: $a <-> $b  (mainler mesh, diğerleri main üzerinden route)"
}

ls_() {
  docker ps -a --filter "label=${PREFIX}=1" \
    --format 'table {{.Names}}\t{{.Label "vpslab.net"}}\t{{.Label "vpslab.os"}}\t{{.Ports}}\t{{.Status}}'
}

down() {
  docker ps -aq --filter "label=${PREFIX}=1" | xargs -r docker rm -f
  for n in $(docker network ls --filter "name=${PREFIX}-" --format '{{.Name}}'); do docker network rm "$n" >/dev/null 2>&1 || true; done
  echo ">> hepsi silindi (keyler $KEYDIR'da kaldı)"
}

usage() {
  cat <<EOF
vpslab — local çok-VPS lab

  ./vpslab.sh up <os> <count> [net]   # kur. os: $OS_LIST. net default: main
  ./vpslab.sh connect <name>          # otomatik ssh (per-VPS key)
  ./vpslab.sh link <netA> <netB>      # iki ağı mesh'le
  ./vpslab.sh ls
  ./vpslab.sh down

Örnek:
  ./vpslab.sh up ubuntu 3 netA        # netA: ubuntu1,2,3 (ubuntu1 = main)
  ./vpslab.sh up debian 2 netB        # netB: debian4,5   (debian4 = main)
  ./vpslab.sh connect ubuntu1
  ./vpslab.sh link netA netB          # ubuntu1 <-> debian4 mesh
EOF
}

cmd="${1:-}"; shift || true
case "$cmd" in
  up) up "$@" ;; connect) connect "$@" ;; link) link "$@" ;;
  ls) ls_ ;; down) down ;; *) usage ;;
esac
