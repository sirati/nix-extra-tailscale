# Fast evaluation-time tests for services.extraTailscale assertions and defaults.
{
  pkgs,
  nixpkgs,
  module,
}:
let
  inherit (pkgs) lib;

  evalWith =
    extra:
    nixpkgs.lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        module
        {
          # Minimal host stubs so assertions can be evaluated without hardware config.
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "nodev";
            fsType = "ext4";
          };
          networking.hostName = "evalhost";
          system.stateVersion = "25.05";
        }
        extra
      ];
    };

  failedAssertions =
    extra: map (a: a.message) (lib.filter (a: !a.assertion) (evalWith extra).config.assertions);

  cases = [
    {
      name = "valid-single-container-defaults";
      ok =
        let
          eval = evalWith {
            services.extraTailscale.containers.peer2 = {
              exposeToTailscale = [ 9000 ];
            };
          };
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
          eval = evalWith {
            services.extraTailscale.containers.foreign = {
              exposePeers.nas = "nas.tail1234.ts.net";
            };
          };
          c = eval.config.services.extraTailscale.containers.foreign;
        in
        (lib.filter (a: !a.assertion) eval.config.assertions) == [ ] && c.tailscale.shieldsUp == true;
      msg = "expected outbound-only container to default shieldsUp=true";
    }
    {
      name = "reject-long-container-name";
      ok = lib.any (m: lib.hasInfix "<= 11 characters" m) (failedAssertions {
        services.extraTailscale.containers.toolongname12 = { };
      });
      msg = "expected containerName > 11 chars to fail assertion";
    }
    {
      name = "reject-duplicate-host-address";
      ok = lib.any (m: lib.hasInfix "unique hostAddress" m) (failedAssertions {
        services.extraTailscale.containers = {
          a = { };
          b = { };
        };
      });
      msg = "expected two containers without distinct index/hostAddress to fail assertion";
    }
    {
      name = "reject-shields-up-with-inbound";
      ok = lib.any (m: lib.hasInfix "shieldsUp cannot be true" m) (failedAssertions {
        services.extraTailscale.containers.bad = {
          exposeToTailscale = [ 9000 ];
          tailscale.shieldsUp = true;
        };
      });
      msg = "expected shieldsUp=true with exposeToTailscale to fail assertion";
    }
    {
      name = "reject-duplicate-outbound-host-port";
      ok = lib.any (m: lib.hasInfix "duplicate host listen address:port" m) (failedAssertions {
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
      });
      msg = "expected duplicate host listen port across containers to fail assertion";
    }
    {
      name = "reject-duplicate-inbound-port-in-container";
      ok = lib.any (m: lib.hasInfix "duplicate tailscalePort" m) (failedAssertions {
        services.extraTailscale.containers.dup = {
          exposeToTailscale = [
            9000
            {
              tailscalePort = 9000;
              hostPort = 9001;
            }
          ];
        };
      });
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
