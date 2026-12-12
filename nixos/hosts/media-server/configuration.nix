# Edit this configuration file to define what should be installed on
# your system. Help is available in the configuration.nix(5) man page, on
# https://search.nixos.org/options and in the NixOS manual (`nixos-help`).
# NixOS-WSL specific options are documented on the NixOS-WSL repository:
# https://github.com/nix-community/NixOS-WSL
{
  config,
  lib,
  pkgs,
  username,
  ...
}: {
  nixpkgs.config.allowUnfree = true;

  imports = [./hardware-configuration.nix];

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  system.stateVersion = "24.11";

  nix.settings.experimental-features = ["nix-command" "flakes"];
  nix.settings.trusted-users = ["root" "boc"];

  environment.systemPackages = with pkgs; [git vim wget docker gnupg];

  environment.variables.EDITOR = "vim";

  programs.zsh.enable = true;

  users.users.${username} = {
    shell = pkgs.zsh;
    isNormalUser = true;
    group = "users";
    extraGroups = ["wheel" "networkmanager" "docker"];
  };

  security.sudo.enable = true;
  security.sudo.wheelNeedsPassword = false;

  # Keep the classic dbus implementation: nixpkgs 27.05 defaults to the broker,
  # and live-switching dbus triggers the nixos-rebuild pre-switch inhibitor
  # (which would make the daily system.autoUpgrade switch fail every night).
  services.dbus.implementation = "dbus";

  services.openssh.enable = true;
  virtualisation.docker.enable = true;

  # Disable USB autosuspend for the Sonoff Zigbee 3.0 dongle (CP2102, 10c4:ea60):
  # autosuspend makes the coordinator unresponsive (Z2M: SRSP ping timeout).
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="usb", ATTRS{idVendor}=="10c4", ATTRS{idProduct}=="ea60", ATTR{power/control}="on"
    ACTION=="add", SUBSYSTEM=="tty", ATTRS{idVendor}=="10c4", ATTRS{idProduct}=="ea60", ATTR{power/control}="on"
  '';

  # Firewall: keep SSH (22) open at all times + Home Assistant (host network, 8123).
  # HARD RULE: never remove 22 from this list (see ~/.vibe/skills/home-server-safety).
  networking.firewall.allowedTCPPorts = [ 22 8123 8086 21063 1883 9001 8090 53 80 443 ]; # 53/80/443 = dnsmasq+Caddy for tailscale split-DNS home zone # 8086 = ha-mcp, 21063 = HomeKit HAP, 1883 = MQTT, 9001 = MQTT ws, 8090 = Zigbee2MQTT frontend
  # UDP ports for Home Assistant LAN discovery (host network): mDNS (5353) + SSDP (1900).
  networking.firewall.allowedUDPPorts = [ 5353 1900 53 ]; # 53 = DNS for tailscale split-DNS
  # Let IGMP through so the router's multicast snooping keeps our groups alive.
  networking.firewall.extraInputRules = ''
    ip protocol igmp accept
  '';


  # Nightly archive of the home-server stack (HA config + consistent DB copy,
  # zigbee2mqtt + mosquitto data) into /home/boc/backups/<date>, kept 14 days.
  systemd.services.home-server-backup = {
    description = "Nightly archive of home-server configs";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${
        pkgs.writeShellApplication {
          name = "home-server-backup";
          runtimeInputs = [ pkgs.coreutils pkgs.gnutar pkgs.gzip pkgs.findutils pkgs.docker ];
          text = ''
            set -euo pipefail
            umask 077
            DEST=/home/boc/backups/$(date +%F)
            mkdir -p "$DEST"
            # consistent copy of the HA database via the container's python (sqlite online backup)
            mkdir -p /home/boc/home-server/homeassistant/backups
            docker exec homeassistant python3 -c "import sqlite3; s=sqlite3.connect('/config/home-assistant_v2.db'); d=sqlite3.connect('/config/backups/nightly.db'); s.backup(d); d.close(); s.close()"
            cp /home/boc/home-server/homeassistant/backups/nightly.db "$DEST/home-assistant_v2.db"
            # HA config without live db files, logs, lock
            tar -czf "$DEST/homeassistant-config.tgz" -C /home/boc/home-server/homeassistant \
              --exclude='home-assistant_v2.db*' --exclude='home-assistant.log*' --exclude='backups' --exclude='.ha_run.lock' .
            # zigbee2mqtt + mosquitto (config incl. passwd + data)
            tar -czf "$DEST/zigbee-mosquitto.tgz" -C /home/boc/home-server zigbee2mqtt mosquitto
            # retention: drop day-folders older than 14 days
            find /home/boc/backups -mindepth 1 -maxdepth 1 -type d -mtime +14 -exec rm -rf {} +
            echo "backup done: $DEST"
          '';
        }
      }/bin/home-server-backup";
    };
  };
  systemd.timers.home-server-backup = {
    description = "Nightly home-server backup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:30:00";
      Persistent = true;
    };
  };
  hardware.enableRedistributableFirmware = true;
  hardware.enableAllFirmware = true;
  boot.initrd.kernelModules = ["i915"];

  hardware.firmware = with pkgs; [linux-firmware];

  boot.kernelModules = ["i915"];
  boot.kernelParams = ["i915.enable_guc=3" "i915.fastboot=1" "i915.force_probe=46d4"];

  hardware.opengl.enable = true;
  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [
      libva
      libva-utils
      intel-media-driver # Modern Intel VAAPI / QSV driver
      intel-compute-runtime # OpenCL support (tone mapping, etc)
      ocl-icd # OpenCL ICD loader
      intel-gpu-tools # GPU monitoring tools
    ];
  };

  networking.useDHCP = true;

  services.tailscale.enable = true;
  # Auto-join the tailnet at boot with the reusable auth key kept OUTSIDE the
  # repo at /etc/tailscale/authkey (root:root 0400). It is read at runtime, so
  # it never enters the nix store or git. On a fresh reinstall, recreate that
  # file; otherwise fall back to interactive `sudo tailscale login`.
  systemd.services.tailscale-autologin = {
    description = "Join the tailnet with the auth key if not logged in";
    after = [ "tailscaled.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = [ pkgs.tailscale pkgs.jq ];
    script = ''
      state="$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty')"
      if [ "$state" != "Running" ]; then
        echo "tailscale state: ''${state:-unknown} - logging in with /etc/tailscale/authkey"
        tailscale up --auth-key "$(cat /etc/tailscale/authkey)"
      fi
    '';
  };

  # Monthly rotation of the reusable Tailscale auth key so it never expires
  # (auth keys are capped at 90 days). Uses the OAuth client credentials in
  # /etc/tailscale/oauth-client.env (root:root 0400, outside the repo) to mint a
  # fresh 90-day key, install it atomically as /etc/tailscale/authkey (read by
  # tailscale-autologin on next login), and delete superseded rotation keys.
  # Requires the tailnet tag "tag:media-server" (tagOwners) for OAuth-created keys.
  systemd.services.tailscale-key-rotate = {
    description = "Rotate the Tailscale auth key via the OAuth client";
    serviceConfig = {
      Type = "oneshot";
    };
    path = [ pkgs.coreutils pkgs.curl pkgs.jq pkgs.tailscale ];
    script = ''
      set -euo pipefail
      . /etc/tailscale/oauth-client.env
      : "$TS_OAUTH_CLIENT_ID" "$TS_OAUTH_CLIENT_SECRET"
      TAILNET="$(tailscale status --json | jq -r .MagicDNSSuffix)"
      TOKEN="$(curl -sf -X POST https://login.tailscale.com/api/v2/oauth/token \
        -d grant_type=client_credentials \
        -d client_id="$TS_OAUTH_CLIENT_ID" \
        -d client_secret="$TS_OAUTH_CLIENT_SECRET" | jq -r .access_token)"
      DESC="media-server-nixos-$(date +%Y-%m)"
      RESP="$(curl -sf -X POST "https://api.tailscale.com/api/v2/tailnet/$TAILNET/keys" \
        -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
        -d "{\"capabilities\":{\"devices\":{\"create\":{\"reusable\":true,\"ephemeral\":false,\"tags\":[\"tag:media-server\"]}}},\"expirySeconds\":7776000,\"description\":\"$DESC\"}")"
      NEWKEY="$(printf '%s' "$RESP" | jq -r .key)"
      NEWID="$(printf '%s' "$RESP" | jq -r .id)"
      umask 077
      printf '%s' "$NEWKEY" > /etc/tailscale/authkey.new
      chmod 0400 /etc/tailscale/authkey.new
      mv /etc/tailscale/authkey.new /etc/tailscale/authkey
      echo "installed new auth key: $DESC (id $NEWID)"
      curl -sf "https://api.tailscale.com/api/v2/tailnet/$TAILNET/keys" -H "Authorization: Bearer $TOKEN" \
        | jq -r --arg newid "$NEWID" '.keys[] | select(.keyType=="auth") | select((.description // "") | startswith("media-server-nixos")) | select(.id != $newid) | .id' \
        | while read -r id; do
            curl -sf -X DELETE "https://api.tailscale.com/api/v2/tailnet/$TAILNET/keys/$id" -H "Authorization: Bearer $TOKEN" >/dev/null || true
            echo "deleted superseded key: $id"
          done
      echo "tailscale auth key rotation done"
    '';
  };
  systemd.timers.tailscale-key-rotate = {
    description = "Monthly Tailscale auth key rotation";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "monthly";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };

  # Keep the system (incl. tailscale) current so the node is not flagged as
  # outdated/vulnerable in the Tailscale admin console. Daily switch from the
  # dotfiles flake with refreshed inputs; never reboots (allowReboot = false).
  # NOTE: this auto-activates the flake daily, so openssh + port 22 + docker
  # must stay enabled in this file at all times (see home-server-safety skill).
  system.autoUpgrade = {
    enable = true;
    flake = "/home/boc/dotfiles/nixos#media-server";
    flags = [
      "--update-input"
      "nixpkgs"
      "--update-input"
      "home-manager"
      "--update-input"
      "nixos-wsl"
    ];
    dates = "daily";
    operation = "switch";
    allowReboot = false;
  };

  # Use the 'powersave' governor to keep clocks lower and heat down
  powerManagement.cpuFreqGovernor = "powersave";

  # Enable Thermald (Intel's thermal management daemon)
  services.thermald.enable = true;

  # Optional: TLP for aggressive power management
  services.tlp = {
    enable = true;
    settings = {
      CPU_SCALING_GOVERNOR_ON_AC = "powersave";
      CPU_ENERGY_PERF_POLICY_ON_AC = "power";
    };
  };
}
