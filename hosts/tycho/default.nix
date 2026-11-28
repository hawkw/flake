{ nixos-raspberrypi, ... }:

{
  system = "aarch64-linux";

  specialArgs = { inherit nixos-raspberrypi; };

  modules = [
    ./configuration.nix
    nixos-raspberrypi.nixosModules.raspberry-pi-3.base
    nixos-raspberrypi.nixosModules.usb-gadget-ethernet
  ];

  home.modules = [ ./home.nix ];
}
