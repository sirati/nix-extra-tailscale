{
  description = "Isolated systemd-nspawn NixOS containers with dedicated Tailscale instances and bidirectional port bridging";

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
      nixosModules = {
        default = import ./nix/module.nix;
        extraTailscale = import ./nix/module.nix;
      };

      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          eval-tests = import ./tests/eval-tests.nix {
            inherit pkgs nixpkgs;
            module = self.nixosModules.default;
          };
        }
        // nixpkgs.lib.optionalAttrs (system == "x86_64-linux") {
          vm-test = import ./tests/vm-test.nix {
            inherit pkgs;
            module = self.nixosModules.default;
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
