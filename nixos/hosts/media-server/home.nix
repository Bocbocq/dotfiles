{pkgs, ...}: {
  imports = [
    ../../home/core.nix
    ../../home/tools.nix
    ../../home/dev.nix
    ../../home/shell.nix
  ];
}
