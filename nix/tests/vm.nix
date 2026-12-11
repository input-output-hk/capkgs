# End-to-end test of capkgs v3, fully offline:
#   forge   - plays github.com: the fixture source, this repository's
#             projects.json, and a signed cache standing in for cache.iog.io
#   store   - garage S3, public read over HTTP: the bucket and the public store
#   hydra   - the Hydra devx-ci deploys, building the fixture's tag and branch
#             jobsets, and services.capkgs publishing what it built
#   builder - plays the Sync workflow: `capkgs sync`, no credentials
#   client* - plain Nix with no trusted keys and no substituters, fetching
#             from the synced catalog. The minimum Nix must succeed; Nix 2.34
#             hashes self-references differently and must get a clear error.
{
  pkgs,
  capkgs,
  # nixosModules of the Hydra flake devx-ci deploys
  hydraModules,
  consumerFlake,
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
    printf 'subjectAltName=DNS:github.com\n' > ext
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

  packages = [
    "plain"
    "selfref"
    "withexe"
    "broken"
    "singlefile"
  ];

  config = {
    schema = 3;
    hydra = "http://hydra:3000";
    store = publicStore;
    inherit bucket;
    region = "garage";
    keep = 3;
    sources."fixture/tools" = {
      versions = "^(v\\d+-\\d+-\\d+|main)$";
      jobs = lib.genAttrs' packages (p: lib.nameValuePair "${system}.${p}" p);
    };
  };

  forge = pkgs.callPackage ./forge.nix {
    configs = {
      default = config;
      # The garage web endpoint without the bucket's host name serves no bucket.
      wrong-store = config // {
        store = "http://store:3902";
      };
    };
  };

  # A checkout of this repository as the Sync workflow sees it.
  root = pkgs.runCommand "capkgs-test-root" { } ''
    mkdir -p $out/nix $out/catalog
    touch $out/catalog/.gitkeep
    cp ${consumerFlake.flake} $out/flake.nix
    cp ${consumerFlake.lib} $out/nix/lib.nix
    cp ${pkgs.writeText "projects.json" (builtins.toJSON config)} $out/projects.json
  '';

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
      networking.hosts.${nodes.forge.networking.primaryIPAddress} = [ "github.com" ];
    };

  client =
    nixPackage:
    { ... }:
    {
      imports = [
        common
        hosts
      ];
      nix.package = nixPackage;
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
          sslCertificate = "${tls}/forge.crt";
          sslCertificateKey = "${tls}/forge.key";
          root = "/srv/github";
          locations."/cache/".proxyPass = "http://127.0.0.1:5000/";
        };
      };
      services.harmonia.cache = {
        enable = true;
        signKeyPaths = [ forgeSecretKey ];
      };
      systemd.tmpfiles.rules = [
        "d /srv/github/input-output-hk 0755 root root -"
        "L+ /srv/github/fixture - - - - ${forge}/phase1/fixture"
        "L+ /srv/github/input-output-hk/capkgs - - - - ${forge}/capkgs/default"
      ];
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
        networking.firewall.allowedTCPPorts = [ 3000 ];

        # Like ci.iog.io: substitutes from and trusts its one cache.
        nix.settings.substituters = lib.mkOverride 40 [ "https://github.com/cache" ];
        nix.settings.trusted-public-keys = [ forgePublicKey ];
        # The main jobset must see a moved branch at its next poll.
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
        # What devx-ci provisions besides the role: the fork's pg_hba admits
        # local users of the hydra database through this map.
        services.postgresql.identMap = "hydra-users capkgs capkgs";

        services.capkgs = {
          enable = true;
          package = capkgs;
          repository = "https://github.com/input-output-hk/capkgs";
          ref = "main";
          database = "dbname=hydra";
          s3Endpoint = "http://store:3900";
          credentialsFile = awsCredentials;
          # Started by the test only.
          startAt = "2099-01-01";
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

    builder =
      { ... }:
      {
        imports = [
          common
          hosts
        ];
        environment.systemPackages = [
          capkgs
          pkgs.curl
          pkgs.git
        ];
        virtualisation.memorySize = 1024;
      };

    client234 = client pkgs.nixVersions.nix_2_34;
    clientMinimum = client capkgs.nix;
  };

  testScript = ''
    import json

    revs = {(r["phase"], r["version"]): r["rev"] for r in json.load(open("${forge}/revs.json"))}
    system = "${system}"
    hydra_url = "http://localhost:3000"
    project = "fixture-tools"
    published = ["plain", "selfref", "withexe"]
    catalog_url = "${publicStore}/capkgs/catalog/fixture/tools.json"
    s3_catalog = "http://store:3900/${bucket}/capkgs/catalog/fixture/tools.json"

    def api(path):
        return json.loads(hydra.succeed(f"curl -sfL -H 'Accept: application/json' {hydra_url}{path}"))

    def put(path, body):
        hydra.succeed(
            f"curl -sf --referer {hydra_url} -H 'Accept: application/json' -H 'Content-Type: application/json'"
            f" -b /tmp/cookie -X PUT -d '{json.dumps(body)}' {hydra_url}{path}"
        )

    def jobset(name, flake):
        """A flake jobset named as hydra-github-bridge names it."""
        put(f"/jobset/{project}/{name}", {
            "name": name, "description": "", "enabled": "1", "visible": "1", "type": "1",
            "flake": flake, "checkinterval": "5", "keepnr": "3", "schedulingshares": "100",
            "emailoverride": "",
        })

    def wait_for_eval(name, rev):
        """Wait for an evaluation of `rev` whose builds have all finished; its builds by job."""
        def done(_):
            r = hydra.execute(f"curl -sfL -H 'Accept: application/json' {hydra_url}/jobset/{project}/{name}/latest-eval")
            if r[0] != 0:
                return False
            ev = json.loads(r[1])
            if f"rev={rev}" not in ev["flake"]:
                return False
            return all(api(f"/build/{b}")["finished"] == 1 for b in ev["builds"])
        retry(done, timeout_seconds=900)
        ev = api(f"/jobset/{project}/{name}/latest-eval")
        return {(b := api(f"/build/{i}"))["job"].split(".", 1)[1]: b for i in ev["builds"]}

    def tag_jobset(phase, tag):
        name = tag.replace(".", "-")
        jobset(name, f"git+https://github.com/fixture/tools?rev={revs[(phase, tag)]}&submodules=1")
        return wait_for_eval(name, revs[(phase, tag)])

    def publish():
        """Start services.capkgs; whether it succeeded, and its output."""
        status, _ = hydra.execute("systemctl start capkgs.service")
        inv = hydra.succeed("systemctl show -p InvocationID --value capkgs.service").strip()
        out = hydra.succeed(f"journalctl -o cat _SYSTEMD_INVOCATION_ID={inv}")
        print(out)
        return status == 0, out

    def serve_config(variant):
        forge.succeed(f"ln -sfn ${forge}/capkgs/{variant} /srv/github/input-output-hk/capkgs")

    def bucket_catalog():
        return json.loads(builder.succeed(f"curl -sf {catalog_url}"))[system]

    def catalog_code():
        return builder.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {catalog_url}")

    def sync():
        status, out = builder.execute("capkgs sync /root/capkgs 2>&1")
        print(out)
        return status == 0, out

    def git_catalog():
        return json.loads(builder.succeed("cat /root/capkgs/catalog/fixture/tools.json"))[system]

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
        builder.wait_until_succeeds("curl -sf https://github.com/fixture/tools/info/refs")

        # What devx-ci provisions: a read-only role named after the service user.
        hydra.succeed(
            "sudo -u postgres psql -v ON_ERROR_STOP=1 hydra -c '"
            "CREATE ROLE capkgs LOGIN;"
            " GRANT SELECT ON ALL TABLES IN SCHEMA public TO capkgs;"
            " ALTER ROLE capkgs SET default_transaction_read_only = on;'"
        )

        hydra.succeed("su -l hydra -c 'hydra-create-user root --password foobar --role admin'")
        hydra.succeed(
            f"curl -sf --referer {hydra_url} -H 'Accept: application/json' -H 'Content-Type: application/json'"
            f" -c /tmp/cookie -X POST -d '{json.dumps({"username": "root", "password": "foobar"})}' {hydra_url}/login"
        )
        put(f"/project/{project}", {"name": project, "displayname": project, "enabled": "1", "visible": "1"})

    with subtest("Hydra evaluates and builds tags and a branch"):
        # One after the other, so evaluation timestamps order the versions.
        for tag in ["v1.0.0", "v1.0.1", "v1.0.2", "v1.0.3"]:
            builds = tag_jobset("phase1", tag)
        jobset("main", "git+https://github.com/fixture/tools?ref=main")
        main1 = wait_for_eval("main", revs[("phase1", "main")])
        assert main1["broken"]["buildstatus"] != 0, main1["broken"]
        assert all(main1[p]["buildstatus"] == 0 for p in published + ["singlefile"]), main1

    with subtest("a store not serving the bucket fails every target at verify"):
        serve_config("wrong-store")
        ok, out = publish()
        assert not ok
        assert "3 versions, 12 targets, 12 to convert" in out, out
        assert out.count("failed at verify") == 9, out
        assert "is a file, not a directory" in out, out
        assert catalog_code() != "200", "a catalog was written"

    with subtest("an unreachable upload endpoint fails without naming it"):
        out = hydra.fail(
            "systemd-run --wait --pipe --collect --quiet"
            " -p DynamicUser=yes -p User=capkgs -p StateDirectory=capkgs"
            " -p LoadCredential=aws:${awsCredentials} -E HOME=/var/lib/capkgs"
            " -- /bin/sh -c 'AWS_SHARED_CREDENTIALS_FILE=$CREDENTIALS_DIRECTORY/aws exec ${lib.getExe capkgs} publish"
            " /var/lib/capkgs/repository dbname=hydra http://upload-endpoint.invalid:3900 2>&1'"
        )
        print(out)
        assert "fixture/tools failed" in out and "<endpoint>" in out, out
        assert "upload-endpoint.invalid" not in out, out
        assert catalog_code() != "200", "a catalog was written"
        serve_config("default")

    with subtest("a DB row of the wrong shape aborts the run naming the column"):
        # As F20 assumed the fork stored it: without the store directory.
        hydra.succeed("sudo -u postgres psql -v ON_ERROR_STOP=1 hydra -c \"UPDATE buildoutputs SET path = substring(path from 12) WHERE name = 'out'\"")
        ok, out = publish()
        assert not ok
        assert ".out must be a store path" in out and "converting" not in out, out
        hydra.succeed("sudo -u postgres psql -v ON_ERROR_STOP=1 hydra -c \"UPDATE buildoutputs SET path = '/nix/store/' || path WHERE name = 'out'\"")

    with subtest("phase 1: publishes retained versions, fails singlefile, skips broken"):
        ok, out = publish()
        assert not ok, "singlefile must fail the run"
        assert "3 versions, 12 targets, 12 to convert" in out, out
        assert out.count("failed at realise") == 3 and "singlefile" in out, out
        catalog = bucket_catalog()
        entries = catalog["entries"]
        expected = {f"{p}-{v}" for v in ["v1-0-2", "v1-0-3", "main"] for p in published}
        assert set(entries) == expected, sorted(entries)
        assert catalog["latest"] == {p: f"{p}-main" for p in published}, catalog["latest"]

        # Two tags on one commit resolve to their own names; dots survive.
        assert entries["plain-v1-0-2"]["version"] == "v1.0.2"
        assert entries["plain-v1-0-3"]["version"] == "v1.0.3"
        assert entries["plain-v1-0-3"]["rev"] == revs[("phase1", "v1.0.3")]
        assert entries["plain-v1-0-3"]["path"] == entries["plain-v1-0-2"]["path"]
        assert entries["plain-main"]["version"] == "main"
        assert entries["plain-main"]["job"] == f"{system}.plain"
        assert entries["plain-main"]["build"] == main1["plain"]["id"], entries["plain-main"]

        assert entries["withexe-main"]["exeName"] == "with-exe"
        assert "outputsToInstall" not in entries["withexe-main"]["meta"], entries["withexe-main"]
        assert "exeName" not in entries["plain-main"]
        phase1 = catalog

    with subtest("phase 1 again converts only the failing target"):
        ok, out = publish()
        assert not ok
        assert "12 targets, 3 to convert" in out, out
        assert bucket_catalog() == phase1

    builder.succeed(
        "cp -r --no-preserve=mode ${root} /root/capkgs"
        " && cd /root/capkgs && git init -q -b main"
        " && git config user.name ci && git config user.email ci@ci"
        " && git add -A && git commit -qm init"
    )

    with subtest("sync mirrors the verified catalog into git"):
        ok, out = sync()
        assert ok, out
        # v1.0.2 and v1.0.3 share their paths.
        assert "6 new paths to verify" in out, out
        assert git_catalog() == phase1
        builder.succeed("cd /root/capkgs && git add -A && git commit -qm sync")
        ok, out = sync()
        assert ok and "0 new paths to verify" in out, out
        builder.succeed("cd /root/capkgs && git diff --quiet")

    with subtest("sync refuses a catalog entry the store doesn't serve"):
        original = hydra.succeed(f"curl -sf {catalog_url}")
        tampered = json.loads(original)
        tampered[system]["entries"]["plain-main"]["path"] = "/nix/store/" + "0" * 32 + "-plain-fake"
        def upload(text):
            hydra.succeed(f"cat > /tmp/catalog.json <<'EOF'\n{text}\nEOF")
            hydra.succeed(
                "curl -sf --aws-sigv4 aws:amz:garage:s3 --user ${s3.keyId}:${s3.secret}"
                f" -T /tmp/catalog.json {s3_catalog}"
            )
        upload(json.dumps(tampered))
        ok, out = sync()
        assert not ok and "-plain-fake" in out, out
        builder.succeed("cd /root/capkgs && git diff --quiet")
        assert git_catalog() == phase1
        upload(original)

    with subtest("phase 2: a new tag and a moved branch"):
        forge.succeed("ln -sfn ${forge}/phase2/fixture /srv/github/fixture")
        tag_jobset("phase2", "v1.0.4")
        wait_for_eval("main", revs[("phase2", "main")])
        ok, out = publish()
        assert not ok
        # v1.0.4 and the moved main, and v1.0.3's singlefile again.
        assert "3 versions, 12 targets, 9 to convert" in out, out
        catalog = bucket_catalog()
        entries = catalog["entries"]
        expected = {f"{p}-{v}" for v in ["v1-0-3", "v1-0-4", "main"] for p in published}
        assert set(entries) == expected, sorted(entries)
        for p in published:
            assert entries[f"{p}-v1-0-3"] == phase1["entries"][f"{p}-v1-0-3"], p
        assert entries["plain-main"]["rev"] == revs[("phase2", "main")]
        assert entries["plain-main"]["path"] != phase1["entries"]["plain-main"]["path"]
        assert catalog["latest"] == {p: f"{p}-main" for p in published}, catalog["latest"]

        ok, out = sync()
        assert ok, out
        assert git_catalog() == catalog

    builder.succeed("tar -C /root -cf /root/capkgs.tar capkgs")
    builder.copy_from_machine("/root/capkgs.tar", "")
    flake = f"path:/root/capkgs#legacyPackages.{system}.fixture.tools"
    for client in [clientMinimum, client234]:
        client.copy_from_host(str(builder.out_dir / "capkgs.tar"), "/root/capkgs.tar")
        client.succeed("tar -C /root -xf /root/capkgs.tar")

    with subtest("clientMinimum: trustless fetch from the synced catalog"):
        assert clientMinimum.succeed(f"nix run {flake}.plain").strip() == "plain main-2"
        assert clientMinimum.succeed(f"nix run {flake}.plain-v1-0-4").strip() == "plain 1.0.4"

        path = entries["selfref-v1-0-3"]["path"]
        assert clientMinimum.succeed(f"nix run {flake}.selfref-v1-0-3").strip() == f"selfref 1.0.2 {path}"

        # exeName picks the binary `nix run` starts.
        assert clientMinimum.succeed(f"nix eval --raw {flake}.withexe-v1-0-4.exeName") == "with-exe"
        assert clientMinimum.succeed(f"nix run {flake}.withexe-v1-0-4").strip() == "withexe 1.0.4"

        # The closure is content-addressed throughout: nothing signed by the forge.
        infos = json.loads(clientMinimum.succeed(f"nix path-info --json --json-format 1 --recursive --sigs {path}"))
        assert path in infos and len(infos) > 1, infos
        for p, info in infos.items():
            assert info["ca"], f"{p} is not content-addressed: {info}"
            assert not any(s.startswith("cache.example.com-1:") for s in info["signatures"]), info

        # A system without builds has no packages.
        other = "aarch64-darwin" if system != "aarch64-darwin" else "x86_64-linux"
        names = clientMinimum.succeed(f"nix eval --json {flake.replace(system, other)} --apply builtins.attrNames")
        assert json.loads(names) == [], names

    with subtest("clientMinimum: without fetch-closure the error names the feature"):
        out = clientMinimum.fail(
            f"nix eval --option experimental-features 'nix-command flakes' {flake}.plain-v1-0-4.outPath 2>&1"
        )
        assert "needs the fetch-closure experimental feature" in out, out

    with subtest("client234: Nix before ${minimumNixVersion} is refused with a clear error"):
        out = client234.fail(f"nix build --no-link {flake}.selfref-v1-0-3 2>&1")
        assert "capkgs needs Nix >= ${minimumNixVersion}" in out, out
  '';
}
