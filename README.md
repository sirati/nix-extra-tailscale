# nix-extra-tailscale

NixOS flake providing two layers for isolated Tailscale `systemd-nspawn` containers:

1. **Primitive (`nixosModules.primitive` -> `services.tailscaleContainers.<name>`)**: the reusable container, `tailscaled`, `nftables`, Unix-socket port bridge, L3 peer DNAT, and journal mirror building block. It installs no host CLI, so downstream modules (such as `CLIProxyAPI` or custom gateways) can build their own service and CLI on top without command conflicts.
2. **Prebuilt module (`nixosModules.default` / `nixosModules.extraTailscale` -> `services.extraTailscale`)**: layered on `nixosModules.primitive` and `lib.mkCli`. Adds `<addressBase>.<index>.0/24` subnet defaults, `allowedUsers`/`allowedGroups` sudo rules, automatic unprivileged journal mirroring, system-wide `/etc/ssh/ssh_config` blocks, and the `extra-tailscale` host CLI with Bash, Zsh, and Fish completions.

`lib.mkCli` is exported separately so downstream modules built on `nixosModules.primitive` can also generate their own named management CLI and shell completions without duplicating shell code.

## Modes of connectivity

Any container created through either layer supports all three mechanisms in combination:

1. **Tailscale to host (`exposeToTailscale`)**. Opens selected TCP ports on `tailscale0` (and any configured `extraInterfaces` or `extraMacvlans`) inside the container and forwards connections through a bind-mounted Unix socket (`systemd-socket-proxyd`) to a host loopback port (`127.0.0.1:<hostPort>` by default). Container `nftables` drops those ports on `eth0`.
2. **Host to container or Tailscale (`exposeToHost`, `socks5ProxyPort`, `httpProxyPort`)**. Listens on host `127.0.0.1:<hostPort>` and forwards connections through a bind-mounted Unix socket to a service inside the container (`127.0.0.1:<targetPort>`), to `tailscaled`'s built-in SOCKS5 or HTTP outbound proxy, or to a remote peer IP or MagicDNS name on the extra tailnet.
3. **Host to remote peers at L3 (`exposePeers`)**. Assigns each listed peer a constant IP on the container's `/24` (`<prefix>.16` and up), routes that `/24` into the container, and runs `ts-expose-sync` to keep `nftables` DNAT and masquerade pointed at the peer's current MagicDNS IP.

## Security boundary

- All firewall rules live inside the container (`nftables`); the host firewall is untouched apart from optional outbound NAT on container `ve-<name>` interfaces.
- When `blockPrivateEgress` is true (the default), container `nftables` drops new outbound connections over `eth0` to RFC1918, CGNAT, loopback, link-local, multicast, reserved IPv4 ranges, and all IPv6 on `eth0`. The container reaches the public internet (Tailscale control plane, DERP, DNS, public peers) without reaching the host, LAN, WireGuard mesh, main tailnet, or other containers.
- When a container defines no inbound ports (`exposeToTailscale == []` and `extraAllowed*Ports == []`), `tailscale.shieldsUp` defaults to `true`. When inbound ports are defined, `tailscale.shieldsUp` defaults to `false`, and `nftables` opens only those ports on `tailscale0` and configured extra interfaces.
- Container `reloadIfChanged` defaults to `true`, so `nixos-rebuild switch` reloads containers in place instead of restarting `tailscaled` and tearing down active connections.

## Usage: prebuilt `extra-tailscale`

Import `extra-tailscale.nixosModules.default`:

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
  exposeToTailscale = [
    9000
    {
      tailscalePort = 443;
      hostPort = 8443;
      proxyProtocol = "v1";
    }
  ];

  # Expose a remote peer port and tailscaled's SOCKS5 proxy onto host 127.0.0.1.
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

## Usage: building a custom appliance on the primitive

Downstream NixOS modules that ship their own service and CLI import `extra-tailscale.nixosModules.primitive` instead of `default`:

```nix
{ extra-tailscale, ... }:
{
  imports = [ extra-tailscale.nixosModules.primitive ];

  services.tailscaleContainers.myapp = {
    hostAddress = "10.233.71.1";
    localAddress = "10.233.71.2";
    tailscaleStateDir = "/var/lib/myapp/tailscale";
    tailscaleSocketDir = null; # keep /run/tailscale private to the container
    bridgeHostDir = "/run/myapp-bridge";
    bridgeContainerDir = "/run/myapp-bridge";
    blockPrivateEgress = false;
    extraAllowedTCPPorts = [ 8318 ];
    exposeToHost = [
      {
        hostPort = 8317;
        socketName = "api.sock";
        hostUnitName = "myapp-proxy";
        containerUnitName = "myapp-bridge";
        containerRequires = [ "myapp.service" ];
        containerAfter = [ "myapp.service" ];
      }
    ];
    extraBindMounts."/var/lib/myapp" = {
      hostPath = "/var/lib/myapp";
      isReadOnly = false;
    };
    extraConfig = { pkgs, ... }: {
      # Container-internal services live here.
    };
  };
}
```

To build a custom-named CLI around `services.tailscaleContainers`, call `extra-tailscale.lib.mkCli`:

```nix
cli = extra-tailscale.lib.mkCli {
  inherit pkgs lib;
  commandName = "my-tailscale-ctl";
  containers = [
    {
      logicalName = "myapp";
      container = config.services.tailscaleContainers.myapp;
      allowedUsers = [ "alice" ];
    }
  ];
};
```

`mkCli` returns `{ package, helpers, sudoRules }`.

## CLI (`extra-tailscale`)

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

`eval-tests` checks both `nixosModules.primitive` (including verifying no `extra-tailscale` CLI is installed) and `nixosModules.extraTailscale`, plus assertion failures. `vm-test` boots a NixOS VM with two containers and tests inbound and outbound TCP bridging, port remapping, PROXY protocol v1, `tailscaled` SOCKS5/HTTP proxies, L3 peer DNAT, `/etc/ssh/ssh_config` generation, private egress blocking, unprivileged CLI and journal mirror ACLs, and in-place reload without restarting `tailscaled` or dropping a live TCP stream. `handover-vm-test` boots a VM with legacy standalone iptables and `ts_untrusted` containers, opens live TCP streams on every path, and switches to `services.tailscaleContainers` without restarting containers or `tailscaled`, dropping streams, losing state, or leaving stale firewall tables behind.
