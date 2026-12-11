# services.capkgs: publish what Hydra built as content-addressed closures.
# Runs on the Hydra host as an unprivileged user that is not a trusted Nix
# user. Nothing here writes to GitHub.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.capkgs;
  inherit (lib) mkOption types;
in
{
  options.services.capkgs = {
    enable = lib.mkEnableOption "the capkgs publisher";

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ./package.nix { };
      defaultText = lib.literalMD "capkgs built from this flake with the system's nixpkgs";
      description = "The capkgs package; its Nix version determines the CA paths.";
    };

    repository = mkOption {
      type = types.str;
      example = "https://github.com/input-output-hk/capkgs";
      description = "Git URL of the capkgs repository, fetched anonymously for projects.json.";
    };

    ref = mkOption {
      type = types.str;
      example = "main";
      description = "Branch of `repository` whose projects.json is used.";
    };

    database = mkOption {
      type = types.str;
      example = "dbname=hydra";
      description = ''
        libpq connection string of Hydra's database. The service connects as
        the `capkgs` user, which needs a read-only role of that name.
      '';
    };

    s3Endpoint = mkOption {
      type = types.str;
      description = "S3 endpoint URL of the bucket named in projects.json.";
    };

    credentialsFile = mkOption {
      type = types.path;
      description = ''
        AWS shared credentials file with a `default` profile that may write
        the bucket. Read by systemd, so it may be readable by root only.
      '';
    };

    startAt = mkOption {
      type = types.str;
      example = "*:0/15";
      description = "When to run, as a systemd calendar expression.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.capkgs = {
      description = "capkgs publisher";
      inherit (cfg) startAt;
      after = [
        "network-online.target"
        "postgresql.service"
      ];
      wants = [ "network-online.target" ];
      path = [ pkgs.git ];
      environment.HOME = "/var/lib/capkgs";
      script = ''
        export AWS_SHARED_CREDENTIALS_FILE="$CREDENTIALS_DIRECTORY/aws"
        repo=/var/lib/capkgs/repository
        if [ ! -d "$repo/.git" ]; then
          git init --quiet "$repo"
        fi
        git -C "$repo" fetch --quiet ${lib.escapeShellArg cfg.repository} ${lib.escapeShellArg cfg.ref}
        git -C "$repo" checkout --quiet --force --detach FETCH_HEAD
        exec ${lib.getExe cfg.package} publish "$repo" \
          ${lib.escapeShellArg cfg.database} \
          ${lib.escapeShellArg cfg.s3Endpoint}
      '';
      serviceConfig = {
        Type = "oneshot";
        DynamicUser = true;
        # The name the read-only database role is matched by (peer auth).
        User = "capkgs";
        StateDirectory = "capkgs";
        LoadCredential = [ "aws:${cfg.credentialsFile}" ];
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
      };
    };
  };
}
