# Evaluation-time tests for nixosModules.primitive, nixosModules.extraTailscale, and lib.mkCli.
{
  pkgs,
  nixpkgs,
  primitiveModule,
  extraTailscaleModule,
  mkCli,
}:
let
  inherit (pkgs) lib;

  evalWith =
    modules:
    nixpkgs.lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        {
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "nodev";
            fsType = "ext4";
          };
          networking.hostName = "evalhost";
          system.stateVersion = "25.05";
        }
      ]
      ++ modules;
    };

  failedAssertions =
    modules: map (a: a.message) (lib.filter (a: !a.assertion) (evalWith modules).config.assertions);

  hasPackageNamed =
    eval: name:
    lib.any (
      p: (p.name or "") == name || (p.pname or "") == name
    ) eval.config.environment.systemPackages;

  cases = [
    {
      name = "primitive-installs-no-extra-tailscale-cli";
      ok =
        let
          eval = evalWith [
            primitiveModule
            {
              services.tailscaleContainers.custom = {
                hostAddress = "10.233.71.1";
                localAddress = "10.233.71.2";
                tailscaleStateDir = null;
                tailscaleSocketDir = null;
                blockPrivateEgress = false;
                extraAllowedTCPPorts = [ 8318 ];
                exposeToHost = [
                  {
                    hostPort = 8317;
                    socketName = "api.sock";
                    hostUnitName = "custom-proxy";
                    containerUnitName = "custom-bridge";
                  }
                ];
              };
            }
          ];
          c = eval.config.services.tailscaleContainers.custom;
        in
        (lib.filter (a: !a.assertion) eval.config.assertions) == [ ]
        && !(hasPackageNamed eval "extra-tailscale")
        && c.tailscale.shieldsUp == false
        && eval.config.containers.custom.config.networking.hostName == "custom"
        && eval.config.containers.custom.config.networking.defaultGateway.address == "10.233.71.1"
        && eval.config.containers.custom.config.networking.defaultGateway.interface == "eth0"
        && eval.config.containers.custom.config.systemd.services.network-addresses-eth0.reloadIfChanged
        && (eval.config.systemd.sockets ? custom-proxy)
        && (eval.config.systemd.services ? custom-proxy)
        && !(eval.config.containers.custom.bindMounts ? "/var/lib/tailscale")
        && !(eval.config.containers.custom.bindMounts ? "/run/tailscale");
      msg = "expected primitive module to pass without installing extra-tailscale CLI, overriding container hostname, or null bindMounts";
    }
    {
      name = "reject-invalid-legacy-dnat-table";
      ok = lib.any (m: lib.hasInfix "valid nftables table names" m) (failedAssertions [
        primitiveModule
        {
          services.tailscaleContainers.bad = {
            hostAddress = "10.210.2.1";
            localAddress = "10.210.2.2";
            legacyDnatTables = [ "bad; drop" ];
          };
        }
      ]);
      msg = "expected invalid legacyDnatTables entry to fail assertion";
    }
    {
      name = "primitive-and-prebuilt-coexist-with-mkCli";
      ok =
        let
          eval = evalWith [
            primitiveModule
            primitiveModule
            extraTailscaleModule
            (
              {
                config,
                pkgs,
                lib,
                ...
              }:
              let
                customCli = mkCli {
                  inherit pkgs lib;
                  commandName = "my-custom-ts";
                  containers = [
                    {
                      logicalName = "gw";
                      container = config.services.tailscaleContainers.gw;
                    }
                  ];
                };
              in
              {
                services.tailscaleContainers.gw = {
                  hostAddress = "10.210.1.1";
                  localAddress = "10.210.1.2";
                  tailscaleStateDir = null;
                  exposePeers.box = "box.tailnet.ts.net";
                };
                services.extraTailscale.containers.peer2 = {
                  index = 1;
                  exposeToTailscale = [ 9000 ];
                };
                environment.systemPackages = [ customCli.package ];
              }
            )
          ];
        in
        (lib.filter (a: !a.assertion) eval.config.assertions) == [ ]
        && (hasPackageNamed eval "extra-tailscale")
        && (hasPackageNamed eval "my-custom-ts")
        && (eval.config.services.tailscaleContainers.gw.computed.peerMappings != [ ])
        &&
          (builtins.head eval.config.services.tailscaleContainers.gw.computed.peerMappings).ip
          == "10.210.1.16";
      msg = "expected primitive container, extraTailscale container, and mkCli wrapper to coexist cleanly";
    }
    {
      name = "extra-tailscale-cli-can-be-disabled";
      ok =
        let
          eval = evalWith [
            extraTailscaleModule
            {
              services.extraTailscale = {
                cli.enable = false;
                containers.peer2.exposeToTailscale = [ 9000 ];
              };
            }
          ];
        in
        (lib.filter (a: !a.assertion) eval.config.assertions) == [ ]
        && !(hasPackageNamed eval "extra-tailscale");
      msg = "expected services.extraTailscale.cli.enable = false to omit extra-tailscale CLI";
    }
    {
      name = "valid-single-container-defaults";
      ok =
        let
          eval = evalWith [
            extraTailscaleModule
            {
              services.extraTailscale.containers.peer2 = {
                exposeToTailscale = [ 9000 ];
              };
            }
          ];
          c = eval.config.services.extraTailscale.containers.peer2;
        in
        (lib.filter (a: !a.assertion) eval.config.assertions) == [ ]
        && c.tailscale.shieldsUp == false
        && c.hostAddress == "10.234.1.1"
        && c.localAddress == "10.234.1.2"
        && c.reloadIfChanged == true
        && c.blockPrivateEgress == true;
      msg = "expected single inbound container defaults to pass assertions with shieldsUp=false";
    }
    {
      name = "outbound-only-defaults-shields-up";
      ok =
        let
          eval = evalWith [
            extraTailscaleModule
            {
              services.extraTailscale.containers.foreign = {
                exposePeers.nas = "nas.tail1234.ts.net";
              };
            }
          ];
          c = eval.config.services.extraTailscale.containers.foreign;
        in
        (lib.filter (a: !a.assertion) eval.config.assertions) == [ ] && c.tailscale.shieldsUp == true;
      msg = "expected outbound-only container to default shieldsUp=true";
    }
    {
      name = "reject-long-container-name";
      ok = lib.any (m: lib.hasInfix "<= 11 characters" m) (failedAssertions [
        extraTailscaleModule
        {
          services.extraTailscale.containers.toolongname12 = { };
        }
      ]);
      msg = "expected containerName > 11 chars to fail assertion";
    }
    {
      name = "reject-duplicate-host-address";
      ok = lib.any (m: lib.hasInfix "unique hostAddress" m) (failedAssertions [
        extraTailscaleModule
        {
          services.extraTailscale.containers = {
            a = { };
            b = { };
          };
        }
      ]);
      msg = "expected two containers without distinct index/hostAddress to fail assertion";
    }
    {
      name = "reject-shields-up-with-inbound";
      ok = lib.any (m: lib.hasInfix "shieldsUp cannot be true" m) (failedAssertions [
        extraTailscaleModule
        {
          services.extraTailscale.containers.bad = {
            exposeToTailscale = [ 9000 ];
            tailscale.shieldsUp = true;
          };
        }
      ]);
      msg = "expected shieldsUp=true with exposeToTailscale to fail assertion";
    }
    {
      name = "reject-duplicate-outbound-host-port";
      ok = lib.any (m: lib.hasInfix "duplicate host listen address:port" m) (failedAssertions [
        extraTailscaleModule
        {
          services.extraTailscale.containers = {
            a = {
              index = 1;
              exposeToHost = [ 18080 ];
            };
            b = {
              index = 2;
              socks5ProxyPort = 18080;
            };
          };
        }
      ]);
      msg = "expected duplicate host listen port across containers to fail assertion";
    }
    {
      name = "reject-duplicate-inbound-port-in-container";
      ok = lib.any (m: lib.hasInfix "duplicate tailscalePort" m) (failedAssertions [
        extraTailscaleModule
        {
          services.extraTailscale.containers.dup = {
            exposeToTailscale = [
              9000
              {
                tailscalePort = 9000;
                hostPort = 9001;
              }
            ];
          };
        }
      ]);
      msg = "expected duplicate tailscalePort inside one container to fail assertion";
    }
  ];

  failures = lib.filter (c: !c.ok) cases;
in
assert lib.assertMsg (failures == [ ]) (
  "eval-tests failed:\n" + lib.concatMapStringsSep "\n" (f: "  - ${f.name}: ${f.msg}") failures
);
pkgs.runCommand "extra-tailscale-eval-tests" { } ''
  echo "All ${toString (lib.length cases)} eval-test cases passed." > $out
''
