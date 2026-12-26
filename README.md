# nix-extra-tailscale

NixOS module for running additional isolated Tailscale instances inside `systemd-nspawn` containers with declarative port bridging and optional L3 peer DNAT.

Each entry under `services.extraTailscale.containers.<name>` creates a NixOS container in a private network namespace with its own `tailscaled`, `/dev/net/tun`, persistent `/var/lib/tailscale`, and `nftables` policy. Nothing from the host's main tailnet or WireGuard mesh enters the container.

## Modes of connectivity

A container can use any combination of three mechanisms:

1. **Tailscale to host (`exposeToTailscale`)**. Opens selected TCP ports on `tailscale0` (and any configured `extraInterfaces` or `extraMacvlans`) inside the container and forwards connections through a bind-mounted Unix socket (`systemd-socket-proxyd`) to a host loopback port (`127.0.0.1:<hostPort>` by default). Container `nftables` drops those ports on `eth0`.
2. **Host to container or Tailscale (`exposeToHost`, `socks5ProxyPort`, `httpProxyPort`)**. Listens on host `127.0.0.1:<hostPort>` and forwards connections through a bind-mounted Unix socket to a service inside the container (`127.0.0.1:<targetPort>`), to `tailscaled`'s built-in SOCKS5 or HTTP outbound proxy, or to a remote peer IP or MagicDNS name on the extra tailnet.
3. **Host to remote peers at L3 (`exposePeers`)**. Assigns each listed peer a constant IP on the container's `/24` (`<addressBase>.<index>.16` and up), routes that `/24` into the container, and runs `ts-expose-sync` to keep `nftables` DNAT and masquerade pointed at the peer's current MagicDNS IP. Generates matching OpenSSH `Host <container>-<peer>` blocks in `/etc/ssh/ssh_config` when `sshConfig.enable` is true.

## Security boundary

- All firewall rules live inside the container (`nftables`); the host firewall is untouched apart from optional outbound NAT on container `ve-<name>` interfaces.
- When `blockPrivateEgress` is true (the default), container `nftables` drops new outbound connections over `eth0` to RFC1918, CGNAT, loopback, link-local, multicast, reserved IPv4 ranges, and all IPv6 on `eth0`. The container reaches the public internet (Tailscale control plane, DERP, DNS, public peers) without reaching the host, LAN, WireGuard mesh, main tailnet, or other containers.
- When a container defines no inbound ports (`exposeToTailscale == []` and `extraAllowed*Ports == []`), `tailscale.shieldsUp` defaults to `true`, so `extra-tailscale <name> up` passes `--shields-up` and `nftables` drops all unsolicited traffic on `tailscale0`.
- When inbound ports are defined, `tailscale.shieldsUp` defaults to `false`, and `nftables` opens only those ports on `tailscale0` and configured extra interfaces.
- Container `reloadIfChanged` defaults to `true`, so `nixos-rebuild switch` reloads containers in place instead of restarting `tailscaled` and tearing down active connections.

## Usage

Add the flake input and import `extra-tailscale.nixosModules.default`:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    extra-tailscale = {
      url = "github:sirati/nix-extra-tailscale";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, extra-tailscale, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        extra-tailscale.nixosModules.default
        ./configuration.nix
      ];
    };
  };
}
```

### Example: expose a host port onto a second tailnet

```nix
services.extraTailscale.containers.peer2 = {
  index = 1;
  allowedUsers = [ "alice" ];

  # Peers on this tailnet connect to <container-ts-ip>:9000 -> host 127.0.0.1:9000.
  # Remap ports or enable PROXY protocol v1 when needed.
  exposeToTailscale = [
    9000
    {
      tailscalePort = 443;
      hostPort = 8443;
      proxyProtocol = "v1";
    }
  ];

  # Optional: expose a remote peer port or tailscaled's SOCKS5 proxy onto host 127.0.0.1.
  exposeToHost = [
    {
      hostPort = 18080;
      targetAddress = "remote-service.tail12345.ts.net";
      targetPort = 8080;
    }
  ];
  socks5ProxyPort = 11055;
};
```

### Example: one-way outbound gateway into a foreign tailnet

```nix
services.extraTailscale.containers.foreign = {
  index = 2;
  # shieldsUp defaults to true because exposeToTailscale is empty.
  exposePeers = {
    server = {
      peer = "server.example-tailnet.ts.net";
      ssh = {
        IdentityFile = "~/.ssh/keys/server-login.pub";
        IdentitiesOnly = "yes";
      };
    };
  };
};
```

## Options

Top-level options under `services.extraTailscale`:

| Option | Default | Purpose |
| --- | --- | --- |
| `addressBase` | `"10.234"` | First two octets of container `/24` subnets (`<addressBase>.<index>.0/24`). |
| `enableNat` | `true` | Default for per-container `enableNat`. |
| `containers.<name>` | `{}` | Attribute set of isolated Tailscale containers. |

Per-container options under `services.extraTailscale.containers.<name>`:

| Option | Default | Purpose |
| --- | --- | --- |
| `enable` | `true` | Enable or disable this container. |
| `containerName` | `<name>` | `systemd-nspawn` machine name (at most 11 chars for `ve-<name>`). |
| `index` | `null` (uses `1`) | Subnet index `1..254`; `.1` host, `.2` container, `.16+` for `exposePeers`. |
| `hostAddress` / `localAddress` | `<base>.<index>.1` / `.2` | Explicit veth IPv4 addresses (optional if `index` is set). |
| `exposeToTailscale` | `[]` | TCP ports on `tailscale0` forwarded to host loopback via Unix socket. |
| `exposeToHost` | `[]` | Host loopback TCP ports forwarded to a container or Tailscale peer target. |
| `socks5ProxyPort` / `httpProxyPort` | `null` | Enable `tailscaled`'s SOCKS5 or HTTP outbound proxy and expose it on host `127.0.0.1`. |
| `exposePeers` | `{}` | Remote peers mapped to constant host-routed IPs with MagicDNS tracking. |
| `sshConfig.enable` | `true` | Write `Host <name>-<peer>` blocks into `/etc/ssh/ssh_config` for `exposePeers`. |
| `tailscale.hostname` | host `networking.hostName` | Tailnet hostname announced by the container. |
| `tailscale.shieldsUp` | `true` if no inbound ports | Pass `--shields-up` to `tailscale up`. |
| `tailscale.authKeyFile` | `null` | Host string path to an auth key file, bind-mounted read-only for unattended login. |
| `tailscale.extraUpFlags` / `extraSetFlags` / `extraDaemonFlags` | `[]` | Additional flags for `tailscale up`, `tailscale set`, and `tailscaled`. |
| `blockPrivateEgress` | `true` | Drop outbound container traffic on `eth0` to private, CGNAT, loopback, link-local, and IPv6 addresses. |
| `useHostResolvConf` / `nameservers` | `false` / `["1.1.1.1" "9.9.9.9"]` | Container DNS configuration (avoids host Tailscale `100.100.100.100`). |
| `reloadIfChanged` | `true` | Reload the container in place on `nixos-rebuild switch`. |
| `allowedUsers` / `allowedGroups` | `[]` | Users and groups granted scoped `NOPASSWD` Tailscale control and mirrored log access. |
| `logMirror.enable` | `allowedUsers != [] \|\| allowedGroups != []` | Mirror the container journal to `/var/log/extra-tailscale/<name>` with POSIX ACLs. |
| `extraInterfaces` / `extraMacvlans` | `[]` | Additional host interfaces or macvlans passed into the container. |
| `extraAllowedTCPPorts` / `extraAllowedUDPPorts` | `[]` | Extra ports opened on `tailscale0` for services added via `extraConfig`. |
| `extraConfig` | `{}` | Additional NixOS module merged into the container's `config`. |

## CLI

Enabling any container installs `extra-tailscale` with Bash, Zsh, and Fish completions:

```bash
extra-tailscale list                         # list containers, port bridges, and peer mappings (no sudo)
extra-tailscale <name> status                # container, bridge, and tailscale status (no sudo)
extra-tailscale <name> peers                 # tailnet MagicDNS names and L3 mappings (no sudo)
extra-tailscale <name> ports                 # configured port bridges and socket states (no sudo)
extra-tailscale <name> ip                    # container Tailscale IPs (no sudo)
extra-tailscale <name> up [tailscale args]   # join or update tailnet (root or allowedUsers)
extra-tailscale <name> down                  # disconnect tailnet (root or allowedUsers)
extra-tailscale <name> logout                # log out of tailnet (root or allowedUsers)
extra-tailscale <name> logs [journalctl ...] # container logs (no sudo when logMirror is enabled)
extra-tailscale <name> shell                 # root shell inside container (always requires sudo)
```

## Testing

```bash
nix flake check
```

The `vm-test` check boots a NixOS VM with two containers and verifies inbound port bridging, port remapping, PROXY protocol v1, outbound port bridging, `tailscaled` SOCKS5/HTTP proxies, L3 peer DNAT, `/etc/ssh/ssh_config` generation, private egress blocking, unprivileged CLI and journal mirror ACLs, and in-place container reload without dropping a live TCP stream.
