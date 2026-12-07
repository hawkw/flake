# Observer role: collects metrics and logs from every host in the flake, and
# serves Grafana, VictoriaMetrics (or Prometheus), and other observability
# services. homepage. Enabled by `profiles.observability.observer.enable`.
{ config, lib, pkgs, self, ... }:

with lib;
let
  cfg = config.profiles.observability;
  enabled = cfg.enable && cfg.observer.enable;

  grafanaPort = config.services.grafana.settings.server.http_port;
  promPort = config.services.prometheus.port;
  uptimeKumaPort = 3001;
  appleHealthPort = 6969;
  vmPort = cfg.observer.victoriametrics.port;
  vmGrafanaDatasource = "victoriametrics-metrics-datasource";
  # Grafana psotgres database settings
  grafanaPgDb = {
    name = "grafana";
    user = "grafana";
  };


  # The domain of the certificate requested by the ACME profile. This should
  # include a `*.<domain>` wildcard subject alternate name, and therefore, each
  # observability service can be served as a subdomain one label below it (e.g.
  # `grafana.<domain>`).
  vhostDomain = config.profiles.acme.domain;
  # Service domains
  # Configured separately from `vhostDomain`, since every host's vmagent pushes
  # to it (see `default.nix`).
  vmDomain = cfg.victoriametricsDomain;
  grafanaDomain = config.services.grafana.settings.server.domain;
  promDomain = "prometheus.${vhostDomain}";
  uptimeKumaDomain = "uptime.${vhostDomain}";

  # Services on the observer host to expose through the reverse proxy (either
  # caddy or gninx, depending on which is enabled). Each virtual host will proxy
  # to `127.0.0.1:<port>`, and permanently redirects each path in `redirects` to
  # the corresponding path on the same vhost. The set of vhosts to generate
  # depends on which observability services are enabled on this system.
  #
  # N.B. that in some cases, we must pass extra config to nginx (such as
  # enabling websockets), in `nginxExtraConfig`. `caddyExtraConfig` (default
  # empty) is the Caddy equivalent.
  #
  # `accessLog` (default `true`) controls whether the proxy writes an access
  # log line for each request to the vhost.
  proxiedVhosts = mapAttrs (_: v: { accessLog = true; caddyExtraConfig = ""; } // removeAttrs v [ "enable" ]) (filterAttrs (_: v: v.enable) {
    ${vhostDomain} = {
      enable = cfg.observer.dashy.enable;
      port = config.services.docker-dashy.port;
      redirects = { };
      nginxExtraConfig = "";
    };
    ${grafanaDomain} = {
      enable = true;
      port = grafanaPort;
      # rewrite public dashboard URLs to shorter ones
      redirects = mapAttrs'
        (name: hash: nameValuePair "/${name}" "/public-dashboards/${hash}")
        cfg.observer.grafana.publicDashboards;
      nginxExtraConfig = "";
    };
    ${uptimeKumaDomain} = {
      enable = cfg.observer.uptimeKuma.enable;
      port = uptimeKumaPort;
      redirects = { };
      nginxExtraConfig = "";
    };
    "status.${vhostDomain}" = {
      enable = cfg.observer.uptimeKuma.enable;
      port = uptimeKumaPort;
      redirects = { };
      nginxExtraConfig = ''
        proxy_set_header Host status.${vhostDomain};
        proxy_set_header X-Forwarded-Host status.${vhostDomain};
      '';
    };
    ${promDomain} = {
      enable = !cfg.observer.victoriametrics.enable;
      port = promPort;
      redirects = { };
      nginxExtraConfig = "";
    };
    ${vmDomain} = {
      enable = cfg.observer.victoriametrics.enable;
      port = vmPort;
      redirects = { };
      # nginx has no basic auth configured, so we assert that it is not
      # configured to serve the VictoriaMetrics vhost.
      # TODO(eliza): fix that maybe, except that i dgaf.
      nginxExtraConfig = "";
      # The vmagent user may only push samples. Everything else (queries, the
      # UI) requires the admin user.
      caddyExtraConfig =
        let
          # Generate a file directive that reads the bcrypt hash of each secret
          # from the corresponding agenix secret file when the config is loaded.
          loadHash = secret: "{file.${config.age.secrets.${secret}.path}}";
        in
        ''
          @push path /api/v1/write
          basic_auth @push {
            vmagent ${loadHash "victoriametrics-vmagent-password-hash"}
            admin ${loadHash "victoriametrics-admin-password-hash"}
          }

          @notPush not path /api/v1/write
          basic_auth @notPush {
            admin ${loadHash "victoriametrics-admin-password-hash"}
          }
        '';
    };
    # the domain for Loki logs to be pushed to is configured separately, so that
    # it can also be used in the observed host alloy config.
    ${cfg.loki.domain} = {
      enable = cfg.loki.enable;
      port = cfg.loki.port;
      redirects = { };
      # Alloy batches up to 1 MiB of log lines (before snappy compression) per
      # push, which can exceed nginx's default 1 MiB request body limit.
      nginxExtraConfig = "client_max_body_size 16m;";
      # Every host pushes about once a second, so access logs would be a
      # constant stream of writes. With nginx, which logs to the journal each
      # push would also produce a log line that Alloy then pushes back to Loki
      # needlessly.
      accessLog = false;
    };
  });

  # All systems configured by the flake. Used to generate scrape targets.
  allHostConfigs = mapAttrs (_: system: system.config) self.outputs.nixosConfigurations;
  # All hosts which the victoriametrics instance should scrape directly. Systems
  # using a local vmagent push their metrics to the remote write endpoint, so
  # they do not need to be included here.
  scrapeHosts = filterAttrs
    (_: cfg: !cfg.profiles.observability.vmagent.enable)
    allHostConfigs;

  # Scrape targets for directly-scraped hosts. This is generated from the list
  # of systems which do not use local vmagent to push metrics, and scrapes those
  # hosts by their LAN DNS names.
  #
  # Job names, labels, and other settings come from each host's
  # `promscrape.targets`.
  lanScrapeConfigs = mapAttrsToList
    (job_name: static_configs: {
      inherit job_name static_configs;
    })
    (zipAttrs (mapAttrsToList
      (host: hostCfg: mapAttrs
        (_: target:
          let
            # TODO(eliza): use networking.fqdn for this...
            domain = "${host}.sys.${cfg.observer.lanDomain}";
          in
          {
            targets = [ "${domain}:${toString target.port}" ];
            inherit (target) labels;
          })
        hostCfg.profiles.observability.promscrape.targets)
      scrapeHosts));

  # eclssd scrape targets
  eclssScrapeTargets =
    let
      mkScrapeConfig = (instance: config:
        let
          subdomain = "${instance}.eclss.${cfg.observer.lanDomain}";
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
      lanDomain = mkOption {
        type = types.str;
        default = config.profiles.acme.domain;
        defaultText = literalExpression "config.profiles.acme.domain";
        example = "home.example.com";
        description = ''
          The LAN DNS domain for discovering scraped hosts.

          This only affects how the observer finds other hosts. The observability
          services are always served under `profiles.acme.domain`, since
          their vhosts use that certificate.

          Eventually, this will probably change to using networking.fqdn to
          discover hosts on the LAN.
        '';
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
            added to the reverse proxy configuration.'';
          default = { };
          example = {
            "eclss" = "5c87345de11549dca71df920f8de526d";
            "eliza-ops" = "bc53c5457dbd4705bb0d56e67f57408c";
          };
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
        # Install plugins from the Nix store, rather than by hand into Grafana's
        # data directory. N.B. that this means Grafana loads plugins only from
        # here, so any other plugin must be added here too.
        declarativePlugins = mkIf cfg.observer.victoriametrics.enable [
          pkgs.grafanaPlugins.victoriametrics-metrics-datasource
        ];
        settings = {
          # auth.disable_login_form = true;
          "auth.anonymous".enable = true;
          "auth.anonymous".enabled = true;
          "auth.anonymous".org_name = "randos";
          "auth.anonymous".org_role = "Viewer";

          server = {
            domain = "grafana.${vhostDomain}";
            serve_from_sub_path = true;
            http_port = mkDefault 9094;
            http_addr = "127.0.0.1";
          };

          security =
            let
              secrets = config.age.secrets;
            in
            {
              admin_user = "admin";
              # agenix secrets are read using the Grafana file provider:
              # https://grafana.com/docs/grafana/latest/setup-grafana/configure-grafana/#file-provider

              # N.B. that this sets the default admin password when grafana
              # first runs. Changing it afterwards does not change the password.
              # To change the admin password after the database has been
              # initialized, use `grafana cli admin reset-admin-password`.
              admin_password = "$__file{${secrets.grafana-default-admin-password.path}}";
              # The key Grafana uses to encrypt secrets stored in its database
              # (e.g. datasource credentials),.
              secret_key = "$__file{${secrets.grafana-secret-key.path}}";
            };

          plugins = mkIf cfg.observer.victoriametrics.enable {
            # The packaged plugin ships a signature manifest, but Grafana
            # rejects the signature if any packaged file differs from it, which
            # can happen if the Nix build patches the backend binary. This
            # keeps the plugin loading either way.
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
        # VictoriaMetrics gets these in its own scrape config file.
        globalConfig = mkIf (!cfg.observer.victoriametrics.enable) cfg.promscrape.defaultConfig;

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

        # N.B. that job names must be unique. The exporters on every host
        # (including this one, and including the SNMP and UniFi exporters) are
        # in `lanScrapeConfigs`, or pushed by vmagent, so they must not get
        # jobs of their own here.
        scrapeConfigs = mkMerge [
          # Exporters on hosts without vmagent.
          lanScrapeConfigs
          [
            # # eclss
            # {
            #   job_name = "eclss";
            #   static_configs = eclssScrapeTargets;
            #   relabel_configs = [
            #     {
            #       source_labels = [ "__address__" ];
            #       target_label = "address";
            #     }
            #     # {
            #     #   "if" = ''{instance=~"clavius.*"}'';
            #     #   target_label = "location";
            #     #   replacement = "office";
            #     # }
            #   ];
            # }
            # Loki's own metrics.
            {
              job_name = "loki";
              static_configs = [{
                targets = [ "127.0.0.1:${toString cfg.loki.port}" ];
                labels.instance = config.networking.hostName;
              }];
            }
          ]
        ];
      };

      assertions = [
        (
          let
            jobs = map (j: j.job_name) config.services.prometheus.scrapeConfigs;
            duplicates = unique (filter (j: count (x: x == j) jobs > 1) jobs);
          in
          {
            assertion = duplicates == [ ];
            message = ''
              profiles.observability.observer: Prometheus scrape job names must
              be unique, but these are defined more than once:
              ${concatStringsSep ", " duplicates}
            '';
          }
        )
        {
          assertion = cfg.observer.grafana.useSystemPostgres -> config.services.postgresql.enable;
          message = ''
            profiles.observability.observer.grafana.useSystemPostgres is set, but
            `services.postgresql` is not enabled.
          '';
        }
        {
          assertion = config.profiles.acme.enable;
          message = ''
            profiles.observability.observer: `profiles.acme` must be enabled to
            request TLS certificates for observability services.
          '';
        }
      ];

      warnings = mkMerge [
        (mkIf cfg.snmp.enable [ "i haven't finished the SNMP config so this probly wont work" ])
      ];

      age.secrets = mkMerge [
        {
          # Grafana secrets are shared across all hosts, so moving it to a new
          # system will just rekey the secrets to that host, so these needn't
          # be changed
          grafana-default-admin-password = {
            generator.script = "passphrase";
            owner = "grafana";
          };
          # WARNING: Do not regenerate this once Grafana has been set up. A new
          # key makes Grafana unable to decrypt secrets already stored in its
          # database.
          grafana-secret-key = {
            generator.script = "base64";
            owner = "grafana";
          };
        }
        (mkIf cfg.observer.enableUnifi {
          unpoller-copernicus.rekeyFile = ./unpoller-copernicus.age;
        })
      ];
    }

    #### VictoriaMetrics ####
    (mkIf cfg.observer.victoriametrics.enable {
      # If the observer runs vmagent, it pushes to its own VictoriaMetrics
      # directly, rather than through DNS and the reverse proxy.
      profiles.observability.vmagent = {
        remoteWriteUrl = mkDefault "http://127.0.0.1:${toString vmPort}/api/v1/write";
        # Authentication is enforced by the reverse proxy, which this bypasses.
        basicAuth.enable = mkDefault false;
      };
      services.victoriametrics =
        let
          vmCfg = cfg.observer.victoriametrics;
          scrapeConfigFile = (pkgs.formats.yaml { }).generate "prom-scrape-config.yml" {
            global = cfg.promscrape.defaultConfig;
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
                #
                # TODO(eliza): mayhaps this ought to be enabled only when ZFS is
                # in use...
                "-fs.disableMincore"
                # Enable self-scraping to collect victoriametrics' own metrics.
                "-selfScrapeInterval=${cfg.promscrape.interval}"
              ]
              (mkIf (vmCfg.inMemoryDataFlushInterval != null) [
                "-inmemoryDataFlushInterval=${vmCfg.inMemoryDataFlushInterval}"
              ])
            ];
        };

      # VictoriaMetrics is reached through its vhost, so its port is not opened
      # on the LAN. The Apple Health ingester container still connects to it
      # directly, via the Docker bridge (`host.docker.internal`), which the
      # firewall does not trust by default.
      networking.firewall.interfaces.docker0.allowedTCPPorts =
        mkIf cfg.observer.appleHealthIngester.enable [ vmPort ];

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
              title = vhostDomain;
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
                    url = "http://noctis-bmc.sys.${cfg.observer.lanDomain}";
                  }
                  {
                    title = "Rack #1 PDU #1";
                    icon = "mdi-power-socket-us";
                    url = "http://pdu1.rack1.${cfg.observer.lanDomain}";
                  }
                ] ++ (lists.optional cfg.observer.victoriametrics.enable {
                  title = "VictoriaMetrics";
                  icon = "si-victoriametrics";
                  url = "https://${vmDomain}";
                });
              }
            ];

          };
        };
      })

    #### nginx reverse proxy ####
    # if nginx is enabled, configure it to serve the vhosts in `proxiedVhosts`.
    (mkIf config.services.nginx.enable {
      assertions = [{
        assertion = !cfg.observer.victoriametrics.enable;
        message = ''
          profiles.observability.observer: the VictoriaMetrics vhost is
          configured to require basic authentication, which is only implemented
          for Caddy.
        '';
      }];
      services.nginx.virtualHosts = mapAttrs
        (name: v: {
          forceSSL = true;
          useACMEHost = vhostDomain;
          locations = mapAttrs
            (_: target: { return = "301 $scheme://${name}${target}"; })
            v.redirects // {
            "/" = {
              proxyPass = "http://127.0.0.1:${toString v.port}/";
              proxyWebsockets = true;
              extraConfig = v.nginxExtraConfig
                + optionalString (!v.accessLog) "\naccess_log off;\n";
            };
          };
        })
        proxiedVhosts;
    })

    #### caddy reverse proxy ####
    # if caddy is enabled, configure it to serve the vhosts in `proxiedVhosts`.
    (mkIf config.services.caddy.enable {
      # N.B. that Caddy orders directives by type, so `basic_auth` in
      # `caddyExtraConfig` always runs before `reverse_proxy`, regardless of the
      # order in which they appear with the config.
      services.caddy.virtualHosts = mapAttrs
        (_: v: {
          useACMEHost = vhostDomain;
          # An empty `log` block disables the access log.
          logFormat = mkIf (!v.accessLog) null;
          extraConfig = concatStrings
            (mapAttrsToList (path: target: "redir ${path} ${target} permanent\n") v.redirects)
          + v.caddyExtraConfig
          + "reverse_proxy 127.0.0.1:${toString v.port}\n";
        })
        proxiedVhosts;

      # Basic auth credentials for the VictoriaMetrics vhost. The plaintext
      # passwords are Agenix `intermediary` secrets, so they are never decrypted
      # on this host. Instead, we generate derived secrets with their bcrypt
      # hashes for use in the Caddy config. The admin password can be read
      # with `agenix view`.
      #
      # N.B. that Caddy reads the hashes only when it loads its config. After
      # regenerating a password, Caddy must be reloaded to use the new hash.
      age.secrets = mkIf cfg.observer.victoriametrics.enable (
        let
          mkHash = password: {
            owner = config.services.caddy.user;
            generator = {
              dependencies = [ config.age.secrets.${password} ];
              # `caddy hash-password` reads the password from stdin (which
              # keeps it out of argv), and prints a bcrypt hash.
              script = { pkgs, lib, decrypt, deps, ... }: ''
                ${decrypt} ${lib.escapeShellArg (head deps).file} \
                  | ${pkgs.caddy}/bin/caddy hash-password
              '';
            };
          };
        in
        {
          victoriametrics-admin-password = {
            generator.script = "passphrase";
            intermediary = true;
          };
          victoriametrics-admin-password-hash = mkHash "victoriametrics-admin-password";
          victoriametrics-vmagent-password-hash = mkHash "victoriametrics-vmagent-password";
        }
      );
    })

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
