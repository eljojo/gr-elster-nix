{
  description = "gr-elster - Elster smart meter receiver for GNU Radio";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    let
      # Systems to support (includes Raspberry Pi)
      supportedSystems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];

      # Helper to generate per-system outputs
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;

      # Package builder for each system. The NixOS module and the overlay pass the
      # host's own pkgs, so its overlays (e.g. a test skip on a dependency) apply and
      # gnuradio is built once, not again from a second, unpatched nixpkgs.
      mkPackages = system: mkPackagesFor (import nixpkgs { inherit system; });
      mkPackagesFor = pkgs:
        let
          python = pkgs.python3;

          # Core gr-elster library
          gr-elster = pkgs.stdenv.mkDerivation rec {
            pname = "gr-elster";
            version = "git";

            src = pkgs.fetchFromGitHub {
              owner = "argilo";
              repo = "gr-elster";
              rev = "master";
              sha256 = "sha256-jyjSMARDx3Ly+90kggmxJVHSp0FU0Ak2Tudv8ulJiLk";
            };

            nativeBuildInputs = [
              pkgs.cmake
              pkgs.pkg-config
              pkgs.swig
            ];

            buildInputs = [
              pkgs.gnuradio
              pkgs.volk
              pkgs.spdlog
              pkgs.gmp
              pkgs.boost
              python
              python.pkgs.numpy
              python.pkgs.pybind11
            ];

            cmakeFlags = [
              "-DCMAKE_BUILD_TYPE=Release"
              "-DGR_ELSTER_ENABLE=ON"
            ];

            postInstall = ''
              mkdir -p $out/share/gnuradio/grc/blocks
              cp $src/apps/*.grc $out/share/gnuradio/grc/blocks/

              mkdir -p $out/bin
              cp $src/apps/decode_pcap.py $out/bin/elster-decode
              chmod +x $out/bin/elster-decode
            '';
          };

          # Find the correct soapy modules path (varies by version)
          soapyModulesPath = let
            dirs = builtins.attrNames (builtins.readDir "${pkgs.soapyrtlsdr}/lib/SoapySDR");
            moduleDirs = builtins.filter (n: builtins.match "modules.*" n != null) dirs;
          in "${pkgs.soapyrtlsdr}/lib/SoapySDR/${builtins.head moduleDirs}";

          # Generate the nogui Python script from our custom GRC (uses Soapy, not osmosdr)
          elster-nogui-py = pkgs.runCommand "elster-nogui-py" {
            nativeBuildInputs = [ pkgs.gnuradio ];
            HOME = "/tmp";
          } ''
            mkdir -p $out /tmp/.grc_gnuradio

            # Generate the hierarchical block first and put it where grcc can find it
            export GRC_HIER_PATH=$out
            export GRC_BLOCKS_PATH="$out:${gr-elster}/share/gnuradio/grc/blocks"

            grcc -o $out ${gr-elster}/share/gnuradio/grc/blocks/elster_channel_rx.grc

            # Now generate our custom nogui script (uses Soapy source, works on all platforms)
            grcc -o $out ${./grc/elster_nogui.grc}
          '';

          # Complete receiver package with wrapper script
          elster-rx = pkgs.writeShellScriptBin "elster-rx" ''
            set -e

            # Environment setup
            export SOAPY_SDR_PLUGIN_PATH="${soapyModulesPath}"
            export PYTHONPATH="${elster-nogui-py}:${gr-elster}/lib/${python.libPrefix}/site-packages:${pkgs.gnuradio}/lib/${python.libPrefix}/site-packages:${python.pkgs.numpy}/${python.sitePackages}:''${PYTHONPATH:-}"
            export GRC_BLOCKS_PATH="${gr-elster}/share/gnuradio/grc/blocks"

            # Data directory for pcap files
            DATA_DIR="''${ELSTER_DATA_DIR:-$PWD}"
            cd "$DATA_DIR"

            # Use local script if present, otherwise use the built-in one
            if [ -f "./elster_nogui.py" ]; then
              exec ${python}/bin/python3 ./elster_nogui.py "$@"
            else
              exec ${python}/bin/python3 ${elster-nogui-py}/elster_nogui.py "$@"
            fi
          '';

          # Decoder utility
          elster-decode = pkgs.writeShellScriptBin "elster-decode" ''
            export PYTHONPATH="${python.pkgs.pygraphviz}/lib/${python.libPrefix}/site-packages:''${PYTHONPATH:-}"
            exec ${python}/bin/python3 ${gr-elster}/bin/elster-decode "$@"
          '';

          # Feeds one meter into Home Assistant: the register over MQTT, the
          # hourly readings as an external statistic. Replaces the hourly
          # re-decode, which crashed on one bad packet and kept a full copy of
          # its output every hour.
          elster-feed = pkgs.writeShellScriptBin "elster-feed" ''
            exec ${python.withPackages (ps: [ ps.paho-mqtt ps.websocket-client ])}/bin/python3 ${./elster_feed.py} "$@"
          '';

        in {
          inherit gr-elster elster-rx elster-decode elster-feed elster-nogui-py;
          default = gr-elster;
        };

    in {
      # Per-system outputs
      packages = forAllSystems (system: mkPackages system);

      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = "${(mkPackages system).elster-rx}/bin/elster-rx";
        };
        elster-rx = {
          type = "app";
          program = "${(mkPackages system).elster-rx}/bin/elster-rx";
        };
        elster-decode = {
          type = "app";
          program = "${(mkPackages system).elster-decode}/bin/elster-decode";
        };
      });

      devShells = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };
          python = pkgs.python3;
          packages = mkPackages system;
        in {
          default = pkgs.mkShell {
            packages = [
              pkgs.gnuradio
              pkgs.rtl-sdr
              pkgs.soapysdr
              pkgs.soapyrtlsdr
              python
              python.pkgs.numpy
              python.pkgs.pygraphviz
              packages.gr-elster
              packages.elster-rx
              packages.elster-decode
            ] ++ pkgs.lib.optionals pkgs.stdenv.isLinux [
              pkgs.gqrx
            ];

            shellHook = ''
              export SOAPY_SDR_PLUGIN_PATH="$(ls -d ${pkgs.soapyrtlsdr}/lib/SoapySDR/modules* | head -1)"
              export GRC_BLOCKS_PATH="${packages.gr-elster}/share/gnuradio/grc/blocks''${GRC_BLOCKS_PATH:+:$GRC_BLOCKS_PATH}"
              export PYTHONPATH="${packages.gr-elster}/lib/${python.libPrefix}/site-packages:''${PYTHONPATH:-}"

              echo ""
              echo "=== gr-elster dev shell ==="
              echo ""
              echo "Commands:"
              echo "  elster-rx                    - Run CLI receiver"
              echo "  elster-decode *.pcap         - Decode captured packets"
              echo "  gnuradio-companion           - Open GUI (Linux)"
              echo ""
            '';
          };
        });

      # NixOS module for systemd service
      nixosModules.default = { config, lib, pkgs, ... }:
        let
          cfg = config.services.elster;
          packages = mkPackagesFor pkgs;
        in {
          options.services.elster = {
            enable = lib.mkEnableOption "Elster smart meter receiver";

            dataDir = lib.mkOption {
              type = lib.types.path;
              default = "/var/lib/elster";
              description = "Directory to store pcap captures";
            };

            user = lib.mkOption {
              type = lib.types.str;
              default = "elster";
              description = "User to run the service as";
            };

            group = lib.mkOption {
              type = lib.types.str;
              default = "elster";
              description = "Group to run the service as";
            };

            frequency = lib.mkOption {
              type = lib.types.int;
              default = 910600000;
              description = "Center frequency in Hz (default 910.6 MHz)";
            };

            gain = lib.mkOption {
              type = lib.types.int;
              default = 30;
              description = "RF gain in dB";
            };

            deviceSerial = lib.mkOption {
              type = lib.types.str;
              default = "";
              example = "elster";
              description = "RTL-SDR serial number to use (set with rtl_eeprom -s). Empty = use first available.";
            };

            keepDays = lib.mkOption {
              type = lib.types.nullOr lib.types.ints.positive;
              default = 40;
              description = ''
                Delete captures not written to in this many days, once a day; the
                newest is always kept. Null keeps them all. The feed continues its
                sums from what Home Assistant already holds, so pruning loses no
                imported history. Continuous capture writes about 2 MB a day.
              '';
            };

            feed = {
              enable = lib.mkEnableOption "feeding one meter's readings into Home Assistant";

              meter = lib.mkOption {
                type = lib.types.int;
                example = 123456;
                description = "LAN ID printed on the meter's label (the digits after 055-), in decimal.";
              };

              mqtt = {
                host = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "MQTT broker for the register sensor (with Home Assistant discovery). Null skips MQTT.";
                };
                port = lib.mkOption {
                  type = lib.types.port;
                  default = 1883;
                };
                user = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                };
                passwordFile = lib.mkOption {
                  type = lib.types.nullOr lib.types.path;
                  default = null;
                  description = "Read through systemd LoadCredential, so it can stay root-only.";
                };
              };

              homeAssistant = {
                url = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  example = "ws://homeassistant.local:8123/api/websocket";
                  description = "Websocket API for importing hourly statistics. Null skips the import.";
                };
                tokenFile = lib.mkOption {
                  type = lib.types.nullOr lib.types.path;
                  default = null;
                  description = "Long-lived access token. Read through systemd LoadCredential, so it can stay root-only.";
                };
              };
            };
          };

          config = lib.mkIf cfg.enable {
            # Create user/group
            users.users.${cfg.user} = {
              isSystemUser = true;
              group = cfg.group;
              home = cfg.dataDir;
              extraGroups = [ "plugdev" ];  # For USB access to RTL-SDR
            };
            users.groups.${cfg.group} = {};
            users.groups.plugdev = {};

            # Prevent kernel DVB drivers from claiming the RTL-SDR
            boot.blacklistedKernelModules = [
              "dvb_usb_rtl28xxu"
              "dvb_usb_v2"
              "rtl2832"
              "dvb_core"
            ];

            # Ensure data directory exists
            systemd.tmpfiles.rules = [
              "d ${cfg.dataDir} 0755 ${cfg.user} ${cfg.group} -"
            ];

            # udev rules for RTL-SDR - sets permissions and tags for systemd device units
            services.udev.extraRules = ''
              SUBSYSTEM=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="2838", GROUP="plugdev", MODE="0660", TAG+="systemd"
              SUBSYSTEM=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="2832", GROUP="plugdev", MODE="0660", TAG+="systemd"
            '';

            # The systemd service
            systemd.services.elster = {
              description = "Elster Smart Meter Receiver";
              after = [ "network.target" "systemd-udev-settle.service" ];
              wants = [ "systemd-udev-settle.service" ];
              wantedBy = [ "multi-user.target" ];

              environment = {
                ELSTER_DATA_DIR = cfg.dataDir;
                ELSTER_DEV_ARGS = lib.optionalString (cfg.deviceSerial != "") "serial=${cfg.deviceSerial}";
                SOAPY_SDR_PLUGIN_PATH = let
                  dirs = builtins.attrNames (builtins.readDir "${pkgs.soapyrtlsdr}/lib/SoapySDR");
                  moduleDirs = builtins.filter (n: builtins.match "modules.*" n != null) dirs;
                in "${pkgs.soapyrtlsdr}/lib/SoapySDR/${builtins.head moduleDirs}";
                PYTHONPATH = lib.concatStringsSep ":" [
                  "${packages.gr-elster}/lib/${pkgs.python3.libPrefix}/site-packages"
                  "${pkgs.gnuradio}/lib/${pkgs.python3.libPrefix}/site-packages"
                  "${pkgs.python3.pkgs.numpy}/${pkgs.python3.sitePackages}"
                  "${packages.elster-nogui-py}"
                ];
                GRC_BLOCKS_PATH = "${packages.gr-elster}/share/gnuradio/grc/blocks";
              };

              serviceConfig = {
                Type = "simple";
                User = cfg.user;
                Group = cfg.group;
                WorkingDirectory = cfg.dataDir;
                ExecStart = "${packages.elster-rx}/bin/elster-rx";
                Restart = "always";
                RestartSec = 10;

                # Hardening
                NoNewPrivileges = true;
                ProtectSystem = "strict";
                ProtectHome = true;
                ReadWritePaths = [ cfg.dataDir ];
                PrivateTmp = true;
              };
            };

            systemd.services.elster-prune = lib.mkIf (cfg.keepDays != null) {
              description = "Delete Elster captures older than ${toString cfg.keepDays} days";
              path = [ pkgs.coreutils pkgs.findutils ];
              script = ''
                cd ${lib.escapeShellArg cfg.dataDir}
                # The newest capture is the one elster-rx appends to and the feed
                # follows; it stays even if the receiver has been off a long time.
                # Newest by write time, not number: elster-rx reuses the lowest
                # free number once older ones are gone.
                newest=$(ls -1t elster-*.pcap 2>/dev/null | head -n 1)
                find . -maxdepth 1 -name 'elster-*.pcap' ! -name "$newest" \
                  -mtime +${toString cfg.keepDays} -print -delete
              '';
              serviceConfig = {
                Type = "oneshot";
                User = cfg.user;
                Group = cfg.group;
                NoNewPrivileges = true;
                ProtectSystem = "strict";
                ProtectHome = true;
                ReadWritePaths = [ cfg.dataDir ];
                PrivateTmp = true;
              };
            };
            systemd.timers.elster-prune = lib.mkIf (cfg.keepDays != null) {
              wantedBy = [ "timers.target" ];
              timerConfig = {
                OnCalendar = "daily";
                Persistent = true;
              };
            };

            # Follows the pcaps elster-rx writes; on start it replays all of
            # them still on disk (imports overwrite by hour, so that is
            # harmless) and continues the running sum from Home Assistant.
            systemd.services.elster-feed = lib.mkIf cfg.feed.enable {
              description = "Feed Elster meter ${toString cfg.feed.meter} into Home Assistant";
              after = [ "elster.service" "network-online.target" ];
              wants = [ "network-online.target" ];
              wantedBy = [ "multi-user.target" ];

              serviceConfig = {
                Type = "simple";
                User = cfg.user;
                Group = cfg.group;
                ExecStart = lib.escapeShellArgs ([
                  "${packages.elster-feed}/bin/elster-feed"
                  "--data-dir" cfg.dataDir
                  "--meter" (toString cfg.feed.meter)
                ] ++ lib.optionals (cfg.feed.mqtt.host != null) ([
                  "--mqtt-host" cfg.feed.mqtt.host
                  "--mqtt-port" (toString cfg.feed.mqtt.port)
                ] ++ lib.optionals (cfg.feed.mqtt.user != null) [
                  "--mqtt-user" cfg.feed.mqtt.user
                  "--mqtt-password-file" "%d/mqtt-password"
                ]) ++ lib.optionals (cfg.feed.homeAssistant.url != null) [
                  "--ha-url" cfg.feed.homeAssistant.url
                  "--ha-token-file" "%d/ha-token"
                ]);
                LoadCredential =
                  lib.optional (cfg.feed.mqtt.passwordFile != null) "mqtt-password:${cfg.feed.mqtt.passwordFile}"
                  ++ lib.optional (cfg.feed.homeAssistant.tokenFile != null) "ha-token:${cfg.feed.homeAssistant.tokenFile}";
                Restart = "always";
                RestartSec = 30;

                NoNewPrivileges = true;
                ProtectSystem = "strict";
                ProtectHome = true;
                ReadOnlyPaths = [ cfg.dataDir ];
                PrivateTmp = true;
              };
            };
          };
        };

      # Overlay for use in other flakes
      overlays.default = final: prev: {
        gr-elster = (mkPackagesFor final).gr-elster;
        elster-rx = (mkPackagesFor final).elster-rx;
        elster-decode = (mkPackagesFor final).elster-decode;
        elster-feed = (mkPackagesFor final).elster-feed;
      };
    };
}
