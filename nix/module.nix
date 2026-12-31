{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.services.capkgs;
  str = mkOption { type = types.str; };
  strings = mkOption { type = types.attrsOf types.str; };
  source = types.submodule {
    options = {
      tags = mkOption {
        type = types.nullOr (
          types.submodule {
            options = {
              pattern = str;
              keep = mkOption { type = types.int; };
            };
          }
        );
      };
      pins = strings;
      programs = strings;
      jobs = strings;
    };
  };
  file = pkgs.writeTextFile {
    name = "capkgs.json";
    text = builtins.toJSON {
      inherit (cfg)
        hydraUrl
        database
        store
        bucket
        region
        s3Endpoint
        listen
        sources
        ;
    };
    checkPhase = ''
      ${lib.getExe cfg.package} check --config "$target"
    '';
  };
  unit = command: credential: {
    after = [
      "network-online.target"
      "postgresql.service"
      "hydra-server.service"
    ];
    wants = [ "network-online.target" ];
    environment.CAPKGS_CONFIG = toString file;
    restartTriggers = [ file ];
    serviceConfig = {
      DynamicUser = true;
      User = "capkgs";
      PrivateTmp = true;
      ProtectHome = true;
      NoNewPrivileges = true;
      ExecStart = "${lib.getExe cfg.package} ${command} --config $CAPKGS_CONFIG ${credential}";
    };
  };
in
{
  options.services.capkgs = {
    enable = lib.mkEnableOption "capkgs";
    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ./package.nix { };
    };
    hydraUrl = str;
    hydraPasswordFile = mkOption { type = types.path; };
    database = str;
    store = str;
    bucket = str;
    region = str;
    s3Endpoint = str;
    credentialsFile = mkOption { type = types.path; };
    listen = str;
    sources = mkOption { type = types.attrsOf source; };
  };
  config = lib.mkIf cfg.enable {
    systemd.services.capkgs-jobsets = lib.mkMerge [
      (unit "jobsets" "--hydra-password-file %d/password")
      {
        before = [ "capkgs.service" ];
        startLimitIntervalSec = 0;
        serviceConfig = {
          Type = "oneshot";
          Restart = "on-failure";
          RestartSec = 30;
          RemainAfterExit = true;
          LoadCredential = "password:${cfg.hydraPasswordFile}";
        };
      }
    ];
    systemd.services.capkgs = lib.mkMerge [
      (unit "serve" "--s3-credentials-file %d/aws")
      {
        wantedBy = [ "multi-user.target" ];
        wants = [ "capkgs-jobsets.service" ];
        after = [ "capkgs-jobsets.service" ];
        environment = {
          HOME = "/var/lib/capkgs";
          NIX_CONFIG = "extra-experimental-features = nix-command flakes fetch-closure";
        };
        serviceConfig = {
          StateDirectory = "capkgs";
          LoadCredential = "aws:${cfg.credentialsFile}";
          Restart = "on-failure";
          RestartSec = 5;
        };
      }
    ];
  };
}
