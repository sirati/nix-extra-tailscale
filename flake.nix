{
  description = "Isolated systemd-nspawn Tailscale container primitive and prebuilt extra-tailscale NixOS module";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    {
      self,
      nixpkgs,
      ...
    }:
    let
      systems = [
        "aarch64-linux"
        "x86_64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      # Reusable helpers for downstream modules building on nixosModules.primitive.
      lib = {
        mkCli = import ./nix/cli.nix;
      };

      nixosModules = {
        # Low-level primitive: services.tailscaleContainers.<name> (installs no host CLI).
        # Exported as paths (not `import`ed lambdas) so NixOS deduplicates
        # repeated imports across multiple downstream modules.
        primitive = ./nix/primitive.nix;
        # Prebuilt module built on primitive: services.extraTailscale + `extra-tailscale` CLI.
        extraTailscale = ./nix/extra-tailscale.nix;
        default = ./nix/extra-tailscale.nix;
      };

      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          eval-tests = import ./tests/eval-tests.nix {
            inherit pkgs nixpkgs;
            primitiveModule = self.nixosModules.primitive;
            extraTailscaleModule = self.nixosModules.extraTailscale;
            inherit (self.lib) mkCli;
          };
        }
        // nixpkgs.lib.optionalAttrs (system == "x86_64-linux") {
          vm-test = import ./tests/vm-test.nix {
            inherit pkgs;
            module = self.nixosModules.default;
            primitiveModule = self.nixosModules.primitive;
          };
          handover-vm-test = import ./tests/handover-vm-test.nix {
            inherit pkgs;
            primitiveModule = self.nixosModules.primitive;
          };
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.nixfmt
            ];
          };
        }
      );
    };
}
