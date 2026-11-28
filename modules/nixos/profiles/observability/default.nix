# Profile for monitoring and telemetry.
#
# The main module configures services on a host to export monitoring (i.e.
# Prometheus metrics, etc), and the main configuration options for all hosts.
#
# Systems that collect telemetry data additionally declare
# `profiles.observability.observer.enable = true` to configure services like the
# prometheus collector. The observer configuration is defined in `observer.nix`.
#
# This module also computes `profiles.observability.enabledExporters`, which the
# observer module reads from every host's config to find the Prometheus scrape
# targets on the other systems in the flake.
{ config, lib, ... }:

with lib;
let
  cfg = config.profiles.observability;
  cfgExporters = config.services.prometheus.exporters;

  # List of exporter names that are deprecated and whose configs should not be
  # accessed.
  deprecatedExporterNames = [
    # The attribute named `unifi-poller` is deprecated in favor of
    # `unipoller`, and accessing the config for it emits a warning, so we
    # skip it to avoid that.
    "unifi-poller"
    # The `minio` exporter has been removed, so avoid touching it, since
    # accessing its attributes is an error.
    "minio"
    # The option `tor' can no longer be used since it's been removed. The
    # Tor exporter has been removed, as it was broken and unmaintained.
    "tor"
    # The option `rspamd' can no longer be used since it's been removed. The
    # Rspamd exporter has been removed. You can use the Rspamd /metrics
    # endpoint directly instead:
    "rspamd"
  ];

  enabledExporters = attrsets.filterAttrs
    (name: cfg:
      # Before accessing the exporter's config, make sure it's not deprecated,
      # to avoid a warning/error for accessing it. Also, a couple of exporters
      # are lists rather than attrsets, so avoid touching those, since it
      # would be a type error to access their `enable` property.
      if !(elem name deprecatedExporterNames) && isAttrs cfg
      then cfg.enable else false)
    cfgExporters;

  mkPromAvahiService = { name, port }:
    ''
      <?xml version="1.0" standalone='no'?>
      <!DOCTYPE service-group SYSTEM "avahi-service.dtd">
      <service-group>
        <name replace-wildcards="yes">Prometheus ${name}-exporter on %h</name>
        <service protocol="any">
          <type>_prometheus-http._tcp</type>
          <port>${toString port}</port>
        </service>
        <txt-record>service=${name}</txt-record>
        <txt-record>host=${config.networking.hostName}.local</txt-record>
      </service-group>
    '';
  mkPromExporterAvahiService = (name: mkPromAvahiService {
    inherit name;
    port = cfgExporters.${name}.port;
  });
in
{
  imports = [ ./observer.nix ./loki.nix ];

  options.profiles.observability = with types; {
    enable = mkEnableOption "observability";
    prometheusMdns.enable = mkEnableOption "Prometheus mDNS service discovery";
    scrapeTailscale = mkEnableOption "prometheus scrapes over tailscale";

    observer = {
      enable = mkEnableOption "observability collector";
      enableUnifi = mkEnableOption "Unifi poller";
      rootDomain = mkOption {
        type = str;
        default = "elizas.website";
        description = "The root domain for observability services.";
      };
      victoriametrics = {
        enable = mkOption {
          type = bool;
          default = true;
          description = "use VictoriaMetrics as the timeseries database (instead of Prometheus).";
        };
        port = mkOption {
          type = int;
          default = 8428;
          description = "VictoriaMetrics TSDB port";
        };
      };

      grafana = {
        publicDashboards = mkOption {
          type = attrsOf str;
          description = ''
            A map of URL paths to Grafana public dashboard URLs. A redirect
            for each path to the corresponding public dashboard URL will be
            added to NGINX.'';
          default = {
            "eclss" = "5c87345de11549dca71df920f8de526d";
            "eliza-ops" = "bc53c5457dbd4705bb0d56e67f57408c";
          };
        };

        secretKeyFile = mkOption {
          type = path;
        };
      };
    };

    snmp = {
      enable = mkEnableOption "SNMP";
    };

    enabledExporters = mkOption {
      type = attrsOf raw;
      readOnly = true;
      description = ''
        The configuration of every Prometheus exporter enabled on this host,
        by exporter name.

        This is computed automatically from `services.prometheus.exporters`,
        and read by the observer from every host in the flake to generate its
        scrape targets.
      '';
    };
  };

  config = mkMerge [
    # This should be set regardless of `cfg.enable`, since the observer scrapes
    # every host's enabled exporters, whether or not that host enables the other
    # configs in this profile.
    { profiles.observability.enabledExporters = enabledExporters; }

    (mkIf cfg.enable (mkMerge [
      #### OBSERVEE: default prometheus exporters ####
      {
        services.prometheus.exporters = {
          node = {
            enable = mkDefault true;
            enabledCollectors = [
              "systemd "
              # "zfs"
            ];
            port = mkDefault 9002;
            openFirewall = mkDefault true;
          };
          # there are permissions issues with the smartctl exporter that i
          # haven't figured out yet...
          # smartctl = {
          #   enable = mkDefault true;
          #   openFirewall = mkDefault true;
          # };
          systemd = {
            enable = mkDefault true;
            openFirewall = mkDefault true;
          };
        };
      }

      #### OBSERVEE: prometheus mDNS ####
      (mkIf cfg.prometheusMdns.enable {
        # make an Avahi mDNS service for each enabled Prometheus exporter.
        services.avahi.extraServiceFiles = mkIf cfg.prometheusMdns.enable (attrsets.mapAttrs'
          (name: value: { name = "${name}-exporter"; value = mkPromExporterAvahiService name; })
          enabledExporters);
      })

      ### OBSERVEE: snmpd ###
      # FIXME(eliz): make this actually work
      # (mkIf cfg.snmp.enable {
      #   services.snmpd = {
      #     enable = true;
      #     openFirewall = true;
      #   };
      # })
    ]))
  ];
}
