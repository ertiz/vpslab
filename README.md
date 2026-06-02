# vpslab

> Spin up disposable, SSH-able "VPS-like" Linux boxes on your laptop with Docker — pick the distro, pick how many, and mesh separate networks together. One small Bash script, no dependencies beyond Docker.

`vpslab` gives you a local playground that behaves like a small fleet of VPS instances: each box runs `sshd`, gets its **own auto-generated SSH key**, lives on a named Docker network, and can be reached by name from its peers. Perfect for testing Ansible playbooks, cluster setups, deploy scripts, networking, or anything you'd otherwise rent five cheap VPSes for.

---

## Features

- 🐧 **Multi-distro** — `ubuntu`, `debian`, `amazon` (Amazon Linux 2023), `alpine`, `rocky`. One flag switches the base image.
- 🔢 **Scale on demand** — `up ubuntu 3` brings up three boxes; run it again to add more.
- 🔑 **Per-VPS SSH keys** — every box gets a unique `ed25519` keypair under `~/.ssh/vpslab/`. No shared secrets.
- ⚡ **One-command connect** — `connect ubuntu1` resolves the port and key for you and drops you into a shell.
- 🕸️ **Network mesh** — put boxes on separate networks, then `link` them. The "main" node of each network becomes a router, and every box learns its peers by name (`ping debian5` just works across networks).
- 🧹 **Clean teardown** — `down` removes every container and network in one shot.
- 📦 **Zero install** — single Bash script, works on macOS (Bash 3.2) and Linux.

---

## Requirements

- [Docker](https://docs.docker.com/get-docker/) (Desktop or Engine), running.
- Bash (the script is compatible with macOS's stock Bash 3.2).
- `ssh` / `ssh-keygen` (preinstalled on macOS and most Linux distros).

---

## Install

```bash
git clone https://github.com/<you>/vpslab.git
cd vpslab
chmod +x vpslab.sh
```

> Optional: symlink it onto your `PATH` so you can call `vpslab` from anywhere:
> ```bash
> ln -s "$PWD/vpslab.sh" /usr/local/bin/vpslab
> ```

---

## Quick start

```bash
# Bring up a network "netA" with 3 Ubuntu boxes (first one becomes the network's main/router)
./vpslab.sh up ubuntu 3 netA

# Bring up a second network "netB" with 2 Debian boxes
./vpslab.sh up debian 2 netB

# SSH into a box — key + port handled automatically
./vpslab.sh connect ubuntu1

# Mesh the two networks together
./vpslab.sh link netA netB

# From inside ubuntu2 you can now reach a box on the other network by name:
#   vpsuser@ubuntu2:~$ ping debian5

# See everything
./vpslab.sh ls

# Tear it all down
./vpslab.sh down
```

---

## Commands

| Command | Description |
|---|---|
| `up <os> <count> [net]` | Build (if needed) and start `<count>` boxes of `<os>` on network `<net>` (default: `main`). The first box created on a network is its **main** node. |
| `connect <name>` | SSH into a box using its dedicated key and mapped port. |
| `link <netA> <netB>` | Mesh two networks so their boxes can reach each other (see [How the mesh works](#how-the-mesh-works)). |
| `ls` | List all vpslab boxes with their network, OS, ports, and status. |
| `down` | Remove all vpslab containers and networks. Keys are kept. |

**Supported `<os>` values:** `ubuntu` · `debian` · `amazon` · `alpine` · `rocky`

### Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `BASE_PORT` | `2200` | Host port for the first box; subsequent boxes get the next free port. |

```bash
BASE_PORT=3000 ./vpslab.sh up ubuntu 2 netA
```

---

## How it works

- Each box is a Docker container running `sshd`, with a `vpsuser` account that has **passwordless `sudo`** and **key-only SSH** (no passwords).
- Boxes are tracked with Docker **labels** (`vpslab=1`, `vpslab.net`, `vpslab.os`, `vpslab.main`), so the script can list, route, and tear them down without keeping any state files.
- Host ports are mapped per box (`2200`, `2201`, …) so you can reach each one from your machine at `localhost:<port>`.
- Within a single network, Docker's built-in DNS already lets boxes reach each other by name.

### How the mesh works

When you `link netA netB`:

1. The **main** node of each network (the first box created there) is also attached to the *other* network — so `mainA` and `mainB` can see each other directly.
2. Each main turns on IP forwarding and `MASQUERADE`, becoming a router for its network.
3. Every non-main box gets a route to the other network's subnet **via its own main**.
4. Each box's `/etc/hosts` is populated with all peer names, so cross-network access works **by name**, not just by IP.

```
        netA (vpslab-netA)                 netB (vpslab-netB)
   ┌───────────────────────┐         ┌───────────────────────┐
   │  ubuntu1 (MAIN) ◄──────┼─────────┼─────► debian4 (MAIN)   │
   │  ubuntu2               │  route  │       debian5          │
   │  ubuntu3               │         │                        │
   └───────────────────────┘         └───────────────────────┘
     non-mains reach netB               non-mains reach netA
     via ubuntu1                        via debian4
```

---

## Caveats

- **Containers, not VMs.** These boxes share your host kernel. There's **no `systemd`** by default, so `systemctl` won't work. For service-manager testing you'd need a `systemd`-enabled base image plus `--privileged`.
- **Amazon Linux ≠ a real AMI.** `amazonlinux:2023` matches the AWS package base but is a container, not a bootable EC2 AMI.
- **`NET_ADMIN` capability** is granted to each box so the mesh routing/iptables can be configured. Fine for a local lab; review before adapting elsewhere.
- **The mesh depends on main nodes.** If a network's main box is removed, that network's cross-network routing breaks.
- **No persistence.** `down` deletes everything (containers + networks). Generated keys under `~/.ssh/vpslab/` are kept.
- **Local lab only.** The `MASQUERADE -j` rule is broad and the SSH config is permissive (`StrictHostKeyChecking=no`). Don't use this as-is for anything production-facing.

---

## License

MIT — see [LICENSE](LICENSE).
