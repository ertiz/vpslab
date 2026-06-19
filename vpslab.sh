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
    # panel/app port: publish container :8080 (ce-panel etc.) to a host
    # port derived from the ssh port so it stays unique per node.
    local panel_port=$((8080 + port - BASE_PORT))
    local mainflag=""
    if [ "$is_main" = 1 ] && [ "$i" = 1 ]; then mainflag="--label ${PREFIX}.main=1"; fi
    docker rm -f "$name" >/dev/null 2>&1 || true
    gen_key "$name"
    docker run -d --name "$name" --hostname "$name" \
      --network "$dnet" --cap-add NET_ADMIN -p "${port}:22" -p "${panel_port}:8080" \
      --label "${PREFIX}=1" --label "${PREFIX}.net=$net" \
      --label "${PREFIX}.os=$os" --label "${PREFIX}.panel=$panel_port" $mainflag "${PREFIX}/$os" >/dev/null
    inject_key "$name"
    local cip; cip=$(ip_any "$name")
    echo ">> $name  (net=$net${mainflag:+, MAIN})"
    echo "     internal IP : $cip"
    echo "     ssh         : localhost:$port   ->  ./vpslab.sh connect $name"
    echo "     panel (8080): http://localhost:$panel_port"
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
  # expose sidecars first (they hold the docker networks)
  docker ps -aq --filter "name=${PREFIX}-expose-" | xargs -r docker rm -f >/dev/null 2>&1 || true
  docker ps -aq --filter "label=${PREFIX}=1" | xargs -r docker rm -f
  for n in $(docker network ls --filter "name=${PREFIX}-" --format '{{.Name}}'); do docker network rm "$n" >/dev/null 2>&1 || true; done
  echo ">> hepsi silindi (keyler $KEYDIR'da kaldı)"
}

# all running vpslab nodes
nodes_all() { docker ps --filter "label=${PREFIX}=1" --format '{{.Names}}'; }

# init — symlink this script into PATH so `vpslab` works from anywhere
# (macOS / Linux). Prefers /usr/local/bin (sudo if needed), falls back to
# ~/.local/bin.
init() {
  local src dst
  src="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  chmod +x "$src" 2>/dev/null || true
  dst=/usr/local/bin/vpslab
  if ln -sf "$src" "$dst" 2>/dev/null; then :
  elif sudo ln -sf "$src" "$dst" 2>/dev/null; then :
  else
    mkdir -p "$HOME/.local/bin"; dst="$HOME/.local/bin/vpslab"
    ln -sf "$src" "$dst"
    case ":$PATH:" in
      *":$HOME/.local/bin:"*) ;;
      *) echo "!! $HOME/.local/bin PATH'te değil — shell rc'ne ekle:"
         echo "   echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zshrc" ;;
    esac
  fi
  echo ">> kuruldu: $dst -> $src"
  echo "   artık her yerden:  vpslab <cmd>"
}

# info <name> — print a node's identity, internal IP, and host-published
# ports (ssh, panel, any extra exposes).
info() {
  local name="${1:?usage: vpslab info <name>}"
  docker inspect "$name" >/dev/null 2>&1 || { echo "node '$name' not found" >&2; return 1; }
  local os net status cip ssh_p panel_p
  os=$(docker inspect "$name" -f "{{index .Config.Labels \"${PREFIX}.os\"}}")
  net=$(docker inspect "$name" -f "{{index .Config.Labels \"${PREFIX}.net\"}}")
  status=$(docker inspect "$name" -f '{{.State.Status}}')
  cip=$(ip_any "$name")
  ssh_p=$(docker port "$name" 22/tcp 2>/dev/null | head -1 | sed 's/.*://')
  panel_p=$(docker port "$name" 8080/tcp 2>/dev/null | head -1 | sed 's/.*://')
  echo "$name  ($os, net=$net, $status)"
  echo "  internal IP   : ${cip:-?}"
  echo "  host (ssh)    : localhost:${ssh_p:-?}   ->  ./vpslab.sh connect $name"
  [ -n "$panel_p" ] && echo "  host (panel)  : http://localhost:$panel_p"
  echo "  published     :"
  docker port "$name" 2>/dev/null | sed 's/^/    /'
  # socat-sidecar exposes for this node
  local ex
  ex=$(docker ps --filter "name=${PREFIX}-expose-$name-" --format '{{.Names}} {{.Ports}}' 2>/dev/null)
  [ -n "$ex" ] && { echo "  extra exposes :"; printf '%s\n' "$ex" | sed 's/^/    /'; }
}

# expose <name> <container_port> [host_port] — publish a port of an
# already-running node without recreating it, via a socat sidecar on the
# same docker network (Docker can't add -p to a live container).
expose() {
  local name="${1:?usage: vpslab expose <name> <container_port> [host_port]}"
  local cport="${2:?container port required}"
  local hport="${3:-$cport}"
  docker inspect "$name" >/dev/null 2>&1 || { echo "node '$name' not found" >&2; return 1; }
  local net; net=$(docker inspect "$name" -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' | awk '{print $1}')
  local sc="${PREFIX}-expose-$name-$hport"
  docker rm -f "$sc" >/dev/null 2>&1 || true
  docker run -d --name "$sc" --network "$net" -p "${hport}:${hport}" \
    alpine/socat "TCP-LISTEN:${hport},fork,reuseaddr" "TCP:${name}:${cport}" >/dev/null \
    || { echo "expose failed (need image alpine/socat? docker pull alpine/socat)" >&2; return 1; }
  echo ">> localhost:$hport  ->  $name:$cport   (sidecar $sc)"
}

# first IP of a container across any network it's on
ip_any() {
  docker inspect "$1" -f '{{range $k, $v := .NetworkSettings.Networks}}{{$v.IPAddress}} {{end}}' 2>/dev/null | awk '{print $1}'
}

# host <target> <domain...>
# Map one or more domains to a target's IP in every node's /etc/hosts.
#   target = host           → the Docker host (your mac), auto-resolved
#                             via host.docker.internal
#   target = <container>    → that container's IP (auto via docker inspect)
# Idempotent: existing entries for the same domains are replaced.
host() {
  target="${1:-}"; shift || true
  if [ -z "$target" ] || [ "$#" -eq 0 ]; then
    echo "usage: vpslab host <host|container> <domain> [domain...]" >&2
    return 1
  fi
  domains="$*"

  if [ "$target" = host ]; then
    anynode=$(nodes_all | head -1)
    [ -n "$anynode" ] || { echo "no running vpslab nodes" >&2; return 1; }
    ip=$(dexec "$anynode" "getent hosts host.docker.internal | awk '{print \$1}'" | tr -d '\r\n')
    [ -n "$ip" ] || { echo "could not resolve host.docker.internal (Docker Desktop only)" >&2; return 1; }
    echo ">> '$domains' -> docker host (mac) @ $ip"
  else
    ip=$(ip_any "$target")
    [ -n "$ip" ] || { echo "container '$target' not found / has no IP" >&2; return 1; }
    echo ">> '$domains' -> container $target @ $ip"
  fi

  # alternation of escaped domains for the cleanup grep
  dre=$(printf '%s' "$domains" | sed 's/\./\\./g; s/ /|/g')
  for n in $(nodes_all); do
    [ "$n" = "$target" ] && continue   # never point a node at itself
    # /etc/hosts is a bind-mount, so `sed -i` (rename) fails with EBUSY.
    # Rewrite in place via a temp file + `cat >` (truncate, no rename):
    # drop any prior lines for these domains, then append one mapping.
    dexec "$n" "grep -vE '[[:space:]]($dre)([[:space:]]|\$)' /etc/hosts > /tmp/.h 2>/dev/null || true; cat /tmp/.h > /etc/hosts; rm -f /tmp/.h; printf '%s %s\n' '$ip' '$domains' >> /etc/hosts"
    echo "   $n updated"
  done
}

usage() {
  cat <<EOF
vpslab — local çok-VPS lab

  ./vpslab.sh up <os> <count> [net]   # kur. os: $OS_LIST. net default: main
  ./vpslab.sh connect <name>          # otomatik ssh (per-VPS key)
  ./vpslab.sh link <netA> <netB>      # iki ağı mesh'le
  ./vpslab.sh host <target> <domain>  # domaini IP'ye bağla (her node'da /etc/hosts)
  ./vpslab.sh info <name>             # iç IP + dış (publish) portlar + ssh/panel URL
  ./vpslab.sh expose <name> <cport> [hport]  # çalışan node'da port dışa aç (socat)
  ./vpslab.sh init                    # PATH'e kur → her yerden `vpslab`
  ./vpslab.sh ls
  ./vpslab.sh down

Örnek:
  ./vpslab.sh up ubuntu 3 netA        # netA: ubuntu1,2,3 (ubuntu1 = main)
  ./vpslab.sh up debian 2 netB        # netB: debian4,5   (debian4 = main)
  ./vpslab.sh connect ubuntu1
  ./vpslab.sh link netA netB          # ubuntu1 <-> debian4 mesh
  ./vpslab.sh host host get.podmaker.test api.podmaker.test   # → mac (IP otomatik)
  ./vpslab.sh host ubuntu2 app.test                           # → ubuntu2 IP
  ./vpslab.sh info ubuntu2                                    # ubuntu2 bilgileri
  ./vpslab.sh expose ubuntu2 9000                            # ubuntu2:9000 → localhost:9000
EOF
}

cmd="${1:-}"; shift || true
case "$cmd" in
  up) up "$@" ;; connect) connect "$@" ;; link) link "$@" ;;
  host) host "$@" ;; info) info "$@" ;; expose) expose "$@" ;; init) init ;;
  ls) ls_ ;; down) down ;; *) usage ;;
esac
