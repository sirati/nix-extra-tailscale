# NixOS VM integration test verifying zero-disruption live handover from
# legacy standalone container configurations to `services.tailscaleContainers`:
#
# 1. `proxyct` (modeled after legacy `cliproxyapi-container`):
#    - Starts with legacy iptables `networking.firewall.enable = true`, default
#      container hostname (`proxyct`), host Unix-socket bridge (`proxyct-proxy`),
#      and an inbound peer port (`8318`) on `tsim0` (same firewall class as
#      `tailscale0`).
#    - Live switches via `switch-to-configuration test` to
#      `services.tailscaleContainers.proxyct` (`networking.nftables.enable = true`,
#      `Restart=on-failure` added on reloaded host bridge).
#    - Proves container MainPID, `tailscaled` MainPID, and `proxyct-proxy` MainPID
#      never restart, container hostname stays `proxyct`, `/var/lib/tailscale`
#      state survives, active TCP streams on both `127.0.0.1:8317` and
#      `tsim0:8318` survive uninterrupted, `firewall.service` is replaced cleanly
#      by `nftables.service`, IPv4 + IPv6 ping work on `tsim0`, and unexposed
#      ports / `eth0` access stay blocked.
#
# 2. `untrusted` (modeled after legacy `untrusted-tailscale.nix`):
#    - Starts WITHOUT `reloadIfChanged` on `container@untrusted.service`, with
#      `postStart` setting the `/24` route, rootfs-internal `/var/lib/tailscale`,
#      bind-mounted `/run/untrusted-tailscale/untrusted`, `table inet ts_untrusted`,
#      `table ip ts_untrusted_nat`, and dynamically created `table ip ts_untrusted_dnat`.
#    - Live switches via `switch-to-configuration test` to
#      `services.tailscaleContainers.untrusted` with
#      `legacyDnatTables = [ "ts_untrusted_dnat" ]`.
#    - Proves `container@untrusted.service` reloads in place (same MainPID),
#      `tailscaled` inside keeps the same MainPID, container rootfs state survives,
#      an active TCP stream through `10.210.1.16:2323` DNAT + masquerade survives
#      without interruption, ALL legacy nftables tables (`ts_untrusted`,
#      `ts_untrusted_nat`, `ts_untrusted_dnat`) are removed, host `/24` route
#      persists, new DNAT connections work, reverse connections stay blocked, and
#      a full container restart re-installs the `/24` route via the routes unit.
{
  pkgs,
  primitiveModule,
}:
let
  tcpServer = pkgs.writeScript "handover-tcp-server" ''
    #!${pkgs.python3}/bin/python3
    import socket
    import sys
    import threading

    bind_host = sys.argv[1]
    bind_port = int(sys.argv[2])
    tag = sys.argv[3]

    def handle(conn, addr):
        with conn:
            while True:
                data = conn.recv(4096)
                if not data:
                    break
                conn.sendall(f"{tag}|peer={addr[0]}|".encode() + data)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((bind_host, bind_port))
    srv.listen(64)
    while True:
        conn, addr = srv.accept()
        threading.Thread(target=handle, args=(conn, addr), daemon=True).start()
  '';

  streamProbe = pkgs.writeScript "handover-stream-probe" ''
    #!${pkgs.python3}/bin/python3
    import os
    import socket
    import sys
    import time

    host = sys.argv[1]
    port = int(sys.argv[2])
    expected_prefix = sys.argv[3]
    ready_file = sys.argv[4]
    finish_file = sys.argv[5]
    done_file = sys.argv[6]

    s = socket.create_connection((host, port), timeout=5)
    s.sendall(b"before\n")
    r1 = s.recv(4096).decode()
    assert r1.startswith(expected_prefix) and r1.endswith("|before\n"), repr(r1)
    with open(ready_file, "w") as f:
        f.write("ok")
    while not os.path.exists(finish_file):
        time.sleep(0.1)
    s.sendall(b"after\n")
    r2 = s.recv(4096).decode()
    assert r2.startswith(expected_prefix) and r2.endswith("|after\n"), repr(r2)
    s.close()
    with open(done_file, "w") as f:
        f.write("ok")
  '';

  # Shared pre-start host setup that creates a veth pair `tsim0` <-> `tsim0p`
  # (with `tsim0p` inside netns `peer_proxy`) before `container@proxyct` starts
  # so `systemd-nspawn --network-interface=tsim0` moves `tsim0` into `proxyct`.
  proxyPeerVethSetup = pkgs.writeShellScript "setup-proxy-peer-veth" ''
    set -euo pipefail
    ip=${pkgs.iproute2}/bin/ip
    if ! $ip netns list | grep -qw peer_proxy; then
      $ip netns add peer_proxy
      $ip netns exec peer_proxy $ip link set lo up
      $ip link add tsim0 type veth peer name tsim0p netns peer_proxy
      $ip netns exec peer_proxy $ip addr add 100.64.91.2/24 dev tsim0p
      $ip netns exec peer_proxy $ip -6 addr add fd7a:115c:a1e0::2/64 dev tsim0p nodad
      $ip netns exec peer_proxy $ip link set tsim0p up
    fi
  '';

  # Shared container-side configuration for proxyct's simulated app & peer interface.
  proxyctAppConfig =
    { pkgs, ... }:
    {
      environment.systemPackages = [
        pkgs.iproute2
        pkgs.iputils
        pkgs.python3
      ];
      systemd.services.tsim0-addr = {
        wantedBy = [ "multi-user.target" ];
        after = [ "network-pre.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = pkgs.writeShellScript "tsim0-addr" ''
            set -euo pipefail
            ip=${pkgs.iproute2}/bin/ip
            $ip addr replace 100.64.91.1/24 dev tsim0
            $ip -6 addr replace fd7a:115c:a1e0::1/64 dev tsim0 nodad
            $ip link set tsim0 up
          '';
        };
      };
      systemd.services.app-local-8317 = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${tcpServer} 127.0.0.1 8317 app8317";
      };
      systemd.services.app-peer-8318 = {
        wantedBy = [ "multi-user.target" ];
        after = [ "tsim0-addr.service" ];
        requires = [ "tsim0-addr.service" ];
        serviceConfig.ExecStart = "${tcpServer} 0.0.0.0 8318 peer8318";
      };
    };

  legacyUntrustedMappings = pkgs.writeText "legacy-ts-expose-untrusted" ''
    10.210.1.16 100.64.77.2
  '';

  legacyWaitForSocket = pkgs.writeShellScript "legacy-wait-sock" ''
    for _ in $(${pkgs.coreutils}/bin/seq 1 300); do
      if [ -S /run/proxyct-bridge/api.sock ]; then
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 0.1
    done
    exit 1
  '';
in
pkgs.testers.runNixOSTest {
  name = "extra-tailscale-handover-vm-test";

  nodes.machine =
    { config, lib, ... }:
    {
      imports = [ primitiveModule ];
      options.test = {
        migrated = lib.mkOption {
          type = lib.types.bool;
          default = false;
        };
        eth0Churn = lib.mkOption {
          type = lib.types.bool;
          default = false;
        };
      };
      config = {
        virtualisation.memorySize = 2048;
        networking.hostName = "evalhost";

        environment.systemPackages = [
          pkgs.iproute2
          pkgs.iputils
          pkgs.python3
        ];

        # Set up the peer_proxy veth before container@proxyct starts.
        systemd.services = lib.mkMerge [
          {
            setup-proxy-peer-veth = {
              wantedBy = [ "multi-user.target" ];
              before = [ "container@proxyct.service" ];
              requiredBy = [ "container@proxyct.service" ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${proxyPeerVethSetup}";
              };
            };
          }
          (lib.mkIf (!config.test.migrated) {
            "container@proxyct" = {
              reloadIfChanged = true;
            };

            proxyct-proxy = {
              description = "Legacy localhost proxy into proxyct";
              requires = [
                "proxyct-proxy.socket"
                "container@proxyct.service"
              ];
              after = [
                "proxyct-proxy.socket"
                "container@proxyct.service"
              ];
              reloadIfChanged = true;
              serviceConfig = {
                ExecStartPre = "${legacyWaitForSocket}";
                ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=4096 /run/proxyct-bridge/api.sock";
                ExecReload = "${pkgs.util-linux}/bin/prlimit --pid $MAINPID --nofile=524288:524288";
                LimitNOFILE = 524288;
                PrivateTmp = true;
                PrivateNetwork = false;
              };
            };

            # Legacy untrusted container had NO reloadIfChanged and installed the
            # /24 route in postStart.
            "container@untrusted" = {
              preStart = "${pkgs.coreutils}/bin/install -d -m 0755 /run/untrusted-tailscale/untrusted";
              postStart = "${pkgs.iproute2}/bin/ip route replace 10.210.1.0/24 via 10.210.1.2 src 10.210.1.1";
            };
          })
        ];

        networking.nat = {
          enable = lib.mkDefault true;
          internalInterfaces = lib.mkDefault [ "ve-+" ];
        };

        # --- LEGACY PRE-MIGRATION CONFIGURATION (booted generation) ---
        systemd.tmpfiles.rules = lib.mkIf (!config.test.migrated) [
          "d /var/lib/proxyct/tailscale 0700 root root -"
          "d /run/proxyct-bridge 0755 root root -"
          "d /run/untrusted-tailscale 0755 root root -"
          "d /run/untrusted-tailscale/untrusted 0755 root root -"
        ];

        systemd.sockets.proxyct-proxy = lib.mkIf (!config.test.migrated) {
          description = "Legacy localhost socket bridge for proxyct";
          wantedBy = [ "sockets.target" ];
          listenStreams = [ "127.0.0.1:8317" ];
          socketConfig.Backlog = 4096;
        };

        containers = lib.mkIf (!config.test.migrated) {
          proxyct = {
            autoStart = true;
            timeoutStartSec = "4min";
            privateNetwork = true;
            hostAddress = "10.233.71.1";
            localAddress = "10.233.71.2";
            interfaces = [ "tsim0" ];
            allowedDevices = [
              {
                node = "/dev/net/tun";
                modifier = "rwm";
              }
            ];
            bindMounts = {
              "/var/lib/tailscale" = {
                hostPath = "/var/lib/proxyct/tailscale";
                isReadOnly = false;
              };
              "/run/proxyct-bridge" = {
                hostPath = "/run/proxyct-bridge";
                isReadOnly = false;
              };
            };
            config =
              { pkgs, ... }:
              {
                imports = [ proxyctAppConfig ];
                system.stateVersion = "24.11";
                networking.useHostResolvConf = lib.mkDefault true;
                networking.firewall = {
                  enable = true;
                  trustedInterfaces = [ "lo" ];
                  interfaces = {
                    tailscale0.allowedTCPPorts = [ 8318 ];
                    tsim0.allowedTCPPorts = [ 8318 ];
                  };
                };
                services.tailscale = {
                  enable = true;
                  openFirewall = true;
                };
                systemd.sockets.proxyct-bridge = {
                  description = "Legacy Unix socket for proxyct";
                  wantedBy = [ "sockets.target" ];
                  listenStreams = [ "/run/proxyct-bridge/api.sock" ];
                  socketConfig = {
                    SocketMode = "0660";
                    Backlog = 4096;
                  };
                };
                systemd.services.proxyct-bridge = {
                  description = "Legacy Unix socket bridge for proxyct";
                  after = [
                    "proxyct-bridge.socket"
                    "app-local-8317.service"
                  ];
                  requires = [
                    "proxyct-bridge.socket"
                    "app-local-8317.service"
                  ];
                  reloadIfChanged = true;
                  serviceConfig = {
                    ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --connections-max=4096 127.0.0.1:8317";
                    ExecReload = "${pkgs.util-linux}/bin/prlimit --pid $MAINPID --nofile=524288:524288";
                    LimitNOFILE = 524288;
                    Restart = "on-failure";
                    RestartSec = 2;
                  };
                };
              };
          };

          untrusted = {
            autoStart = true;
            privateNetwork = true;
            hostAddress = "10.210.1.1";
            localAddress = "10.210.1.2";
            enableTun = true;
            bindMounts."/run/tailscale" = {
              hostPath = "/run/untrusted-tailscale/untrusted";
              isReadOnly = false;
            };
            config =
              { pkgs, lib, ... }:
              {
                system.stateVersion = "25.05";
                networking.hostName = "evalhost";
                networking.useHostResolvConf = lib.mkForce false;
                services.resolved.enable = true;
                networking.nameservers = [
                  "1.1.1.1"
                  "9.9.9.9"
                ];
                services.tailscale = {
                  enable = true;
                  useRoutingFeatures = "none";
                  # Userspace networking in test VM so simulated `tailscale0` veth
                  # can coexist with a live running `tailscaled.service`.
                  extraDaemonFlags = [ "--tun=userspace-networking" ];
                };
                systemd.services.tailscaled.serviceConfig.RuntimeDirectoryPreserve = "yes";
                environment.systemPackages = [
                  pkgs.iproute2
                  pkgs.nftables
                  pkgs.python3
                  pkgs.tailscale
                ];
                networking.firewall.enable = false;
                networking.nftables.enable = true;
                networking.nftables.tables.ts_untrusted = {
                  family = "inet";
                  content = ''
                    chain input {
                      type filter hook input priority filter; policy drop;
                      ct state invalid drop
                      ct state established,related accept
                      iifname "lo" accept
                      iifname "eth0" ip saddr 10.210.1.1 icmp type echo-request accept
                    }
                    chain forward {
                      type filter hook forward priority filter; policy drop;
                      ct state invalid drop
                      ct state established,related accept
                      iifname "eth0" oifname "tailscale0" ip saddr 10.210.1.1 ct status dnat ct state new accept
                    }
                    chain output {
                      type filter hook output priority filter; policy accept;
                      ct state established,related accept
                      ct state invalid drop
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
                    }
                  '';
                };
                networking.nftables.tables.ts_untrusted_nat = {
                  family = "ip";
                  content = ''
                    chain postrouting {
                      type nat hook postrouting priority srcnat; policy accept;
                      oifname "tailscale0" masquerade
                    }
                  '';
                };
                systemd.services.ts-forwarding = {
                  wantedBy = [ "multi-user.target" ];
                  after = [ "nftables.service" ];
                  before = [ "ts-expose-sync.service" ];
                  serviceConfig = {
                    Type = "oneshot";
                    RemainAfterExit = true;
                    ExecStart = "${pkgs.procps}/bin/sysctl -w net.ipv4.ip_forward=1";
                  };
                };
                systemd.services.ts-expose-sync = {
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
                        name = "legacy-ts-expose-sync";
                        runtimeInputs = [
                          pkgs.coreutils
                          pkgs.nftables
                        ];
                        text = ''
                          applied="-"
                          while true; do
                            rules=""
                            while IFS=' ' read -r ip tip || [ -n "$ip" ]; do
                              [ -n "$ip" ] || continue
                              rules="$rules
                          iifname \"eth0\" ip daddr $ip dnat to $tip"
                            done < ${legacyUntrustedMappings}
                            if [ "$rules" != "$applied" ]; then
                              nft -f - <<EOF
                          add table ip ts_untrusted_dnat
                          delete table ip ts_untrusted_dnat
                          table ip ts_untrusted_dnat {
                            chain prerouting {
                              type nat hook prerouting priority dstnat; policy accept;
                              $rules
                            }
                          }
                          EOF
                              applied="$rules"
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

        # --- MIGRATED PRIMITIVE-BACKED CONFIGURATION ---
        services.tailscaleContainers = lib.mkIf config.test.migrated {
          proxyct = {
            hostAddress = "10.233.71.1";
            localAddress = "10.233.71.2";
            extraInterfaces = [ "tsim0" ];
            reloadIfChanged = true;
            timeoutStartSec = "4min";
            tailscaleStateDir = "/var/lib/proxyct/tailscale";
            tailscaleSocketDir = null;
            bridgeHostDir = "/run/proxyct-bridge";
            bridgeContainerDir = "/run/proxyct-bridge";
            useHostResolvConf = true;
            blockPrivateEgress = false;
            tailscale = {
              openFirewall = true;
              shieldsUp = false;
            };
            extraAllowedTCPPorts = [ 8318 ];
            exposeToHost = [
              {
                hostPort = 8317;
                hostAddress = "127.0.0.1";
                targetAddress = "127.0.0.1";
                targetPort = 8317;
                socketName = "api.sock";
                hostUnitName = "proxyct-proxy";
                containerUnitName = "proxyct-bridge";
                containerRequires = [ "app-local-8317.service" ];
                containerAfter = [ "app-local-8317.service" ];
              }
            ];
            extraConfig =
              { pkgs, ... }:
              {
                imports = [ proxyctAppConfig ];
                systemd.services.network-addresses-eth0.environment = lib.mkIf config.test.eth0Churn {
                  VMTEST_ETH0_CHURN = "1";
                };
              };
          };

          untrusted = {
            unitPrefix = "untrusted-tailscale-untrusted";
            hostAddress = "10.210.1.1";
            localAddress = "10.210.1.2";
            tailscaleStateDir = null;
            tailscaleSocketDir = "/run/untrusted-tailscale/untrusted";
            useHostResolvConf = false;
            nameservers = [
              "1.1.1.1"
              "9.9.9.9"
            ];
            blockPrivateEgress = true;
            tailscale = {
              hostname = "evalhost";
              shieldsUp = true;
              openFirewall = false;
              useRoutingFeatures = "none";
              extraDaemonFlags = [ "--tun=userspace-networking" ];
            };
            exposePeers.spider = "100.64.77.2";
            legacyDnatTables = [ "ts_untrusted_dnat" ];
            extraConfig =
              { pkgs, ... }:
              {
                environment.systemPackages = [
                  pkgs.iproute2
                  pkgs.python3
                ];
                systemd.services.network-addresses-eth0.environment = lib.mkIf config.test.eth0Churn {
                  VMTEST_ETH0_CHURN = "1";
                };
              };
          };
        };

        specialisation = {
          migrated.configuration = {
            test.migrated = true;
          };
          eth0Churn.configuration = {
            test.migrated = true;
            test.eth0Churn = true;
          };
        };
      };
    };

  testScript = ''
    import shlex

    def in_ct(name, cmd):
        return machine.succeed(f"nixos-container run {name} -- bash -c {shlex.quote(cmd)}")

    def host_pid(unit):
        return machine.succeed(f"systemctl show -p MainPID --value {unit}").strip()

    def tcp_roundtrip(host, port, msg="hello\n", netns=None):
        py = (
            "import socket, sys; "
            "s = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5); "
            "s.sendall(sys.argv[3].encode()); "
            "s.shutdown(socket.SHUT_WR); "
            "chunks = []; "
            "exec('while (c := s.recv(4096)): chunks.append(c)'); "
            "s.close(); "
            "sys.stdout.write(bytes().join(chunks).decode())"
        )
        cmd = f"python3 -c {shlex.quote(py)} {shlex.quote(host)} {port} {shlex.quote(msg)}"
        if netns is not None:
            cmd = f"ip netns exec {shlex.quote(netns)} {cmd}"
        return cmd

    def tcp_expect_blocked(host, port, netns=None):
        py = (
            "import socket, sys\n"
            "try:\n"
            "    s = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=2)\n"
            "    s.close()\n"
            "    sys.exit(1)\n"
            "except OSError:\n"
            "    sys.exit(0)\n"
        )
        cmd = f"python3 -c {shlex.quote(py)} {shlex.quote(host)} {port}"
        if netns is not None:
            cmd = f"ip netns exec {shlex.quote(netns)} {cmd}"
        return cmd

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("container@proxyct.service")
    machine.wait_for_unit("container@untrusted.service")

    with subtest("legacy containers boot with iptables, ts_untrusted tables, and active traffic"):
        # Verify legacy proxyct state.
        assert in_ct("proxyct", "hostname").strip() == "proxyct"
        in_ct("proxyct", "systemctl is-active firewall.service")
        in_ct("proxyct", "systemctl is-active tailscaled.service")
        machine.succeed("echo proxyct-ts-state > /var/lib/proxyct/tailscale/handover.marker")

        # Verify legacy untrusted state & simulated tailscale0 peer.
        assert in_ct("untrusted", "hostname").strip() == "evalhost"
        in_ct("untrusted", "systemctl is-active nftables.service")
        in_ct("untrusted", "systemctl is-active tailscaled.service")
        machine.wait_until_succeeds("test -S /run/untrusted-tailscale/untrusted/tailscaled.sock")
        in_ct("untrusted", "mkdir -p /var/lib/tailscale && echo untrusted-ts-state > /var/lib/tailscale/handover.marker")
        in_ct("untrusted", """
          ip netns add peer_u
          ip link add tailscale0 type veth peer name veth_u netns peer_u
          ip addr add 100.64.77.1/24 dev tailscale0
          ip link set tailscale0 up
          ip netns exec peer_u ip link set lo up
          ip netns exec peer_u ip addr add 100.64.77.2/24 dev veth_u
          ip netns exec peer_u ip link set veth_u up
          ip netns exec peer_u ip route add default via 100.64.77.1
          nohup ip netns exec peer_u ${tcpServer} 100.64.77.2 2323 spider2323 >/tmp/peer_u.log 2>&1 &
        """)
        machine.wait_until_succeeds(
            "nixos-container run untrusted -- nft list table ip ts_untrusted_dnat | grep -q '100.64.77.2'"
        )
        machine.wait_until_succeeds(
            "nixos-container run untrusted -- ip netns exec peer_u ss -ltn | grep -q '100.64.77.2:2323 '"
        )

        # Warm up all three paths and verify baseline traffic before switching.
        assert machine.succeed(tcp_roundtrip("127.0.0.1", 8317, "ok\n")) == "app8317|peer=127.0.0.1|ok\n"
        assert machine.succeed(tcp_roundtrip("100.64.91.1", 8318, "ok\n", netns="peer_proxy")) == "peer8318|peer=100.64.91.2|ok\n"
        assert machine.succeed(tcp_roundtrip("10.210.1.16", 2323, "ok\n")) == "spider2323|peer=100.64.77.1|ok\n"

    with subtest("live switch-to-configuration hands over both containers with zero drops and zero restarts"):
        proxyct_pid_before = host_pid("container@proxyct.service")
        proxyct_bridge_pid_before = host_pid("proxyct-proxy.service")
        proxyct_ts_pid_before = in_ct("proxyct", "systemctl show -p MainPID --value tailscaled.service").strip()

        untrusted_pid_before = host_pid("container@untrusted.service")
        untrusted_ts_pid_before = in_ct("untrusted", "systemctl show -p MainPID --value tailscaled.service").strip()

        assert proxyct_ts_pid_before not in ("", "0"), proxyct_ts_pid_before
        assert untrusted_ts_pid_before not in ("", "0"), untrusted_ts_pid_before

        # Open three long-lived TCP streams across every path before switching:
        # 1. Host 127.0.0.1:8317 -> Unix bridge -> proxyct localhost
        # 2. Simulated Tailscale peer -> proxyct tsim0:8318 (iptables -> nftables transition!)
        # 3. Host -> 10.210.1.16:2323 -> untrusted DNAT + masquerade -> peer_u
        machine.succeed("nohup ${streamProbe} 127.0.0.1 8317 'app8317|' /tmp/s1.ready /tmp/s.finish /tmp/s1.done >/tmp/s1.log 2>&1 &")
        machine.succeed("nohup ip netns exec peer_proxy ${streamProbe} 100.64.91.1 8318 'peer8318|' /tmp/s2.ready /tmp/s.finish /tmp/s2.done >/tmp/s2.log 2>&1 &")
        machine.succeed("nohup ${streamProbe} 10.210.1.16 2323 'spider2323|' /tmp/s3.ready /tmp/s.finish /tmp/s3.done >/tmp/s3.log 2>&1 &")
        machine.wait_until_succeeds("test -f /tmp/s1.ready && test -f /tmp/s2.ready && test -f /tmp/s3.ready")

        out = machine.succeed("/run/booted-system/specialisation/migrated/bin/switch-to-configuration test 2>&1")
        print(out)

        # Neither container nor tailscaled nor host socket-proxyd restarted.
        assert host_pid("container@proxyct.service") == proxyct_pid_before, "container@proxyct restarted!"
        assert host_pid("proxyct-proxy.service") == proxyct_bridge_pid_before, "proxyct-proxy restarted!"
        assert in_ct("proxyct", "systemctl show -p MainPID --value tailscaled.service").strip() == proxyct_ts_pid_before, (
            "proxyct tailscaled restarted!"
        )

        assert host_pid("container@untrusted.service") == untrusted_pid_before, "container@untrusted restarted!"
        assert in_ct("untrusted", "systemctl show -p MainPID --value tailscaled.service").strip() == untrusted_ts_pid_before, (
            "untrusted tailscaled restarted!"
        )

        # Finish all three live TCP streams after the switch.
        machine.succeed("touch /tmp/s.finish")
        machine.wait_until_succeeds("test -f /tmp/s1.done && test -f /tmp/s2.done && test -f /tmp/s3.done")

    with subtest("proxyct keeps hostname, state, and nftables firewall parity (TCP, ICMPv4, ICMPv6)"):
        assert in_ct("proxyct", "cat /etc/hostname").strip() == "proxyct"
        assert in_ct("proxyct", "hostname").strip() == "proxyct"
        assert in_ct("proxyct", "cat /var/lib/tailscale/handover.marker").strip() == "proxyct-ts-state"

        # Legacy firewall.service is gone; nftables.service took over cleanly.
        in_ct("proxyct", "! systemctl is-active firewall.service")
        in_ct("proxyct", "systemctl is-active nftables.service")
        tables = in_ct("proxyct", "nft list tables")
        assert "table inet tailscale_container" in tables, tables

        # New connections work on both 127.0.0.1:8317 and tsim0:8318.
        assert machine.succeed(tcp_roundtrip("127.0.0.1", 8317, "post\n")) == "app8317|peer=127.0.0.1|post\n"
        assert machine.succeed(tcp_roundtrip("100.64.91.1", 8318, "post\n", netns="peer_proxy")) == "peer8318|peer=100.64.91.2|post\n"

        # IPv4 and IPv6 ping over tsim0 succeed (shieldsUp=false parity with NixOS firewall).
        machine.succeed("ip netns exec peer_proxy ping -c 1 -W 2 100.64.91.1")
        machine.succeed("ip netns exec peer_proxy ping -6 -c 1 -W 2 fd7a:115c:a1e0::1")

        # Unexposed port on tsim0 and peer port on eth0 remain blocked.
        machine.succeed(tcp_expect_blocked("100.64.91.1", 8317, netns="peer_proxy"))
        machine.succeed(tcp_expect_blocked("10.233.71.2", 8318))

    with subtest("untrusted cleans up ALL legacy nftables tables, preserves state and route, and survives restart"):
        assert in_ct("untrusted", "cat /etc/hostname").strip() == "evalhost"
        assert in_ct("untrusted", "cat /var/lib/tailscale/handover.marker").strip() == "untrusted-ts-state"
        machine.succeed("test -S /run/untrusted-tailscale/untrusted/tailscaled.sock")

        # Wait for new ts-expose-sync to atomically swap ts_untrusted_dnat -> tailscale_container_dnat.
        machine.wait_until_succeeds(
            "nixos-container run untrusted -- nft list table ip tailscale_container_dnat | grep -q '100.64.77.2'"
        )
        tables = in_ct("untrusted", "nft list tables")
        assert "ts_untrusted" not in tables, f"stale legacy table left behind:\n{tables}"
        assert "table inet tailscale_container" in tables, tables
        assert "table ip tailscale_container_nat" in tables, tables
        assert "table ip tailscale_container_dnat" in tables, tables

        # Routes unit is active and reloadable without dropping the route.
        machine.succeed("systemctl is-active untrusted-tailscale-untrusted-routes.service")
        machine.succeed("ip route show 10.210.1.0/24 | grep -q 'via 10.210.1.2'")
        machine.succeed("systemctl reload untrusted-tailscale-untrusted-routes.service")
        machine.succeed("ip route show 10.210.1.0/24 | grep -q 'via 10.210.1.2'")

        # New host -> peer DNAT connections work; reverse peer -> untrusted/host stays blocked.
        assert machine.succeed(tcp_roundtrip("10.210.1.16", 2323, "post\n")) == "spider2323|peer=100.64.77.1|post\n"
        in_ct("untrusted", tcp_expect_blocked("100.64.77.1", 8318, netns="peer_u"))
        in_ct("untrusted", tcp_expect_blocked("10.210.1.1", 8318, netns="peer_u"))

        # Full container restart re-installs the /24 route via untrusted-tailscale-untrusted-routes.service.
        machine.succeed("systemctl restart container@untrusted.service")
        machine.wait_for_unit("untrusted-tailscale-untrusted-routes.service")
        machine.succeed("ip route show 10.210.1.0/24 | grep -q 'via 10.210.1.2'")

    with subtest("network-addresses-eth0 reloads in place without wiping routes, self-heals broken eth0, and survives restart"):
        # Re-attach peer_u after the container restart above so we can hold a live
        # DNAT TCP stream across a network-addresses-eth0 unit change (like a nixpkgs bump).
        in_ct("untrusted", """
          ip netns add peer_u
          ip link add tailscale0 type veth peer name veth_u netns peer_u
          ip addr add 100.64.77.1/24 dev tailscale0
          ip link set tailscale0 up
          ip netns exec peer_u ip link set lo up
          ip netns exec peer_u ip addr add 100.64.77.2/24 dev veth_u
          ip netns exec peer_u ip link set veth_u up
          ip netns exec peer_u ip route add default via 100.64.77.1
          nohup ip netns exec peer_u ${tcpServer} 100.64.77.2 2323 spider2323 >/tmp/peer_u.log 2>&1 &
        """)
        machine.wait_until_succeeds(
            "nixos-container run untrusted -- ip netns exec peer_u ss -ltn | grep -q '100.64.77.2:2323 '"
        )
        machine.wait_until_succeeds(
            "nixos-container run untrusted -- nft list table ip tailscale_container_dnat | grep -q '100.64.77.2'"
        )

        # Baseline: both containers have host /32 and default routes on eth0 and answer ping.
        machine.succeed("ping -c 1 -W 2 10.210.1.2")
        machine.succeed("ping -c 1 -W 2 10.233.71.2")
        u_routes = in_ct("untrusted", "ip -4 route show dev eth0")
        assert "10.210.1.1" in u_routes and "default via 10.210.1.1" in u_routes, u_routes
        p_routes = in_ct("proxyct", "ip -4 route show dev eth0")
        assert "10.233.71.1" in p_routes and "default via 10.233.71.1" in p_routes, p_routes

        # Simulate a nixpkgs bump changing network-addresses-eth0.service inside both containers
        # while holding a live DNAT stream across untrusted.
        untrusted_pid_before = host_pid("container@untrusted.service")
        proxyct_pid_before = host_pid("container@proxyct.service")
        machine.succeed("nohup ${streamProbe} 10.210.1.16 2323 'spider2323|' /tmp/s4.ready /tmp/s4.finish /tmp/s4.done >/tmp/s4.log 2>&1 &")
        machine.wait_until_succeeds("test -f /tmp/s4.ready")

        out = machine.succeed("/run/booted-system/specialisation/eth0Churn/bin/switch-to-configuration test 2>&1")
        print(out)

        assert host_pid("container@untrusted.service") == untrusted_pid_before, "container@untrusted restarted!"
        assert host_pid("container@proxyct.service") == proxyct_pid_before, "container@proxyct restarted!"
        machine.succeed("touch /tmp/s4.finish")
        machine.wait_until_succeeds("test -f /tmp/s4.done")

        # Routes and ping survive network-addresses-eth0 reload in both containers.
        machine.succeed("ping -c 1 -W 2 10.210.1.2")
        machine.succeed("ping -c 1 -W 2 10.233.71.2")
        u_routes = in_ct("untrusted", "ip -4 route show dev eth0")
        assert "10.210.1.1" in u_routes and "default via 10.210.1.1" in u_routes, u_routes
        p_routes = in_ct("proxyct", "ip -4 route show dev eth0")
        assert "10.233.71.1" in p_routes and "default via 10.233.71.1" in p_routes, p_routes

        # Simulate a container whose eth0 routes were already wiped by an older nixpkgs reload,
        # then verify switching back reloads network-addresses-eth0 and self-heals in place.
        in_ct("untrusted", "ip -4 route del default dev eth0 && ip -4 route del 10.210.1.1 dev eth0")
        machine.fail("ping -c 1 -W 1 10.210.1.2")
        machine.succeed("/run/booted-system/specialisation/migrated/bin/switch-to-configuration test 2>&1")
        assert host_pid("container@untrusted.service") == untrusted_pid_before, "container@untrusted restarted during self-heal!"
        machine.succeed("ping -c 1 -W 2 10.210.1.2")
        assert machine.succeed(tcp_roundtrip("10.210.1.16", 2323, "healed\n")) == "spider2323|peer=100.64.77.1|healed\n"

        # Even a manual systemctl restart of network-addresses-eth0 restores both routes.
        in_ct("untrusted", "systemctl restart network-addresses-eth0.service")
        machine.succeed("ping -c 1 -W 2 10.210.1.2")
        u_routes = in_ct("untrusted", "ip -4 route show dev eth0")
        assert "10.210.1.1" in u_routes and "default via 10.210.1.1" in u_routes, u_routes
        assert machine.succeed(tcp_roundtrip("10.210.1.16", 2323, "restarted\n")) == "spider2323|peer=100.64.77.1|restarted\n"
  '';
}
