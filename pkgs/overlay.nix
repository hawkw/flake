final: prev: {
  ckan-1_29 = prev.callPackage ./ckan-1_29.nix { };
  humility = prev.callPackage ./humility.nix { };
  prometheusMdns = prev.callPackage ./prometheus-mdns.nix { };
  technic-launcher = prev.callPackage ./technic-launcher.nix { };
  xfel = prev.callPackage ./xfel.nix { };
  gnomeExtensions.pop-shell = prev.callPackage ./pop-shell { };
  gnomeExtensions.snap-shell = prev.callPackage ./snap-shell { };
}
