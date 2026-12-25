{ lib, module, pkgs }:

let
  mountpoint = "/mnt/s3ql";
  bucketUrl = "s3c4://example.invalid/s3ql-test";

  testSystem = lib.nixosSystem {
    modules = [
      module
      {
        nixpkgs.pkgs = pkgs;

        services.s3ql = {
          enable = true;

          secrets = {
            accessKey = "/run/secrets/s3ql-access-key";
            passphrase = "/run/secrets/s3ql-passphrase";
            secretKey = "/run/secrets/s3ql-secret-key";
          };

          settings = {
            inherit mountpoint;
            bucket = {
              name = "ci";
              url = bucketUrl;
            };
            backendOptions = [ "sig-region=example" ];
            cache = {
              directory = "/var/cache/s3ql";
              size = 1024;
            };
            mkfs = {
              flag = "/var/lib/s3ql/mkfs-done";
              skip = false;
            };
            connections = 3;
            threads = 2;
            fsck = {
              enable = true;
              schedule = "*-*-* 04:15:00";
              skipIfUnitsActive = [
                "backup-one.service"
                "backup-two.service"
              ];
            };
          };
        };
        system.stateVersion = "25.05";
      }
    ];
    system = pkgs.stdenv.hostPlatform.system;
  };
  testConfig = testSystem.config;

  services = testConfig.systemd.services;
  mounts = testConfig.systemd.mounts;

  authService = services.s3ql-auth;
  fsService = services.s3ql-fs;
  fsckService = services.s3ql-fsck;
  mountService = services.s3ql-mount;

  authStart = authService.serviceConfig.ExecStart;
  fsStart = fsService.serviceConfig.ExecStart;
  fsckStart = fsckService.serviceConfig.ExecStart;
  mountStart = mountService.serviceConfig.ExecStart;
  mountStop = mountService.serviceConfig.ExecStop;

  fsckTimer = testConfig.systemd.timers.s3ql-fsck;

  mountUnit = lib.findFirst (mount: mount.name == "mnt-s3ql.mount") null mounts;

  assertCheck = name: condition:
    lib.assertMsg condition "s3ql module test failed: ${name}";

  checks = [
    (assertCheck "enables the module" testConfig.services.s3ql.enable)
    (assertCheck "derives the mount unit name from the mountpoint"
      (testConfig.services.s3ql.settings.mountUnitName == "mnt-s3ql.mount"))
    (assertCheck "creates the mountpoint with tmpfiles"
      (lib.elem "d ${mountpoint} 0755 root root -" testConfig.systemd.tmpfiles.rules))

    (assertCheck "registers the synthetic systemd mount"
      (mountUnit != null))
    (assertCheck "points the synthetic mount at the S3QL mountpoint"
      (mountUnit != null && mountUnit.where == mountpoint))
    (assertCheck "uses the S3 bucket URL as the synthetic mount source"
      (mountUnit != null && mountUnit.what == bucketUrl))
    (assertCheck "stores backend options"
      (testConfig.services.s3ql.settings.backendOptions == [ "sig-region=example" ]))
    (assertCheck "orders the synthetic mount after s3ql-mount"
      (mountUnit != null && mountUnit.requires == [ "s3ql-mount.service" ]))

    (assertCheck "generates the auth setup service"
      (authService.description == "s3ql authfile setup"))
    (assertCheck "keeps the auth setup service oneshot"
      (authService.serviceConfig.Type == "oneshot"))
    (assertCheck "runs auth setup as root"
      (authService.serviceConfig.User == "root" && authService.serviceConfig.Group == "root"))
    (assertCheck "uses a generated auth setup command"
      (lib.hasSuffix "/bin/run" authStart))

    (assertCheck "orders fs setup after auth and network"
      (fsService.requires == [ "network-online.target" "s3ql-auth.service" ]))
    (assertCheck "runs fs setup as a oneshot"
      (fsService.serviceConfig.Type == "oneshot"))
    (assertCheck "skips fs setup when the mountpoint is already active"
      (lib.hasSuffix "/bin/run" fsService.serviceConfig.ExecCondition))
    (assertCheck "uses a generated fs setup command"
      (lib.hasSuffix "/bin/run" fsStart))

    (assertCheck "generates periodic fsck service when enabled"
      (fsckService.description == "Periodic S3QL filesystem check"))
    (assertCheck "orders periodic fsck after auth and network"
      (fsckService.requires == [ "network-online.target" "s3ql-auth.service" ]))
    (assertCheck "runs periodic fsck as a oneshot"
      (fsckService.serviceConfig.Type == "oneshot"))
    (assertCheck "runs periodic fsck as root"
      (fsckService.serviceConfig.User == "root" && fsckService.serviceConfig.Group == "root"))
    (assertCheck "uses a generated periodic fsck command"
      (lib.hasSuffix "/bin/s3ql-fsck" fsckStart))
    (assertCheck "enables periodic fsck timer"
      (fsckTimer.timerConfig.Unit == "s3ql-fsck.service"))
    (assertCheck "uses configured periodic fsck schedule"
      (fsckTimer.timerConfig.OnCalendar == "*-*-* 04:15:00"))
    (assertCheck "defaults to daily fsck attempts"
      (testSystem.options.services.s3ql.settings.fsck.schedule.default == "*-*-* 02:30:00"))

    (assertCheck "starts the mount service for multi-user systems"
      (mountService.wantedBy == [ "multi-user.target" ]))
    (assertCheck "orders mount service after fs setup"
      (mountService.requires == [ "network-online.target" "s3ql-fs.service" ]))
    (assertCheck "runs mount service as root"
      (mountService.serviceConfig.User == "root" && mountService.serviceConfig.Group == "root"))
    (assertCheck "uses a generated shutdown command"
      (lib.hasSuffix "/bin/s3ql-stop" mountStop))
  ];
in
assert lib.all (check: check) checks;
pkgs.runCommand "s3ql-module-test" { } ''
  assert_contains() {
    ${pkgs.gnugrep}/bin/grep -F -- "$1" "$2" > /dev/null || {
      echo "s3ql module test failed: expected $2 to contain: $1"
      exit 1
    }
  }

  assert_not_contains() {
    if ${pkgs.gnugrep}/bin/grep -F -- "$1" "$2" > /dev/null; then
      echo "s3ql module test failed: expected $2 not to contain: $1"
      exit 1
    fi
  }

  assert_command_block_not_contains() {
    block="$(${pkgs.gnugrep}/bin/grep -A 4 -F -- "$1" "$2")"
    case "$block" in
      *"$3"*)
        echo "s3ql module test failed: expected $1 block in $2 not to contain: $3"
        exit 1
        ;;
    esac
  }

  assert_contains "storage-url: ${bucketUrl}" ${lib.escapeShellArg authStart}
  assert_contains "backend-login:" ${lib.escapeShellArg authStart}
  assert_contains "backend-password:" ${lib.escapeShellArg authStart}
  assert_contains "fs-passphrase:" ${lib.escapeShellArg authStart}
  assert_contains "backend-options: sig-region=example" ${lib.escapeShellArg authStart}

  assert_contains "fsck.s3ql" ${lib.escapeShellArg fsStart}
  assert_contains "--authfile /root/s3ql-auth" ${lib.escapeShellArg fsStart}
  assert_contains "--batch" ${lib.escapeShellArg fsStart}
  assert_contains "--cachedir /var/cache/s3ql" ${lib.escapeShellArg fsStart}
  assert_contains "--force-remote" ${lib.escapeShellArg fsStart}
  assert_contains "--log syslog" ${lib.escapeShellArg fsStart}
  assert_not_contains "--compress" ${lib.escapeShellArg fsStart}

  assert_contains "mkfs.s3ql" ${lib.escapeShellArg fsStart}
  assert_contains "--authfile /root/s3ql-auth" ${lib.escapeShellArg fsStart}
  assert_contains "--cachedir /var/cache/s3ql" ${lib.escapeShellArg fsStart}
  assert_command_block_not_contains "mkfs.s3ql" ${lib.escapeShellArg fsStart} "--log"

  assert_not_contains "stamp" ${lib.escapeShellArg fsckStart}
  assert_not_contains "date +%Y-%m" ${lib.escapeShellArg fsckStart}
  assert_contains "backup-one.service" ${lib.escapeShellArg fsckStart}
  assert_contains "backup-two.service" ${lib.escapeShellArg fsckStart}
  assert_contains "systemctl stop s3ql-mount.service" ${lib.escapeShellArg fsckStart}
  assert_contains "mountpoint -q ${mountpoint}" ${lib.escapeShellArg fsckStart}
  assert_contains "fsck.s3ql" ${lib.escapeShellArg fsckStart}
  assert_contains "--authfile /root/s3ql-auth" ${lib.escapeShellArg fsckStart}
  assert_contains "--batch" ${lib.escapeShellArg fsckStart}
  assert_contains "--cachedir /var/cache/s3ql" ${lib.escapeShellArg fsckStart}
  assert_contains "--max-connections 3" ${lib.escapeShellArg fsckStart}
  assert_contains "--max-threads 2" ${lib.escapeShellArg fsckStart}
  assert_contains "--log syslog" ${lib.escapeShellArg fsckStart}
  assert_not_contains "--force" ${lib.escapeShellArg fsckStart}

  # Exercise the generated wrapper with fake commands. No real mount, backend,
  # credentials or filesystem data are accessed by these tests.
  mkdir mocks
  export calls="$PWD/calls"
  cat > mocks/systemctl <<'EOF'
  #!${pkgs.runtimeShell}
  printf 'systemctl %s\n' "$*" >> "$calls"
  if [ "$1" = show ]; then
    printf '%s\n' "''${busy_state:-inactive}"
  elif [ "$1" = stop ]; then
    exit "''${stop_status:-0}"
  fi
  EOF
  cat > mocks/mountpoint <<'EOF'
  #!${pkgs.runtimeShell}
  printf 'mountpoint %s\n' "$*" >> "$calls"
  exit "''${mount_status:-1}"
  EOF
  cat > mocks/fsck.s3ql <<'EOF'
  #!${pkgs.runtimeShell}
  printf 'fsck %s\n' "$*" >> "$calls"
  exit "''${fsck_status:-0}"
  EOF
  chmod +x mocks/*
  # Remove only the generated PATH prefix so the wrapper invokes the mocks.
  ${pkgs.gnused}/bin/sed '/^export PATH=/d' ${lib.escapeShellArg fsckStart} > fsck-under-test
  export PATH="$PWD/mocks:$PATH"

  : > "$calls"
  ${pkgs.runtimeShell} fsck-under-test
  ${pkgs.runtimeShell} fsck-under-test
  test "$(${pkgs.gnugrep}/bin/grep -c '^fsck ' "$calls")" -eq 2
  assert_contains "systemctl stop s3ql-mount.service" "$calls"
  assert_contains "mountpoint -q ${mountpoint}" "$calls"
  assert_not_contains "--force" "$calls"

  for busy_state in active activating; do
    : > "$calls"
    export busy_state
    ${pkgs.runtimeShell} fsck-under-test
    assert_not_contains "systemctl stop" "$calls"
    assert_not_contains "fsck " "$calls"
  done
  unset busy_state

  : > "$calls"
  status=0
  stop_status=1 ${pkgs.runtimeShell} fsck-under-test || status=$?
  test "$status" -eq 1
  assert_not_contains "mountpoint " "$calls"
  assert_not_contains "fsck " "$calls"

  : > "$calls"
  status=0
  mount_status=0 ${pkgs.runtimeShell} fsck-under-test || status=$?
  test "$status" -eq 1
  assert_not_contains "fsck " "$calls"

  for fsck_status in 0 128 19 172; do
    : > "$calls"
    export fsck_status
    status=0
    ${pkgs.runtimeShell} fsck-under-test || status=$?
    test "$status" -eq "$fsck_status"
    assert_contains "fsck " "$calls"
  done
  unset fsck_status

  assert_contains "mount.s3ql" ${lib.escapeShellArg mountStart}
  assert_contains "--allow-other" ${lib.escapeShellArg mountStart}
  assert_contains "--authfile /root/s3ql-auth" ${lib.escapeShellArg mountStart}
  assert_contains "--cachedir /var/cache/s3ql" ${lib.escapeShellArg mountStart}
  assert_contains "--cachesize 1024" ${lib.escapeShellArg mountStart}
  assert_contains "--fg" ${lib.escapeShellArg mountStart}
  assert_contains "--max-connections 3" ${lib.escapeShellArg mountStart}
  assert_contains "--max-threads 2" ${lib.escapeShellArg mountStart}
  assert_contains "--log syslog" ${lib.escapeShellArg mountStart}
  assert_not_contains "--threads" ${lib.escapeShellArg mountStart}

  assert_contains "mountpoint -q ${mountpoint}" ${lib.escapeShellArg mountStop}
  assert_contains "umount.s3ql ${mountpoint}" ${lib.escapeShellArg mountStop}
  assert_contains "printf '%s\\n' \"\$output\" >&2" ${lib.escapeShellArg mountStop}

  mkdir -p "$out"
  touch "$out/passed"
''
