{
  config,
  pkgs,
  plasma-manager,
  nixvim,
  oh-my-pi,
  pi,
  username,
  ip,
  xremap,
  ...
}:
{
  _module.args = { inherit username ip; };
  imports = [
    xremap.homeManagerModules.default
    ../component/home
    ../component/home/desktop
    ./omp.nix
    ./pi/defaults.nix
    ./nixvim.nix
  ];
  xdg.userDirs.enable = true;
}
