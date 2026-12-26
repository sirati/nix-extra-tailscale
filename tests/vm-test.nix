# NixOS VM integration test for services.extraTailscale.
#
# Verifies:
# - Multiple concurrent containers (alpha and beta) with independent tailscaled
#   daemons, state dirs, Unix socket bridges, and veth subnets.
# - Inbound TCP bridging (exposeToTailscale): tailscale0 -> Unix socket -> host
#   127.0.0.1, including port remapping and PROXY protocol v1, while eth0 is
#   blocked by container nftables.
# - Outbound TCP bridging (exposeToHost): host 127.0.0.1 -> Unix socket ->
#   container-local services and remote peers on tailscale0, plus tailscaled's
#   SOCKS5 and HTTP proxy ports.
# - L3 peer exposure (exposePeers): host constant IP 10.234.2.16 -> container
#   DNAT + masquerade -> peer over tailscale0, plus /etc/ssh/ssh_config block.
# - Private egress isolation: container cannot connect to host/private IPs over
#   eth0.
# - Unprivileged CLI (list, status, ports, logs via POSIX ACL log mirror) for
#   allowedUsers and denial for unlisted users.
# - Seamless container reload on `switch-to-configuration test` adding a new
#   inbound port without restarting container@alpha or dropping live streams.
{
  pkgs,
  module,
  primitiveModule,
}:
let
  tcpServer = pkgs.writeScript "test-tcp-server" ''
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
                reply = f"{tag}|peer={addr[0]}|".encode() + data
                conn.sendall(reply)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((bind_host, bind_port))
    srv.listen(64)
    while True:
        conn, addr = srv.accept()
        threading.Thread(target=handle, args=(conn, addr), daemon=True).start()
  '';

  streamProbe = pkgs.writeScript "test-stream-probe" ''
    #!${pkgs.python3}/bin/python3
    import os
    import socket
    import time

    s = socket.create_connection(("127.0.0.1", 18080), timeout=5)
    s.sendall(b"before\n")
    r1 = s.recv(4096).decode()
    assert r1 == "cont18080|peer=127.0.0.1|before\n", r1
    with open("/tmp/stream.ready", "w") as f:
        f.write("ok")
    while not os.path.exists("/tmp/stream.finish"):
        time.sleep(0.1)
    s.sendall(b"after\n")
    r2 = s.recv(4096).decode()
    assert r2 == "cont18080|peer=127.0.0.1|after\n", r2
    s.close()
    with open("/tmp/stream.done", "w") as f:
        f.write("ok")
  '';
in
pkgs.testers.runNixOSTest {
  name = "extra-tailscale-vm-test";

  nodes.machine =
    { lib, ... }:
    {
      imports = [
        module
        primitiveModule
      ];
      virtualisation.memorySize = 2048;

      environment.systemPackages = [
        pkgs.iproute2
        pkgs.python3
      ];

      users.users.alice = {
        isNormalUser = true;
      };
      users.users.bob = {
        isNormalUser = true;
      };

      # Host-side echo servers that alpha exposes over its Tailscale interface.
      systemd.services = {
        host-echo-9000 = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${tcpServer} 127.0.0.1 9000 host9000";
        };
        host-echo-9101 = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${tcpServer} 127.0.0.1 9101 host9101";
        };
        host-echo-9102 = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${tcpServer} 127.0.0.1 9102 host9102";
        };
        host-echo-9003 = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${tcpServer} 127.0.0.1 9003 host9003";
        };
      };

      services.extraTailscale.containers = {
        alpha = {
          index = 1;
          allowedUsers = [ "alice" ];
          socks5ProxyPort = 11055;
          httpProxyPort = 11056;
          exposeToTailscale = [
            9000
            {
              tailscalePort = 9001;
              hostPort = 9101;
            }
            {
              tailscalePort = 9002;
              hostPort = 9102;
              proxyProtocol = "v1";
            }
          ];
          exposeToHost = [
            18080
            {
              hostPort = 18081;
              targetAddress = "127.0.0.1";
              targetPort = 8081;
            }
            {
              hostPort = 18082;
              targetAddress = "100.64.99.2";
              targetPort = 8082;
            }
          ];
          extraConfig =
            { pkgs, ... }:
            {
              environment.systemPackages = [
                pkgs.iproute2
                pkgs.python3
              ];
              systemd.services.container-echo-18080 = {
                wantedBy = [ "multi-user.target" ];
                serviceConfig.ExecStart = "${tcpServer} 127.0.0.1 18080 cont18080";
              };
              systemd.services.container-echo-8081 = {
                wantedBy = [ "multi-user.target" ];
                serviceConfig.ExecStart = "${tcpServer} 127.0.0.1 8081 cont8081";
              };
            };
        };

        beta = {
          index = 2;
          exposePeers = {
            simpeer = {
              peer = "100.64.88.2";
              ssh = {
                User = "deploy";
                IdentitiesOnly = "yes";
              };
            };
          };
          extraConfig =
            { pkgs, ... }:
            {
              environment.systemPackages = [
                pkgs.iproute2
                pkgs.python3
              ];
            };
        };
      };

      specialisation.addedPort.configuration = {
        services.extraTailscale.containers.alpha.exposeToTailscale = lib.mkForce [
          9000
          {
            tailscalePort = 9001;
            hostPort = 9101;
          }
          {
            tailscalePort = 9002;
            hostPort = 9102;
            proxyProtocol = "v1";
          }
          9003
        ];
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
    machine.wait_for_unit("container@alpha.service")
    machine.wait_for_unit("container@beta.service")
    machine.wait_for_unit("extra-tailscale-beta-routes.service")
    machine.wait_for_unit("extra-tailscale-log-mirror-alpha.service")

    with subtest("tailscaled starts cleanly inside both containers and exposes read-only socket"):
        machine.wait_until_succeeds("test -S /run/extra-tailscale/alpha/tailscale/tailscaled.sock")
        machine.wait_until_succeeds("test -S /run/extra-tailscale/beta/tailscale/tailscaled.sock")
        in_ct("alpha", "systemctl is-active tailscaled.service")
        in_ct("beta", "systemctl is-active tailscaled.service")
        # Verify tailscaled's built-in SOCKS5 and HTTP proxy ports are listening
        # inside alpha and bridged out to host 127.0.0.1.
        machine.wait_until_succeeds("nixos-container run alpha -- ss -ltn | grep -q '127.0.0.1:11055 '")
        machine.wait_until_succeeds("nixos-container run alpha -- ss -ltn | grep -q '127.0.0.1:11056 '")
        machine.succeed("ss -ltn | grep -q '127.0.0.1:11055 '")
        machine.succeed("ss -ltn | grep -q '127.0.0.1:11056 '")
        # SOCKS5 handshake: send client greeting (VER=5, NMETHODS=1, NOAUTH=0), expect 0x05 0x00.
        socks_reply = machine.succeed(
            "python3 -c 'import socket; s=socket.create_connection((\"127.0.0.1\", 11055), timeout=5); "
            "s.sendall(b\"\\x05\\x01\\x00\"); print(s.recv(2).hex()); s.close()'"
        ).strip()
        assert socks_reply == "0500", f"unexpected SOCKS5 reply: {socks_reply}"

    with subtest("unprivileged CLI, log mirror ACLs, and SSH config generation"):
        out = machine.succeed("su - alice -c 'extra-tailscale list'")
        assert "alpha" in out and "beta" in out, out
        assert "shields-up=false" in out and "shields-up=true" in out, out
        ports_out = machine.succeed("su - alice -c 'extra-tailscale alpha ports'")
        assert "tailscale:9000 -> host 127.0.0.1:9000" in ports_out, ports_out
        assert "host 127.0.0.1:18080 -> container 127.0.0.1:18080" in ports_out, ports_out
        assert "(socks5)" in ports_out and "(http-proxy)" in ports_out, ports_out
        # Read-only status via bind-mounted tailscaled.sock without sudo.
        status_out = machine.succeed("su - alice -c 'extra-tailscale alpha status'")
        assert "=== Container alpha" in status_out, status_out
        # Log mirror readable by allowedUser alice with real entries and zero restarts, denied to bob.
        machine.wait_until_succeeds("su - alice -c 'extra-tailscale alpha logs -u tailscaled.service' | grep -qi 'tailscale'")
        restarts = machine.succeed("systemctl show -p NRestarts --value extra-tailscale-log-mirror-alpha.service").strip()
        assert restarts == "0", f"log mirror restarted: {restarts}"
        machine.fail("su - bob -c 'test -r /var/log/extra-tailscale/alpha'")
        # /etc/ssh/ssh_config contains the generated exposePeers entry for beta.
        ssh_cfg = machine.succeed("cat /etc/ssh/ssh_config")
        assert "Host beta-simpeer" in ssh_cfg, ssh_cfg
        assert "HostName 10.234.2.16" in ssh_cfg, ssh_cfg
        assert "User deploy" in ssh_cfg, ssh_cfg

    with subtest("exposeToHost bridges host 127.0.0.1 to container-local services"):
        r1 = machine.succeed(tcp_roundtrip("127.0.0.1", 18080, "ping1\n"))
        assert r1 == "cont18080|peer=127.0.0.1|ping1\n", r1
        r2 = machine.succeed(tcp_roundtrip("127.0.0.1", 18081, "ping2\n"))
        assert r2 == "cont8081|peer=127.0.0.1|ping2\n", r2

    with subtest("private egress isolation blocks container -> host over eth0"):
        in_ct("alpha", tcp_expect_blocked("10.234.1.1", 9000))
        in_ct("alpha", tcp_expect_blocked("10.234.2.2", 9000))

    with subtest("switch-to-configuration reloads container@alpha without restarting tailscaled or dropping live stream"):
        alpha_pid_before = host_pid("container@alpha.service")
        host_bridge_pid_before = host_pid("extra-tailscale-alpha-out-18080.service")
        tailscaled_pid_before = in_ct("alpha", "systemctl show -p MainPID --value tailscaled.service").strip()
        assert tailscaled_pid_before not in ("", "0"), tailscaled_pid_before

        # Hold a live TCP connection open across 127.0.0.1:18080 during the switch.
        machine.succeed("nohup ${streamProbe} >/tmp/stream.log 2>&1 &")
        machine.wait_until_succeeds("test -f /tmp/stream.ready")

        out = machine.succeed("/run/booted-system/specialisation/addedPort/bin/switch-to-configuration test 2>&1")
        print(out)

        assert host_pid("container@alpha.service") == alpha_pid_before, "container@alpha restarted!"
        assert host_pid("extra-tailscale-alpha-out-18080.service") == host_bridge_pid_before, "out-18080 bridge restarted!"
        tailscaled_pid_after = in_ct("alpha", "systemctl show -p MainPID --value tailscaled.service").strip()
        assert tailscaled_pid_after == tailscaled_pid_before, (
            f"tailscaled restarted during reload: {tailscaled_pid_before} -> {tailscaled_pid_after}"
        )

        # Finish the live stream and verify zero interruption.
        machine.succeed("touch /tmp/stream.finish")
        machine.wait_until_succeeds("test -f /tmp/stream.done")

    # Stop tailscaled inside both containers and attach simulated tailscale0
    # veth interfaces to separate peer namespaces so we can verify real TCP
    # traffic across tailscale0 (including port 9003 added by the live reload)
    # in an offline VM.
    with subtest("simulate tailscale0 interfaces for alpha and beta"):
        in_ct("alpha", """
          systemctl stop tailscaled.service
          ip netns add peer_a
          ip link add tailscale0 type veth peer name veth_a netns peer_a
          ip addr add 100.64.99.1/24 dev tailscale0
          ip link set tailscale0 up
          ip netns exec peer_a ip link set lo up
          ip netns exec peer_a ip addr add 100.64.99.2/24 dev veth_a
          ip netns exec peer_a ip link set veth_a up
          ip netns exec peer_a ip route add default via 100.64.99.1
          nohup ip netns exec peer_a ${tcpServer} 100.64.99.2 8082 peera8082 >/tmp/peer_a.log 2>&1 &
        """)
        in_ct("beta", """
          systemctl stop tailscaled.service
          ip netns add peer_b
          ip link add tailscale0 type veth peer name veth_b netns peer_b
          ip addr add 100.64.88.1/24 dev tailscale0
          ip link set tailscale0 up
          ip netns exec peer_b ip link set lo up
          ip netns exec peer_b ip addr add 100.64.88.2/24 dev veth_b
          ip netns exec peer_b ip link set veth_b up
          ip netns exec peer_b ip route add default via 100.64.88.1
          nohup ip netns exec peer_b ${tcpServer} 100.64.88.2 7777 peerb7777 >/tmp/peer_b.log 2>&1 &
        """)
        # Wait for peer echo servers and beta's ts-expose-sync DNAT rule.
        machine.wait_until_succeeds(
            "nixos-container run alpha -- ip netns exec peer_a ss -ltn | grep -q '100.64.99.2:8082 '"
        )
        machine.wait_until_succeeds(
            "nixos-container run beta -- ip netns exec peer_b ss -ltn | grep -q '100.64.88.2:7777 '"
        )
        machine.wait_until_succeeds(
            "nixos-container run beta -- nft list table ip tailscale_container_dnat | grep -q '100.64.88.2'"
        )

    with subtest("exposeToTailscale forwards tailscale0 ports (including reloaded 9003) to host 127.0.0.1 and blocks eth0"):
        r9000 = in_ct("alpha", tcp_roundtrip("100.64.99.1", 9000, "from-ts\n", netns="peer_a"))
        assert r9000 == "host9000|peer=127.0.0.1|from-ts\n", repr(r9000)

        r9001 = in_ct("alpha", tcp_roundtrip("100.64.99.1", 9001, "remapped\n", netns="peer_a"))
        assert r9001 == "host9101|peer=127.0.0.1|remapped\n", repr(r9001)

        r9002 = in_ct("alpha", tcp_roundtrip("100.64.99.1", 9002, "with-pp\n", netns="peer_a"))
        assert "PROXY TCP4 100.64.99.2 100.64.99.1 " in r9002 and "with-pp\n" in r9002, repr(r9002)

        r9003 = in_ct("alpha", tcp_roundtrip("100.64.99.1", 9003, "after-reload\n", netns="peer_a"))
        assert r9003 == "host9003|peer=127.0.0.1|after-reload\n", repr(r9003)

        # Unexposed container port must be rejected on tailscale0.
        in_ct("alpha", tcp_expect_blocked("100.64.99.1", 18080, netns="peer_a"))

        # Exposed port must NOT be reachable from eth0 (host veth).
        machine.succeed(tcp_expect_blocked("10.234.1.2", 9000))

    with subtest("exposeToHost forwards host 127.0.0.1 to remote peer over tailscale0"):
        r_peer = machine.succeed(tcp_roundtrip("127.0.0.1", 18082, "to-peer\n"))
        assert r_peer == "peera8082|peer=100.64.99.1|to-peer\n", repr(r_peer)

    with subtest("exposePeers L3 DNAT forwards host constant IP to beta peer and blocks reverse"):
        r_dnat = machine.succeed(tcp_roundtrip("10.234.2.16", 7777, "via-dnat\n"))
        assert r_dnat == "peerb7777|peer=100.64.88.1|via-dnat\n", repr(r_dnat)
        # Reverse direction from peer_b into beta/host must be blocked.
        in_ct("beta", tcp_expect_blocked("100.64.88.1", 9000, netns="peer_b"))
        in_ct("beta", tcp_expect_blocked("10.234.2.1", 9000, netns="peer_b"))
  '';
}
