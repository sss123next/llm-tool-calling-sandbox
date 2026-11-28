# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors

# ts-exec — the session executor that lives next to tool-sandbox.
#
#   nix build .#ts-exec            # ./result/bin/ts-exec
#   nix profile install .#ts-exec  # tool-sandbox finds it through $PATH
#   nix develop                    # the build shell (same as -f ts-exec-dev.nix)
#   nix flake show .
#
# Only the binary is packaged on purpose: tool-sandbox resolves it as
# $TS_EXEC -> next to the script -> $PATH, and the wrapper scripts belong to
# wherever the cgroup pool was set up, not to a read-only store path.
{
  description = "ts-exec: shared PID-ns session executor for tool-sandbox";

  # Same convention as `import <nixpkgs> { }` in ts-exec-dev.nix: resolve
  # nixpkgs through the local registry, so the binary is built against the
  # nixpkgs (and the mirror) the surrounding system already uses.  Override
  # with `-i nixpkgs=flake:_` or `--override-input` when you want another one.
  inputs.nixpkgs.url = "flake:nixpkgs";

  outputs = { self, nixpkgs }:
    let
      # ts-exec.rs declares its FFI by hand, syscall numbers included
      # (SYS_pidfd_open = 434), so it is x86_64-only.
      systems = [ "x86_64-linux" ];
      eachSystem = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = eachSystem (pkgs:
        let
          ts-exec = pkgs.callPackage ./ts-exec-pkg.nix { };
        in
        {
          inherit ts-exec;
          default = ts-exec;
        });

      # For a system config that already has nixpkgs: build the binary with
      # the system's own nixpkgs instead of a second instance.
      overlays.default = final: prev: {
        ts-exec = final.callPackage ./ts-exec-pkg.nix { };
      };

      devShells = eachSystem (pkgs: {
        default = import ./ts-exec-dev.nix { inherit pkgs; };
      });

      formatter = eachSystem (pkgs: pkgs.nixfmt-rfc-style);
    };
}
