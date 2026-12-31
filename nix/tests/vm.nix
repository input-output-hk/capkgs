{
  pkgs,
  capkgs,
  # nixosModules of the Hydra pinned in flake.nix
  hydraModules,
}:
let
  inherit (pkgs) lib;
  system = pkgs.stdenv.hostPlatform.system;

  # Test-only signing key of the forge's cache (from nixpkgs' harmonia test).
  forgeSecretKey = pkgs.writeText "forge-key" "cache.example.com-1:9FhO0w+7HjZrhvmzT1VlAZw4OSAlFGTgC24Seg3tmPl4gZBdwZClzTTHr9cVzJpwsRSYLTu7hEAQe3ljy92CWg==";
  forgePublicKey = "cache.example.com-1:eIGQXcGQpc00x6/XFcyacLEUmC07u4RAEHt5Y8vdglo=";

  tls = pkgs.runCommand "capkgs-test-tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
      -subj /CN=capkgs-test-ca -keyout $out/ca.key -out $out/ca.crt
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -subj /CN=github.com -keyout $out/forge.key -out forge.csr
    printf 'subjectAltName=DNS:github.com,DNS:api.github.com\n' > ext
    openssl x509 -req -in forge.csr -CA $out/ca.crt -CAkey $out/ca.key -CAcreateserial \
      -days 3650 -extfile ext -out $out/forge.crt
  '';

  bucket = "capkgs";
  publicStore = "http://${bucket}.web.garage:3902";
  s3 = {
    keyId = "GK31c2f218a2e44f485b94239e";
    secret = "b892c0665f0ada8a4755dae98baa3b133590e11dae3bcc1f9d2d1d4c1a5e4a90";
  };
  awsCredentials = pkgs.writeText "aws-credentials" ''
    [default]
    aws_access_key_id = ${s3.keyId}
    aws_secret_access_key = ${s3.secret}
  '';

  inherit (import ../lib.nix) minimumNixVersion;

  nix234 = pkgs.nixVersions.nix_2_34;
  forge = pkgs.callPackage ./forge.nix { };
  pin = "3b7b16279836091b621d3df0fde8bf0fe6a8948e";
  common = {
    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
      "fetch-closure"
    ];
    nix.settings.substituters = lib.mkForce [ ];
    security.pki.certificateFiles = [ "${tls}/ca.crt" ];
  };

  hosts =
    { nodes, ... }:
    {
      networking.hosts.${nodes.store.networking.primaryIPAddress} = [ "${bucket}.web.garage" ];
      networking.hosts.${nodes.forge.networking.primaryIPAddress} = [
        "github.com"
        "api.github.com"
      ];
    };

  clientModule = {
    imports = [
      common
      hosts
    ];
    nix.package = capkgs.nix;
    nix.settings.trusted-public-keys = lib.mkForce [ ];
    virtualisation.memorySize = 1024;
  };
in
pkgs.testers.runNixOSTest {
  name = "capkgs";

  nodes = {
    forge = {
      imports = [ common ];
      networking.firewall.allowedTCPPorts = [ 443 ];
      services.nginx = {
        enable = true;
        virtualHosts."github.com" = {
          onlySSL = true;
          serverAliases = [ "api.github.com" ];
          locations."/repos/".root = "${forge}/api";
          locations."/IntersectMBO/fixture/archive/".root = "${forge}/api";
          sslCertificate = "${tls}/forge.crt";
          sslCertificateKey = "${tls}/forge.key";
          root = "${forge}";
          locations."/cache/".proxyPass = "http://127.0.0.1:5000/";
        };
      };
      services.harmonia.cache = {
        enable = true;
        signKeyPaths = [ forgeSecretKey ];
      };
      virtualisation.additionalPaths = [ pkgs.busybox ];
    };

    store = {
      networking.firewall.allowedTCPPorts = [
        3900
        3902
      ];
      services.garage = {
        enable = true;
        package = pkgs.garage_2;
        settings = {
          replication_factor = 1;
          consistency_mode = "consistent";
          rpc_bind_addr = "[::]:3901";
          rpc_secret = "5c1915fa04d0b6739675c61bf5907eb0fe3d9c69850c83820f51b4d25d13868c";
          s3_api = {
            s3_region = "garage";
            api_bind_addr = "[::]:3900";
            root_domain = ".s3.garage";
          };
          s3_web = {
            bind_addr = "[::]:3902";
            root_domain = ".web.garage";
            index = "index.html";
          };
        };
      };
      virtualisation.diskSize = 4 * 1024;
    };

    hydra =
      { ... }:
      {
        imports = [
          common
          hosts
          hydraModules.web-app
          hydraModules.notify
          hydraModules.evaluator
          hydraModules.queue-runner
          hydraModules.builder
          ../module.nix
        ];
        networking.firewall.allowedTCPPorts = [
          80
          3000
        ];

        # Like ci.iog.io: substitutes from and trusts its one cache.
        nix.settings.substituters = lib.mkOverride 40 [ "https://github.com/cache" ];
        nix.settings.trusted-public-keys = [ forgePublicKey ];
        nix.settings.tarball-ttl = 0;

        services.hydra-dev = {
          enable = true;
          hydraURL = "http://hydra:3000";
          notificationSender = "hydra@localhost";
        };
        services.hydra-queue-runner-dev.enable = true;
        services.hydra-queue-builder-dev = {
          enable = true;
          queueRunnerAddr = "http://[::1]:50051";
        };
        systemd.services.hydra-send-stats.enable = false;
        services.postgresql.enable = true;
        # Host provisioning besides the role: Hydra's pg_hba admits
        # local users of the hydra database through this map.
        services.postgresql.identMap = "hydra-users capkgs capkgs";

        services.capkgs = {
          enable = true;
          package = capkgs;
          hydraUrl = "http://localhost:3000";
          hydraPasswordFile = pkgs.writeText "password" "fixture-password";
          database = "postgresql://capkgs@localhost/hydra?host=/run/postgresql";
          store = publicStore;
          inherit bucket;
          region = "garage";
          s3Endpoint = "http://store:3900";
          credentialsFile = awsCredentials;
          listen = "127.0.0.1:8800";
          sources."IntersectMBO/fixture" = {
            tags = {
              pattern = "^v\\d+\\.\\d+\\.\\d+$";
              keep = 1;
            };
            pins.fixed = pin;
            programs = { };
            jobs."${system}.selfref" = "selfref";
          };
        };
        systemd.services.capkgs.wantedBy = lib.mkForce [ ];
        services.nginx = {
          enable = true;
          virtualHosts.hydra.locations."= /capkgs/flake.tar.gz".proxyPass =
            "http://127.0.0.1:8800/flake.tar.gz";
        };
        environment.systemPackages = [
          pkgs.jq
          pkgs.curl
        ];
        virtualisation.memorySize = 4096;
        virtualisation.cores = 2;
        virtualisation.diskSize = 8 * 1024;
        virtualisation.writableStore = true;
      };
    client = {
      imports = [ clientModule ];
      virtualisation.additionalPaths = [ nix234 ];
    };
    fresh = clientModule;
  };
  testScript = ''
    import json
    from email.parser import Parser

    assert open("${forge}/pin-rev").read().strip() == "${pin}", "update the fixture pin from forge/pin-rev"
    system = "${system}"
    hydra_url = "http://localhost:3000"
    project = "IntersectMBO-fixture"
    url = "http://hydra/capkgs/flake.tar.gz"
    flake = f"path:/root/app#legacyPackages.{system}.IntersectMBO.fixture"
    pin_url = "/jobset/capkgs/IntersectMBO-fixture-fixed"
    catalog_url = "${publicStore}/capkgs/catalog/IntersectMBO/fixture.json"

    def api(path):
        return json.loads(hydra.succeed(f"curl -sfL -H 'Accept: application/json' {hydra_url}{path}"))

    def request(method, path, body):
        hydra.succeed(
            f"curl -sf --referer {hydra_url} -H 'Accept: application/json' -H 'Content-Type: application/json'"
            f" -b /tmp/cookie -c /tmp/cookie -X {method} -d '{json.dumps(body)}' {hydra_url}{path}"
        )

    def snapshot(version):
        path = hydra.wait_until_succeeds(
            f"curl -sf {url} | tar -xzO source/catalog/IntersectMBO/fixture.json"
            f" | jq -er '.systems[\"{system}\"].entries[\"selfref-{version}\"].path'",
            timeout=300,
        ).strip()
        headers = hydra.succeed(f"curl -sfI {url}")
        fields = Parser().parsestr(headers.split("\n", 1)[1])
        immutable = f"${publicStore}/capkgs/flake/{fields['ETag'].strip(chr(34))}.tar.gz"
        assert fields["Link"] == f'<{immutable}>; rel="immutable"', headers
        return immutable, path

    def locked(machine):
        return json.loads(machine.succeed("cat /root/app/flake.lock"))["nodes"]["capkgs"]["locked"]["url"]

    start_all()

    with subtest("services come up"):
        forge.wait_for_unit("nginx.service")
        forge.wait_for_unit("harmonia.socket")
        store.wait_for_unit("garage.service")
        store.wait_for_open_port(3900)
        node_id = store.succeed("garage node id").strip().split("@")[0]
        store.succeed(f"garage layout assign -z dc1 -c 1G {node_id}")
        store.succeed("garage layout apply --version 1")
        store.succeed("garage key import --yes -n capkgs ${s3.keyId} ${s3.secret}")
        store.succeed("garage bucket create ${bucket}")
        store.succeed("garage bucket allow --read --write --owner ${bucket} --key capkgs")
        store.succeed("garage bucket website --allow ${bucket}")

        hydra.wait_for_unit("hydra-init.service")
        hydra.wait_for_unit("hydra-server.service")
        hydra.wait_for_open_port(3000)
        hydra.wait_until_succeeds("curl -sf https://github.com/cache/nix-cache-info")

        # Host provisioning: a read-only role named after the service user.
        hydra.succeed(
            "sudo -u postgres psql -v ON_ERROR_STOP=1 hydra -c '"
            "CREATE ROLE capkgs LOGIN;"
            " GRANT SELECT ON ALL TABLES IN SCHEMA public TO capkgs;"
            " ALTER ROLE capkgs SET default_transaction_read_only = on;'"
        )

        hydra.succeed("su -l hydra -c 'hydra-create-user root --password foobar --role admin'")
        request("POST", "/login", {"username": "root", "password": "foobar"})
        request("PUT", f"/project/{project}", {"name": project, "displayname": project, "enabled": "1", "visible": "1"})
        hydra.succeed("su -l hydra -c 'hydra-create-user capkgs --password fixture-password'")
        request("PUT", "/project/capkgs", {"name":"capkgs","displayname":"capkgs","owner":"capkgs","enabled":"1","visible":"1"})

    def override(unit, change):
        base = hydra.succeed(f"systemctl show {unit} -p Environment --value | tr ' ' '\\n' | sed -n 's/^CAPKGS_CONFIG=//p'").strip()
        hydra.succeed(f"jq '{change}' {base} >/run/{unit}.json")
        hydra.succeed(f"mkdir -p /run/systemd/system/{unit}.service.d; printf '[Service]\\nEnvironment=CAPKGS_CONFIG=/run/{unit}.json\\n' >/run/systemd/system/{unit}.service.d/config.conf; systemctl daemon-reload")

    with subtest("create the pin and refuse an unverifiable closure"):
        override("capkgs", '.store="http://store:3902"')
        hydra.succeed("systemctl start capkgs")
        pin = api(pin_url)
        assert pin["description"] == "IntersectMBO/fixture fixed pin" and int(pin["enabled"]) == 1 and pin["visible"], pin
        hydra.wait_until_succeeds("curl -sf http://localhost:8800/metrics | grep 'step=\"verify\".* 1$'", timeout=240)
        hydra.fail(f"curl -sf {catalog_url}")
        hydra.succeed("systemctl stop capkgs; unlink /run/systemd/system/capkgs.service.d/config.conf; systemctl daemon-reload")

    with subtest("lock the pin through nginx and run its unsigned recursive closure"):
        hydra.succeed("systemctl start capkgs")
        old, path = snapshot("fixed")
        consumer = '{ inputs.capkgs.url = "' + url + '"; outputs = {self,capkgs}: { inherit (capkgs) legacyPackages; }; }'
        client.succeed(f"mkdir /root/app; cd /root/app; echo '{consumer}' > flake.nix; nix flake lock")
        assert locked(client) == old
        # 2.35 otherwise reuses the expected evaluation failure from 2.34.
        out = client.fail(f"XDG_CACHE_HOME=/tmp/nix234 ${nix234}/bin/nix build --no-link {flake}.selfref-fixed 2>&1")
        assert "capkgs needs Nix >= ${minimumNixVersion}" in out, out
        assert client.succeed(f"nix run {flake}.selfref-fixed").strip() == f"selfref main {path}"
        infos = json.loads(client.succeed(f"nix path-info --json --json-format 1 --recursive --sigs {path}"))
        assert path in infos and len(infos)>1 and all(i["ca"] and not i["signatures"] for i in infos.values()), infos
        client.succeed("tar -C /root -cf /root/app.tar app")
        client.copy_from_machine("/root/app.tar", "")

    with subtest("a Hydra notification publishes the tag"):
        rev = open("${forge}/tag-rev").read().strip()
        request("PUT", f"/jobset/{project}/tag-1-0-1", {
            "name": "tag-1-0-1", "description": "v1.0.1 tag", "enabled": "1", "visible": "1", "type": "1",
            "flake": f"git+https://github.com/IntersectMBO/fixture?rev={rev}&submodules=1",
            "checkinterval": "3600", "keepnr": "3", "schedulingshares": "100", "emailoverride": "",
        })
        new, tag_path = snapshot("v1-0-1")
        assert old != new

    with subtest("a fresh client runs the old lock and updates to the tag"):
        fresh.copy_from_host(str(client.out_dir / "app.tar"), "/root/app.tar")
        fresh.succeed("tar -C /root -xf /root/app.tar")
        (client.out_dir / "app.tar").unlink()
        assert fresh.succeed(f"nix run {flake}.selfref-fixed").strip() == f"selfref main {path}"
        assert locked(fresh) == old
        fresh.succeed("cd /root/app; nix flake update capkgs")
        assert locked(fresh) == new
        assert fresh.succeed(f"nix run {flake}.selfref-v1-0-1").strip() == f"selfref 1.0.1 {tag_path}"

    with subtest("disable removed pins"):
        hydra.succeed("systemctl stop capkgs")
        override("capkgs-jobsets", ".sources[].pins={}")
        hydra.succeed("systemctl restart capkgs-jobsets")
        pin = api(pin_url)
        assert int(pin["enabled"]) == 0 and not pin["visible"], pin
  '';
}
