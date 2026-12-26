# NixOS module: isolated systemd-nspawn containers, each running an independent
# Tailscale daemon with declarative bidirectional TCP port bridging over
# bind-mounted Unix sockets and optional L3 peer DNAT exposure.
#
# Security & network boundary:
# - Each container runs in a private network namespace with its own `tailscaled`
#   and `tailscale0` device, completely separate from the host's tailnet and
#   WireGuard mesh.
# - All container firewall rules live inside the container (nftables); the host
#   firewall is left untouched except for optional outbound NAT on container
#   veth interfaces.
# - By default (`blockPrivateEgress = true`), container `nftables` drops new
#   outbound connections on `eth0` to RFC1918, CGNAT, loopback, link-local,
#   multicast, reserved IPv4 ranges, and all IPv6 on `eth0`. The container can
#   reach the public internet (Tailscale control plane, DERP, DNS, direct peers)
#   but cannot initiate connections to the host, LAN, WireGuard, main tailnet,
#   or other containers.
# - Ports passed across the container boundary use socket-activated
#   `systemd-socket-proxyd` pairs over bind-mounted Unix sockets:
#     * `exposeToTailscale`: container `tailscale0:<port>` -> Unix socket ->
#       host `127.0.0.1:<hostPort>` (firewall opens those ports only on
#       `tailscale0` and configured extra interfaces, never on `eth0`).
#     * `exposeToHost`: host `127.0.0.1:<hostPort>` -> Unix socket -> container
#       `<targetAddress>:<targetPort>` (container-local service, Tailscale
#       SOCKS5/HTTP proxy, or a remote peer on the extra tailnet).
#     * `exposePeers`: L3 DNAT + masquerade giving selected remote tailnet peers
#       constant host-routed IPs (`<addressBase>.<index>.16+`) with MagicDNS
#       tracking and optional OpenSSH `Host` blocks.
# - By default, containers without inbound ports (`exposeToTailscale == []`)
#   pass `--shields-up` to `tailscale up` and drop all inbound tailnet traffic.
# - By default (`reloadIfChanged = true`), `nixos-rebuild switch` reloads each
#   container in place instead of restarting it, keeping `tailscaled` and live
#   socket bridges up.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.extraTailscale;
  hostName = config.networking.hostName;
  inherit (lib) mkOption types;

  formatHostPort =
    addr: port:
    if lib.hasInfix ":" addr && !(lib.hasPrefix "[" addr) then
      "[${addr}]:${toString port}"
    else
      "${addr}:${toString port}";

  sanitizeId = s: lib.replaceStrings [ "." ":" "[" "]" "/" " " ] [ "_" "_" "" "" "_" "_" ] s;

  bridgeContainerDir = "/run/extra-tailscale-bridge";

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
            systemd listens dual-stack on the port and nftables restricts access
            strictly to tailscale0 and configured extra interfaces.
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
          description = "Enable host NAT for this container's veth interface so it can reach the internet and Tailscale.";
        };

        reloadIfChanged = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Reload the container in place on `nixos-rebuild switch` instead of
            restarting it, keeping `tailscaled` and live socket bridges active.
          '';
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
          type = types.str;
          default = "${c.stateDir}/tailscale";
          defaultText = lib.literalExpression ''"<stateDir>/tailscale"'';
          description = "Persistent host directory bind-mounted to /var/lib/tailscale inside the container.";
        };

        useHostResolvConf = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Whether to inherit the host's /etc/resolv.conf. Defaults to false
            because a host running Tailscale MagicDNS points resolv.conf at
            100.100.100.100, which a private network namespace cannot reach
            before its own tailscaled connects.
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
            private/CGNAT/loopback/link-local/multicast/reserved IPv4 ranges
            and all IPv6 on eth0. Allows public internet access (Tailscale
            control plane, DERP, DNS, public peers) while preventing the
            container from initiating connections to the host, LAN, WireGuard,
            main tailnet, or other containers.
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

        allowedUsers = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Host users permitted to run Tailscale control subcommands (up/down/logout/netcheck/ping) for this container without full sudo, and read its mirrored logs.";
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
            description = ''
              Mirror this container's systemd journal into a host directory
              readable via POSIX ACLs by allowedUsers and allowedGroups without
              sudo or host-wide systemd-journal membership. Runs as a separate
              host unit so enabling it never restarts the container.
            '';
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
            description = "Initial journalctl --since lookback when seeding a fresh mirror with no saved cursor.";
          };
        };

        tailscale = {
          hostname = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Tailnet hostname announced by this container. When null, inherits the host's networking.hostName.";
          };

          shieldsUp = mkOption {
            type = types.bool;
            default =
              c.exposeToTailscale == [ ] && c.extraAllowedTCPPorts == [ ] && c.extraAllowedUDPPorts == [ ];
            defaultText = lib.literalExpression "exposeToTailscale == [ ] && extraAllowedTCPPorts == [ ] && extraAllowedUDPPorts == [ ]";
            description = ''
              Pass `--shields-up` in `extra-tailscale <name> up` so tailscaled
              rejects all incoming connections from its tailnet. Automatically
              defaults to false when inbound ports are configured.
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
            description = "Optional host path to a Tailscale auth key file (string path, never copied to the Nix store), bind-mounted read-only into the container for unattended login.";
          };

          extraUpFlags = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Extra flags passed to `tailscale up` (both by `extra-tailscale <name> up` and NixOS `services.tailscale.extraUpFlags`).";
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
          example = [
            9000
            {
              tailscalePort = 443;
              hostPort = 8443;
            }
          ];
          description = ''
            TCP ports accepted on the container's `tailscale0` (and configured
            extra interfaces) and bridged out of the container to the host over
            bind-mounted Unix sockets. Each entry is either a port number
            (forwarding `tailscale0:<port>` to host `127.0.0.1:<port>`) or an
            attribute set `{ tailscalePort, hostPort ?, hostAddress ?, listenAddress ?, proxyProtocol ?, maxConnections ? }`.
          '';
        };

        exposeToHost = mkOption {
          type = types.listOf (types.either types.port exposeToHostSub);
          default = [ ];
          example = [
            8080
            {
              hostPort = 15432;
              targetAddress = "db.tail12345.ts.net";
              targetPort = 5432;
            }
          ];
          description = ''
            TCP ports exposed onto the host (`127.0.0.1:<hostPort>` by default)
            and bridged into the container over bind-mounted Unix sockets to a
            container-local service or a remote peer on the extra tailnet. Each
            entry is either a port number (forwarding host `127.0.0.1:<port>` to
            container `127.0.0.1:<port>`) or an attribute set `{ hostPort, hostAddress ?, targetAddress ?, targetPort ?, maxConnections ? }`.
          '';
        };

        socks5ProxyPort = mkOption {
          type = types.nullOr types.port;
          default = null;
          description = ''
            Optional port on host `127.0.0.1` exposing tailscaled's built-in
            SOCKS5 outbound proxy (`--socks5-server=127.0.0.1:<port>`) through
            the container's Tailscale network.
          '';
        };

        httpProxyPort = mkOption {
          type = types.nullOr types.port;
          default = null;
          description = ''
            Optional port on host `127.0.0.1` exposing tailscaled's built-in
            HTTP outbound proxy (`--outbound-http-proxy-listen=127.0.0.1:<port>`)
            through the container's Tailscale network.
          '';
        };

        exposePeers = mkOption {
          type = types.attrsOf (types.either types.str exposePeerSub);
          default = { };
          example = {
            nas = "nas.tail12345.ts.net";
            spider = {
              peer = "spider.bream-herring.ts.net";
              ssh = {
                IdentityFile = "~/.ssh/keys/server-login.pub";
                IdentitiesOnly = "yes";
              };
            };
          };
          description = ''
            Remote peers on this container's tailnet exposed to the host as
            constant local IPs on the container's /24 (`<addressBase>.<index>.16`
            and up) via container DNAT and masquerade. `ts-expose-sync` tracks
            MagicDNS IP changes every 20 seconds.
          '';
        };

        sshConfig = {
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "Generate system-wide OpenSSH `Host <name>-<peer>` blocks in programs.ssh.extraConfig for every entry in exposePeers.";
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

  normalizeInbound =
    entry:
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
          }
        else
          entry;
    in
    f
    // {
      id = toString f.tailscalePort;
    };

  normalizeOutbound =
    label: entry:
    let
      f =
        if builtins.isInt entry then
          {
            hostPort = entry;
            hostAddress = "127.0.0.1";
            targetAddress = "127.0.0.1";
            targetPort = entry;
            maxConnections = 4096;
          }
        else
          entry;
    in
    f
    // {
      inherit label;
      id =
        if f.hostAddress == "127.0.0.1" then
          toString f.hostPort
        else
          "${sanitizeId f.hostAddress}-${toString f.hostPort}";
    };

  enrichContainer =
    raw:
    let
      effectiveIndex = if raw.index != null then raw.index else 1;
      subnetPrefix = "${cfg.addressBase}.${toString effectiveIndex}";
      subnet = "${subnetPrefix}.0/24";
      inboundForwards = map normalizeInbound raw.exposeToTailscale;
      outboundForwards =
        (map (normalizeOutbound null) raw.exposeToHost)
        ++ lib.optional (raw.socks5ProxyPort != null) (normalizeOutbound "socks5" raw.socks5ProxyPort)
        ++ lib.optional (raw.httpProxyPort != null) (normalizeOutbound "http-proxy" raw.httpProxyPort);
      peerMaps = lib.imap0 (
        i: local:
        let
          val = raw.exposePeers.${local};
          peer = if builtins.isString val then val else val.peer;
          ssh = if builtins.isString val then { } else val.ssh;
        in
        {
          inherit local peer ssh;
          ip = "${subnetPrefix}.${toString (16 + i)}";
          alias = "${raw.name}-${local}";
        }
      ) (lib.attrNames raw.exposePeers);
      allowedInterfaces = lib.unique (
        [ "tailscale0" ] ++ raw.extraInterfaces ++ map (iface: "mv-${iface}") raw.extraMacvlans
      );
      runRoot = "/run/extra-tailscale/${raw.containerName}";
      bridgeHostDir = "${runRoot}/bridge";
      tailscaleRunHostDir = "${runRoot}/tailscale";
    in
    raw
    // {
      inherit
        subnetPrefix
        subnet
        inboundForwards
        outboundForwards
        peerMaps
        allowedInterfaces
        runRoot
        bridgeHostDir
        tailscaleRunHostDir
        ;
    };

  enabledContainers = map enrichContainer (lib.filter (c: c.enable) (lib.attrValues cfg.containers));

  natContainers = lib.filter (c: c.enableNat) enabledContainers;

  cli = import ./cli.nix {
    inherit pkgs lib formatHostPort;
    containers = enabledContainers;
  };

  mkWaitForSocket =
    sockPath:
    pkgs.writeShellScript "extra-tailscale-wait-sock" ''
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
      cursorFile = "${c.stateDir}/.journal-export-cursor";
      getter = pkgs.writeShellApplication {
        name = "extra-tailscale-log-mirror-getter-${c.containerName}";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.gnused
          pkgs.systemd
        ];
        text = ''
          set -euo pipefail
          container=${lib.escapeShellArg c.containerName}
          cursor_file=${lib.escapeShellArg cursorFile}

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
      serviceScript = pkgs.writeShellScript "extra-tailscale-log-mirror-${c.containerName}" ''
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
      "extra-tailscale-log-mirror-${c.containerName}" = {
        description = "Unprivileged journal mirror for extra-tailscale container (${c.containerName})";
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
          ReadWritePaths = [
            c.logMirror.dir
            c.stateDir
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
          lib.nameValuePair "extra-tailscale-${c.containerName}-in-${f.id}" {
            description = "Unix socket from extra-tailscale container (${c.containerName}) tailscale:${toString f.tailscalePort} to host ${formatHostPort f.hostAddress f.hostPort}";
            wantedBy = [ "sockets.target" ];
            before = [ "container@${c.containerName}.service" ];
            listenStreams = [ "${c.bridgeHostDir}/in-${f.id}.sock" ];
            socketConfig = {
              SocketMode = "0600";
              Backlog = 4096;
            };
          }
        ) c.inboundForwards
      );
      outboundSockets = lib.listToAttrs (
        map (
          f:
          lib.nameValuePair "extra-tailscale-${c.containerName}-out-${f.id}" {
            description = "Host listener ${formatHostPort f.hostAddress f.hostPort} bridged into extra-tailscale container (${c.containerName})";
            wantedBy = [ "sockets.target" ];
            listenStreams = [ (formatHostPort f.hostAddress f.hostPort) ];
            socketConfig.Backlog = 4096;
          }
        ) c.outboundForwards
      );
    in
    inboundSockets // outboundSockets;

  mkHostServices =
    c:
    let
      inboundServices = lib.listToAttrs (
        map (
          f:
          lib.nameValuePair "extra-tailscale-${c.containerName}-in-${f.id}" {
            description = "Host proxy for extra-tailscale container (${c.containerName}) tailscale:${toString f.tailscalePort} -> ${formatHostPort f.hostAddress f.hostPort}";
            requires = [ "extra-tailscale-${c.containerName}-in-${f.id}.socket" ];
            after = [ "extra-tailscale-${c.containerName}-in-${f.id}.socket" ];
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
        ) c.inboundForwards
      );
      outboundServices = lib.listToAttrs (
        map (
          f:
          let
            sockPath = "${c.bridgeHostDir}/out-${f.id}.sock";
          in
          lib.nameValuePair "extra-tailscale-${c.containerName}-out-${f.id}" {
            description = "Host proxy ${formatHostPort f.hostAddress f.hostPort} into extra-tailscale container (${c.containerName})";
            requires = [
              "extra-tailscale-${c.containerName}-out-${f.id}.socket"
              "container@${c.containerName}.service"
            ];
            after = [
              "extra-tailscale-${c.containerName}-out-${f.id}.socket"
              "container@${c.containerName}.service"
            ];
            reloadIfChanged = true;
            serviceConfig = {
              ExecStartPre = "${mkWaitForSocket sockPath}";
              ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=${toString f.maxConnections} ${sockPath}";
              ExecReload = "${pkgs.util-linux}/bin/prlimit --pid $MAINPID --nofile=524288:524288";
              LimitNOFILE = 524288;
              PrivateTmp = true;
              PrivateNetwork = false;
              Restart = "on-failure";
              RestartSec = 2;
            };
          }
        ) c.outboundForwards
      );
      containerUnit = {
        "container@${c.containerName}" = {
          preStart = ''
            ${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg c.stateDir} ${lib.escapeShellArg c.tailscaleStateDir}
            ${pkgs.coreutils}/bin/install -d -m 0755 ${lib.escapeShellArg c.runRoot} ${lib.escapeShellArg c.bridgeHostDir} ${lib.escapeShellArg c.tailscaleRunHostDir}
          '';
        }
        // lib.optionalAttrs c.reloadIfChanged {
          reloadIfChanged = true;
        };
      };
      routesUnit = lib.optionalAttrs (c.peerMaps != [ ]) {
        "extra-tailscale-routes-${c.containerName}" = {
          description = "Host /24 route for extra-tailscale container (${c.containerName})";
          wantedBy = [
            "multi-user.target"
            "container@${c.containerName}.service"
          ];
          after = [ "container@${c.containerName}.service" ];
          bindsTo = [ "container@${c.containerName}.service" ];
          partOf = [ "container@${c.containerName}.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.iproute2}/bin/ip route replace ${c.subnet} via ${c.localAddress} src ${c.hostAddress}";
            ExecStop = "-${pkgs.iproute2}/bin/ip route del ${c.subnet} via ${c.localAddress} src ${c.hostAddress}";
          };
        };
      };
    in
    inboundServices // outboundServices // containerUnit // routesUnit // (mkLogMirrorUnits c);

  mkContainerDef =
    c:
    let
      inboundTcpPorts = lib.unique (
        (map (f: f.tailscalePort) c.inboundForwards) ++ c.extraAllowedTCPPorts
      );
      inboundUdpPorts = lib.unique c.extraAllowedUDPPorts;
      allowedIfacesNft = lib.concatMapStringsSep ", " (i: ''"${i}"'') c.allowedInterfaces;
      mappingsFile = pkgs.writeText "ts-expose-${c.containerName}" (
        lib.concatMapStrings (m: "${m.ip} ${m.peer}\n") c.peerMaps
      );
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

      bindMounts = {
        "/var/lib/tailscale" = {
          hostPath = c.tailscaleStateDir;
          isReadOnly = false;
        };
        "/run/tailscale" = {
          hostPath = c.tailscaleRunHostDir;
          isReadOnly = false;
        };
        "${bridgeContainerDir}" = {
          hostPath = c.bridgeHostDir;
          isReadOnly = false;
        };
      }
      // lib.optionalAttrs (c.tailscale.authKeyFile != null) {
        "/run/extra-tailscale-authkey" = {
          hostPath = c.tailscale.authKeyFile;
          isReadOnly = true;
        };
      };

      config =
        { pkgs, lib, ... }:
        {
          imports = [ c.extraConfig ];

          system.stateVersion = lib.mkDefault "25.05";
          networking.hostName = lib.mkOverride 900 (
            if c.tailscale.hostname != null then c.tailscale.hostname else hostName
          );

          networking.useDHCP = lib.mkOverride 900 false;
          networking.useHostResolvConf = lib.mkOverride 900 c.useHostResolvConf;
          services.resolved.enable = lib.mkOverride 900 (!c.useHostResolvConf);
          networking.nameservers = lib.mkIf (!c.useHostResolvConf) (lib.mkOverride 900 c.nameservers);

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
            authKeyFile = "/run/extra-tailscale-authkey";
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
          networking.nftables.tables.extra_tailscale = {
            family = "inet";
            content = ''
              chain input {
                type filter hook input priority filter; policy drop;
                ct state invalid drop
                ct state established,related accept
                iifname "lo" accept
                iifname "eth0" ip saddr ${c.hostAddress} icmp type echo-request accept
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
                ${lib.optionalString (c.peerMaps != [ ])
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

          networking.nftables.tables.extra_tailscale_nat = lib.mkIf (c.peerMaps != [ ]) {
            family = "ip";
            content = ''
              chain postrouting {
                type nat hook postrouting priority srcnat; policy accept;
                oifname "tailscale0" masquerade
              }
            '';
          };

          # Container-side sockets for inbound (tailscale0 -> Unix socket) and
          # outbound (Unix socket -> container/tailnet) port bridges.
          systemd.sockets =
            (lib.listToAttrs (
              map (
                f:
                lib.nameValuePair "et-in-${f.id}" {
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
              ) c.inboundForwards
            ))
            // (lib.listToAttrs (
              map (
                f:
                lib.nameValuePair "et-out-${f.id}" {
                  description = "Unix socket bridge into container for ${formatHostPort f.targetAddress f.targetPort}";
                  wantedBy = [ "sockets.target" ];
                  listenStreams = [ "${bridgeContainerDir}/out-${f.id}.sock" ];
                  socketConfig = {
                    SocketMode = "0660";
                    Backlog = 4096;
                  };
                }
              ) c.outboundForwards
            ));

          systemd.services = {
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
              lib.nameValuePair "et-in-${f.id}" {
                description = "Forward tailscale port ${toString f.tailscalePort} to host bridge socket";
                requires = [ "et-in-${f.id}.socket" ];
                after = [ "et-in-${f.id}.socket" ];
                reloadIfChanged = true;
                serviceConfig = {
                  ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=${toString f.maxConnections} ${proxyProtoFlag}${bridgeContainerDir}/in-${f.id}.sock";
                  ExecReload = "${pkgs.util-linux}/bin/prlimit --pid $MAINPID --nofile=524288:524288";
                  LimitNOFILE = 524288;
                  Restart = "on-failure";
                  RestartSec = 2;
                };
              }
            ) c.inboundForwards
          ))
          // (lib.listToAttrs (
            map (
              f:
              lib.nameValuePair "et-out-${f.id}" {
                description = "Forward host bridge socket to ${formatHostPort f.targetAddress f.targetPort}";
                requires = [ "et-out-${f.id}.socket" ];
                after = [ "et-out-${f.id}.socket" ];
                reloadIfChanged = true;
                serviceConfig = {
                  ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=${toString f.maxConnections} ${formatHostPort f.targetAddress f.targetPort}";
                  ExecReload = "${pkgs.util-linux}/bin/prlimit --pid $MAINPID --nofile=524288:524288";
                  LimitNOFILE = 524288;
                  Restart = "on-failure";
                  RestartSec = 2;
                };
              }
            ) c.outboundForwards
          ))
          // lib.optionalAttrs (c.peerMaps != [ ]) {
            # systemd-sysctl is skipped in nspawn (/proc/sys is read-only),
            # but /proc/sys/net of a private netns is writable.
            ts-forwarding = {
              wantedBy = [ "multi-user.target" ];
              after = [ "nftables.service" ];
              before = [ "ts-expose-sync.service" ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${pkgs.procps}/bin/sysctl -w net.ipv4.ip_forward=1";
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
                      add table ip extra_tailscale_dnat
                      delete table ip extra_tailscale_dnat
                      table ip extra_tailscale_dnat {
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

  mkSudoRules =
    c:
    let
      helperExe = lib.getExe cli.helpers.${c.name};
    in
    (map (user: {
      users = [ user ];
      commands = [
        {
          command = helperExe;
          options = [ "NOPASSWD" ];
        }
      ];
    }) c.allowedUsers)
    ++ (map (group: {
      groups = [ group ];
      commands = [
        {
          command = helperExe;
          options = [ "NOPASSWD" ];
        }
      ];
    }) c.allowedGroups);

  mkTmpfiles =
    c:
    let
      logDirACLs = lib.concatStringsSep "," (
        (map (u: "u:${u}:r-x,d:u:${u}:r-X") c.allowedUsers)
        ++ (map (g: "g:${g}:r-x,d:g:${g}:r-X") c.allowedGroups)
      );
      logFileACLs = lib.concatStringsSep "," (
        (map (u: "u:${u}:r-X") c.allowedUsers) ++ (map (g: "g:${g}:r-X") c.allowedGroups)
      );
    in
    [
      "d ${c.stateDir} 0700 root root -"
      "d ${c.tailscaleStateDir} 0700 root root -"
      "d ${c.runRoot} 0755 root root -"
      "d ${c.bridgeHostDir} 0755 root root -"
      "d ${c.tailscaleRunHostDir} 0755 root root -"
    ]
    ++ lib.optionals c.logMirror.enable (
      [ "d ${c.logMirror.dir} 0750 root root -" ]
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
        ) c.peerMaps
      )
    ) enabledContainers
  );

  allSudoRules = lib.concatMap mkSudoRules enabledContainers;
  allOutboundEndpoints = lib.concatMap (
    c: map (f: "${f.hostAddress}:${toString f.hostPort}") c.outboundForwards
  ) enabledContainers;
in
{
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

    containers = mkOption {
      type = types.attrsOf (types.submodule containerSub);
      default = { };
      description = "Isolated systemd-nspawn containers, each running an independent Tailscale daemon.";
    };
  };

  config = lib.mkIf (enabledContainers != [ ]) {
    assertions =
      let
        containerNames = map (c: c.containerName) enabledContainers;
        hostAddrs = map (c: c.hostAddress) enabledContainers;
        localAddrs = map (c: c.localAddress) enabledContainers;
        stateDirs = map (c: c.tailscaleStateDir) enabledContainers;
      in
      [
        {
          assertion = lib.length containerNames == lib.length (lib.unique containerNames);
          message = "services.extraTailscale.containers: every enabled container must have a unique containerName.";
        }
        {
          assertion = lib.length hostAddrs == lib.length (lib.unique hostAddrs);
          message = "services.extraTailscale.containers: every enabled container must have a unique hostAddress (set distinct `index` or `hostAddress` values).";
        }
        {
          assertion = lib.length localAddrs == lib.length (lib.unique localAddrs);
          message = "services.extraTailscale.containers: every enabled container must have a unique localAddress (set distinct `index` or `localAddress` values).";
        }
        {
          assertion = lib.length stateDirs == lib.length (lib.unique stateDirs);
          message = "services.extraTailscale.containers: every enabled container must have a unique tailscaleStateDir.";
        }
        {
          assertion = lib.length allOutboundEndpoints == lib.length (lib.unique allOutboundEndpoints);
          message = "services.extraTailscale.containers: duplicate host listen address:port across exposeToHost / socks5ProxyPort / httpProxyPort.";
        }
      ]
      ++ lib.concatMap (
        c:
        let
          inboundPorts = map (f: f.tailscalePort) c.inboundForwards;
        in
        [
          {
            assertion = builtins.stringLength c.containerName <= 11;
            message = "services.extraTailscale.containers.${c.name}: containerName '${c.containerName}' must be <= 11 characters for Linux veth naming.";
          }
          {
            assertion = builtins.match "^[a-zA-Z0-9][a-zA-Z0-9_-]*$" c.containerName != null;
            message = "services.extraTailscale.containers.${c.name}: containerName '${c.containerName}' must match ^[a-zA-Z0-9][a-zA-Z0-9_-]*$.";
          }
          {
            assertion = c.hostAddress != c.localAddress;
            message = "services.extraTailscale.containers.${c.name}: hostAddress and localAddress must be distinct.";
          }
          {
            assertion = lib.length inboundPorts == lib.length (lib.unique inboundPorts);
            message = "services.extraTailscale.containers.${c.name}: duplicate tailscalePort in exposeToTailscale.";
          }
          {
            assertion =
              !(
                c.tailscale.shieldsUp
                && (c.inboundForwards != [ ] || c.extraAllowedTCPPorts != [ ] || c.extraAllowedUDPPorts != [ ])
              );
            message = "services.extraTailscale.containers.${c.name}: tailscale.shieldsUp cannot be true when exposeToTailscale or extraAllowed*Ports is non-empty.";
          }
          {
            assertion = lib.length c.peerMaps <= 238;
            message = "services.extraTailscale.containers.${c.name}: at most 238 exposePeers entries fit in a /24.";
          }
          {
            assertion =
              c.peerMaps == [ ]
              || (c.hostAddress == "${c.subnetPrefix}.1" && c.localAddress == "${c.subnetPrefix}.2");
            message = "services.extraTailscale.containers.${c.name}: when exposePeers is set, hostAddress and localAddress must match <addressBase>.<index>.1 and .2 (use `index` instead of custom veth IPs).";
          }
        ]
      ) enabledContainers;

    environment.systemPackages = [ cli.package ];
    programs.bash.completion.enable = lib.mkDefault true;

    security.sudo.extraRules = lib.mkIf (allSudoRules != [ ]) allSudoRules;

    programs.ssh.extraConfig = lib.mkIf (sshConfigText != "") sshConfigText;

    networking.nat = lib.mkIf (natContainers != [ ]) {
      enable = lib.mkDefault true;
      internalInterfaces = map (c: "ve-${c.containerName}") natContainers;
    };

    systemd.tmpfiles.rules = [
      "d /var/lib/extra-tailscale 0700 root root -"
      "d /run/extra-tailscale 0755 root root -"
    ]
    ++ lib.optional (lib.any (
      c: c.logMirror.enable
    ) enabledContainers) "d /var/log/extra-tailscale 0755 root root -"
    ++ lib.concatMap mkTmpfiles enabledContainers;

    systemd.sockets = lib.mkMerge (map mkHostSockets enabledContainers);
    systemd.services = lib.mkMerge (map mkHostServices enabledContainers);

    containers = lib.listToAttrs (
      map (c: lib.nameValuePair c.containerName (mkContainerDef c)) enabledContainers
    );
  };
}
