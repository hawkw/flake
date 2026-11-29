{ config, lib, ... }:

with lib;
let
  cfg = config.profiles.observability;

  # Generate the Alloy configuration for journal log scraping.
  mkAlloyConfig = lokiUrl: ''
    loki.write "default" {
      endpoint {
        url = "${lokiUrl}"
      }
    }

    // systemd relabeling rules
    discovery.relabel "logs_journal_scrape" {
      targets = []

      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label  = "unit"
      }

      rule {
        source_labels = ["__journal__boot_id"]
        target_label  = "boot_id"
      }

      rule {
        source_labels = ["__journal__transport"]
        target_label  = "transport"
      }

      rule {
        source_labels = ["__journal_priority_keyword"]
        target_label  = "level"
      }
    }

    // read logs from journald
    loki.source.journal "journald_logs" {
      forward_to     = [loki.write.default.receiver]
      relabel_rules  = discovery.relabel.logs_journal_scrape.rules
      max_age        = "12h"
      format_as_json = true
      labels         = {
        job  = "systemd-journal",
        instance = "${config.networking.hostName}",
      }
    }
  '';
in
{
  options.profiles.observability.loki = with types; {
    enable = mkOption {
      type = bool;
      default = true;
      description = "Enable the Loki log aggregation service.";
    };
    port = mkOption {
      type = int;
      default = 3100;
      description = ''
        The port to run the Loki service on. Loki listens only on localhost;
        other hosts push to it through the reverse proxy at `domain`.
      '';
    };

    domain = mkOption {
      type = str;
      default = "loki.home.elizas.website";
      description = ''
        The DNS name of the Loki vhost on the observer, which every host's
        Alloy pushes logs to over HTTPS. The observer serves this vhost using
        its `profiles.acme` certificate, which must cover this name.

        This name should resolve to whichever host is the observer (e.g. as a
        CNAME to that host's name), so that moving the observer requires only
        a DNS change, rather than rebuilding every host.
      '';
    };

    retentionPeriod = mkOption {
      type = strMatching "[1-9][0-9]*[dwy]";
      default = "31d";
      example = "14d";
      description = ''
        How long the compactor should retain log entries before deleting them,
        in days (`d`), weeks (`w`), or years (`y`).
      '';
    };

    alloyPort = mkOption {
      type = int;
      default = 28183;
      description = "The port to run the Alloy HTTP server on.";
    };
  };

  config = mkMerge [
    #### OBSERVEE: Alloy log shipper ####
    (mkIf cfg.loki.enable {
      services.alloy = {
        enable = true;
        extraFlags = [
          "--server.http.listen-addr=127.0.0.1:${toString cfg.loki.alloyPort}"
          "--disable-reporting"
        ];
      };

      environment.etc."alloy/config.alloy".text = mkDefault
        (mkAlloyConfig "https://${cfg.loki.domain}/loki/api/v1/push");
    })

    #### OBSERVER: Loki server ####
    (mkIf (cfg.loki.enable && cfg.observer.enable) (
      let
        # Loki's systemd `StateDirectory=`, relative to /var/lib.
        stateDir = "loki";
        dataDir = "/var/lib/${stateDir}";
      in
      {
        # Let systemd create Loki's data directory, and chown it to Loki's user,
        # when Loki starts, rather than having user activation create it as
        # Loki's home directory (`createHome`). Having systemd do it by creating
        # the `StateDirectory` instead ensures that this happens when the
        # service starts, which (if we are using `requiresZfsMounts`) will only
        # happen after the dataset is mounted.
        users.users.${config.services.loki.user}.createHome = mkForce false;
        systemd.services.loki.serviceConfig = {
          StateDirectory = stateDir;
          StateDirectoryMode = "0700";
        };

        services.grafana.provision.datasources.settings.datasources = [
          {
            name = "Loki";
            type = "loki";
            access = "proxy";
            url = "http://127.0.0.1:${toString cfg.loki.port}";
          }
        ];

        # On the observer node, point Alloy at the local Loki instance
        # instead of the default remote URL. This way, the observer's own logs
        # (including the reverse proxy's) don't depend on DNS or on the proxy.
        environment.etc."alloy/config.alloy".text = mkForce
          (mkAlloyConfig "http://localhost:${toString cfg.loki.port}/loki/api/v1/push");

        #### OBSERVER: Loki ####
        services.loki = {
          enable = true;
          # This must be set by this module, as we configure `StateDirectory` to
          # create it. A conflicting definition will break things.
          inherit dataDir;
          configuration = {
            # TODO(eliza): auth?
            auth_enabled = false;
            server = {
              http_listen_address = "127.0.0.1";
              http_listen_port = cfg.loki.port;
              # Loki's gRPC server (port 9095 by default) is only used
              # between Loki's own components in this single-instance setup.
              grpc_listen_address = "127.0.0.1";
            };

            common = {
              ring = {
                # The address this instance advertises to the (in-memory) ring,
                # which Loki's components use to reach each other over gRPC.
                # Must be reachable on `grpc_listen_address`.
                instance_addr = "127.0.0.1";
                kvstore.store = "inmemory";
              };
              replication_factor = 1;
              path_prefix = dataDir;
            };

            # ingester = {
            #   # Any chunk not receiving new logs in this time will be flushed
            #   chunk_idle_period = "1h";
            #   # All chunks will be flushed when they hit this age, default is 1h
            #   max_chunk_age = "1h";
            #   # Loki will attempt to build chunks up to 1.5MB, flushing first if
            #   # chunk_idle_period or max_chunk_age is reached first
            #   chunk_target_size = 1048576;
            #   # Must be greater than index read cache TTL if using an index cache
            #   # (Default index read cache TTL is 5m)
            #   chunk_retain_period = "30s";
            #   # # Chunk transfers disabled
            #   # max_transfer_retries = 0;
            # };

            schema_config.configs = [
              {
                from = "2020-01-01";
                store = "tsdb";
                object_store = "filesystem";
                schema = "v13";
                index = {
                  prefix = "index_";
                  period = "24h";
                };
              }
            ];

            storage_config = {
              # boltdb_shipper = {
              #   active_index_directory = "${dataDir}/boltdb-shipper-active";
              #   cache_location = "${dataDir}/boltdb-shipper-cache";
              #   # Can be increased for faster performance over longer query
              #   # periods, uses more disk space
              #   cache_ttl = "24h";
              # };
              filesystem = {
                directory = "${dataDir}/chunks";
              };
            };

            # Delete log entries older than `retentionPeriod`. Retention is
            # applied by the compactor, which marks expired chunks for deletion
            # and removes them after `retention_delete_delay`.
            compactor = {
              working_directory = "${dataDir}/compactor";
              retention_enabled = true;
              # Required when retention is enabled, to store delete requests.
              delete_request_store = "filesystem";
            };
            limits_config.retention_period = cfg.loki.retentionPeriod;

            # chunk_store_config = {
            #   max_look_back_period = "0s";
            # };

          };
        };
      }
    ))
  ];
}
