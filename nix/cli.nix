# Builds the `extra-tailscale` host CLI (with Bash, Zsh, and Fish completions)
# and one immutable root-only helper per container for scoped NOPASSWD sudo
# access when `allowedUsers` or `allowedGroups` are configured.
{
  pkgs,
  lib,
  containers,
  formatHostPort,
}:
let
  mkHelper =
    c:
    let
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
      name = "extra-tailscale-helper-${c.containerName}";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.nixos-container
        pkgs.systemd
      ];
      text = ''
        set -euo pipefail

        if [ "$(id -u)" -ne 0 ]; then
          echo "extra-tailscale-helper-${c.containerName} must run as root" >&2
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

  helpers = lib.listToAttrs (map (c: lib.nameValuePair c.name (mkHelper c)) containers);

  containerNames = lib.concatStringsSep " " (map (c: c.name) containers);

  formatSummaryLines =
    c:
    let
      inboundLines = map (
        f:
        "tailscale:${toString f.tailscalePort} -> host ${formatHostPort f.hostAddress f.hostPort}"
        + lib.optionalString (f.proxyProtocol != null) " (proxy-protocol=${f.proxyProtocol})"
      ) c.inboundForwards;
      outboundLines = map (
        f:
        "host ${formatHostPort f.hostAddress f.hostPort} -> container ${formatHostPort f.targetAddress f.targetPort}"
        + lib.optionalString (f.label != null) " (${f.label})"
      ) c.outboundForwards;
      peerLines = map (m: "${m.ip}  ${m.alias} -> ${m.peer}") c.peerMaps;
    in
    {
      inherit inboundLines outboundLines peerLines;
    };

  bashCompletion = ''
    _extra_tailscale_completions() {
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
    complete -F _extra_tailscale_completions extra-tailscale
  '';

  zshCompletion = ''
    #compdef extra-tailscale

    _extra_tailscale() {
      local -a containers subcmds
      containers=(
        ${lib.concatMapStringsSep "\n        " (
          c: "'${c.name}:Isolated Tailscale container (${c.containerName})'"
        ) containers}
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

    _extra_tailscale "$@"
  '';

  fishCompletion = ''
    set -l __et_containers ${lib.concatMapStringsSep " " (c: lib.escapeShellArg c.name) containers}
    complete -c extra-tailscale -f
    complete -c extra-tailscale -n "__fish_use_subcommand" -a "list" -d "List configured containers"
    complete -c extra-tailscale -n "__fish_use_subcommand" -a "help" -d "Show usage"
    for c in $__et_containers
      complete -c extra-tailscale -n "__fish_use_subcommand" -a "$c" -d "Isolated Tailscale container"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "status" -d "Show status (no sudo)"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "peers" -d "Show peers and host mappings"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "ip" -d "Show Tailscale IPs"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "ports" -d "Show port bridges"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "up" -d "Join or update tailnet"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "login" -d "Alias for up"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "down" -d "Disconnect tailnet"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "logout" -d "Log out of tailnet"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "netcheck" -d "Run tailscale netcheck"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "ping" -d "Ping a peer"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "logs" -d "Show container logs"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "shell" -d "Root shell in container"
      complete -c extra-tailscale -n "__fish_seen_subcommand_from $c; and not __fish_seen_subcommand_from status peers ip ports up login down logout netcheck ping logs shell run" -a "run" -d "Run a command in container"
    end
    complete -c extra-tailscale -n "__fish_seen_subcommand_from up login" -l auth-key -d "Auth key"
    complete -c extra-tailscale -n "__fish_seen_subcommand_from up login" -l hostname -d "Override tailnet hostname"
    complete -c extra-tailscale -n "__fish_seen_subcommand_from up login" -l login-server -d "Custom coordination server"
    complete -c extra-tailscale -n "__fish_seen_subcommand_from up login" -l qr -d "Show login QR code"
    complete -c extra-tailscale -n "__fish_seen_subcommand_from up login" -l force-reauth -d "Force re-authentication"
  '';

  cliBin = pkgs.writeShellApplication {
    name = "extra-tailscale";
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
      extra-tailscale - manage isolated Tailscale systemd-nspawn containers

      Usage:
        extra-tailscale list
        extra-tailscale <container> status             Container, port bridges, and tailscale status (no sudo)
        extra-tailscale <container> peers              Tailnet peers, MagicDNS names, and L3 peer mappings (no sudo)
        extra-tailscale <container> ip [args...]       Container Tailscale IP addresses (no sudo)
        extra-tailscale <container> ports              Configured port bridges and socket unit states (no sudo)
        extra-tailscale <container> up [args...]       Join or update the container Tailscale connection (aliases: login, join)
        extra-tailscale <container> down               Disconnect the container Tailscale connection
        extra-tailscale <container> logout             Log out of the container Tailscale connection
        extra-tailscale <container> netcheck           Run tailscale netcheck inside the container
        extra-tailscale <container> ping <peer> [...]  Ping a peer from inside the container
        extra-tailscale <container> logs [args...]     Read container logs (uses unprivileged log mirror when available)
        extra-tailscale <container> shell              Open a root shell inside the container (requires sudo)
        extra-tailscale <container> run <cmd...>       Run a command inside the container (requires sudo)
      EOF
      }

      require_root() {
        if [ "$(id -u)" -ne 0 ]; then
          exec sudo "$0" "$@"
        fi
      }

      # Populate per-container metadata variables for the given container name.
      load_container() {
        local name="$1"
        case "$name" in
      ${lib.concatMapStringsSep "\n" (
        c:
        let
          allowedUsersStr = lib.concatStringsSep " " (map lib.escapeShellArg c.allowedUsers);
          allowedGroupsStr = lib.concatStringsSep " " (map lib.escapeShellArg c.allowedGroups);
          logDir = if c.logMirror.enable then c.logMirror.dir else "";
        in
        ''
          ${lib.escapeShellArg c.name})
            C_MACHINE=${lib.escapeShellArg c.containerName}
            C_SOCK=${lib.escapeShellArg "${c.tailscaleRunHostDir}/tailscaled.sock"}
            C_HELPER=${lib.escapeShellArg (lib.getExe helpers.${c.name})}
            C_LOG_DIR=${lib.escapeShellArg logDir}
            C_SHIELDS_UP=${if c.tailscale.shieldsUp then "true" else "false"}
            C_ALLOWED_USERS=(${allowedUsersStr})
            C_ALLOWED_GROUPS=(${allowedGroupsStr})
            ;;
        ''
      ) containers}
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
        c:
        let
          summary = formatSummaryLines c;
          lines =
            (map (l: "  in:   ${l}") summary.inboundLines) ++ (map (l: "  out:  ${l}") summary.outboundLines);
          body = if lines == [ ] then "  (none)" else lib.concatStringsSep "\n" lines;
        in
        ''
          ${lib.escapeShellArg c.name})
            cat <<'EOF'
          ${body}
          EOF
            ;;
        ''
      ) containers}
        esac
      }

      print_port_units() {
        local name="$1"
        case "$name" in
      ${lib.concatMapStringsSep "\n" (
        c:
        let
          inChecks = map (
            f:
            let
              u = "extra-tailscale-${c.containerName}-in-${f.id}.socket";
            in
            ''printf '  in:   tailscale:%s -> host %s  [%s]\n' ${lib.escapeShellArg (toString f.tailscalePort)} ${lib.escapeShellArg (formatHostPort f.hostAddress f.hostPort)} "$(systemctl is-active ${lib.escapeShellArg u} || true)"''
          ) c.inboundForwards;
          outChecks = map (
            f:
            let
              u = "extra-tailscale-${c.containerName}-out-${f.id}.socket";
              lbl = lib.optionalString (f.label != null) " (${f.label})";
            in
            ''printf '  out:  host %s -> container %s%s  [%s]\n' ${lib.escapeShellArg (formatHostPort f.hostAddress f.hostPort)} ${lib.escapeShellArg (formatHostPort f.targetAddress f.targetPort)} ${lib.escapeShellArg lbl} "$(systemctl is-active ${lib.escapeShellArg u} || true)"''
          ) c.outboundForwards;
          allChecks = inChecks ++ outChecks;
          body = if allChecks == [ ] then ''echo "  (none)"'' else lib.concatStringsSep "\n" allChecks;
        in
        ''
          ${lib.escapeShellArg c.name})
            ${body}
            ;;
        ''
      ) containers}
        esac
      }

      print_peer_mappings() {
        local name="$1"
        case "$name" in
      ${lib.concatMapStringsSep "\n" (
        c:
        let
          summary = formatSummaryLines c;
          body =
            if summary.peerLines == [ ] then
              "  (none)"
            else
              lib.concatMapStringsSep "\n" (l: "  ${l}") summary.peerLines;
        in
        ''
          ${lib.escapeShellArg c.name})
            cat <<'EOF'
          ${body}
          EOF
            ;;
        ''
      ) containers}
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
          echo "peer DNS names (use these in exposePeers or exposeToHost.targetAddress):"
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
    name = "extra-tailscale";
    paths = [
      cliBin
      (pkgs.writeTextDir "share/bash-completion/completions/extra-tailscale" bashCompletion)
      (pkgs.writeTextDir "share/zsh/site-functions/_extra-tailscale" zshCompletion)
      (pkgs.writeTextDir "share/fish/vendor_completions.d/extra-tailscale.fish" fishCompletion)
    ];
    meta.mainProgram = "extra-tailscale";
  };
in
{
  inherit package helpers;
}
