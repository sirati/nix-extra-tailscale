# Reusable builder for a host management CLI (with Bash, Zsh, and Fish
# completions) and per-container scoped root helpers over containers defined
# with `services.tailscaleContainers`.
#
# Parameters:
# - pkgs, lib
# - commandName ? "extra-tailscale": binary and completion name
# - description ? "manage isolated Tailscale systemd-nspawn containers"
# - containers: list of `{ logicalName, container, allowedUsers ? [], allowedGroups ? [] }`
#   where `container` is an entry from `config.services.tailscaleContainers.<name>`.
{
  pkgs,
  lib,
  commandName ? "extra-tailscale",
  description ? "manage isolated Tailscale systemd-nspawn containers",
  containers,
}:
let
  formatHostPort =
    addr: port:
    if lib.hasInfix ":" addr && !(lib.hasPrefix "[" addr) then
      "[${addr}]:${toString port}"
    else
      "${addr}:${toString port}";

  fnIdent = lib.replaceStrings [ "-" "." ] [ "_" "_" ] commandName;

  normalizeEntry =
    entry:
    let
      c = entry.container;
    in
    {
      logicalName = entry.logicalName or c.name;
      allowedUsers = entry.allowedUsers or [ ];
      allowedGroups = entry.allowedGroups or [ ];
      inherit c;
    };

  entries = map normalizeEntry containers;

  mkHelper =
    e:
    let
      c = e.c;
      upDefaults = [
        "--reset"
        (if c.tailscale.shieldsUp then "--shields-up" else "--shields-up=false")
      ]
      ++ lib.optional (
        c.tailscale.useRoutingFeatures == "none" || c.tailscale.useRoutingFeatures == "server"
      ) "--accept-routes=false"
      ++ lib.optional (c.tailscale.hostname != null) "--hostname=${c.tailscale.hostname}"
      ++ c.tailscale.extraUpFlags;
    in
    pkgs.writeShellApplication {
      name = "${commandName}-helper-${c.containerName}";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.nixos-container
        pkgs.systemd
      ];
      text = ''
        set -euo pipefail

        if [ "$(id -u)" -ne 0 ]; then
          echo "${commandName}-helper-${c.containerName} must run as root" >&2
          exit 1
        fi

        CONTAINER=${lib.escapeShellArg c.containerName}
        TS=/run/current-system/sw/bin/tailscale
        UP_DEFAULTS=(${lib.escapeShellArgs upDefaults})

        check_running() {
          if ! systemctl is-active --quiet "container@$CONTAINER.service"; then
            echo "container $CONTAINER is not running (systemctl start container@$CONTAINER)" >&2
            exit 1
          fi
        }

        container_exec() {
          check_running
          exec nixos-container run "$CONTAINER" -- "$@"
        }

        cmd="''${1:-}"
        shift || true

        case "$cmd" in
          up)
            container_exec "$TS" up "''${UP_DEFAULTS[@]}" "$@"
            ;;
          down)
            container_exec "$TS" down "$@"
            ;;
          logout)
            container_exec "$TS" logout "$@"
            ;;
          netcheck)
            container_exec "$TS" netcheck "$@"
            ;;
          ping)
            container_exec "$TS" ping "$@"
            ;;
          *)
            echo "unknown helper command: $cmd" >&2
            exit 2
            ;;
        esac
      '';
    };

  helpers = lib.listToAttrs (map (e: lib.nameValuePair e.logicalName (mkHelper e)) entries);

  sudoRules = lib.concatMap (
    e:
    let
      helperExe = lib.getExe helpers.${e.logicalName};
    in
    (map (user: {
      users = [ user ];
      commands = [
        {
          command = helperExe;
          options = [ "NOPASSWD" ];
        }
      ];
    }) e.allowedUsers)
    ++ (map (group: {
      groups = [ group ];
      commands = [
        {
          command = helperExe;
          options = [ "NOPASSWD" ];
        }
      ];
    }) e.allowedGroups)
  ) entries;

  containerNames = lib.concatStringsSep " " (map (e: e.logicalName) entries);

  formatSummaryLines =
    c:
    let
      inboundLines = map (
        f:
        "tailscale:${toString f.tailscalePort} -> host ${formatHostPort f.hostAddress f.hostPort}"
        + lib.optionalString (f.proxyProtocol != null) " (proxy-protocol=${f.proxyProtocol})"
      ) c.computed.inboundBridges;
      outboundLines = map (
        f:
        "host ${formatHostPort f.hostAddress f.hostPort} -> container ${formatHostPort f.targetAddress f.targetPort}"
        + lib.optionalString (f.label != null) " (${f.label})"
      ) c.computed.outboundBridges;
      peerLines = map (m: "${m.ip}  ${m.alias} -> ${m.peer}") c.computed.peerMappings;
    in
    {
      inherit inboundLines outboundLines peerLines;
    };

  bashCompletion = ''
    _${fnIdent}_completions() {
      local cur cmd sub containers subcmds
      COMPREPLY=()
      cur="''${COMP_WORDS[COMP_CWORD]}"

      containers="${containerNames}"
      subcmds="status peers ip ports up login down logout netcheck ping logs shell run"

      if [ "$COMP_CWORD" -eq 1 ]; then
        mapfile -t COMPREPLY < <(compgen -W "$containers list help" -- "$cur")
        return 0
      fi

      cmd="''${COMP_WORDS[1]}"
      case " $containers " in
        *" $cmd "*) ;;
        *) return 0 ;;
      esac

      if [ "$COMP_CWORD" -eq 2 ]; then
        mapfile -t COMPREPLY < <(compgen -W "$subcmds" -- "$cur")
        return 0
      fi

      sub="''${COMP_WORDS[2]}"
      case "$sub" in
        up|login|join|join-tailscale)
          mapfile -t COMPREPLY < <(compgen -W "--auth-key= --hostname= --login-server= --qr --force-reauth --accept-dns=false --accept-routes --shields-up --exit-node= --timeout=" -- "$cur")
          if [ "''${#COMPREPLY[@]}" -eq 1 ] && [[ "''${COMPREPLY[0]}" == *= ]]; then
            compopt -o nospace 2>/dev/null || true
          fi
          ;;
        logs)
          mapfile -t COMPREPLY < <(compgen -W "-f --follow -n --since --until -e -p -u --no-pager tailscaled.service ts-expose-sync.service nftables.service" -- "$cur")
          ;;
        run)
          if [ "$COMP_CWORD" -eq 3 ]; then
            mapfile -t COMPREPLY < <(compgen -c -- "$cur")
          else
            mapfile -t COMPREPLY < <(compgen -f -- "$cur")
          fi
          ;;
      esac
    }
    complete -F _${fnIdent}_completions ${commandName}
  '';

  zshCompletion = ''
    #compdef ${commandName}

    _${fnIdent}() {
      local -a containers subcmds
      containers=(
        ${lib.concatMapStringsSep "\n        " (
          e: "'${e.logicalName}:Isolated Tailscale container (${e.c.containerName})'"
        ) entries}
      )
      subcmds=(
        'status:Show container, port bridges, and tailscale status (no sudo)'
        'peers:Show tailnet peers and exposed host mappings (no sudo)'
        'ip:Show container Tailscale IP addresses (no sudo)'
        'ports:Show configured port bridges and socket states (no sudo)'
        'up:Join or update the container tailnet connection'
        'login:Alias for up'
        'down:Disconnect the container tailnet session'
        'logout:Log the container out of its tailnet'
        'netcheck:Run tailscale netcheck inside the container'
        'ping:Ping a peer from inside the container'
        'logs:Show container logs (uses unprivileged log mirror when enabled)'
        'shell:Open a root shell inside the container (requires sudo)'
        'run:Run a command inside the container (requires sudo)'
      )

      if (( CURRENT == 2 )); then
        local -a first
        first=($containers 'list:List configured containers' 'help:Show usage')
        _describe -t commands 'container or command' first
        return
      fi

      case "$words[2]" in
        list|help|-h|--help) return ;;
      esac

      if (( CURRENT == 3 )); then
        _describe -t subcommands 'action' subcmds
        return
      fi

      case "$words[3]" in
        up|login|join|join-tailscale)
          _arguments \
            '--auth-key=[Authenticate with an auth key]:key:' \
            '--hostname=[Override tailnet hostname]:hostname:' \
            '--login-server=[Custom coordination server URL]:url:' \
            '--qr[Show QR code for login URL]' \
            '--force-reauth[Force re-authentication]' \
            '--accept-dns=[Accept MagicDNS]:bool:(true false)' \
            '--accept-routes=[Accept subnet routes]:bool:(true false)' \
            '--shields-up=[Block inbound connections]:bool:(true false)' \
            '--exit-node=[Use an exit node]:node:' \
            '--timeout=[Timeout for tailscale up]:duration:'
          ;;
        logs)
          _arguments \
            '(-f --follow)'{-f,--follow}'[Follow log output]' \
            '-n[Number of lines]:lines:' \
            '--since=[Show entries since]:time:' \
            '--until=[Show entries until]:time:' \
            '-e[Jump to end]' \
            '-p[Filter by priority]:priority:(emerg alert crit err warning notice info debug)' \
            '-u[Filter by unit]:unit:(tailscaled.service ts-expose-sync.service nftables.service)'
          ;;
        run)
          shift 2 words
          (( CURRENT -= 2 ))
          _normal
          ;;
      esac
    }

    _${fnIdent} "$@"
  '';

  fishCompletion = ''
    set -l __${fnIdent}_containers ${
      lib.concatMapStringsSep " " (e: lib.escapeShellArg e.logicalName) entries
    }
    complete -c ${commandName} -f
    complete -c ${commandName} -n "__fish_use_subcommand" -a "list" -d "List configured containers"
    complete -c ${commandName} -n "__fish_use_subcommand" -a "help" -d "Show usage"
    for c in $__${fnIdent}_containers
      complete -c ${commandName} -n "__fish_use_subcommand" -a "$c" -d "Isolated Tailscale container"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "status" -d "Show status (no sudo)"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "peers" -d "Show peers and host mappings"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "ip" -d "Show Tailscale IPs"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "ports" -d "Show port bridges"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "up" -d "Join or update tailnet"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "login" -d "Alias for up"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "down" -d "Disconnect tailnet"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "logout" -d "Log out of tailnet"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "netcheck" -d "Run tailscale netcheck"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "ping" -d "Ping a peer"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "logs" -d "Show container logs"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "shell" -d "Root shell in container"
      complete -c ${commandName} -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "run" -d "Run a command in container"
    end
    complete -c ${commandName} -n "__fish_seen_subcommand_from up login" -l auth-key -d "Auth key"
    complete -c ${commandName} -n "__fish_seen_subcommand_from up login" -l hostname -d "Override tailnet hostname"
    complete -c ${commandName} -n "__fish_seen_subcommand_from up login" -l login-server -d "Custom coordination server"
    complete -c ${commandName} -n "__fish_seen_subcommand_from up login" -l qr -d "Show login QR code"
    complete -c ${commandName} -n "__fish_seen_subcommand_from up login" -l force-reauth -d "Force re-authentication"
  '';

  cliBin = pkgs.writeShellApplication {
    name = commandName;
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnused
      pkgs.jq
      pkgs.nixos-container
      pkgs.systemd
      pkgs.tailscale
    ];
    text = ''
      set -euo pipefail

      known="${containerNames}"

      usage() {
        cat <<'EOF'
      ${commandName} - ${description}

      Usage:
        ${commandName} list
        ${commandName} <container> status             Container, port bridges, and tailscale status (no sudo)
        ${commandName} <container> peers              Tailnet peers, MagicDNS names, and L3 peer mappings (no sudo)
        ${commandName} <container> ip [args...]       Container Tailscale IP addresses (no sudo)
        ${commandName} <container> ports              Configured port bridges and socket unit states (no sudo)
        ${commandName} <container> up [args...]       Join or update the container Tailscale connection (aliases: login, join)
        ${commandName} <container> down               Disconnect the container Tailscale connection
        ${commandName} <container> logout             Log out of the container Tailscale connection
        ${commandName} <container> netcheck           Run tailscale netcheck inside the container
        ${commandName} <container> ping <peer> [...]  Ping a peer from inside the container
        ${commandName} <container> logs [args...]     Read container logs (uses unprivileged log mirror when available)
        ${commandName} <container> shell              Open a root shell inside the container (requires sudo)
        ${commandName} <container> run <cmd...>       Run a command inside the container (requires sudo)
      EOF
      }

      require_root() {
        if [ "$(id -u)" -ne 0 ]; then
          exec sudo "$0" "$@"
        fi
      }

      load_container() {
        local name="$1"
        case "$name" in
      ${lib.concatMapStringsSep "\n" (
        e:
        let
          c = e.c;
          allowedUsersStr = lib.concatStringsSep " " (map lib.escapeShellArg e.allowedUsers);
          allowedGroupsStr = lib.concatStringsSep " " (map lib.escapeShellArg e.allowedGroups);
          logDir = if c.logMirror.enable then c.logMirror.dir else "";
          sockPath = if c.tailscaleSocketDir != null then "${c.tailscaleSocketDir}/tailscaled.sock" else "";
        in
        ''
          ${lib.escapeShellArg e.logicalName})
            C_MACHINE=${lib.escapeShellArg c.containerName}
            C_SOCK=${lib.escapeShellArg sockPath}
            C_HELPER=${lib.escapeShellArg (lib.getExe helpers.${e.logicalName})}
            C_LOG_DIR=${lib.escapeShellArg logDir}
            C_SHIELDS_UP=${if c.tailscale.shieldsUp then "true" else "false"}
            C_ALLOWED_USERS=(${allowedUsersStr})
            C_ALLOWED_GROUPS=(${allowedGroupsStr})
            ;;
        ''
      ) entries}
          *)
            echo "unknown container: $name (known: $known)" >&2
            exit 1
            ;;
        esac
      }

      user_is_allowed() {
        if [ "$(id -u)" -eq 0 ]; then
          return 0
        fi
        local cur_user
        cur_user="$(id -un)"
        local u g grp
        for u in "''${C_ALLOWED_USERS[@]}"; do
          if [ "$u" = "$cur_user" ]; then
            return 0
          fi
        done
        for grp in $(id -Gn); do
          for g in "''${C_ALLOWED_GROUPS[@]}"; do
            if [ "$g" = "$grp" ]; then
              return 0
            fi
          done
        done
        return 1
      }

      run_helper() {
        if [ "$(id -u)" -eq 0 ]; then
          "$C_HELPER" "$@"
          return $?
        fi
        if user_is_allowed; then
          sudo -n "$C_HELPER" "$@"
          return $?
        fi
        exec sudo "$C_HELPER" "$@"
      }

      check_running() {
        if ! systemctl is-active --quiet "container@$C_MACHINE.service"; then
          echo "container $C_MACHINE is not running (systemctl start container@$C_MACHINE)" >&2
          exit 1
        fi
      }

      ts_readonly() {
        check_running
        if [ -z "$C_SOCK" ]; then
          echo "container $C_MACHINE does not expose tailscaled.sock on the host (tailscaleSocketDir = null)" >&2
          exit 1
        fi
        if [ ! -S "$C_SOCK" ]; then
          echo "socket $C_SOCK not found yet (is tailscaled running inside $C_MACHINE?)" >&2
          exit 1
        fi
        tailscale --socket="$C_SOCK" "$@"
      }

      print_ports() {
        local name="$1"
        case "$name" in
      ${lib.concatMapStringsSep "\n" (
        e:
        let
          summary = formatSummaryLines e.c;
          lines =
            (map (l: "  in:   ${l}") summary.inboundLines) ++ (map (l: "  out:  ${l}") summary.outboundLines);
          body = if lines == [ ] then "  (none)" else lib.concatStringsSep "\n" lines;
        in
        ''
          ${lib.escapeShellArg e.logicalName})
            cat <<'EOF'
          ${body}
          EOF
            ;;
        ''
      ) entries}
        esac
      }

      print_port_units() {
        local name="$1"
        case "$name" in
      ${lib.concatMapStringsSep "\n" (
        e:
        let
          c = e.c;
          inChecks = map (
            f:
            let
              u = "${f.effectiveHostUnitName}.socket";
            in
            ''printf '  in:   tailscale:%s -> host %s  [%s]\n' ${lib.escapeShellArg (toString f.tailscalePort)} ${lib.escapeShellArg (formatHostPort f.hostAddress f.hostPort)} "$(systemctl is-active ${lib.escapeShellArg u} || true)"''
          ) c.computed.inboundBridges;
          outChecks = map (
            f:
            let
              u = "${f.effectiveHostUnitName}.socket";
              lbl = lib.optionalString (f.label != null) " (${f.label})";
            in
            ''printf '  out:  host %s -> container %s%s  [%s]\n' ${lib.escapeShellArg (formatHostPort f.hostAddress f.hostPort)} ${lib.escapeShellArg (formatHostPort f.targetAddress f.targetPort)} ${lib.escapeShellArg lbl} "$(systemctl is-active ${lib.escapeShellArg u} || true)"''
          ) c.computed.outboundBridges;
          allChecks = inChecks ++ outChecks;
          body = if allChecks == [ ] then ''echo "  (none)"'' else lib.concatStringsSep "\n" allChecks;
        in
        ''
          ${lib.escapeShellArg e.logicalName})
            ${body}
            ;;
        ''
      ) entries}
        esac
      }

      print_peer_mappings() {
        local name="$1"
        case "$name" in
      ${lib.concatMapStringsSep "\n" (
        e:
        let
          summary = formatSummaryLines e.c;
          body =
            if summary.peerLines == [ ] then
              "  (none)"
            else
              lib.concatMapStringsSep "\n" (l: "  ${l}") summary.peerLines;
        in
        ''
          ${lib.escapeShellArg e.logicalName})
            cat <<'EOF'
          ${body}
          EOF
            ;;
        ''
      ) entries}
        esac
      }

      orig_args=("$@")
      cmd="''${1:-}"
      case "$cmd" in
        ""|-h|--help|help)
          usage
          exit 0
          ;;
        list)
          for c in $known; do
            load_container "$c"
            state="$(systemctl is-active "container@$C_MACHINE.service" || true)"
            printf '%s (machine=%s, state=%s, shields-up=%s)\n' "$c" "$C_MACHINE" "$state" "$C_SHIELDS_UP"
            print_ports "$c"
            peers_out="$(print_peer_mappings "$c")"
            if [ "$peers_out" != "  (none)" ]; then
              echo "  peers:"
              printf '%s\n' "$peers_out" | sed 's/^/  /'
            fi
          done
          exit 0
          ;;
      esac

      name="$cmd"
      shift
      load_container "$name"

      sub="''${1:-status}"
      if [ "$#" -gt 0 ]; then
        shift
      fi

      case "$sub" in
        status)
          if [ "$#" -gt 0 ]; then
            ts_readonly status "$@"
            exit $?
          fi
          printf '=== Container %s (machine=%s) ===\n' "$name" "$C_MACHINE"
          printf 'systemd:    %s\n' "$(systemctl is-active "container@$C_MACHINE.service" || true)"
          printf 'shields-up: %s\n' "$C_SHIELDS_UP"
          echo ""
          echo "=== Port bridges ==="
          print_port_units "$name"
          peers_out="$(print_peer_mappings "$name")"
          if [ "$peers_out" != "  (none)" ]; then
            echo ""
            echo "=== Exposed peers (L3 DNAT) ==="
            printf '%s\n' "$peers_out"
          fi
          echo ""
          echo "=== Isolated Tailscale ($name) ==="
          ts_readonly status || true
          ;;
        ports)
          print_port_units "$name"
          ;;
        peers)
          ts_readonly status || true
          echo ""
          echo "peer DNS names:"
          ts_readonly status --json 2>/dev/null | jq -r '
            (.Peer // {} | to_entries | map(.value)) as $peers
            | if ($peers | length) == 0 then
                "  (none)"
              else
                $peers[]
                | "  \(.DNSName // .HostName | rtrimstr("."))  (\((.TailscaleIPs // [])[0] // "no-ip")\(if .ShareeNode then ", shared" else "" end))"
              end
          ' || echo "  (unavailable)"
          echo ""
          echo "exposed peers (L3 DNAT):"
          print_peer_mappings "$name"
          ;;
        ip)
          ts_readonly ip "$@"
          ;;
        up|login|join|join-tailscale)
          run_helper up "$@"
          ;;
        down)
          run_helper down "$@"
          ;;
        logout)
          run_helper logout "$@"
          ;;
        netcheck)
          run_helper netcheck "$@"
          ;;
        ping)
          run_helper ping "$@"
          ;;
        logs)
          if [ -n "$C_LOG_DIR" ] && [ -d "$C_LOG_DIR" ] && [ -r "$C_LOG_DIR" ]; then
            if [ "$#" -eq 0 ]; then
              exec journalctl -D "$C_LOG_DIR" -n 100 --no-pager
            fi
            exec journalctl -D "$C_LOG_DIR" "$@"
          fi
          require_root "''${orig_args[@]}"
          if [ "$#" -eq 0 ]; then
            exec journalctl -M "$C_MACHINE" -u tailscaled -u ts-expose-sync -u nftables --no-pager -n 100
          fi
          exec journalctl -M "$C_MACHINE" "$@"
          ;;
        shell)
          require_root "''${orig_args[@]}"
          check_running
          exec nixos-container root-login "$C_MACHINE"
          ;;
        run)
          require_root "''${orig_args[@]}"
          check_running
          exec nixos-container run "$C_MACHINE" -- "$@"
          ;;
        *)
          echo "unknown subcommand: $sub" >&2
          usage >&2
          exit 2
          ;;
      esac
    '';
  };

  package = pkgs.symlinkJoin {
    name = commandName;
    paths = [
      cliBin
      (pkgs.writeTextDir "share/bash-completion/completions/${commandName}" bashCompletion)
      (pkgs.writeTextDir "share/zsh/site-functions/_${commandName}" zshCompletion)
      (pkgs.writeTextDir "share/fish/vendor_completions.d/${commandName}.fish" fishCompletion)
    ];
    meta.mainProgram = commandName;
  };
in
{
  inherit package helpers sudoRules;
}
