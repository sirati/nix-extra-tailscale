# NixOS primitive module: `services.tailscaleContainers.<name>`.
#
# Provides isolated `systemd-nspawn` containers, each running an independent
# `tailscaled` instance in a private network namespace with:
# - nftables firewall and optional private-egress isolation (host firewall untouched
#   apart from optional outbound NAT on container `ve-<name>` interfaces),
# - declarative bidirectional TCP port bridging over bind-mounted Unix sockets
#   using socket-activated `systemd-socket-proxyd`,
# - optional L3 peer DNAT exposure (`exposePeers` + `ts-expose-sync` MagicDNS
#   tracking + host /24 routing + optional `/etc/ssh/ssh_config` blocks),
# - optional unprivileged container journal mirroring with POSIX ACLs, and
# - in-place container reloads (`reloadIfChanged`) on `nixos-rebuild switch`.
#
# This module installs no host CLI command. Higher-level modules (such as
# `nixosModules.extraTailscale`, `services.cliproxyapi-container`, or custom
# host gateways) import this primitive and add their own services or CLI.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.tailscaleContainers;
  inherit (lib) mkOption types;

  formatHostPort =
    addr: port:
    if lib.hasInfix ":" addr && !(lib.hasPrefix "[" addr) then
      "[${addr}]:${toString port}"
    else
      "${addr}:${toString port}";

  sanitizeId = s: lib.replaceStrings [ "." ":" "[" "]" "/" " " ] [ "_" "_" "" "" "_" "_" ] s;

  subnetPrefixOf =
    addr:
    let
      m = builtins.match "^([0-9]+\\.[0-9]+\\.[0-9]+)\\.1$" addr;
    in
    if m == null then null else builtins.elemAt m 0;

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
          description = ''
            Optional bind address inside the container. When null (default),
            systemd listens on 0.0.0.0 and [::] (BindIPv6Only=ipv6-only) and
            nftables restricts access strictly to tailscale0 and configured
            extra interfaces.
          '';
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
        socketName = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Optional filename inside bridgeHostDir/bridgeContainerDir (defaults to in-<tailscalePort>.sock).";
        };
        hostUnitName = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Optional host systemd socket/service base name (defaults to <unitPrefix>-in-<tailscalePort>).";
        };
        containerUnitName = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Optional container systemd socket/service base name (defaults to <containerUnitPrefix>-in-<tailscalePort>).";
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
          description = ''
            Destination address resolved inside the container. Use "127.0.0.1"
            for a service running inside the container, or a Tailscale peer IP
            or MagicDNS hostname to reach a peer on the extra tailnet.
          '';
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
        socketName = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Optional filename inside bridgeHostDir/bridgeContainerDir (defaults to out-<id>.sock).";
        };
        hostUnitName = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Optional host systemd socket/service base name (defaults to <unitPrefix>-out-<id>).";
        };
        containerUnitName = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Optional container systemd socket/service base name (defaults to <containerUnitPrefix>-out-<id>).";
        };
        containerRequires = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Additional container systemd units required by the container-side bridge service.";
        };
        containerAfter = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Additional container systemd units ordered before the container-side bridge service.";
        };
        waitForSocket = mkOption {
          type = types.bool;
          default = true;
          description = "Wait in ExecStartPre (with lib.mkDefault) for the container's bridge socket file to appear before launching systemd-socket-proxyd.";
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

  bindMountSub = types.submodule {
    options = {
      hostPath = mkOption {
        type = types.str;
        description = "Host path to bind-mount into the container.";
      };
      isReadOnly = mkOption {
        type = types.bool;
        default = true;
        description = "Whether to mount read-only inside the container.";
      };
    };
  };

  normalizeInbound =
    c: entry:
    let
      f =
        if builtins.isInt entry then
          {
            tailscalePort = entry;
            hostPort = entry;
            hostAddress = "127.0.0.1";
            listenAddress = null;
            proxyProtocol = null;
            maxConnections = 4096;
            socketName = null;
            hostUnitName = null;
            containerUnitName = null;
          }
        else
          entry;
      id = toString f.tailscalePort;
    in
    f
    // {
      inherit id;
      effectiveSocketName = if f.socketName != null then f.socketName else "in-${id}.sock";
      effectiveHostUnitName =
        if f.hostUnitName != null then f.hostUnitName else "${c.unitPrefix}-in-${id}";
      effectiveContainerUnitName =
        if f.containerUnitName != null then f.containerUnitName else "${c.containerUnitPrefix}-in-${id}";
    };

  normalizeOutbound =
    c: label: entry:
    let
      f =
        if builtins.isInt entry then
          {
            hostPort = entry;
            hostAddress = "127.0.0.1";
            targetAddress = "127.0.0.1";
            targetPort = entry;
            maxConnections = 4096;
            socketName = null;
            hostUnitName = null;
            containerUnitName = null;
            containerRequires = [ ];
            containerAfter = [ ];
            waitForSocket = true;
          }
        else
          entry;
      id =
        if f.hostAddress == "127.0.0.1" then
          toString f.hostPort
        else
          "${sanitizeId f.hostAddress}-${toString f.hostPort}";
    in
    f
    // {
      inherit id label;
      effectiveSocketName = if f.socketName != null then f.socketName else "out-${id}.sock";
      effectiveHostUnitName =
        if f.hostUnitName != null then f.hostUnitName else "${c.unitPrefix}-out-${id}";
      effectiveContainerUnitName =
        if f.containerUnitName != null then f.containerUnitName else "${c.containerUnitPrefix}-out-${id}";
    };

  containerSub =
    { name, config, ... }:
    let
      c = config;
      prefix = subnetPrefixOf c.hostAddress;
      inboundBridges = map (normalizeInbound c) c.exposeToTailscale;
      outboundBridges =
        (map (normalizeOutbound c null) c.exposeToHost)
        ++ lib.optional (c.socks5ProxyPort != null) (normalizeOutbound c "socks5" c.socks5ProxyPort)
        ++ lib.optional (c.httpProxyPort != null) (normalizeOutbound c "http-proxy" c.httpProxyPort);
      peerMappings = lib.imap0 (
        i: local:
        let
          val = c.exposePeers.${local};
          peer = if builtins.isString val then val else val.peer;
          ssh = if builtins.isString val then { } else val.ssh;
        in
        {
          inherit local peer ssh;
          ip = if prefix != null then "${prefix}.${toString (16 + i)}" else "";
          alias = "${c.peerAliasPrefix}-${local}";
        }
      ) (lib.attrNames c.exposePeers);
    in
    {
      options = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Whether to enable this isolated Tailscale container.";
        };

        name = mkOption {
          type = types.str;
          default = name;
          readOnly = true;
          description = "Attribute key of this container in services.tailscaleContainers.";
        };

        containerName = mkOption {
          type = types.str;
          default = name;
          description = "Name of the systemd-nspawn container (must be <= 11 characters for Linux ve-<name> veth naming).";
        };

        unitPrefix = mkOption {
          type = types.str;
          default = "tailscale-container-${c.containerName}";
          defaultText = lib.literalExpression ''"tailscale-container-<containerName>"'';
          description = "Base prefix for generated host systemd bridge/route unit names.";
        };

        containerUnitPrefix = mkOption {
          type = types.str;
          default = "tsct";
          description = "Base prefix for generated container-side systemd bridge unit names.";
        };

        peerAliasPrefix = mkOption {
          type = types.str;
          default = name;
          description = "Prefix used for exposePeers aliases (<peerAliasPrefix>-<local>).";
        };

        hostAddress = mkOption {
          type = types.str;
          description = "Host-side IPv4 address of the container's private veth link.";
        };

        localAddress = mkOption {
          type = types.str;
          description = "Container-side IPv4 address of the private veth link.";
        };

        enableNat = mkOption {
          type = types.bool;
          default = true;
          description = "Enable host NAT for this container's veth interface (ve-<containerName>).";
        };

        reloadIfChanged = mkOption {
          type = types.bool;
          default = true;
          description = "Reload container@<containerName> in place on `nixos-rebuild switch` instead of restarting it.";
        };

        timeoutStartSec = mkOption {
          type = types.str;
          default = if c.reloadIfChanged then "4min" else "1min";
          defaultText = lib.literalExpression ''if reloadIfChanged then "4min" else "1min"'';
          description = "Start timeout for container@<containerName>.service.";
        };

        tailscaleStateDir = mkOption {
          type = types.nullOr types.str;
          default = "/var/lib/tailscale-containers/${c.containerName}/tailscale";
          defaultText = lib.literalExpression ''"/var/lib/tailscale-containers/<containerName>/tailscale"'';
          description = ''
            Persistent host directory bind-mounted to /var/lib/tailscale inside
            the container (mode 0700 root:root). Set to null to keep Tailscale
            state inside the container's own rootfs instead of bind-mounting.
          '';
        };

        tailscaleSocketDir = mkOption {
          type = types.nullOr types.str;
          default = "/run/tailscale-containers/${c.containerName}/tailscale";
          defaultText = lib.literalExpression ''"/run/tailscale-containers/<containerName>/tailscale"'';
          description = ''
            Host runtime directory bind-mounted to /run/tailscale inside the
            container so host read-only commands can talk to tailscaled.sock
            without entering the container. Set to null to keep /run/tailscale
            private to the container.
          '';
        };

        bridgeHostDir = mkOption {
          type = types.str;
          default = "/run/tailscale-containers/${c.containerName}/bridge";
          defaultText = lib.literalExpression ''"/run/tailscale-containers/<containerName>/bridge"'';
          description = "Host runtime directory holding Unix bridge sockets when exposeToTailscale or exposeToHost is configured.";
        };

        bridgeContainerDir = mkOption {
          type = types.str;
          default = "/run/tailscale-containers-bridge";
          description = "Container mount point for bridgeHostDir when port bridges are configured.";
        };

        extraBindMounts = mkOption {
          type = types.attrsOf bindMountSub;
          default = { };
          description = "Additional bind mounts passed to containers.<containerName>.bindMounts.";
        };

        useHostResolvConf = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Whether to inherit the host's /etc/resolv.conf. Defaults to false
            so containers do not inherit a host Tailscale MagicDNS 100.100.100.100
            resolver that is unreachable inside a private network namespace.
          '';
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
          description = ''
            Block new outbound connections from the container over eth0 to
            RFC1918, CGNAT, loopback, link-local, multicast, reserved IPv4
            ranges, and all IPv6 on eth0.
          '';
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

        logMirror = {
          enable = mkOption {
            type = types.bool;
            default = false;
            description = ''
              Mirror this container's systemd journal into a host directory
              readable via POSIX ACLs by logMirror.allowedUsers and
              logMirror.allowedGroups without sudo or host-wide systemd-journal
              membership. Runs as a separate host service so enabling it never
              restarts the container.
            '';
          };

          serviceName = mkOption {
            type = types.str;
            default = "tailscale-container-log-mirror-${c.containerName}";
            defaultText = lib.literalExpression ''"tailscale-container-log-mirror-<containerName>"'';
            description = "Host systemd service name for the container journal mirror.";
          };

          dir = mkOption {
            type = types.str;
            default = "/var/log/tailscale-containers/${c.containerName}";
            defaultText = lib.literalExpression ''"/var/log/tailscale-containers/<containerName>"'';
            description = "Host directory holding the read-only mirrored container journal files.";
          };

          cursorFile = mkOption {
            type = types.str;
            default = "/var/lib/tailscale-containers/${c.containerName}/.journal-export-cursor";
            defaultText = lib.literalExpression ''"/var/lib/tailscale-containers/<containerName>/.journal-export-cursor"'';
            description = "Host file storing the journalctl export cursor across mirror restarts.";
          };

          allowedUsers = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Host users granted POSIX read ACLs on logMirror.dir.";
          };

          allowedGroups = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Host groups granted POSIX read ACLs on logMirror.dir.";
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
            description = ''
              Optional hostname set for this container and announced to
              Tailscale. When null, keeps the container's default hostname
              (containerName).
            '';
          };

          shieldsUp = mkOption {
            type = types.bool;
            default =
              c.exposeToTailscale == [ ] && c.extraAllowedTCPPorts == [ ] && c.extraAllowedUDPPorts == [ ];
            defaultText = lib.literalExpression "exposeToTailscale == [ ] && extraAllowedTCPPorts == [ ] && extraAllowedUDPPorts == [ ]";
            description = ''
              Whether this container is expected to run with `--shields-up`.
              Automatically defaults to false when inbound ports are configured.
            '';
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
          description = ''
            TCP ports accepted on tailscale0 (and configured extra interfaces)
            inside the container and bridged out to the host over bind-mounted
            Unix sockets.
          '';
        };

        exposeToHost = mkOption {
          type = types.listOf (types.either types.port exposeToHostSub);
          default = [ ];
          description = ''
            TCP ports exposed onto the host (127.0.0.1 by default) and bridged
            into the container over bind-mounted Unix sockets to a container
            service or a remote tailnet peer.
          '';
        };

        socks5ProxyPort = mkOption {
          type = types.nullOr types.port;
          default = null;
          description = "Optional host 127.0.0.1 port exposing tailscaled's built-in SOCKS5 outbound proxy.";
        };

        httpProxyPort = mkOption {
          type = types.nullOr types.port;
          default = null;
          description = "Optional host 127.0.0.1 port exposing tailscaled's built-in HTTP outbound proxy.";
        };

        exposePeers = mkOption {
          type = types.attrsOf (types.either types.str exposePeerSub);
          default = { };
          description = ''
            Remote peers on this container's tailnet exposed to the host as
            constant local IPs on the container's /24 (<prefix>.16 and up) via
            container DNAT and masquerade with MagicDNS tracking.
          '';
        };

        legacyDnatTables = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = ''
            Optional legacy ip-family nftables DNAT table names (for example
            `["ts_untrusted_dnat"]`) atomically deleted inside the same
            `nft -f` transaction when `ts-expose-sync` installs
            `tailscale_container_dnat`, allowing zero-gap migration from older
            standalone modules.
          '';
        };

        sshConfig = {
          enable = mkOption {
            type = types.bool;
            default = false;
            description = "Generate system-wide OpenSSH `Host <peerAliasPrefix>-<peer>` blocks in programs.ssh.extraConfig for exposePeers.";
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
          description = "Additional NixOS module configuration merged into containers.<containerName>.config.";
        };

        # Read-only computed metadata for consumers (CLIs, Home Manager SSH blocks, etc.).
        computed = mkOption {
          type = types.attrs;
          readOnly = true;
          internal = true;
          default = {
            inherit
              inboundBridges
              outboundBridges
              peerMappings
              ;
            subnetPrefix = prefix;
            subnet = if prefix != null then "${prefix}.0/24" else null;
            hasBridges = inboundBridges != [ ] || outboundBridges != [ ];
            allowedInterfaces = lib.unique (
              [ "tailscale0" ] ++ c.extraInterfaces ++ map (iface: "mv-${iface}") c.extraMacvlans
            );
          };
          description = "Computed bridge and peer metadata derived from this container's options.";
        };
      };
    };

  enabledContainers = lib.filter (c: c.enable) (lib.attrValues cfg);
  natContainers = lib.filter (c: c.enableNat) enabledContainers;

  mkWaitForSocket =
    sockPath:
    pkgs.writeShellScript "tailscale-container-wait-sock" ''
      for _ in $(${pkgs.coreutils}/bin/seq 1 300); do
        if [ -S ${lib.escapeShellArg sockPath} ]; then
          exit 0
        fi
        ${pkgs.coreutils}/bin/sleep 0.1
      done
      echo "Bridge socket ${sockPath} did not appear within 30s" >&2
      exit 1
    '';

  mkLogMirrorUnits =
    c:
    let
      cursorDir = builtins.dirOf c.logMirror.cursorFile;
      getter = pkgs.writeShellApplication {
        name = "${c.logMirror.serviceName}-getter";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.gnused
          pkgs.systemd
        ];
        text = ''
          set -euo pipefail
          container=${lib.escapeShellArg c.containerName}
          cursor_file=${lib.escapeShellArg c.logMirror.cursorFile}

          for _ in $(seq 1 30); do
            if journalctl -M "$container" -n 0 >/dev/null 2>&1; then
              break
            fi
            sleep 1
          done

          # Seed the cursor from the last entry before initialLookback when no
          # cursor exists yet. systemd 261+ rejects combining --since= with
          # --cursor-file=.
          if [ ! -s "$cursor_file" ]; then
            cursor="$(
              journalctl -M "$container" --until=${lib.escapeShellArg c.logMirror.initialLookback} -n 1 --show-cursor --no-pager 2>/dev/null \
                | sed -n 's/^-- cursor: //p' \
                | tail -n 1 || true
            )"
            if [ -n "$cursor" ]; then
              printf '%s\n' "$cursor" > "$cursor_file"
            fi
          fi

          args=(-M "$container" -f -o export --cursor-file="$cursor_file")
          if [ ! -s "$cursor_file" ]; then
            args+=(-n all)
          fi
          exec journalctl "''${args[@]}"
        '';
      };
      serviceScript = pkgs.writeShellScript c.logMirror.serviceName ''
        exec ${pkgs.systemd}/lib/systemd/systemd-journal-remote \
          --split-mode=none \
          --compress=yes \
          --max-use=${lib.escapeShellArg c.logMirror.maxUse} \
          --max-file-size=${lib.escapeShellArg c.logMirror.maxFileSize} \
          --max-files=${toString c.logMirror.maxFiles} \
          --output=${lib.escapeShellArg "${c.logMirror.dir}/system.journal"} \
          --getter=${lib.escapeShellArg (lib.getExe getter)}
      '';
    in
    lib.optionalAttrs c.logMirror.enable {
      ${c.logMirror.serviceName} = {
        description = "Unprivileged journal mirror for Tailscale container (${c.containerName})";
        wantedBy = [ "multi-user.target" ];
        after = [
          "container@${c.containerName}.service"
          "systemd-machined.service"
        ];
        bindsTo = [ "container@${c.containerName}.service" ];
        serviceConfig = {
          Type = "simple";
          ExecStart = "${serviceScript}";
          Restart = "always";
          RestartSec = 5;
          KillMode = "mixed";
          TimeoutStopSec = 15;
          # Must remain false so /var/log/journal/<machine-id> -> /tmp/nspawn-root-*
          # symlinks resolve inside journalctl -M <container>.
          PrivateTmp = false;
          ProtectHome = true;
          ProtectSystem = "strict";
          ReadWritePaths = lib.unique [
            c.logMirror.dir
            cursorDir
          ];
        };
      };
    };

  mkHostSockets =
    c:
    let
      inboundSockets = lib.listToAttrs (
        map (
          f:
          lib.nameValuePair f.effectiveHostUnitName {
            description = "Unix socket from Tailscale container (${c.containerName}) tailscale:${toString f.tailscalePort} to host ${formatHostPort f.hostAddress f.hostPort}";
            wantedBy = [ "sockets.target" ];
            before = [ "container@${c.containerName}.service" ];
            listenStreams = [ "${c.bridgeHostDir}/${f.effectiveSocketName}" ];
            socketConfig = {
              SocketMode = "0600";
              Backlog = 4096;
            };
          }
        ) c.computed.inboundBridges
      );
      outboundSockets = lib.listToAttrs (
        map (
          f:
          lib.nameValuePair f.effectiveHostUnitName {
            description = "Host listener ${formatHostPort f.hostAddress f.hostPort} bridged into Tailscale container (${c.containerName})";
            wantedBy = [ "sockets.target" ];
            listenStreams = [ (formatHostPort f.hostAddress f.hostPort) ];
            socketConfig.Backlog = 4096;
          }
        ) c.computed.outboundBridges
      );
    in
    inboundSockets // outboundSockets;

  mkHostServices =
    c:
    let
      inboundServices = lib.listToAttrs (
        map (
          f:
          lib.nameValuePair f.effectiveHostUnitName {
            description = "Host proxy for Tailscale container (${c.containerName}) tailscale:${toString f.tailscalePort} -> ${formatHostPort f.hostAddress f.hostPort}";
            requires = [ "${f.effectiveHostUnitName}.socket" ];
            after = [ "${f.effectiveHostUnitName}.socket" ];
            reloadIfChanged = true;
            serviceConfig = {
              ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=${toString f.maxConnections} ${formatHostPort f.hostAddress f.hostPort}";
              ExecReload = "${pkgs.util-linux}/bin/prlimit --pid $MAINPID --nofile=524288:524288";
              LimitNOFILE = 524288;
              PrivateTmp = true;
              PrivateNetwork = false;
              Restart = "on-failure";
              RestartSec = 2;
            };
          }
        ) c.computed.inboundBridges
      );
      outboundServices = lib.listToAttrs (
        map (
          f:
          let
            sockPath = "${c.bridgeHostDir}/${f.effectiveSocketName}";
          in
          lib.nameValuePair f.effectiveHostUnitName {
            description = "Host proxy ${formatHostPort f.hostAddress f.hostPort} into Tailscale container (${c.containerName})";
            requires = [
              "${f.effectiveHostUnitName}.socket"
              "container@${c.containerName}.service"
            ];
            after = [
              "${f.effectiveHostUnitName}.socket"
              "container@${c.containerName}.service"
            ];
            reloadIfChanged = true;
            serviceConfig = {
              ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=${toString f.maxConnections} ${sockPath}";
              ExecReload = "${pkgs.util-linux}/bin/prlimit --pid $MAINPID --nofile=524288:524288";
              LimitNOFILE = 524288;
              PrivateTmp = true;
              PrivateNetwork = false;
              Restart = "on-failure";
              RestartSec = 2;
            }
            // lib.optionalAttrs f.waitForSocket {
              ExecStartPre = lib.mkDefault "${mkWaitForSocket sockPath}";
            };
          }
        ) c.computed.outboundBridges
      );
      preStartCmds =
        lib.optional (
          c.tailscaleStateDir != null
        ) "${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg c.tailscaleStateDir}"
        ++ lib.optional (
          c.tailscaleSocketDir != null
        ) "${pkgs.coreutils}/bin/install -d -m 0755 ${lib.escapeShellArg c.tailscaleSocketDir}"
        ++ lib.optional c.computed.hasBridges "${pkgs.coreutils}/bin/install -d -m 0755 ${lib.escapeShellArg c.bridgeHostDir}";
      containerUnit = {
        "container@${c.containerName}" =
          lib.optionalAttrs (preStartCmds != [ ]) {
            preStart = lib.concatStringsSep "\n" preStartCmds;
          }
          // lib.optionalAttrs c.reloadIfChanged {
            reloadIfChanged = true;
          };
      };
      routesUnit = lib.optionalAttrs (c.computed.peerMappings != [ ] && c.computed.subnet != null) {
        "${c.unitPrefix}-routes" = {
          description = "Host /24 route for Tailscale container (${c.containerName})";
          wantedBy = [
            "multi-user.target"
            "container@${c.containerName}.service"
          ];
          after = [ "container@${c.containerName}.service" ];
          bindsTo = [ "container@${c.containerName}.service" ];
          partOf = [ "container@${c.containerName}.service" ];
          reloadIfChanged = true;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.iproute2}/bin/ip route replace ${c.computed.subnet} via ${c.localAddress} src ${c.hostAddress}";
            ExecReload = "${pkgs.iproute2}/bin/ip route replace ${c.computed.subnet} via ${c.localAddress} src ${c.hostAddress}";
            ExecStop = "-${pkgs.iproute2}/bin/ip route del ${c.computed.subnet} via ${c.localAddress} src ${c.hostAddress}";
          };
        };
      };
    in
    inboundServices // outboundServices // containerUnit // routesUnit // (mkLogMirrorUnits c);

  mkContainerDef =
    c:
    let
      inboundTcpPorts = lib.unique (
        (map (f: f.tailscalePort) c.computed.inboundBridges) ++ c.extraAllowedTCPPorts
      );
      inboundUdpPorts = lib.unique c.extraAllowedUDPPorts;
      allowedIfacesNft = lib.concatMapStringsSep ", " (i: ''"${i}"'') c.computed.allowedInterfaces;
      mappingsFile = pkgs.writeText "ts-expose-${c.containerName}" (
        lib.concatMapStrings (m: "${m.ip} ${m.peer}\n") c.computed.peerMappings
      );
      localCidr = if lib.hasInfix "/" c.localAddress then c.localAddress else "${c.localAddress}/32";
      hostIp = lib.head (lib.splitString "/" c.hostAddress);
      eth0ReloadScript = pkgs.writeShellScript "network-addresses-eth0-reload" ''
        set -euo pipefail
        ${pkgs.iproute2}/bin/ip link set dev eth0 up
        ${pkgs.iproute2}/bin/ip addr replace ${lib.escapeShellArg localCidr} dev eth0 nodad
        ${pkgs.iproute2}/bin/ip -4 route replace ${lib.escapeShellArg hostIp} proto static dev eth0
        ${pkgs.iproute2}/bin/ip -4 route replace default proto static via ${lib.escapeShellArg hostIp} dev eth0
      '';
      legacyDnatDeleteLines = lib.concatMapStrings (
        t: "add table ip ${t}\ndelete table ip ${t}\n"
      ) c.legacyDnatTables;
      daemonFlags =
        c.tailscale.extraDaemonFlags
        ++ lib.optional (
          c.socks5ProxyPort != null
        ) "--socks5-server=127.0.0.1:${toString c.socks5ProxyPort}"
        ++ lib.optional (
          c.httpProxyPort != null
        ) "--outbound-http-proxy-listen=127.0.0.1:${toString c.httpProxyPort}";
      upFlags =
        (lib.optional c.tailscale.shieldsUp "--shields-up")
        ++ lib.optional (c.tailscale.hostname != null) "--hostname=${c.tailscale.hostname}"
        ++ c.tailscale.extraUpFlags;
    in
    {
      autoStart = true;
      timeoutStartSec = lib.mkDefault c.timeoutStartSec;
      privateNetwork = true;
      hostAddress = c.hostAddress;
      localAddress = c.localAddress;
      interfaces = c.extraInterfaces;
      macvlans = c.extraMacvlans;
      enableTun = true;

      bindMounts =
        c.extraBindMounts
        // lib.optionalAttrs (c.tailscaleStateDir != null) {
          "/var/lib/tailscale" = {
            hostPath = c.tailscaleStateDir;
            isReadOnly = false;
          };
        }
        // lib.optionalAttrs (c.tailscaleSocketDir != null) {
          "/run/tailscale" = {
            hostPath = c.tailscaleSocketDir;
            isReadOnly = false;
          };
        }
        // lib.optionalAttrs c.computed.hasBridges {
          "${c.bridgeContainerDir}" = {
            hostPath = c.bridgeHostDir;
            isReadOnly = false;
          };
        }
        // lib.optionalAttrs (c.tailscale.authKeyFile != null) {
          "/run/tailscale-container-authkey" = {
            hostPath = c.tailscale.authKeyFile;
            isReadOnly = true;
          };
        };

      config =
        { pkgs, lib, ... }:
        {
          imports = [ c.extraConfig ];

          system.stateVersion = lib.mkDefault "25.05";
          networking.hostName = lib.mkIf (c.tailscale.hostname != null) (
            lib.mkOverride 900 c.tailscale.hostname
          );

          networking.useDHCP = lib.mkOverride 900 false;
          networking.useHostResolvConf = lib.mkOverride 900 c.useHostResolvConf;
          services.resolved.enable = lib.mkOverride 900 (!c.useHostResolvConf);
          networking.nameservers = lib.mkIf (!c.useHostResolvConf) (lib.mkOverride 900 c.nameservers);

          # NixOS nixos-containers.nix only declares eth0.ipv4.addresses and
          # leaves the host/default routes to container-init (boot-only).
          # Declaring defaultGateway on eth0 ensures network-addresses-eth0
          # always restores both routes if restarted, and reloading it in place
          # avoids running preStop (`ip addr del`) during nixpkgs reloads.
          networking.defaultGateway = lib.mkOverride 900 {
            address = hostIp;
            interface = "eth0";
          };

          services.tailscale = {
            enable = true;
            openFirewall = false;
            port = c.tailscale.port;
            useRoutingFeatures = c.tailscale.useRoutingFeatures;
            extraDaemonFlags = daemonFlags;
            extraUpFlags = upFlags;
            extraSetFlags = c.tailscale.extraSetFlags;
          }
          // lib.optionalAttrs (c.tailscale.authKeyFile != null) {
            authKeyFile = "/run/tailscale-container-authkey";
          };

          environment.systemPackages = [
            pkgs.tailscale
            pkgs.nftables
            pkgs.jq
          ];

          # All firewall rules live inside the container via nftables.
          # Note: NixOS containers rename systemd-nspawn's `host0` to `eth0`.
          networking.firewall.enable = false;
          networking.nftables.enable = true;
          networking.nftables.tables.tailscale_container = {
            family = "inet";
            content = ''
              chain input {
                type filter hook input priority filter; policy drop;
                ct state invalid drop
                ct state established,related accept
                iifname "lo" accept
                iifname "eth0" ip saddr ${c.hostAddress} icmp type echo-request accept
                ${lib.optionalString (!c.tailscale.shieldsUp) ''
                  iifname { ${allowedIfacesNft} } icmp type echo-request accept
                  iifname { ${allowedIfacesNft} } icmpv6 type { nd-redirect, 139 } drop
                  iifname { ${allowedIfacesNft} } meta l4proto ipv6-icmp accept
                ''}
                ${lib.optionalString c.tailscale.openFirewall "udp dport ${toString c.tailscale.port} accept"}
                ${lib.optionalString (inboundTcpPorts != [ ])
                  "iifname { ${allowedIfacesNft} } tcp dport { ${
                    lib.concatMapStringsSep ", " toString inboundTcpPorts
                  } } ct state new accept"
                }
                ${lib.optionalString (inboundUdpPorts != [ ])
                  "iifname { ${allowedIfacesNft} } udp dport { ${
                    lib.concatMapStringsSep ", " toString inboundUdpPorts
                  } } ct state new accept"
                }
              }
              chain forward {
                type filter hook forward priority filter; policy drop;
                ct state invalid drop
                ct state established,related accept
                ${lib.optionalString (c.computed.peerMappings != [ ])
                  ''iifname "eth0" oifname "tailscale0" ip saddr ${c.hostAddress} ct status dnat ct state new accept''
                }
              }
              chain output {
                type filter hook output priority filter; policy accept;
                ct state established,related accept
                ct state invalid drop
                ${lib.optionalString c.blockPrivateEgress ''
                  # Container may reach the public internet (control plane, DERP,
                  # DNS, public peers), never the host, LAN, WireGuard, main
                  # tailnet, or other containers over eth0.
                  oifname "eth0" ip daddr {
                    10.0.0.0/8,
                    100.64.0.0/10,
                    127.0.0.0/8,
                    169.254.0.0/16,
                    172.16.0.0/12,
                    192.168.0.0/16,
                    224.0.0.0/4,
                    240.0.0.0/4
                  } drop
                  oifname "eth0" meta nfproto ipv6 drop
                ''}
              }
            '';
          };

          networking.nftables.tables.tailscale_container_nat = lib.mkIf (c.computed.peerMappings != [ ]) {
            family = "ip";
            content = ''
              chain postrouting {
                type nat hook postrouting priority srcnat; policy accept;
                oifname "tailscale0" masquerade
              }
            '';
          };

          systemd.sockets =
            (lib.listToAttrs (
              map (
                f:
                lib.nameValuePair f.effectiveContainerUnitName {
                  description = "Tailscale listener on port ${toString f.tailscalePort} bridged to host";
                  wantedBy = [ "sockets.target" ];
                  listenStreams =
                    if f.listenAddress == null then
                      [
                        "0.0.0.0:${toString f.tailscalePort}"
                        "[::]:${toString f.tailscalePort}"
                      ]
                    else
                      [ (formatHostPort f.listenAddress f.tailscalePort) ];
                  socketConfig = {
                    Backlog = 4096;
                  }
                  // lib.optionalAttrs (f.listenAddress == null) {
                    BindIPv6Only = "ipv6-only";
                  };
                }
              ) c.computed.inboundBridges
            ))
            // (lib.listToAttrs (
              map (
                f:
                lib.nameValuePair f.effectiveContainerUnitName {
                  description = "Unix socket bridge into container for ${formatHostPort f.targetAddress f.targetPort}";
                  wantedBy = [ "sockets.target" ];
                  listenStreams = [ "${c.bridgeContainerDir}/${f.effectiveSocketName}" ];
                  socketConfig = {
                    SocketMode = "0660";
                    Backlog = 4096;
                  };
                }
              ) c.computed.outboundBridges
            ));

          systemd.services = {
            network-addresses-eth0 = {
              reloadIfChanged = true;
              serviceConfig.ExecReload = "${eth0ReloadScript}";
            };
          }
          // lib.optionalAttrs (c.tailscaleSocketDir != null) {
            # /run/tailscale is bind-mounted from the host; keep the mount dir on stop.
            tailscaled.serviceConfig.RuntimeDirectoryPreserve = "yes";
          }
          // (lib.listToAttrs (
            map (
              f:
              let
                proxyProtoFlag = lib.optionalString (
                  f.proxyProtocol != null
                ) "--proxy-protocol=${f.proxyProtocol} ";
              in
              lib.nameValuePair f.effectiveContainerUnitName {
                description = "Forward tailscale port ${toString f.tailscalePort} to host bridge socket";
                requires = [ "${f.effectiveContainerUnitName}.socket" ];
                after = [ "${f.effectiveContainerUnitName}.socket" ];
                reloadIfChanged = true;
                serviceConfig = {
                  ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=${toString f.maxConnections} ${proxyProtoFlag}${c.bridgeContainerDir}/${f.effectiveSocketName}";
                  ExecReload = "${pkgs.util-linux}/bin/prlimit --pid $MAINPID --nofile=524288:524288";
                  LimitNOFILE = 524288;
                  Restart = "on-failure";
                  RestartSec = 2;
                };
              }
            ) c.computed.inboundBridges
          ))
          // (lib.listToAttrs (
            map (
              f:
              lib.nameValuePair f.effectiveContainerUnitName {
                description = "Forward host bridge socket to ${formatHostPort f.targetAddress f.targetPort}";
                requires = [ "${f.effectiveContainerUnitName}.socket" ] ++ f.containerRequires;
                after = [ "${f.effectiveContainerUnitName}.socket" ] ++ f.containerAfter;
                reloadIfChanged = true;
                serviceConfig = {
                  ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=${toString f.maxConnections} ${formatHostPort f.targetAddress f.targetPort}";
                  ExecReload = "${pkgs.util-linux}/bin/prlimit --pid $MAINPID --nofile=524288:524288";
                  LimitNOFILE = 524288;
                  Restart = "on-failure";
                  RestartSec = 2;
                };
              }
            ) c.computed.outboundBridges
          ))
          // lib.optionalAttrs (c.computed.peerMappings != [ ]) {
            # systemd-sysctl is skipped in nspawn (/proc/sys is read-only),
            # but /proc/sys/net of a private netns is writable.
            ts-forwarding = {
              wantedBy = [ "multi-user.target" ];
              after = [ "nftables.service" ];
              before = [ "ts-expose-sync.service" ];
              reloadIfChanged = true;
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${pkgs.procps}/bin/sysctl -w net.ipv4.ip_forward=1";
                ExecReload = "${pkgs.procps}/bin/sysctl -w net.ipv4.ip_forward=1";
              };
            };

            # Keep the DNAT table pointed at each peer's current tailnet IP
            # resolved from its Tailscale DNS name (host IP stays constant).
            ts-expose-sync = {
              wantedBy = [ "multi-user.target" ];
              after = [
                "tailscaled.service"
                "nftables.service"
                "ts-forwarding.service"
              ];
              wants = [ "tailscaled.service" ];
              serviceConfig = {
                Restart = "always";
                RestartSec = 5;
                ExecStart = lib.getExe (
                  pkgs.writeShellApplication {
                    name = "ts-expose-sync";
                    runtimeInputs = [
                      pkgs.coreutils
                      pkgs.jq
                      pkgs.nftables
                      pkgs.tailscale
                    ];
                    text = ''
                      resolve_peer() {
                        local peer="$1" tip=""
                        if [[ "$peer" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                          printf '%s\n' "$peer"
                          return 0
                        fi
                        tip=$(tailscale ip -4 "$peer" 2>/dev/null | head -n1 || true)
                        if [[ "$tip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                          printf '%s\n' "$tip"
                          return 0
                        fi
                        tip=$(tailscale status --json 2>/dev/null | jq -r --arg p "''${peer%.}" '
                          .Peer // {} | to_entries[].value
                          | select(((.DNSName // "" | rtrimstr(".")) | ascii_downcase) == ($p | ascii_downcase)
                                or ((.HostName // "") | ascii_downcase) == ($p | ascii_downcase))
                          | (.TailscaleIPs // [])[]
                          | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$"))
                        ' | head -n1 || true)
                        if [[ "$tip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                          printf '%s\n' "$tip"
                          return 0
                        fi
                        return 1
                      }

                      applied="-"
                      while true; do
                        rules=""
                        while IFS=' ' read -r ip peer || [ -n "$ip" ]; do
                          [ -n "$ip" ] || continue
                          if ! tip=$(resolve_peer "$peer"); then
                            echo "peer $peer not resolvable yet" >&2
                            continue
                          fi
                          rules="$rules
                      iifname \"eth0\" ip daddr $ip dnat to $tip"
                        done < ${mappingsFile}
                        if [ "$rules" != "$applied" ]; then
                          nft -f - <<EOF
                      ${legacyDnatDeleteLines}add table ip tailscale_container_dnat
                      delete table ip tailscale_container_dnat
                      table ip tailscale_container_dnat {
                        chain prerouting {
                          type nat hook prerouting priority dstnat; policy accept;
                          $rules
                        }
                      }
                      EOF
                          applied="$rules"
                          echo "applied:$rules"
                        fi
                        sleep 20
                      done
                    '';
                  }
                );
              };
            };
          };
        };
    };

  ensureParentTmpfiles =
    mode: dir:
    let
      parent = builtins.dirOf dir;
      skip = [
        "/"
        "/var"
        "/var/lib"
        "/var/log"
        "/run"
        "/etc"
        "/tmp"
      ];
    in
    lib.optional (!(lib.elem parent skip)) "d ${parent} ${mode} root root -";

  mkTmpfiles =
    c:
    let
      logDirACLs = lib.concatStringsSep "," (
        (map (u: "u:${u}:r-x,d:u:${u}:r-X") c.logMirror.allowedUsers)
        ++ (map (g: "g:${g}:r-x,d:g:${g}:r-X") c.logMirror.allowedGroups)
      );
      logFileACLs = lib.concatStringsSep "," (
        (map (u: "u:${u}:r-X") c.logMirror.allowedUsers)
        ++ (map (g: "g:${g}:r-X") c.logMirror.allowedGroups)
      );
      cursorDir = builtins.dirOf c.logMirror.cursorFile;
    in
    lib.optionals (c.tailscaleStateDir != null) (
      (ensureParentTmpfiles "0700" c.tailscaleStateDir) ++ [ "d ${c.tailscaleStateDir} 0700 root root -" ]
    )
    ++ lib.optionals (c.tailscaleSocketDir != null) (
      (ensureParentTmpfiles "0755" c.tailscaleSocketDir)
      ++ [ "d ${c.tailscaleSocketDir} 0755 root root -" ]
    )
    ++ lib.optionals c.computed.hasBridges (
      (ensureParentTmpfiles "0755" c.bridgeHostDir) ++ [ "d ${c.bridgeHostDir} 0755 root root -" ]
    )
    ++ lib.optionals c.logMirror.enable (
      (ensureParentTmpfiles "0700" cursorDir)
      ++ [ "d ${cursorDir} 0700 root root -" ]
      ++ (ensureParentTmpfiles "0755" c.logMirror.dir)
      ++ [ "d ${c.logMirror.dir} 0750 root root -" ]
      ++ lib.optionals (logDirACLs != "") [
        "a+ ${c.logMirror.dir} - - - - ${logDirACLs}"
        "A+ ${c.logMirror.dir} - - - - ${logFileACLs}"
      ]
    );

  sshConfigText = lib.concatStringsSep "\n" (
    lib.concatMap (
      c:
      lib.optionals c.sshConfig.enable (
        map (
          m:
          lib.concatStringsSep "\n" (
            [
              "Host ${m.alias}"
              "  HostName ${m.ip}"
            ]
            ++ lib.mapAttrsToList (k: v: "  ${k} ${v}") m.ssh
          )
        ) c.computed.peerMappings
      )
    ) enabledContainers
  );

  allOutboundEndpoints = lib.concatMap (
    c: map (f: "${f.hostAddress}:${toString f.hostPort}") c.computed.outboundBridges
  ) enabledContainers;
  allTailscaleStateDirs = lib.filter (d: d != null) (map (c: c.tailscaleStateDir) enabledContainers);
  allTailscaleSocketDirs = lib.filter (d: d != null) (
    map (c: c.tailscaleSocketDir) enabledContainers
  );
in
{
  options.services.tailscaleContainers = mkOption {
    type = types.attrsOf (types.submodule containerSub);
    default = { };
    description = ''
      Low-level primitive for isolated systemd-nspawn containers running
      independent Tailscale daemons with optional Unix-socket TCP port bridges,
      L3 peer DNAT, and journal mirroring. Does not install any host CLI.
    '';
  };

  config = lib.mkIf (enabledContainers != [ ]) {
    assertions =
      let
        containerNames = map (c: c.containerName) enabledContainers;
        hostAddrs = map (c: c.hostAddress) enabledContainers;
        localAddrs = map (c: c.localAddress) enabledContainers;
      in
      [
        {
          assertion = lib.length containerNames == lib.length (lib.unique containerNames);
          message = "services.tailscaleContainers: every enabled container must have a unique containerName.";
        }
        {
          assertion = lib.length hostAddrs == lib.length (lib.unique hostAddrs);
          message = "services.tailscaleContainers: every enabled container must have a unique hostAddress.";
        }
        {
          assertion = lib.length localAddrs == lib.length (lib.unique localAddrs);
          message = "services.tailscaleContainers: every enabled container must have a unique localAddress.";
        }
        {
          assertion = lib.length allTailscaleStateDirs == lib.length (lib.unique allTailscaleStateDirs);
          message = "services.tailscaleContainers: every enabled container with tailscaleStateDir != null must use a unique directory.";
        }
        {
          assertion = lib.length allTailscaleSocketDirs == lib.length (lib.unique allTailscaleSocketDirs);
          message = "services.tailscaleContainers: every enabled container with tailscaleSocketDir != null must use a unique directory.";
        }
        {
          assertion = lib.length allOutboundEndpoints == lib.length (lib.unique allOutboundEndpoints);
          message = "services.tailscaleContainers: duplicate host listen address:port across exposeToHost / socks5ProxyPort / httpProxyPort.";
        }
      ]
      ++ lib.concatMap (
        c:
        let
          inboundPorts = map (f: f.tailscalePort) c.computed.inboundBridges;
        in
        [
          {
            assertion = builtins.stringLength c.containerName <= 11;
            message = "services.tailscaleContainers.${c.name}: containerName '${c.containerName}' must be <= 11 characters for Linux veth naming.";
          }
          {
            assertion = builtins.match "^[a-zA-Z0-9][a-zA-Z0-9_-]*$" c.containerName != null;
            message = "services.tailscaleContainers.${c.name}: containerName '${c.containerName}' must match ^[a-zA-Z0-9][a-zA-Z0-9_-]*$.";
          }
          {
            assertion = c.hostAddress != c.localAddress;
            message = "services.tailscaleContainers.${c.name}: hostAddress and localAddress must be distinct.";
          }
          {
            assertion = lib.length inboundPorts == lib.length (lib.unique inboundPorts);
            message = "services.tailscaleContainers.${c.name}: duplicate tailscalePort in exposeToTailscale.";
          }
          {
            assertion =
              !(
                c.tailscale.shieldsUp
                && (
                  c.computed.inboundBridges != [ ] || c.extraAllowedTCPPorts != [ ] || c.extraAllowedUDPPorts != [ ]
                )
              );
            message = "services.tailscaleContainers.${c.name}: tailscale.shieldsUp cannot be true when exposeToTailscale or extraAllowed*Ports is non-empty.";
          }
          {
            assertion = lib.length c.computed.peerMappings <= 238;
            message = "services.tailscaleContainers.${c.name}: at most 238 exposePeers entries fit in a /24.";
          }
          {
            assertion =
              c.computed.peerMappings == [ ]
              || (c.computed.subnetPrefix != null && c.localAddress == "${c.computed.subnetPrefix}.2");
            message = "services.tailscaleContainers.${c.name}: when exposePeers is set, hostAddress and localAddress must be <a.b.c>.1 and <a.b.c>.2.";
          }
          {
            assertion = builtins.all (
              t: builtins.match "^[a-zA-Z_][a-zA-Z0-9_-]*$" t != null
            ) c.legacyDnatTables;
            message = "services.tailscaleContainers.${c.name}: legacyDnatTables entries must be valid nftables table names.";
          }
        ]
      ) enabledContainers;

    programs.ssh.extraConfig = lib.mkIf (sshConfigText != "") sshConfigText;

    networking.nat = lib.mkIf (natContainers != [ ]) {
      enable = lib.mkDefault true;
      internalInterfaces = map (c: "ve-${c.containerName}") natContainers;
    };

    systemd.tmpfiles.rules = lib.unique (lib.concatMap mkTmpfiles enabledContainers);

    systemd.sockets = lib.mkMerge (map mkHostSockets enabledContainers);
    systemd.services = lib.mkMerge (map mkHostServices enabledContainers);

    containers = lib.listToAttrs (
      map (c: lib.nameValuePair c.containerName (mkContainerDef c)) enabledContainers
    );
  };
}
