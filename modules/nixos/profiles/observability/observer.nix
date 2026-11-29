# Observer role: collects metrics and logs from every host in the flake, and
# serves Grafana, VictoriaMetrics (or Prometheus), and other observability
# services. homepage. Enabled by `profiles.observability.observer.enable`.
{ config, lib, pkgs, self, ... }:

with lib;
let
  cfg = config.profiles.observability;
  enabled = cfg.enable && cfg.observer.enable;
  mdnsJson = "/etc/prometheus/mdns-sd.json";
  grafanaPort = config.services.grafana.settings.server.http_port;
  grafanaDomain = config.services.grafana.settings.server.domain;
  promDomain = "prometheus.${cfg.observer.rootDomain}";
  promPort = config.services.prometheus.port;
  uptimeKumaPort = 3001;
  uptimeKumaDomain = "uptime.${cfg.observer.rootDomain}";
  appleHealthPort = 6969;
  vmPort = cfg.observer.victoriametrics.port;
  vmGrafanaDatasource = "victoriametrics-datasource";
  # Grafana psotgres database settings
  grafanaPgDb = {
    name = "grafana";
    user = "grafana";
  };

  # All systems configured by the flake. Used to generate scrape targets.
  allHostConfigs = mapAttrs (_: system: system.config) self.outputs.nixosConfigurations;

  newMkExporter = { instance, hostname ? instance }: (service: exporter: {
    targets = [ "${hostname}:${toString exporter.port}" ];
    labels = {
      inherit instance service;
    };
  });

  # tailscale scrape targets
  tailscaleScrapeTargets =
    let
      hostConfigs = filterAttrs (_: config: config.profiles.observability.scrapeTailscale) allHostConfigs;
      mkHostExporters =
        (instance: config:
          let
            mkExporter = newMkExporter {
              inherit instance;
            };
          in
          mapAttrsToList mkExporter config.profiles.observability.enabledExporters);
    in
    concatLists (mapAttrsToList mkHostExporters hostConfigs);
  # local domain scrape targets
  lanScrapeTargets =
    let
      hostConfigs = filterAttrs (_: config: !config.profiles.observability.scrapeTailscale) allHostConfigs;
      mkHostExporters = (instance: config:
        let
          subdomain = "${instance}.sys.home.${cfg.observer.rootDomain}";
          mkExporter = newMkExporter {
            inherit instance;
            hostname = subdomain;
          };
        in
        mapAttrsToList mkExporter config.profiles.observability.enabledExporters);
    in
    concatLists (mapAttrsToList mkHostExporters hostConfigs);

  # eclssd scrape targets
  eclssScrapeTargets =
    let
      mkScrapeConfig = (instance: config:
        let
          subdomain = "${instance}.eclss.home.${cfg.observer.rootDomain}";
          eclssdPort = config.services.eclssd.server.port;
        in
        {
          targets = [ "${subdomain}:${toString eclssdPort}" ];
          labels = {
            inherit instance;
            location = "${config.services.eclssd.location}";
          };
        }
      );
      eclssHosts = filterAttrs (_: cfg: cfg.services.eclssd.enable) allHostConfigs;
    in
    (mapAttrsToList mkScrapeConfig eclssHosts);
in
{
  options.profiles.observability.observer =
    let
      vmDuration = types.strMatching ''[0-9]+[smhdwy]?'';
    in
    {
      enable = mkEnableOption "observability collector";
      enableUnifi = mkEnableOption "Unifi poller";
      rootDomain = mkOption {
        type = types.str;
        default = "elizas.website";
        description = "The root domain for observability services.";
      };

      victoriametrics = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = ''
            use VictoriaMetrics as the timeseries database (instead of Prometheus).
          '';
        };
        port = mkOption {
          type = types.int;
          default = 8428;
          description = "VictoriaMetrics TSDB port";
        };

        # TODO(eliza): contribute this to the upstream nixos module
        retentionPeriod = mkOption {
          type = types.nullOr vmDuration;
          default = null;
          example = "15d";
          description = ''
            How long to retain samples in storage.
            The minimum retentionPeriod is 24h or 1d. See also -retentionFilter
            The following optional suffixes are supported: s (second), h (hour),
            d (day), w (week), y (year).
            If a suffix isn't set, then the duration is counted in months
            (default 1).

            See [the VictoriaMetrics documentation][1] for more information.
            [1]: https://docs.victoriametrics.com/victoriametrics/single-server-victoriametrics/#retention
          '';
        };

        inMemoryDataFlushInterval = mkOption {
          type = types.nullOr vmDuration;
          default = null;
          example = "15s";
          description = ''
            Configures the flush interval for in-memory data.

            The interval for guaranteed saving of in-memory data to disk.
            The saved data survives unclean shutdowns such as OOM crash,
            hardware reset, SIGKILL, etc. Bigger intervals may help increase the
            lifetime of flash storage with limited write cycles (e.g. Raspberry
            Pi). Smaller intervals increase disk IO load.
            Minimum supported value is 1s (default 5s).

            If this is `null`, no `-inmemoryDataFlushInterval` setting is passed
            to VictoriaMetrics, so the default value is used.

            See [the VictoriaMetrics documentation][1] for more information.
            [1]: https://docs.victoriametrics.com/victoriametrics/single-server-victoriametrics/#storage
          '';
        };
      };

      grafana = {
        useSystemPostgres = mkOption {
          type = types.bool;
          default = config.services.postgresql.enable;
          description = "use the system PostgreSQL database for Grafana.";
        };
        publicDashboards = mkOption {
          type = with types; attrsOf str;
          description = ''
            A map of URL paths to Grafana public dashboard URLs. A redirect
            for each path to the corresponding public dashboard URL will be
            added to NGINX.'';
          default = { };
          example = {
            "eclss" = "5c87345de11549dca71df920f8de526d";
            "eliza-ops" = "bc53c5457dbd4705bb0d56e67f57408c";
          };
        };

        secretKeyFile = mkOption {
          type = types.path;
        };
      };

      appleHealthIngester = {
        enable = mkEnableOption "ingest data from Apple Health (requires victoriametrics)";
      };

      dashy = {
        enable = mkEnableOption "enable Dashy homepage";
      };

      uptimeKuma = {
        enable = mkEnableOption "enable Uptime Kuma uptime monitoring";
      };
    };

  config = mkIf enabled (mkMerge [
    {
      #### Grafana ####
      services.grafana = {
        enable = true;
        settings = {
          # auth.disable_login_form = true;
          "auth.anonymous".enable = true;
          "auth.anonymous".enabled = true;
          "auth.anonymous".org_name = "randos";
          "auth.anonymous".org_role = "Viewer";

          server = {
            domain = "grafana.${cfg.observer.rootDomain}";
            serve_from_sub_path = true;
            http_port = mkDefault 9094;
            http_addr = "127.0.0.1";
          };

          security = {
            admin_user = "admin";
            # default, pls changeme
            # TODO: put this in an agenix secret so it doesn't have to be changed post install..
            admin_password = "admin";
            # using the Grafana file provider:
            # https://grafana.com/docs/grafana/latest/setup-grafana/configure-grafana/#file-provider
            secret_key = "$__file{${toString cfg.observer.grafana.secretKeyFile}}";
          };

          plugins = mkIf cfg.observer.victoriametrics.enable {
            # see https://docs.victoriametrics.com/grafana-datasource/#why-victoriametrics-datasource-is-unsigned
            allow_loading_unsigned_plugins = vmGrafanaDatasource;
          };

          database = mkIf (cfg.observer.grafana.useSystemPostgres && config.services.postgresql.enable) {
            inherit (grafanaPgDb) name user;
            type = "postgres";
            # Connect over the Unix socket, since the `pg_hba` rules below only
            # allow `local` (socket) connections with peer authentication.
            host = "/run/postgresql";
          };
        };

        provision.datasources.settings.datasources = mkMerge [
          (mkIf (!cfg.observer.victoriametrics.enable) [
            {
              name = "Prometheus";
              type = "prometheus";
              access = "proxy";
              url = "http://127.0.0.1:${toString promPort}";
            }
          ])
          (mkIf cfg.observer.victoriametrics.enable [
            {
              name = "VictoriaMetrics";
              type = vmGrafanaDatasource;
              access = "proxy";
              url = "http://127.0.0.1:${toString vmPort}";
            }
            # TODO until the VictoriaMetrics datasource works
            {
              name = "VictoriaMetrics Prometheus";
              type = "prometheus";
              access = "proxy";
              url = "http://127.0.0.1:${toString vmPort}";
            }
          ])
        ];
      };

      #### Prometheus: scrape configs and exporters ####
      #
      # The scrape configs are also used by VictoriaMetrics when it is enabled.
      services.prometheus = {
        # Only run the Prometheus server if VictoriaMetrics is not the TSDB.
        enable = mkIf (!cfg.observer.victoriametrics.enable) true;
        port = mkIf (!cfg.observer.victoriametrics.enable) (mkDefault 9001);

        exporters = {
          nginx = {
            enable = config.services.nginx.enable;
            port = mkDefault 9113;
            scrapeUri = "http://localhost/nginx_status";
          };
          nginxlog.enable = config.services.nginx.enable;

          # XXX THIS DOESNT WORK
          snmp = mkIf cfg.snmp.enable {
            enable = true;
            configuration = {
              auths = {
                public_v2 = {
                  community = "public";
                  version = 2;
                };
              };
            };
          };

          unpoller = mkIf cfg.observer.enableUnifi {
            enable = true;
            log.prometheusErrors = true;
            loki = {
              url = "http://127.0.0.1:${toString cfg.loki.port}";
            };
            controllers = [{
              user = "readonly2";
              pass = config.age.secrets.unpoller-copernicus.path;
              # Per the Unpoller docs:
              # > When configuring make sure that you do not include :8443
              # > on the url of the controller if you are using unifios.
              # > Those are: UDM Pro, UDM, UXG, or CloudKey with recent
              # > firmware.
              url = "https://unifi";
              verify_ssl = false;
              save_events = true;
              save_anomalies = true;
              save_alarms = true;
              save_dpi = false;
              save_sites = true;
              save_ids = false;
            }];
          };
        };

        scrapeConfigs = mkMerge [
          [
            # tailscale service discovery
            {
              job_name = "tailscale";
              scrape_interval = "10s";
              scrape_timeout = "8s";
              metrics_path = "/metrics";
              scheme = "http";
              static_configs = tailscaleScrapeTargets;
              relabel_configs = [
                {
                  source_labels = [ "__address__" ];
                  target_label = "address";
                }
              ];
            }
            # local DNS service discovery
            {
              job_name = "lan";
              scrape_interval = "10s";
              scrape_timeout = "8s";
              metrics_path = "/metrics";
              scheme = "http";
              static_configs = lanScrapeTargets;
              relabel_configs = [
                {
                  source_labels = [ "__address__" ];
                  target_label = "address";
                }
              ];
            }
            # eclss
            {
              job_name = "eclss";
              scrape_interval = "10s";
              scrape_timeout = "8s";
              metrics_path = "/metrics";
              scheme = "http";
              static_configs = eclssScrapeTargets;
              relabel_configs = [
                {
                  source_labels = [ "__address__" ];
                  target_label = "address";
                }
                # {
                #   "if" = ''{instance=~"clavius.*"}'';
                #   target_label = "location";
                #   replacement = "office";
                # }
              ];
            }
            # local services
            {
              job_name = "${config.networking.hostName}";
              static_configs =
                [
                  {
                    targets = [ "127.0.0.1:${toString cfg.loki.port}" ];
                    labels = {
                      service = "loki";
                      instance = "${config.networking.hostName}";
                    };
                  }
                ];
            }
          ]

          # mDNS service discovery
          (mkIf cfg.prometheusMdns.enable [
            {
              job_name = "mdns-sd";
              scrape_interval = "10s";
              scrape_timeout = "8s";
              metrics_path = "/metrics";
              scheme = "http";
              file_sd_configs = [{
                files = [ mdnsJson ];
                refresh_interval = "5m";
              }];
              relabel_configs = [
                {
                  source_labels = [ "__meta_service" ];
                  target_label = "service";
                }
                {
                  source_labels = [ "__meta_host" ];
                  target_label = "host";
                }
              ];
            }
          ])

          (mkIf cfg.snmp.enable [
            {
              job_name = "snmp_exporter";
              static_configs = [
                {
                  targets = [ "127.0.0.1:${toString config.services.prometheus.exporters.snmp.port}" ];
                  labels = {
                    service = "snmp-exporter";
                    instance = "${config.networking.hostName}";
                  };
                }
              ];
            }
          ])
        ];
      };

      assertions = [{
        assertion = cfg.observer.grafana.useSystemPostgres -> config.services.postgresql.enable;
        message = ''
          profiles.observability.observer.grafana.useSystemPostgres is set, but
          `services.postgresql` is not enabled.
        '';
      }];

      warnings = mkMerge [
        (mkIf cfg.snmp.enable [ "i haven't finished the SNMP config so this probly wont work" ])
      ];

      age.secrets = mkIf cfg.observer.enableUnifi {
        unpoller-copernicus.rekeyFile = ./unpoller-copernicus.age;
      };
    }

    #### Prometheus mDNS service discovery ####
    (mkIf cfg.prometheusMdns.enable {
      environment.systemPackages = with pkgs; [ prometheusMdns ];

      systemd.services.prometheus-mdns = {
        enable = true;
        description = "Prometheus mDNS service discovery";
        unitConfig = { Type = "simple"; };
        # prometheus will warn if the scrape target file is missing, so ensure
        # this service starts first.
        before = [ "prometheus.service" ];
        serviceConfig = {
          ExecStart = ''
            ${pkgs.prometheusMdns}/bin/prometheus-mdns-sd -out ${mdnsJson}
          '';
          Restart = "always";
        };
        wantedBy = [ "multi-user.target" ];
      };
    })

    #### VictoriaMetrics ####
    (mkIf cfg.observer.victoriametrics.enable {
      services.victoriametrics =
        let
          vmCfg = cfg.observer.victoriametrics;
          scrapeConfigFile = (pkgs.formats.yaml { }).generate "prom-scrape-config.yml" {
            scrape_configs = config.services.prometheus.scrapeConfigs;
          };
        in
        {
          enable = true;
          listenAddress = ":${toString vmPort}";
          inherit (vmCfg) retentionPeriod;
          extraOptions =
            mkMerge [
              [
                # required for victoriametrics to parse the config
                "-promscrape.config.strictParse=false"
                "-promscrape.config=${scrapeConfigFile}"
                # rename influxdb metrics names to not be malformed in
                # prometheus
                # e.g. change `/` to `_`, etc
                "-usePromCompatibleNaming=true"
                # Per the VictoriaMetrics docs, there can sometimes be data read
                # corruption on ZFS when using the `mincore()` syscall:
                # https://docs.victoriametrics.com/victoriametrics/troubleshooting/#filesystem-read-corruption-on-zfs
                "-fs.disableMincore"
              ]
              (mkIf (vmCfg.inMemoryDataFlushInterval != null) [
                "-inmemoryDataFlushInterval=${vmCfg.inMemoryDataFlushInterval}"
              ])
            ];
        };

      networking.firewall.allowedTCPPorts = [ vmPort ];

      # Apple Health ingester, which writes to VictoriaMetrics' InfluxDB API.
      virtualisation.oci-containers.containers = mkIf cfg.observer.appleHealthIngester.enable (
        let
          hostDnsName = "host.docker.internal";
        in
        {
          apple-health-ingester = {
            image = "irvinlim/apple-health-ingester:v0.4.0";
            cmd = [
              "--log=debug"
              "--backend.influxdb"
              "--influxdb.serverURL=http://${hostDnsName}:${toString vmPort}"
              "--influxdb.orgName=eliza-networks"
              "--influxdb.metricsBucketName=apple_health_metrics"
              "--influxdb.workoutsBucketName=apple_health_workouts"
              "--http.listenAddr=:${toString appleHealthPort}"
              #                 ngester \
              # --backend.influxdb \
              # --influxdb.serverURL=http://localhost:8086 \
              # --influxdb.authToken=INFLUX_API_TOKEN \
              # --influxdb.orgName=my-org \
              # --influxdb.metricsBucketName=apple_health_metrics \
              # --influxdb.workoutsBucketName=apple_health_workouts
            ];
            environment = {
              TZ = "${config.time.timeZone}";
            };
            ports = [
              "${toString appleHealthPort}:${toString appleHealthPort}"
            ];
            extraOptions = [
              "--add-host=${hostDnsName}:host-gateway"
            ];
          };
        }
      );
    })

    #### Uptime Kuma ####
    (mkIf cfg.observer.uptimeKuma.enable
      {
        services.uptime-kuma = {
          enable = true;
          settings = {
            PORT = toString uptimeKumaPort;
          };
        };
        # service configs for uptime-kuma that the upstream NixOS module
        # doesn't have options for
        systemd.services.uptime-kuma = {
          # add the 'docker' group so that `uptime-kuma` can monitor local
          # Docker containers' up-ness.
          serviceConfig.SupplementaryGroups = "docker";
          # add tailscale to the PATH so that the tailscale ping thingy
          # works.
          path = [ pkgs.tailscale ];
        };
      })

    #### Dashy homepage ####
    (mkIf cfg.observer.dashy.enable
      {
        services.docker-dashy = {
          enable = true;
          settings = {
            pageInfo = {
              title = "home.${cfg.observer.rootDomain}";
            };
            appConfig = {
              # theme = "nord-frost";
              layout = "auto";
              iconSize = "medium";
              language = "en";
              statusCheck = true;
              hideComponents.hideSettings = false;
            };
            sections = [
              # {
              #   name = "overview";
              #   widgets = [
              #     { type = "system-info"; }
              #   ];
              # }
              {
                name = "monitoring";
                icon = "fas fa-monitor-heart-rate";
                items = [
                  {
                    title = "Grafana";
                    icon = "si-grafana";
                    url = "https://${grafanaDomain}";
                  }
                ] ++ (lists.optional cfg.observer.uptimeKuma.enable {
                  title = "Uptime Kuma";
                  icon = "si-uptime-kuma";
                  url = "https://${uptimeKumaDomain}";
                });
              }
              {
                name = "dashboards";
                icon = "fas fa-monitor-heart-rate";
                items = [
                  {
                    title = "ECLSS";
                    icon = "mdi-thermometer-lines";
                    url = "https://${grafanaDomain}/eclss";
                  }
                  {
                    title = "ElizaOps";
                    icon = "mdi-heart-pulse";
                    url = "https://${grafanaDomain}/eliza-ops";
                  }
                ];
              }
              {
                name = "LAN";
                icon = "mdi-lan";
                items = [
                  {
                    title = "Unifi";
                    icon = "si-ubiquiti";
                    url = "https://unifi";
                  }
                  {
                    title = "Noctis BMC";
                    icon = "mdi-console-network-outline";
                    url = "http://noctis-bmc.sys.home.${cfg.observer.rootDomain}";
                  }
                  {
                    title = "Rack #1 PDU #1";
                    icon = "mdi-power-socket-us";
                    url = "http://pdu1.rack1.home.${cfg.observer.rootDomain}";
                  }
                ] ++ (lists.optional cfg.observer.victoriametrics.enable {
                  title = "VictoriaMetrics";
                  icon = "si-victoriametrics";
                  url = "https://${config.networking.hostName}.sys.home.${cfg.observer.rootDomain}:${toString vmPort}";
                });
              }
            ];

          };
        };
      })

    #### nginx reverse proxy ####
    {
      services.nginx.virtualHosts =
        let
          forceSSL = true;
          useACMEHost = "home.${cfg.observer.rootDomain}";
        in
        mkMerge [
          (mkIf config.profiles.nginx.enable {
            "home.${cfg.observer.rootDomain}" = {
              locations."/" = {
                proxyPass = "http://127.0.0.1:${toString config.services.docker-dashy.port}/";
              };
            };

            ${grafanaDomain} =
              let
                # rewrite public dashboard URLs to shorter ones
                redirects = mapAttrs'
                  (name: hash:
                    let
                      location = "/${name}";
                      return = "301 $scheme://${grafanaDomain}/public-dashboards/${hash}";
                    in
                    nameValuePair location {
                      inherit return;
                    })
                  cfg.observer.grafana.publicDashboards;
                locations = redirects // {
                  "/" = {
                    proxyPass = "http://127.0.0.1:${ toString grafanaPort}/";
                    proxyWebsockets = true;
                  };
                };
              in
              {
                inherit locations forceSSL useACMEHost;
              };

            ${uptimeKumaDomain} = {
              inherit forceSSL useACMEHost;
              locations."/" = {
                proxyPass = "http://127.0.0.1:${toString uptimeKumaPort}/";
                proxyWebsockets = true;
              };
            };

            "status.${cfg.observer.rootDomain}" = {
              inherit forceSSL useACMEHost;
              locations."/" = {
                proxyPass = "http://127.0.0.1:${ toString uptimeKumaPort}/";
                proxyWebsockets = true;
                extraConfig = ''
                  proxy_set_header Host status.${cfg.observer.rootDomain};
                  proxy_set_header X-Forwarded-Host status.${cfg.observer.rootDomain};
                '';
              };
            };

            "${config.networking.hostName}.local" = {
              locations."/grafana/" = {
                proxyPass = "http://127.0.0.1:${toString grafanaPort}/";
                proxyWebsockets = true;
                extraConfig = "proxy_redirect default;";
              };
              locations."/prometheus/" = {
                proxyPass = "http://127.0.0.1:${toString promPort}/";
                proxyWebsockets = true;
                extraConfig = "proxy_redirect default;";
              };
            };
          })

          # NOTE: unlike the other vhosts, this one is not conditional on
          # `profiles.nginx.enable`.
          (mkIf (!cfg.observer.victoriametrics.enable) {
            ${promDomain} = {
              inherit forceSSL useACMEHost;
              locations."/" = {
                proxyPass = "http://127.0.0.1:${toString promPort}/";
                proxyWebsockets = true;
              };
            };
          })
        ];
    }

    #### Alloy: nginx log scraping ####
    (mkIf config.profiles.nginx.enable {
      # Allow Alloy to read nginx logs
      systemd.services.alloy.serviceConfig.ReadOnlyPaths = [ "/var/log/nginx" ];

      # Alloy config for scraping nginx log files.
      # This file is loaded alongside the journal config from loki.nix,
      # and forwards parsed nginx logs to the same loki.write endpoint.
      environment.etc."alloy/nginx.alloy".text = ''
        // --- Nginx log file source ---
        loki.source.file "nginx" {
          targets    = [
            {__path__ = "/var/log/nginx/*log", host = "${config.networking.hostName}", job = "nginx"},
          ]
          forward_to = [loki.process.nginx.receiver]
          file_match {
            enabled = true
          }
        }

        // --- Nginx log processing pipeline ---
        loki.process "nginx" {
          forward_to = [loki.write.default.receiver]

          stage.match {
            selector = "{job=\"nginx\"}"

            stage.regex {
              expression = "^(?P<remote_addr>[\\w\\.]+) - (?P<remote_user>[^ ]*) \\[(?P<time_local>.*)\\] \"(?P<method>[^ ]*) (?P<request>[^ ]*) (?P<protocol>[^ ]*)\" (?P<status>[\\d]+) (?P<body_bytes_sent>[\\d]+) \"(?P<http_referer>[^\"]*)\" \"(?P<http_user_agent>[^\"]*)\""
            }

            stage.labels {
              values = {
                remote_addr     = "",
                remote_user     = "",
                time_local      = "",
                method          = "",
                request         = "",
                protocol        = "",
                status          = "",
                body_bytes_sent = "",
                http_referer    = "",
                http_user_agent = "",
              }
            }
          }
        }
      '';
    })

    (mkIf (cfg.observer.grafana.useSystemPostgres && config.services.postgresql.enable) {

      # If Grafana is configured to use the system postgres, make sure that a
      # database exists for it.
      services.postgresql = {
        ensureDatabases = [ grafanaPgDb.name ];
        ensureUsers = [{
          name = grafanaPgDb.user;
          ensureDBOwnership = true;
        }];
        # Host-based authentication for grafana
        authentication = ''
          local ${grafanaPgDb.name} ${grafanaPgDb.user} peer
          local all ${grafanaPgDb.user} reject
        '';
      };

      # If Grafana is using the local postgres, it cannot start unless Postgres
      # is up.
      systemd.services.grafana = {
        after = [ "postgresql.target" ];
        requires = [ "postgresql.target" ];
      };
    })
  ]);
}
