# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 the tool-sandbox authors

# ts-exec as a derivation: one .rs file, zero dependencies, static binary.
#
# Used both by flake.nix (`nix build .#ts-exec`) and by a system config
# (`final.callPackage ./ts-exec-pkg.nix { }` in an overlay), so the binary is
# built from the nixpkgs that surrounds it rather than a pinned second one.
#
# The same flags as ts-exec-dev.nix / build.sh.  Plain `rustc` ignores
# RUSTFLAGS, so they go on the command line.
{ lib, stdenv, rustc, glibc }:

stdenv.mkDerivation (finalAttrs: {
  pname = "ts-exec";
  version = "0.1.0";

  src = lib.sourceFilesBySuffices ./. [ ".rs" ];
  dontUnpack = true;

  nativeBuildInputs = [ rustc ];
  buildInputs = [ glibc.static ];

  # Static on purpose: `serve` re-execs itself through
  # /proc/self/exe inside the session namespace, and the call's bwrap must be
  # able to exec the gate before /nix is bound into that namespace.
  rustFlags = ''
    --edition 2021 -O -C strip=symbols
    -C target-feature=+crt-static
    -C link-arg=-L${glibc.static}/lib
  '';

  buildPhase = ''
    runHook preBuild
    rustc ${finalAttrs.rustFlags} -o ts-exec $src/ts-exec.rs
    runHook postBuild
  '';

  doCheck = true;

  # The RUN-payload codec tests: empty argv elements must survive the wire
  # (their loss is what used to kill every tool call of a session with
  # "bwrap: --setenv takes two arguments").  Pure userspace, runs in the
  # build sandbox.
  checkPhase = ''
    runHook preCheck
    rustc --test --edition 2021 -o ts-exec-test $src/ts-exec.rs
    ./ts-exec-test
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -Dm0755 ts-exec $out/bin/ts-exec
    runHook postInstall
  '';

  meta = {
    description = "Shared PID-ns session executor for tool-sandbox";
    homepage = "https://github.com/sss123next/llm-tool-calling-sandbox";
    license = lib.licenses.gpl3Plus;
    # SYS_pidfd_open (and the rest of the hand-written FFI) is x86_64-only
    platforms = [ "x86_64-linux" ];
    mainProgram = "ts-exec";
  };
})
