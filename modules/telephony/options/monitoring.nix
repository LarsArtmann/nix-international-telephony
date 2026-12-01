# Interface of services.telephony: the monitoring options. Part of the
# options/ split (types and shared defaults live in types.nix; the
# wiring lives one level up, see default.nix).
{
  config,
  lib,
  pkgs,
  ...
}:

{
  options.services.telephony = {

    fail2ban = {
      enable = lib.mkEnableOption "a fail2ban jail that bans sources of repeated SIP auth failures (scanner resistance for 5060/5080; digest auth stays the real gate — see the runbook's security notes)";

      maxretry = lib.mkOption {
        type = lib.types.ints.positive;
        default = 5;
        description = "SIP auth failures within findtime before the source IP is banned.";
      };

      findtime = lib.mkOption {
        type = lib.types.ints.positive;
        default = 600;
        description = "Seconds within which maxretry failures must occur.";
      };

      bantime = lib.mkOption {
        type = lib.types.ints.positive;
        default = 600;
        description = "Seconds a banned source IP is blocked.";
      };

      nginxScanner = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Also guard the HTTPS surface: an nginx jail bans source IPs
            that repeatedly probe scanner paths (wp-login/phpMyAdmin/.env/
            .git/...) against the webphone vhost. Effective only while
            fail2ban.enable and webphone.enable are both set; shares
            maxretry/findtime/bantime with the SIP jail. Like the SIP
            jail this cuts noise, it is not an access gate — TLS plus
            (where configured) basic auth remain the real doors.
            Mutually exclusive with web.edge = "external" (no nginx
            vhost renders there — use caddyScanner on the external
            edge's JSON access log).
          '';
        };
      };

      caddyScanner = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            The external-edge twin of nginxScanner (decision D4: rewrite,
            not retire): a fail2ban jail bans source IPs that repeatedly
            probe scanner paths (wp-login/phpMyAdmin/.env/.git/...)
            against the caddy edge, reading its JSON access log. The
            edge config must log with format json to the configured
            path (the web.edge = "external" render does). Shares
            maxretry/findtime/bantime with the SIP jail; cuts noise,
            never an access gate.
          '';
        };

        logPath = lib.mkOption {
          type = lib.types.str;
          default = "/var/log/caddy/access.log";
          description = "The caddy JSON access log path the scanner jail tails.";
        };
      };
    };

    monitoring = {
      enable = lib.mkEnableOption "the telephony health-check timer (a failing unit means the PBX is sick: sofia profiles down or gateway registrations lost)";

      intervalSec = lib.mkOption {
        type = lib.types.ints.positive;
        default = 60;
        description = ''
          Seconds between health-check runs (OnUnitActiveSec of the
          telephony-health timer).
        '';
      };

      requireGatewayReg = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Fail the health check when a gateway with register = true is not
          in state REGED. Disable while bringing a new ITSP trunk up.
        '';
      };

      scrapeJobs = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        description = ''
          Prometheus scrape jobs the stack's services expose, for a
          host-level scraper to consume. Pass-through list: the telephony
          modules append entries (pbx-lens adds one when its
          monitoring.scrape.enable is on); a host with services.prometheus
          (or Gatus) wires them into its own config, e.g.:

            services.prometheus.scrapeConfigs = map (job: {
              job_name = job.job_name;
              static_configs = [ { targets = job.targets; } ];
              metrics_path = job.metrics_path;
            }) config.services.telephony.monitoring.scrapeJobs;

          Kept as a plain attrs list so no host is forced to import the
          prometheus module to evaluate the telephony stack.
        '';
      };
    };

    backups = {
      enable = lib.mkEnableOption "restic backups of PBX state (voicemail, CDR, recordings) so it is not single-copy on-host";

      repository = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "sftp:u123456@u123456.your-storagebox.de:/backups/pbx";
        description = ''
          restic repository URL (sftp:, rest:, s3:, or a local path for
          tests). Exactly one of repository or repositoryFile when
          backups are enabled. Hetzner Storage Box via sftp is the
          reference off-host target.
        '';
      };

      repositoryFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = ''
          File containing the repository URL (the *File pair of
          repository, for when even the endpoint should stay out of the
          store).
        '';
      };

      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "File containing the restic repository password (required when backups are enabled).";
      };

      paths = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "/var/lib/private/freeswitch" ];
        description = ''
          Paths to back up. The default is the real DynamicUser state
          directory — /var/lib/freeswitch is only a symlink there and
          restic archives symlinks as links, not their contents (the
          VM test caught exactly that). Compose with the module-owned
          services.telephony.state.paths (recordings, CDR, messaging
          media, the webphone online-snapshot dir) so host configs
          never hardcode module paths; add your secrets directory
          (e.g. /var/lib/telephony-secrets) in the host config —
          hosts/pbx-prod shows the shape. Hot-copy caveat: FreeSWITCH
          keeps running during the snapshot, so a mid-write voicemail
          DB row is possible; messages are inserted atomically
          (insert_db), so a restore loses at most the last moments of
          one message. The webphone does not share this caveat: its
          state.paths entry is upstream's sqlite .backup snapshot
          (consistent by construction), and the restic unit pulls a
          fresh one in ahead of every run.
        '';
      };

      calendar = lib.mkOption {
        type = lib.types.str;
        default = "daily";
        description = "systemd calendar expression for the backup timer (OnCalendar).";
      };

      pruneOpts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [
          "--keep-daily 7"
          "--keep-weekly 4"
        ];
        description = "restic forget options applied after each backup (empty = keep everything).";
      };
    };

    alerts = {
      url = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "https://hc-ping.com/<uuid>/fail";
        description = ''
          Webhook URL that receives an HTTP POST whenever a supervised
          unit fails (telephony-health, fail2ban, restic-backup-*).
          Any endpoint that accepts a POST body works (healthchecks.io,
          a Slack webhook, ntfy.sh). Set exactly one of url or urlFile.
        '';
      };

      urlFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "File containing the webhook URL (the *File pair of url, for tokens that must stay out of the store).";
      };
    };
  };
}
