# The project the offline-install checks install: a real mkProject call around the
# smallest machine that boots, so the checks spend their time on the installer.
{
  self,
  nixpkgs,
  disko,
}:
self.lib.mkProject {
  inherit self nixpkgs;
  system = "x86_64-linux";
  installModules = [
    disko.nixosModules.disko
    ./machine.nix
  ];
  optionRoots = [ "testMachine" ];
  flakeStyle = "local";
  upstream = "github:Avunu/nixos-install-helper";
  guidedPrompts = [ "hostName" ];
}
