# Prebuilt `services.extraTailscale` NixOS module layered on top of
# `nixosModules.primitive` (`services.tailscaleContainers`).
#
# Adds:
# - `<addressBase>.<index>.0/24` subnet allocation (default `10.234`),
# - `allowedUsers` / `allowedGroups` with scoped NOPASSWD Tailscale control and
#   automatic unprivileged `logMirror`,
# - system-wide `/etc/ssh/ssh_config` blocks enabled by default for `exposePeers`,
# - the prebuilt `extra-tailscale` host CLI with Bash, Zsh, and Fish completions.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.extraTailscale;
  inherit (lib) mkOption types;

  mkCli = import ./cli.nix;

  exposeToTailscaleSub = types.submodule (
    { config, ... }:
    {
      options = {
        tailscalePort = mkOption {
          type = types.port;
          description = "TCP port listening inside the container on tailscale0 (and any configured extraInterfaces/extraMacvlans).";
        };
        hostPort = mkOption {
          type = types.port;
          default = config.tailscalePort;
          defaultText = lib.literalExpression "tailscalePort";
          description = "Destination TCP port on the host.";
        };
        hostAddress = mkOption {
          type = types.str;
          default = "127.0.0.1";
          description = "Destination address on the host (defaults to loopback 127.0.0.1).";
        };
        listenAddress = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Optional bind address inside the container; null binds 0.0.0.0 and [::] (ipv6-only), firewalled strictly to tailscale0 and extra interfaces.";
        };
        proxyProtocol = mkOption {
          type = types.nullOr (types.enum [ "v1" ]);
          default = null;
          description = "Optional PROXY protocol header injected by the container-side systemd-socket-proxyd so the host service can see the peer IP.";
        };
        maxConnections = mkOption {
          type = types.ints.positive;
          default = 4096;
          description = "Maximum concurrent connections passed to systemd-socket-proxyd.";
        };
      };
    }
  );

  exposeToHostSub = types.submodule (
    { config, ... }:
    {
      options = {
        hostPort = mkOption {
          type = types.port;
          description = "TCP port listening on the host.";
        };
        hostAddress = mkOption {
          type = types.str;
          default = "127.0.0.1";
          description = "Host address to bind (defaults to loopback 127.0.0.1).";
        };
        targetAddress = mkOption {
          type = types.str;
          default = "127.0.0.1";
          description = "Destination address resolved inside the container (127.0.0.1 for a local service, or a Tailscale peer IP or MagicDNS name).";
        };
        targetPort = mkOption {
          type = types.port;
          default = config.hostPort;
          defaultText = lib.literalExpression "hostPort";
          description = "Destination TCP port on targetAddress inside the container or tailnet.";
        };
        maxConnections = mkOption {
          type = types.ints.positive;
          default = 4096;
          description = "Maximum concurrent connections passed to systemd-socket-proxyd.";
        };
      };
    }
  );

  exposePeerSub = types.submodule {
    options = {
      peer = mkOption {
        type = types.str;
        description = "Peer's Tailscale MagicDNS name (FQDN or short name) or Tailscale IPv4 address.";
      };
      ssh = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = "Extra OpenSSH options for the generated Host block (e.g. User, IdentityFile, IdentitiesOnly).";
      };
    };
  };

  containerSub =
    { name, config, ... }:
    let
      c = config;
      effectiveIndex = if c.index != null then c.index else 1;
      subnetPrefix = "${cfg.addressBase}.${toString effectiveIndex}";
    in
    {
      options = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Whether to enable this extra-tailscale container.";
        };

        name = mkOption {
          type = types.str;
          default = name;
          readOnly = true;
          description = "Logical name of this container (the attrset key).";
        };

        containerName = mkOption {
          type = types.str;
          default = name;
          description = "Name of the systemd-nspawn container (must be <= 11 characters for Linux ve-<name> veth naming).";
        };

        index = mkOption {
          type = types.nullOr (types.ints.between 1 254);
          default = null;
          description = ''
            Optional unique number (1..254) selecting the container's /24 subnet
            `<addressBase>.<index>.0/24`: `.1` host, `.2` container, `.16` and
            up for `exposePeers`. Defaults to 1 when omitted; set distinct
            values (or distinct hostAddress/localAddress) when running multiple
            containers.
          '';
        };

        hostAddress = mkOption {
          type = types.str;
          default = "${subnetPrefix}.1";
          defaultText = lib.literalExpression ''"<addressBase>.<index>.1"'';
          description = "Host-side IPv4 address of the container's private veth link.";
        };

        localAddress = mkOption {
          type = types.str;
          default = "${subnetPrefix}.2";
          defaultText = lib.literalExpression ''"<addressBase>.<index>.2"'';
          description = "Container-side IPv4 address of the private veth link.";
        };

        enableNat = mkOption {
          type = types.bool;
          default = cfg.enableNat;
          defaultText = lib.literalExpression "config.services.extraTailscale.enableNat";
          description = "Enable host NAT for this container's veth interface.";
        };

        reloadIfChanged = mkOption {
          type = types.bool;
          default = true;
          description = "Reload the container in place on `nixos-rebuild switch` instead of restarting it.";
        };

        timeoutStartSec = mkOption {
          type = types.str;
          default = if c.reloadIfChanged then "4min" else "1min";
          defaultText = lib.literalExpression ''if reloadIfChanged then "4min" else "1min"'';
          description = "Start timeout for container@<containerName>.service.";
        };

        stateDir = mkOption {
          type = types.str;
          default = "/var/lib/extra-tailscale/${c.containerName}";
          defaultText = lib.literalExpression ''"/var/lib/extra-tailscale/<containerName>"'';
          description = "Persistent host directory for this container's state (root-only).";
        };

        tailscaleStateDir = mkOption {
          type = types.nullOr types.str;
          default = "${c.stateDir}/tailscale";
          defaultText = lib.literalExpression ''"<stateDir>/tailscale"'';
          description = "Persistent host directory bind-mounted to /var/lib/tailscale inside the container (or null to keep state inside the container rootfs).";
        };

        useHostResolvConf = mkOption {
          type = types.bool;
          default = false;
          description = "Whether to inherit the host's /etc/resolv.conf.";
        };

        nameservers = mkOption {
          type = types.listOf types.str;
          default = [
            "1.1.1.1"
            "9.9.9.9"
          ];
          description = "Fallback DNS resolvers configured inside the container when useHostResolvConf is false.";
        };

        blockPrivateEgress = mkOption {
          type = types.bool;
          default = true;
          description = "Block new outbound connections from the container over eth0 to RFC1918, CGNAT, loopback, link-local, multicast, reserved IPv4 ranges, and all IPv6 on eth0.";
        };

        extraInterfaces = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Additional host network interfaces passed into the container alongside tailscale0.";
        };

        extraMacvlans = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Additional host macvlan interfaces passed into the container (named mv-<iface> inside).";
        };

        allowedUsers = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Host users permitted to run Tailscale control subcommands for this container without full sudo, and read its mirrored logs.";
        };

        allowedGroups = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Host groups permitted to run Tailscale control subcommands for this container without full sudo, and read its mirrored logs.";
        };

        logMirror = {
          enable = mkOption {
            type = types.bool;
            default = c.allowedUsers != [ ] || c.allowedGroups != [ ];
            defaultText = lib.literalExpression "allowedUsers != [ ] || allowedGroups != [ ]";
            description = "Mirror this container's systemd journal into a host directory readable via POSIX ACLs by allowedUsers and allowedGroups.";
          };

          dir = mkOption {
            type = types.str;
            default = "/var/log/extra-tailscale/${c.containerName}";
            defaultText = lib.literalExpression ''"/var/log/extra-tailscale/<containerName>"'';
            description = "Host directory holding the read-only mirrored container journal files.";
          };

          maxUse = mkOption {
            type = types.str;
            default = "256M";
            description = "Maximum disk space used by the mirrored container journal.";
          };

          maxFileSize = mkOption {
            type = types.str;
            default = "32M";
            description = "Maximum size of each individual mirrored journal file before rotation.";
          };

          maxFiles = mkOption {
            type = types.ints.positive;
            default = 16;
            description = "Maximum number of rotated mirrored journal files to keep.";
          };

          initialLookback = mkOption {
            type = types.str;
            default = "7 days ago";
            description = "Initial lookback window when seeding a fresh mirror with no saved cursor.";
          };
        };

        tailscale = {
          hostname = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Optional hostname set for this container and announced to Tailscale. When null, keeps the container's default hostname (containerName).";
          };

          shieldsUp = mkOption {
            type = types.bool;
            default =
              c.exposeToTailscale == [ ] && c.extraAllowedTCPPorts == [ ] && c.extraAllowedUDPPorts == [ ];
            defaultText = lib.literalExpression "exposeToTailscale == [ ] && extraAllowedTCPPorts == [ ] && extraAllowedUDPPorts == [ ]";
            description = "Pass `--shields-up` in `extra-tailscale <name> up`. Automatically defaults to false when inbound ports are configured.";
          };

          openFirewall = mkOption {
            type = types.bool;
            default = true;
            description = "Allow direct WireGuard UDP traffic on tailscale.port in the container's nftables input chain.";
          };

          port = mkOption {
            type = types.port;
            default = 41641;
            description = "WireGuard UDP port used by tailscaled inside the container.";
          };

          useRoutingFeatures = mkOption {
            type = types.enum [
              "none"
              "client"
              "server"
              "both"
            ];
            default = "none";
            description = "Passed to services.tailscale.useRoutingFeatures inside the container.";
          };

          authKeyFile = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Optional host string path to a Tailscale auth key file (never copied to the Nix store), bind-mounted read-only into the container.";
          };

          extraUpFlags = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Extra flags passed to `tailscale up`.";
          };

          extraSetFlags = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Extra flags passed to NixOS `services.tailscale.extraSetFlags` inside the container.";
          };

          extraDaemonFlags = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Extra flags passed to `tailscaled` inside the container.";
          };
        };

        exposeToTailscale = mkOption {
          type = types.listOf (types.either types.port exposeToTailscaleSub);
          default = [ ];
          description = "TCP ports accepted on tailscale0 (and extra interfaces) and bridged out to the host over bind-mounted Unix sockets.";
        };

        exposeToHost = mkOption {
          type = types.listOf (types.either types.port exposeToHostSub);
          default = [ ];
          description = "TCP ports exposed onto host 127.0.0.1 and bridged into the container over bind-mounted Unix sockets.";
        };

        socks5ProxyPort = mkOption {
          type = types.nullOr types.port;
          default = null;
          description = "Optional port on host 127.0.0.1 exposing tailscaled's built-in SOCKS5 outbound proxy.";
        };

        httpProxyPort = mkOption {
          type = types.nullOr types.port;
          default = null;
          description = "Optional port on host 127.0.0.1 exposing tailscaled's built-in HTTP outbound proxy.";
        };

        exposePeers = mkOption {
          type = types.attrsOf (types.either types.str exposePeerSub);
          default = { };
          description = "Remote peers on this container's tailnet exposed to the host as constant local IPs on the container's /24 (<addressBase>.<index>.16 and up).";
        };

        sshConfig = {
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "Generate system-wide OpenSSH `Host <name>-<peer>` blocks in programs.ssh.extraConfig for exposePeers.";
          };
        };

        extraAllowedTCPPorts = mkOption {
          type = types.listOf types.port;
          default = [ ];
          description = "Additional TCP ports opened on tailscale0 (and extra interfaces) inside the container for services added via extraConfig.";
        };

        extraAllowedUDPPorts = mkOption {
          type = types.listOf types.port;
          default = [ ];
          description = "Additional UDP ports opened on tailscale0 (and extra interfaces) inside the container for services added via extraConfig.";
        };

        extraConfig = mkOption {
          type = types.deferredModule;
          default = { };
          description = "Additional NixOS module configuration merged into the container's `config`.";
        };
      };
    };

  enabledContainers = lib.filter (c: c.enable) (lib.attrValues cfg.containers);

  cli = mkCli {
    inherit pkgs lib;
    commandName = "extra-tailscale";
    containers = map (c: {
      logicalName = c.name;
      container = config.services.tailscaleContainers.${c.containerName};
      inherit (c) allowedUsers allowedGroups;
    }) enabledContainers;
  };
in
{
  imports = [ ./primitive.nix ];

  options.services.extraTailscale = {
    addressBase = mkOption {
      type = types.str;
      default = "10.234";
      description = "First two octets of the default container /24 subnets (<addressBase>.<index>.0/24).";
    };

    enableNat = mkOption {
      type = types.bool;
      default = true;
      description = "Default value for each container's enableNat option.";
    };

    cli.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Whether to install the `extra-tailscale` host CLI and shell completions.";
    };

    containers = mkOption {
      type = types.attrsOf (types.submodule containerSub);
      default = { };
      description = "Isolated systemd-nspawn containers built on services.tailscaleContainers, managed by the `extra-tailscale` CLI.";
    };
  };

  config = lib.mkIf (enabledContainers != [ ]) {
    services.tailscaleContainers = lib.listToAttrs (
      map (
        c:
        lib.nameValuePair c.containerName {
          enable = true;
          containerName = c.containerName;
          unitPrefix = "extra-tailscale-${c.containerName}";
          containerUnitPrefix = "et";
          peerAliasPrefix = c.name;
          inherit (c)
            hostAddress
            localAddress
            enableNat
            reloadIfChanged
            timeoutStartSec
            tailscaleStateDir
            useHostResolvConf
            nameservers
            blockPrivateEgress
            extraInterfaces
            extraMacvlans
            tailscale
            exposeToTailscale
            exposeToHost
            socks5ProxyPort
            httpProxyPort
            exposePeers
            sshConfig
            extraAllowedTCPPorts
            extraAllowedUDPPorts
            extraConfig
            ;
          tailscaleSocketDir = "/run/extra-tailscale/${c.containerName}/tailscale";
          bridgeHostDir = "/run/extra-tailscale/${c.containerName}/bridge";
          bridgeContainerDir = "/run/extra-tailscale-bridge";
          logMirror = {
            inherit (c.logMirror)
              enable
              dir
              maxUse
              maxFileSize
              maxFiles
              initialLookback
              ;
            serviceName = "extra-tailscale-log-mirror-${c.containerName}";
            cursorFile = "${c.stateDir}/.journal-export-cursor";
            inherit (c) allowedUsers allowedGroups;
          };
        }
      ) enabledContainers
    );

    environment.systemPackages = lib.mkIf cfg.cli.enable [ cli.package ];
    programs.bash.completion.enable = lib.mkIf cfg.cli.enable (lib.mkDefault true);
    security.sudo.extraRules = lib.mkIf (cfg.cli.enable && cli.sudoRules != [ ]) cli.sudoRules;
  };
}
