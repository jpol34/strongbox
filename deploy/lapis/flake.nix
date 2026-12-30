{
  description = "The programs of the Strongbox server device, one set per lane";

  # One input per set, so that updating one moves nothing else. flake.lock holds the pins.
  inputs = {
    nixpkgs-shared.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixpkgs-strongbox.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixpkgs-vaultwarden.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    inputs:
    let
      systems = [
        "aarch64-linux"
        "x86_64-linux"
      ];

      # The wrapper of nixpkgs puts Nix's libraries on LD_LIBRARY_PATH. Every program started from
      # PowerShell gets that too, and those of the system then stop with "GLIBC not found". Here
      # the libraries stand in PowerShell's own files, and LD_LIBRARY_PATH passes unchanged.
      powershellFor =
        pkgs:
        pkgs.powershell.overrideAttrs (old: {
          appendRunpaths = map (library: "${pkgs.lib.getLib library}/lib") old.buildInputs;
          postInstall = (old.postInstall or "") + ''
            rm $out/bin/pwsh $out/share/powershell/pwsh
            makeWrapper $out/share/powershell/.pwsh-wrapped $out/share/powershell/pwsh \
              --set POWERSHELL_TELEMETRY_OPTOUT 1 \
              --set DOTNET_CLI_TELEMETRY_OPTOUT 1
            cp $out/share/powershell/pwsh $out/bin/pwsh
          '';
        });

      # `programs` go into bin; `extra` and `folders` add what is not a program.
      lanes = {
        shared = pkgs: {
          programs = [
            (powershellFor pkgs)
            pkgs.age
            pkgs.rclone
            pkgs.openssh
            pkgs.cloudflared
            pkgs.passt
            pkgs.bubblewrap
          ];
        };
        # lib holds SQLite's library alone: start scripts set LD_LIBRARY_PATH to it.
        strongbox = pkgs: {
          programs = [
            (powershellFor pkgs)
            pkgs.sqlite
          ];
          extra = [ pkgs.sqlite.out ];
          folders = [ "/lib" ];
        };
        vaultwarden = pkgs: {
          programs = [
            pkgs.vaultwarden
            pkgs.vaultwarden.webvault
            pkgs.bitwarden-cli
            pkgs.sqlite
            pkgs.age
            pkgs.openssl
          ];
          folders = [ "/share/vaultwarden" ];
        };
      };

      # `versions` has one line per program, "<name> <version>". install.sh compares it with the
      # copy in the running set.
      setFor =
        system: lane: contentsFor:
        let
          pkgs = inputs."nixpkgs-${lane}".legacyPackages.${system};
          inherit (pkgs) lib;
          contents = contentsFor pkgs;
          versions = lib.concatMapStrings (
            program: "${lib.getName program} ${lib.getVersion program}\n"
          ) contents.programs;
        in
        pkgs.buildEnv {
          name = "strongbox-lapis-${lane}";
          paths =
            map lib.getBin contents.programs
            ++ contents.extra or [ ]
            ++ [ (pkgs.writeTextDir "share/strongbox-lapis/versions" versions) ];
          pathsToLink = [
            "/bin"
            "/share/strongbox-lapis"
          ]
          ++ contents.folders or [ ];
        }
        // {
          inherit versions;
        };
    in
    {
      packages = builtins.listToAttrs (
        map (system: {
          name = system;
          value = builtins.mapAttrs (setFor system) lanes;
        }) systems
      );
    };
}
