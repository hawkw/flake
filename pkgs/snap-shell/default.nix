{ stdenv
, lib
, fetchFromGitHub
, glib
, gjs
, typescript
, unstableGitUpdater
,
}:

let
  extensionUuid = "snap-shell@siddh.me";
in
stdenv.mkDerivation {
  pname = "gnome-shell-extension-snap-shell";
  version = "1.2.0-unstable-2026-12-14";

  src = fetchFromGitHub {
    owner = "siddhpant";
    repo = "snap-shell";
    rev = "81852f4d43f04b9ed961de2055f5b7c30d1647fb";
    hash = "sha256-SclcWgCC99UCCLT+x6Ka+DjUAY/ZNCIKTT0JYfaEZFI=";
  };

  nativeBuildInputs = [
    glib
    gjs
    typescript
  ];

  buildInputs = [ gjs ];

  patches = [
    ./fix-gjs.patch
  ];

  makeFlags = [ "XDG_DATA_HOME=$(out)/share" ];

  passthru = {
    inherit extensionUuid;
    extensionPortalSlug = "snap-shell";
    updateScript = unstableGitUpdater { };
  };

  postPatch = ''
    for file in */main.js; do
      substituteInPlace $file --replace "gjs" "${gjs}/bin/gjs"
    done
  '';

  preFixup = ''
    chmod +x $out/share/gnome-shell/extensions/${extensionUuid}/*/main.js
  '';

  meta = {
    description = "Keyboard-driven layer for GNOME Shell";
    license = lib.licenses.gpl3Only;
    platforms = lib.platforms.linux;
    # maintainers = [ lib.maintainers.genofire ];
    homepage = "https://github.com/siddhpant/snap-shell";
  };
}
