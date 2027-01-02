# The zigdoc package. The Zig dependencies are one directory from the shared
# `zigPackages` fixed-output derivation: `zig build --fetch=all` assembles it,
# and one hash covers every dependency. `just nix-hash` prints the new hash
# after a bump.
{
  lib,
  zig_0_17,
  zigPackages,
  zigPackage,
}:
let
  packageSet = zigPackages {
    zig = zig_0_17;
    src = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions [
        ../build.zig
        ../build.zig.zon
      ];
    };
    hash = "sha256-pQpattmS9VmO3ZIQUFn66az8GSmB4IvYhTTCFn6SUmo=";
  };
in
zigPackage {
  pname = "zigdoc";
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      ../build_reference.zig
      ../src
    ];
  };
  zig = zig_0_17;
  inherit packageSet;
  passVersion = true;
  meta = {
    description = "A command-line tool to view documentation for Zig standard library symbols";
    homepage = "https://github.com/baskingspot/zigdoc";
    license = lib.licenses.mit;
    mainProgram = "zigdoc";
  };
}
