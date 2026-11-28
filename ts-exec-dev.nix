# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors

# Dev shell for building ts-exec (static, portable) on NixOS.
#
#   nix develop -f ts-exec-dev.nix --command \
#     rustc --edition 2021 -O -C strip=symbols -o ts-exec ts-exec.rs
#
# RUSTFLAGS carries the static-link setup; plain `rustc` inside the shell works.
{ pkgs ? import <nixpkgs> { } }:
pkgs.mkShell {
  packages = [ pkgs.gcc pkgs.rustc ];

  env.GLIBIC_STATIC = "${pkgs.glibc.static}";
  # NB: plain `rustc` here ignores RUSTFLAGS — put flags on the command line:
  #   rustc --edition 2021 -O -C strip=symbols -C target-feature=+crt-static \
  #         -C link-arg=-L$GLIBIC_STATIC/lib -o ts-exec ts-exec.rs
  env.BUILD_CMD = ''rustc --edition 2021 -O -C strip=symbols -C target-feature=+crt-static -C link-arg=-L${pkgs.glibc.static}/lib -o ts-exec ts-exec.rs'';

  shellHook = ''
    echo "ts-exec build shell: rustc $(rustc --version | cut -d' ' -f2)"
    echo "run: \$BUILD_CMD"
  '';
}
