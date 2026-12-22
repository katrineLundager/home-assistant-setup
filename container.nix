# Inner NixOS config for the ha-stack container.
# Bundles Home Assistant + ClickHouse + ingestor so all three
# communicate over localhost inside the container.
#
# This file is imported by flake.nix's nixosModules.default, or can
# be used directly:
#   containers.ha-stack.config = import ./container.nix { inherit pkgs lib; };

{ pkgs, lib, ... }:

let
  ingestor = pkgs.callPackage ./clickhouse-ingestor-rs.nix { };
  # Sources WRITER_PASSWORD at start time from the shared secrets env so the
  # password never lands in the world-readable Nix store.
  ingestorStart = pkgs.writeShellScript "clickhouse-ingestor-start" ''
    . /run/secrets/clickhouse-passwords.env
    . /run/secrets/clickhouse-ingestor.env
    export CLICKHOUSE__PASSWORD="''${WRITER_PASSWORD:?WRITER_PASSWORD is not set in /run/secrets/clickhouse-passwords.env}"
    export HA__SUPERVISOR_TOKEN="''${SUPERVISOR_TOKEN:?SUPERVISOR_TOKEN is not set in /run/secrets/clickhouse-ingestor.env}"
    export RUST_LOG=info
    exec ${ingestor}/bin/clickhouse-ingestor
  '';
in
{
  system.stateVersion = "26.05";

  networking.firewall.allowedTCPPorts = [ 8123 ];

  # DNS fix, take two. networking.nameservers alone does NOT work here:
  # NixOS submits those nameservers to resolvconf via
  # network-local-commands.service, which carries
  # ConditionCapability=CAP_NET_ADMIN and therefore never runs inside an
  # nspawn container. resolvconf.service then regenerates /etc/resolv.conf
  # from zero interface records — wiping the working host resolv.conf that
  # the nixos-container start script had copied in — leaving a file with no
  # nameserver lines at all. Every DNS lookup in the container then fails
  # (the nordpool integration dies with ClientConnectorDNSError and its
  # sensor stays "unavailable" forever; everything else here talks to raw
  # IPs, which is why only nordpool broke). So: don't let resolvconf manage
  # the file, and provide a static one instead. Same router DNS as the
  # host, with a public resolver as fallback.
  networking.resolvconf.enable = false;
  environment.etc."resolv.conf".text = ''
    nameserver 192.168.1.1
    nameserver 9.9.9.9
    options edns0
  '';

  time.timeZone = "Europe/Copenhagen";

  # ── Home Assistant ──────────────────────────────────────────────
  services.home-assistant = {
    enable = true;

    customComponents = [
      (pkgs.callPackage ./nordpool.nix { })
      (pkgs.callPackage ./smart-battery-pilot.nix { })
    ];

    extraComponents = [
      "met"
      "isal"
      "forecast_solar"
      "fronius"
      "sma"
      "shelly"
      "peblar"
    ];

    customLovelaceModules = with pkgs.home-assistant-custom-lovelace-modules; [
      apexcharts-card
    ];
    # Un-comment this section the first time you build (otherwise it does not produce
    # the symlink to ui_lovelace.yaml in /var/lib/hass/.
    #    lovelaceConfig = {
    #      title = "My Home";
    #      views = [{
    #        title = "Energy";
    #        path = "energy";
    #        cards = [
    #        { type = "markdown"; title = "Test Card"; content = "# Dashboard is working!"; }
    #        { type = "entities"; title = "All entities"; entities = []; }
    #        ];
    #      }];
    #    };

    lovelaceConfigFile = ./home-assistant-dashboard.yaml;

    config = {
      default_config = { };

      # Pulls a 14-day daily consumption aggregation out of ClickHouse and
      # exposes it as sensor.clickhouse_daily_consumption with `day` and
      # `consumption` array attributes (parallel arrays via FORMAT JSONColumns).
      # The apexcharts-card in home-assistant-dashboard.yaml reads those
      # attributes synchronously in its data_generator — no browser fetch, no
      # CORS, no LAN exposure of ClickHouse.
      #
      # NOTE: sum(state_float) per day mirrors HA's statistics `sum` (sum of all
      # sampled state values each day). For a monotonic energy counter you may
      # prefer the actual daily delta: max(state_float) - min(state_float).
      #
      # The sensors below expose other history the same way: sun elevation,
      # outdoor temperature and the nordpool spot price.
      # NOTE: HA's command_line schema wants one list item per sensor, with
      # `sensor` being that sensor's config dict (not a list of sensors).
      command_line = [
        {
          sensor = {
            name = "ClickHouse Daily Consumption From NRGI";
            # Combines two sources: the NRGI kWh samples (summed directly)
            # and the smart meter's real power (W), which is integrated
            # time-weighted: each sample's watts times the seconds until
            # the next sample, summed per day and divided by 3.6e6 (J per
            # kWh). NOTE: leadInFrame needs an explicit frame ending at
            # 1 FOLLOWING — with the default frame it has no following row
            # and returns the DateTime zero value (1970-01-01) instead of
            # NULL, yielding dt of -1.8e9 seconds. greatest(..., 0)
            # neutralizes the zero default on the final sample of each day.
            # All staircase queries below also cap dt at 300 s
            # (WHERE dt <= 300): during a reporting gap the last watts must
            # not be extrapolated across the whole gap — gap intervals
            # contribute 0 energy instead.
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT day, sum(consumption) AS consumption FROM (SELECT toDate(last_updated) AS day, sum(state_float) AS consumption FROM homeassistant.states WHERE entity_id = 'sensor.clickhouse_main_consumption_nrgi' AND last_updated >= now() - INTERVAL 14 DAY GROUP BY day UNION ALL SELECT day, sum(w * dt) / 3600000 AS consumption FROM (SELECT day, w, dt FROM (SELECT toDate(last_updated) AS day, state_float AS w, greatest(dateDiff('second', last_updated, leadInFrame(last_updated) OVER (PARTITION BY toDate(last_updated) ORDER BY last_updated ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt FROM homeassistant.states WHERE entity_id = 'sensor.smart_meter_ts_65a_3_real_power' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 14 DAY) WHERE dt <= 300) GROUP BY day) GROUP BY day ORDER BY day FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) | round(2) }}";
            unit_of_measurement = "kWh";
            json_attributes = [
              "day"
              "consumption"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_hourly_consumption_from_nrgi
            name = "ClickHouse Monthly Consumption From NRGI";
            # Same two-source combination as the daily sensor: NRGI kWh
            # summed directly + smart meter W integrated time-weighted
            # per month (watts x seconds until next sample / 3.6e6),
            # with the same explicit-window-frame fix as the daily query.
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT month, sum(consumption) AS consumption FROM (SELECT formatDateTime(toStartOfMonth(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS month, sum(state_float) AS consumption FROM homeassistant.states WHERE entity_id = 'sensor.clickhouse_main_consumption_nrgi' GROUP BY month UNION ALL SELECT month, sum(w * dt) / 3600000 AS consumption FROM (SELECT month, w, dt FROM (SELECT formatDateTime(toStartOfMonth(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS month, state_float AS w, greatest(dateDiff('second', last_updated, leadInFrame(last_updated) OVER (PARTITION BY toStartOfMonth(last_updated) ORDER BY last_updated ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt FROM homeassistant.states WHERE entity_id = 'sensor.smart_meter_ts_65a_3_real_power' AND state_float IS NOT NULL) WHERE dt <= 300) GROUP BY month) GROUP BY month ORDER BY month FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) | round(2) }}";
            unit_of_measurement = "kWh";
            json_attributes = [
              "month"
              "consumption"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_hourly_consumption_from_nrgi
            name = "ClickHouse Hourly Consumption From NRGI";
            # Same two-source combination as the daily sensor: NRGI kWh
            # summed directly + smart meter W integrated time-weighted
            # per hour (watts x seconds until next sample / 3.6e6),
            # with the same explicit-window-frame fix as the daily query.
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT hour, sum(consumption) AS consumption FROM (SELECT formatDateTime(toStartOfHour(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS hour, sum(state_float) AS consumption FROM homeassistant.states WHERE entity_id = 'sensor.clickhouse_main_consumption_nrgi' AND last_updated >= now() - INTERVAL 14 DAY GROUP BY hour UNION ALL SELECT hour, sum(w * dt) / 3600000 AS consumption FROM (SELECT hour, w, dt FROM (SELECT formatDateTime(toStartOfHour(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS hour, state_float AS w, greatest(dateDiff('second', last_updated, leadInFrame(last_updated) OVER (PARTITION BY toStartOfHour(last_updated) ORDER BY last_updated ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt FROM homeassistant.states WHERE entity_id = 'sensor.smart_meter_ts_65a_3_real_power' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 14 DAY) WHERE dt <= 300) GROUP BY hour) GROUP BY hour ORDER BY hour FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) }}";

            unit_of_measurement = "kWh";
            json_attributes = [
              "hour"
              "consumption"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_hourly_generation_from_solarnet
            # Hourly photovoltaic energy from solarnet_power_photovoltaics,
            # an instantaneous power (W) sampled event-driven. Energy is the
            # same time-weighted staircase integral as the smart-meter half
            # of the hourly consumption query: each sample's watts times the
            # seconds until the next sample, summed per hour / 3.6e6 (kWh).
            # leadInFrame needs the explicit frame ending at 1 FOLLOWING —
            # with the default frame it returns the DateTime zero value
            # instead of NULL; greatest(..., 0) neutralizes it.
            name = "ClickHouse Daily Consumption From House";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT day, sum(consumption) AS consumption FROM (SELECT day, sum(w * dt) / 3600000 AS consumption FROM (SELECT formatDateTime(toStartOfDay(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS day, state_float AS w, greatest(dateDiff('second', last_updated, leadInFrame(last_updated) OVER (PARTITION BY toStartOfDay(last_updated) ORDER BY last_updated ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt FROM homeassistant.states WHERE entity_id = 'sensor.solarnet_power_load_consumed' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 365 DAY) WHERE dt <= 300 GROUP BY day) GROUP BY day ORDER BY day FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) }}";
            unit_of_measurement = "kWh";

            json_attributes = [
              "day"
              "consumption"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_hourly_generation_from_solarnet
            # Hourly photovoltaic energy from solarnet_power_photovoltaics,
            # an instantaneous power (W) sampled event-driven. Energy is the
            # same time-weighted staircase integral as the smart-meter half
            # of the hourly consumption query: each sample's watts times the
            # seconds until the next sample, summed per hour / 3.6e6 (kWh).
            # leadInFrame needs the explicit frame ending at 1 FOLLOWING —
            # with the default frame it returns the DateTime zero value
            # instead of NULL; greatest(..., 0) neutralizes it.
            name = "ClickHouse Daily Generation From SolarNet";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT day, sum(consumption) AS consumption FROM (SELECT day, sum(w * dt) / 3600000 AS consumption FROM (SELECT formatDateTime(toStartOfDay(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS day, state_float AS w, greatest(dateDiff('second', last_updated, leadInFrame(last_updated) OVER (PARTITION BY toStartOfDay(last_updated) ORDER BY last_updated ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt FROM homeassistant.states WHERE entity_id = 'sensor.solarnet_power_photovoltaics' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 365 DAY) WHERE dt <= 300 GROUP BY day) GROUP BY day ORDER BY day FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) }}";
            unit_of_measurement = "kWh";

            json_attributes = [
              "day"
              "consumption"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_hourly_generation_from_solarnet
            # Hourly photovoltaic energy from solarnet_power_photovoltaics,
            # an instantaneous power (W) sampled event-driven. Energy is the
            # same time-weighted staircase integral as the smart-meter half
            # of the hourly consumption query: each sample's watts times the
            # seconds until the next sample, summed per hour / 3.6e6 (kWh).
            # leadInFrame needs the explicit frame ending at 1 FOLLOWING —
            # with the default frame it returns the DateTime zero value
            # instead of NULL; greatest(..., 0) neutralizes it.
            name = "ClickHouse Hourly Generation From SolarNet";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT hour, sum(consumption) AS consumption FROM (SELECT hour, sum(w * dt) / 3600000 AS consumption FROM (SELECT formatDateTime(toStartOfHour(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS hour, state_float AS w, greatest(dateDiff('second', last_updated, leadInFrame(last_updated) OVER (PARTITION BY toStartOfHour(last_updated) ORDER BY last_updated ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt FROM homeassistant.states WHERE entity_id = 'sensor.solarnet_power_photovoltaics' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 14 DAY) WHERE dt <= 300 GROUP BY hour) GROUP BY hour ORDER BY hour FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) }}";
            unit_of_measurement = "kWh";

            json_attributes = [
              "hour"
              "consumption"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_daily_generation_from_solarnet
            # Today's total photovoltaic energy (kWh), for the PV gauge:
            # the same staircase integral as the hourly sensor above,
            # summed over the whole day instead of grouped per hour.
            # toStartOfDay(now()) is evaluated in the container's local
            # timezone (Europe/Copenhagen), matching the hour labels.
            # Mirrors the hourly sensor's value_template exactly: JSONColumns
            # always returns arrays, so the state must be taken with | last —
            # otherwise the state renders as "[13.6]" (non-numeric), which HA
            # rejects and the sensor is stuck in unknown.
            name = "ClickHouse Todays Generation From SolarNet";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT sum(w * dt) / 3600000 AS consumption FROM (SELECT state_float AS w, greatest(dateDiff('second', last_updated, leadInFrame(last_updated) OVER (ORDER BY last_updated ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt FROM homeassistant.states WHERE entity_id = 'sensor.solarnet_power_photovoltaics' AND state_float IS NOT NULL AND last_updated >= toStartOfDay(now())) WHERE dt <= 300 FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) | round(2) }}";
            unit_of_measurement = "kWh";
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # Hourly average sun elevation, from sun.sun's `elevation`
            # attribute (the ingestor stores full attributes as JSON).
            name = "ClickHouse Sun Elevation";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfHour(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS hour, avg(JSONExtractFloat(attributes, 'elevation')) AS elevation FROM homeassistant.states WHERE entity_id = 'sun.sun' AND JSONHas(attributes, 'elevation') AND last_updated >= now() - INTERVAL 14 DAY GROUP BY hour ORDER BY hour FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.elevation | default([]) | last | default(0) }}";
            unit_of_measurement = "°";
            json_attributes = [
              "hour"
              "elevation"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # Hourly average outdoor temperature. sun.sun has no temperature
            # attribute — it lives on the weather entity.
            name = "ClickHouse Temperature";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfHour(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS hour, avg(JSONExtractFloat(attributes, 'temperature')) AS temperature FROM homeassistant.states WHERE entity_id = 'weather.forecast_home' AND JSONHas(attributes, 'temperature') AND last_updated >= now() - INTERVAL 7 DAY GROUP BY hour ORDER BY hour FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.temperature | default([]) | last | default(0) }}";
            unit_of_measurement = "°C";
            json_attributes = [
              "hour"
              "temperature"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # Nordpool spot price from the latest ClickHouse row. Nordpool is
            # NOT throttled (THROTTLE_ENTITIES is empty): it is on the 15-min
            # DK1 market, so every stored row carries the full
            # today/tomorrow price arrays, and we read them from the latest
            # row's attributes JSON. The last_updated <= now() guard keeps the
            # query on strictly historical rows.
            # raw_today/raw_tomorrow arrive as JSON-encoded strings; the
            # dashboard data_generator does JSON.parse() on them.
            name = "ClickHouse Nordpool Price";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT state_float AS price, JSONExtractRaw(attributes, 'raw_today') AS raw_today, JSONExtractRaw(attributes, 'raw_tomorrow') AS raw_tomorrow, JSONExtractRaw(attributes, 'today') AS today, JSONExtractRaw(attributes, 'tomorrow') AS tomorrow FROM homeassistant.states WHERE entity_id = 'sensor.nordpool_kwh_dk1_dkk_3_10_0' AND state_float IS NOT NULL AND last_updated <= now() ORDER BY last_updated DESC LIMIT 1 FORMAT JSONColumns"
            '';
            # JSONColumns returns each column as an array, so take the last
            # (only) element — same as the other command_line sensors. Without
            # `| last` the state becomes a non-numeric string like "[2.663]"
            # and HA's numeric validation rejects it (ValueError every scan).
            value_template = "{{ value_json.price | default([]) | last | default(0) }}";
            unit_of_measurement = "DKK/kWh";
            json_attributes = [
              "raw_today"
              "raw_tomorrow"
              "today"
              "tomorrow"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # 15-min nordpool spot prices for history graphs (1w and longer).
            # Plain state_float time series: one row per 15-min price slot
            # arrives live from the ingestor (no throttle), and the period
            # before that was materialized the same way by backfill_nordpool.sh.
            # Duplicate slots collapse in avg(). NOTE: DK1 is a 15-min market,
            # so last_updated slots nicely onto toStartOfFifteenMinutes.
            # 31 days of 15-min slots (~3k points) covers a 1w/1mo card; for
            # 3m/5y add a sensor with a coarser GROUP BY (hour/day/week) to
            # keep the attribute payload small. The attribute name stays
            # "hour" for the dashboard data_generator.
            name = "ClickHouse Nordpool History";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfFifteenMinutes(last_updated), '%Y-%m-%dT%H:%i:00', 'Europe/Copenhagen') AS hour, avg(state_float) AS price FROM homeassistant.states WHERE entity_id = 'sensor.nordpool_kwh_dk1_dkk_3_10_0' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 31 DAY GROUP BY hour ORDER BY hour FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.price | default([]) | last | default(0) }}";
            unit_of_measurement = "DKK/kWh";
            json_attributes = [
              "hour"
              "price"
            ];
            # Prices only change every 15 min, so polling faster is wasted work.
            scan_interval = 300;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_hourly_money
            # Actual money flow per hour, joined on the hour bucket:
            #   would_have_paid = household_load_kWh * avg spot price
            #                     (what the load would cost with no solar)
            #   cost            = -(grid_import_kWh * avg spot price)
            #                     (what the grid import actually costs)
            #   earning         = grid_export_kWh * avg spot price
            #   balance         = running sum of (cost + earning) over all
            #                     hours, the cumulative net position in DKK
            # Same three solarnet energy legs as the daily savings sensor,
            # but hourly; all are instantaneous powers (W) sampled
            # event-driven, integrated with the staircase integral
            # (watts x seconds to next sample / 3.6e6, dt capped at 300 s).
            # Spot price is adjusted with the per-kWh charges from the
            # NRGi opgørelse (Oct 2026): import carries nettarif +
            # elafgift + systemtarif + transmissionsnettarif = 0.44467
            # kr/kWh, export carries a 0.04 kr/kWh trading fee.
            name = "ClickHouse Hourly Money";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "
              WITH
                  -- nettarif 0.29092 + reduceret elafgift 0.01000
                  -- + systemtarif 0.09000 + transmissionsnettarif 0.05375
                  0.44467 AS import_tax,
                  -- trading fee per exported kWh
                  0.04 AS export_fee
              SELECT
                  formatDateTime(h.hour, '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS hour,
                  h.would_have_paid,
                  -(h.grid_cost) AS cost,
                  h.grid_earning AS earning,
                  sum(-(h.grid_cost) + h.grid_earning)
                      OVER (ORDER BY h.hour ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS balance
              FROM
              (
                  -- hourly legs: (price +/- charges) x kWh per hour
                  SELECT
                      p.hour AS hour,
                      (p.price + import_tax) * ifNull(l.load, 0) AS would_have_paid,
                      (p.price + import_tax) * ifNull(i.imp, 0) AS grid_cost,
                      (p.price - export_fee) * ifNull(x.exp, 0) AS grid_earning
                  FROM
                  (
                      -- avg spot price per hour (15-min nordpool slots)
                      SELECT toStartOfHour(last_updated) AS hour, avg(state_float) AS price
                      FROM homeassistant.states
                      WHERE entity_id = 'sensor.nordpool_kwh_dk1_dkk_3_10_0'
                        AND state_float IS NOT NULL
                      GROUP BY hour
                  ) AS p
                  LEFT JOIN
                  (
                      -- household consumption kWh per hour (load power W)
                      SELECT hour, sum(w * dt) / 3600000 AS load
                      FROM
                      (
                          SELECT
                              toStartOfHour(last_updated) AS hour,
                              state_float AS w,
                              greatest(dateDiff('second', last_updated, leadInFrame(last_updated)
                                  OVER (PARTITION BY toStartOfHour(last_updated)
                                        ORDER BY last_updated ASC ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt
                          FROM homeassistant.states
                          WHERE entity_id = 'sensor.solarnet_power_load_consumed'
                            AND state_float IS NOT NULL
                      )
                      WHERE dt <= 300
                      GROUP BY hour
                  ) AS l ON p.hour = l.hour
                  LEFT JOIN
                  (
                      -- grid import kWh per hour (import power W)
                      SELECT hour, sum(w * dt) / 3600000 AS imp
                      FROM
                      (
                          SELECT
                              toStartOfHour(last_updated) AS hour,
                              state_float AS w,
                              greatest(dateDiff('second', last_updated, leadInFrame(last_updated)
                                  OVER (PARTITION BY toStartOfHour(last_updated)
                                        ORDER BY last_updated ASC ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt
                          FROM homeassistant.states
                          WHERE entity_id = 'sensor.solarnet_power_grid_import'
                            AND state_float IS NOT NULL
                      )
                      WHERE dt <= 300
                      GROUP BY hour
                  ) AS i ON p.hour = i.hour
                  LEFT JOIN
                  (
                      -- grid export kWh per hour (export power W)
                      SELECT hour, sum(w * dt) / 3600000 AS exp
                      FROM
                      (
                          SELECT
                              toStartOfHour(last_updated) AS hour,
                              state_float AS w,
                              greatest(dateDiff('second', last_updated, leadInFrame(last_updated)
                                  OVER (PARTITION BY toStartOfHour(last_updated)
                                        ORDER BY last_updated ASC ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt
                          FROM homeassistant.states
                          WHERE entity_id = 'sensor.solarnet_power_grid_export'
                            AND state_float IS NOT NULL
                      )
                      WHERE dt <= 300
                      GROUP BY hour
                  ) AS x ON p.hour = x.hour
              ) AS h
              ORDER BY hour ASC
              FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.balance | default([]) | last | default(0) | round(2) }}";
            unit_of_measurement = "DKK";
            # The join scans the full history of three entities, which can
            # exceed HA's default 15 s command_timeout — every poll would
            # then fail and the sensor is stuck on unknown.
            command_timeout = 120;
            json_attributes = [
              "hour"
              "would_have_paid"
              "cost"
              "earning"
              "balance"
            ];
            # Money moves only when consumption/export or the 15-min price
            # slot changes; 5 min matches the other hourly sensors.
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_daily_money
            # The Hourly Money sensor's legs aggregated to whole days:
            #   would_have_paid = household_load_kWh * avg spot price
            #   cost            = -(grid_import_kWh * avg spot price)
            #   earning         = grid_export_kWh * avg spot price
            #   balance         = running sum of (cost + earning) per day
            # Same solarnet legs (load, import, export), staircase-integrated
            # per hour (W x seconds / 3.6e6, dt capped at 300 s) and summed
            # into days. Spot price adjusted with the per-kWh charges from
            # the NRGi opgørelse (Oct 2026): import carries nettarif +
            # elafgift + systemtarif + transmissionsnettarif = 0.44467
            # kr/kWh, export carries a 0.04 kr/kWh trading fee.
            name = "ClickHouse Daily Money";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "
              WITH
                  -- nettarif 0.29092 + reduceret elafgift 0.01000
                  -- + systemtarif 0.09000 + transmissionsnettarif 0.05375
                  0.44467 AS import_tax,
                  -- trading fee per exported kWh
                  0.04 AS export_fee
              SELECT
                  formatDateTime(d.day, '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS day,
                  d.would_have_paid,
                  -(d.grid_cost) AS cost,
                  d.grid_earning AS earning,
                  sum(-(d.grid_cost) + d.grid_earning)
                      OVER (ORDER BY d.day ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS balance
              FROM
              (
                  -- daily legs: (price +/- charges) x kWh per day
                  SELECT
                      toStartOfDay(p.hour) AS day,
                      sum((p.price + import_tax) * ifNull(l.load, 0)) AS would_have_paid,
                      sum((p.price + import_tax) * ifNull(i.imp, 0)) AS grid_cost,
                      sum((p.price - export_fee) * ifNull(x.exp, 0)) AS grid_earning
                  FROM
                  (
                      -- avg spot price per hour (15-min nordpool slots)
                      SELECT toStartOfHour(last_updated) AS hour, avg(state_float) AS price
                      FROM homeassistant.states
                      WHERE entity_id = 'sensor.nordpool_kwh_dk1_dkk_3_10_0'
                        AND state_float IS NOT NULL
                      GROUP BY hour
                  ) AS p
                  LEFT JOIN
                  (
                      -- household consumption kWh per hour (load power W)
                      SELECT hour, sum(w * dt) / 3600000 AS load
                      FROM
                      (
                          SELECT
                              toStartOfHour(last_updated) AS hour,
                              state_float AS w,
                              greatest(dateDiff('second', last_updated, leadInFrame(last_updated)
                                  OVER (PARTITION BY toStartOfHour(last_updated)
                                        ORDER BY last_updated ASC ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt
                          FROM homeassistant.states
                          WHERE entity_id = 'sensor.solarnet_power_load_consumed'
                            AND state_float IS NOT NULL
                      )
                      WHERE dt <= 300
                      GROUP BY hour
                  ) AS l ON p.hour = l.hour
                  LEFT JOIN
                  (
                      -- grid import kWh per hour (import power W)
                      SELECT hour, sum(w * dt) / 3600000 AS imp
                      FROM
                      (
                          SELECT
                              toStartOfHour(last_updated) AS hour,
                              state_float AS w,
                              greatest(dateDiff('second', last_updated, leadInFrame(last_updated)
                                  OVER (PARTITION BY toStartOfHour(last_updated)
                                        ORDER BY last_updated ASC ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt
                          FROM homeassistant.states
                          WHERE entity_id = 'sensor.solarnet_power_grid_import'
                            AND state_float IS NOT NULL
                      )
                      WHERE dt <= 300
                      GROUP BY hour
                  ) AS i ON p.hour = i.hour
                  LEFT JOIN
                  (
                      -- grid export kWh per hour (export power W)
                      SELECT hour, sum(w * dt) / 3600000 AS exp
                      FROM
                      (
                          SELECT
                              toStartOfHour(last_updated) AS hour,
                              state_float AS w,
                              greatest(dateDiff('second', last_updated, leadInFrame(last_updated)
                                  OVER (PARTITION BY toStartOfHour(last_updated)
                                        ORDER BY last_updated ASC ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt
                          FROM homeassistant.states
                          WHERE entity_id = 'sensor.solarnet_power_grid_export'
                            AND state_float IS NOT NULL
                      )
                      WHERE dt <= 300
                      GROUP BY hour
                  ) AS x ON p.hour = x.hour
                  GROUP BY day
              ) AS d
              ORDER BY day ASC
              FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.balance | default([]) | last | default(0) | round(2) }}";
            unit_of_measurement = "DKK";
            # The join scans the full history of three entities, which can
            # exceed HA's default 15 s command_timeout.
            command_timeout = 120;
            json_attributes = [
              "day"
              "would_have_paid"
              "cost"
              "earning"
              "balance"
            ];
            # Daily aggregate; 5 min of polling buys nothing.
            scan_interval = 300;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_daily_savings_from_solar
            # Money saved by solar + battery, per day and cumulative:
            #   would_have_paid = household_load_kWh * avg spot price
            #                     (what everything would cost with no solar)
            #   grid_cost       = grid_import_kWh * avg spot price
            #   grid_earning    = grid_export_kWh * avg spot price
            #   saved           = would_have_paid - (grid_cost - grid_earning)
            #   cumulative      = running total of saved over all days
            # All three energy legs are instantaneous powers (W) sampled
            # event-driven, integrated with the same staircase integral
            # (watts x seconds to next sample / 3.6e6, dt capped at 300 s).
            # Spot price adjusted with the per-kWh charges from the NRGi
            # opgørelse (Oct 2026): import carries nettarif + elafgift +
            # systemtarif + transmissionsnettarif = 0.44467 kr/kWh, export
            # carries a 0.04 kr/kWh trading fee. Without solar all load
            # would be imported, so would_have_paid carries the import
            # charges too.
            # The legs are exposed as attributes so the math can be audited
            # from the dashboard (Developer Tools -> States).
            name = "ClickHouse Daily Savings From Solar";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "
              WITH
                  -- nettarif 0.29092 + reduceret elafgift 0.01000
                  -- + systemtarif 0.09000 + transmissionsnettarif 0.05375
                  0.44467 AS import_tax,
                  -- trading fee per exported kWh
                  0.04 AS export_fee
              SELECT
                  formatDateTime(c.day, '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS day,
                  c.would_have_paid,
                  c.grid_cost,
                  c.grid_earning,
                  c.would_have_paid - c.grid_cost + c.grid_earning AS saved,
                  sum(c.would_have_paid - c.grid_cost + c.grid_earning)
                      OVER (ORDER BY c.day ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS cumulative
              FROM
              (
                  -- daily legs: (price +/- charges) x kWh per day
                  SELECT
                      toStartOfDay(p.hour) AS day,
                      sum((p.price + import_tax) * ifNull(l.load, 0)) AS would_have_paid,
                      sum((p.price + import_tax) * ifNull(i.imp, 0))   AS grid_cost,
                      sum((p.price - export_fee) * ifNull(x.exp, 0))   AS grid_earning
                  FROM
                  (
                      -- avg spot price per hour (15-min nordpool slots)
                      SELECT toStartOfHour(last_updated) AS hour, avg(state_float) AS price
                      FROM homeassistant.states
                      WHERE entity_id = 'sensor.nordpool_kwh_dk1_dkk_3_10_0'
                        AND state_float IS NOT NULL
                      GROUP BY hour
                  ) AS p
                  LEFT JOIN
                  (
                      -- household consumption kWh per hour (load power W)
                      SELECT hour, sum(w * dt) / 3600000 AS load
                      FROM
                      (
                          SELECT
                              toStartOfHour(last_updated) AS hour,
                              state_float AS w,
                              greatest(dateDiff('second', last_updated, leadInFrame(last_updated)
                                  OVER (PARTITION BY toStartOfHour(last_updated)
                                        ORDER BY last_updated ASC ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt
                          FROM homeassistant.states
                          WHERE entity_id = 'sensor.solarnet_power_load_consumed'
                            AND state_float IS NOT NULL
                      )
                      WHERE dt <= 300
                      GROUP BY hour
                  ) AS l ON p.hour = l.hour
                  LEFT JOIN
                  (
                      -- grid import kWh per hour (import power W)
                      SELECT hour, sum(w * dt) / 3600000 AS imp
                      FROM
                      (
                          SELECT
                              toStartOfHour(last_updated) AS hour,
                              state_float AS w,
                              greatest(dateDiff('second', last_updated, leadInFrame(last_updated)
                                  OVER (PARTITION BY toStartOfHour(last_updated)
                                        ORDER BY last_updated ASC ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt
                          FROM homeassistant.states
                          WHERE entity_id = 'sensor.solarnet_power_grid_import'
                            AND state_float IS NOT NULL
                      )
                      WHERE dt <= 300
                      GROUP BY hour
                  ) AS i ON p.hour = i.hour
                  LEFT JOIN
                  (
                      -- grid export kWh per hour (export power W)
                      SELECT hour, sum(w * dt) / 3600000 AS exp
                      FROM
                      (
                          SELECT
                              toStartOfHour(last_updated) AS hour,
                              state_float AS w,
                              greatest(dateDiff('second', last_updated, leadInFrame(last_updated)
                                  OVER (PARTITION BY toStartOfHour(last_updated)
                                        ORDER BY last_updated ASC ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)), 0) AS dt
                          FROM homeassistant.states
                          WHERE entity_id = 'sensor.solarnet_power_grid_export'
                            AND state_float IS NOT NULL
                      )
                      WHERE dt <= 300
                      GROUP BY hour
                  ) AS x ON p.hour = x.hour
                  GROUP BY day
              ) AS c
              ORDER BY day ASC
              FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.cumulative | default([]) | last | default(0) | round(2) }}";
            unit_of_measurement = "DKK";
            command_timeout = 120;
            json_attributes = [
              "day"
              "would_have_paid"
              "grid_cost"
              "grid_earning"
              "saved"
              "cumulative"
            ];
            # Daily aggregate; 5 min of polling buys nothing.
            scan_interval = 300;
          };
        }
        {
          sensor = {
            # Hourly energy delta for the Shelly motorcycle charger.
            # motorcykel_output_energy is a monotonic total counter, so the
            # per-hour consumption is last_value - first_value within the hour
            # (argMax/argMin by last_updated). Rows with state_float NULL
            # (entity "unavailable" while the Shelly sleeps) are excluded.
            name = "ClickHouse Daily Car Energy";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfDay(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS day, argMax(state_float, last_updated) - argMin(state_float, last_updated) AS energy FROM homeassistant.states WHERE entity_id = 'sensor.peblar_ev_charger_lifetime_energy' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 365 DAY GROUP BY day ORDER BY day FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) }}";
            unit_of_measurement = "kWh";
            json_attributes = [
              "day"
              "energy"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # Hourly energy delta for the Shelly motorcycle charger.
            # motorcykel_output_energy is a monotonic total counter, so the
            # per-hour consumption is last_value - first_value within the hour
            # (argMax/argMin by last_updated). Rows with state_float NULL
            # (entity "unavailable" while the Shelly sleeps) are excluded.
            name = "ClickHouse Car Energy";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfHour(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS hour, argMax(state_float, last_updated) AS energy FROM homeassistant.states WHERE entity_id = 'sensor.peblar_ev_charger_lifetime_energy' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 14 DAY GROUP BY hour ORDER BY hour FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) }}";
            unit_of_measurement = "kWh";
            json_attributes = [
              "hour"
              "energy"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # Hourly energy delta for the Shelly motorcycle charger.
            # motorcykel_output_energy is a monotonic total counter, so the
            # per-hour consumption is last_value - first_value within the hour
            # (argMax/argMin by last_updated). Rows with state_float NULL
            # (entity "unavailable" while the Shelly sleeps) are excluded.
            name = "ClickHouse Daily Motorcycle Energy";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfDay(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS day, argMax(state_float, last_updated) - argMin(state_float, last_updated) AS energy FROM homeassistant.states WHERE entity_id = 'sensor.motorcykel_output_energy' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 365 DAY GROUP BY day ORDER BY day FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) }}";
            unit_of_measurement = "kWh";
            json_attributes = [
              "day"
              "energy"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # Hourly energy delta for the Shelly motorcycle charger.
            # motorcykel_output_energy is a monotonic total counter, so the
            # per-hour consumption is last_value - first_value within the hour
            # (argMax/argMin by last_updated). Rows with state_float NULL
            # (entity "unavailable" while the Shelly sleeps) are excluded.
            name = "ClickHouse Motorcycle Energy";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfHour(last_updated), '%Y-%m-%dT%H:00:00', 'Europe/Copenhagen') AS hour, argMax(state_float, last_updated) AS energy FROM homeassistant.states WHERE entity_id = 'sensor.motorcykel_output_energy' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 14 DAY GROUP BY hour ORDER BY hour FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) }}";
            unit_of_measurement = "kWh";
            json_attributes = [
              "hour"
              "energy"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # Per-minute energy consumption for the Peblar car charger, kWh.
            # Unlike the motorcycle charger (a monotonic energy counter,
            # where argMax - argMin works), peblar_ev_charger_power is an
            # instantaneous power in W, sampled event-driven (a row only on
            # change). Energy is therefore a staircase integral: each
            # sample's power is held until the next sample:
            #   kWh = sum(power_W * seconds_to_next_sample) / 3600 / 1000
            # leadInFrame needs an explicit frame ending at 1 FOLLOWING —
            # with the default frame (RANGE UNBOUNDED PRECEDING TO CURRENT
            # ROW) it has no following row and returns the DateTime zero
            # value (1970-01-01) instead of NULL, yielding dt of -1.8e9
            # seconds and huge negative kWh. On the final sample there is
            # no next row, so guard with next_ts > last_updated (same fix
            # as the smart-meter query above).
            # NOTE: %i is minutes in ClickHouse formatDateTime (%M = month).
            name = "ClickHouse Car Consumption";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(s.m, '%Y-%m-%dT%H:%i:00', 'Europe/Copenhagen') AS minute, s.kwh AS consumption FROM (SELECT toStartOfMinute(last_updated) AS m, sum(if(next_ts > last_updated, state_float * dateDiff('second', last_updated, next_ts), 0) / 3600 / 1000) AS kwh FROM (SELECT last_updated, state_float, leadInFrame(last_updated) OVER w AS next_ts FROM homeassistant.states WHERE entity_id = 'sensor.peblar_ev_charger_power' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 48 HOUR WINDOW w AS (ORDER BY last_updated ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING)) AS d GROUP BY m) AS s ORDER BY m FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) }}";
            unit_of_measurement = "kWh";
            json_attributes = [
              "minute"
              "consumption"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # Hourly energy delta for the Shelly motorcycle charger.
            # motorcykel_output_energy is a monotonic total counter, so the
            # per-hour consumption is last_value - first_value within the hour
            # (argMax/argMin by last_updated). Rows with state_float NULL
            # (entity "unavailable" while the Shelly sleeps) are excluded.
            name = "ClickHouse Motorcycle Consumption";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfMinute(last_updated), '%Y-%m-%dT%H:%i:00', 'Europe/Copenhagen') AS minute, argMax(state_float, last_updated) - argMin(state_float, last_updated) AS consumption FROM homeassistant.states WHERE entity_id = 'sensor.motorcykel_output_energy' AND state_float IS NOT NULL AND last_updated >= now() - INTERVAL 48 HOUR GROUP BY minute ORDER BY minute FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.consumption | default([]) | last | default(0) }}";
            unit_of_measurement = "kWh";
            json_attributes = [
              "minute"
              "consumption"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_lux_0xfd01
            # Hourly avg lux from the remote weather-station ClickHouse
            # (default.sensor_0xfd01). TZ=... is required because the NixOS
            # clickhouse-client has no /usr/share/zoneinfo and fails on
            # DateTime values without it.
            # The reader password is read at runtime from
            # /run/ha-reader-password (rendered by ha-stack-reader-password
            # .service from READER_PASSWORD) — never inline it here; this
            # repo is public.
            name = "ClickHouse Lux 0xfd01";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfHour(time), '%Y-%m-%dT%H:00:00') AS hour, avg(lux) AS lux FROM default.sensor_0xfd01 WHERE time >= now() - INTERVAL 14 DAY GROUP BY hour ORDER BY hour FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.lux | default([]) | last | default(0) }}";
            unit_of_measurement = "lux";
            json_attributes = [
              "hour"
              "lux"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_temperature_0xfd01
            name = "ClickHouse Temperature 0xfd01";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfHour(time), '%Y-%m-%dT%H:00:00') AS hour, avg(temperature) AS temperature FROM default.sensor_0xfd01 WHERE time >= now() - INTERVAL 14 DAY GROUP BY hour ORDER BY hour FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.temperature | default([]) | last | default(0) }}";
            unit_of_measurement = "°C";
            json_attributes = [
              "hour"
              "temperature"
            ];
            scan_interval = 5;
          };
        }
        {
          sensor = {
            # -> sensor.clickhouse_temperature_0xfd01
            name = "ClickHouse Rain 0xfd01";
            command = ''
              TZ=Europe/Copenhagen ${pkgs.clickhouse}/bin/clickhouse-client --host 127.0.0.1 --port 9000 --user reader --password "$(cat /run/ha-reader-password)" --query "SELECT formatDateTime(toStartOfHour(time), '%Y-%m-%dT%H:00:00') AS hour, avg(rain_1hr) AS rain FROM default.sensor_0xfd01 WHERE time >= now() - INTERVAL 14 DAY GROUP BY hour ORDER BY hour FORMAT JSONColumns"
            '';
            value_template = "{{ value_json.temperature | default([]) | last | default(0) }}";
            unit_of_measurement = "0.01mm";
            json_attributes = [
              "hour"
              "rain"
            ];
            scan_interval = 5;
          };
        }
      ];

      # Workaround for the nordpool component not picking up day-ahead
      # prices (custom-components/nordpool issues #528 / #539): the
      # integration dies on the midnight rollover and freezes with stale
      # (non-empty) attributes, or keeps an empty tomorrow after the
      # ~13:00 CET publication, or goes unavailable (boot-time DNS).
      # A template trigger fires within a minute of any of those states,
      # like the upstream blueprint from erlendsellie referenced in #539.
      # The template cannot detect the midnight freeze (stale attributes
      # look valid), so a 00:05 reload covers it unconditionally.
      # The template also cannot catch the boot case: if the sensor is
      # already unavailable when HA starts, the template never makes a
      # false->true transition, so it never fires. A homeassistant_started
      # event trigger covers reboots: wait for the network/DNS to settle,
      # reload once, then retry every 2 minutes while the sensor is still
      # unavailable (up to 10 retries).
      automation = [
        {
          alias = "Reload Nordpool when broken";
          id = "nordpool_reload_tomorrow";
          mode = "single";
          max_exceeded = "silent";
          triggers = [
            {
              trigger = "template";
              id = "broken";
              value_template = ''
                {% set entity = 'sensor.nordpool_kwh_dk1_dkk_3_10_0' %}
                {% set broken = states(entity) in ('unknown', 'unavailable') %}
                {% set tomorrow = state_attr(entity, 'tomorrow') %}
                {% set missing = now().hour >= 13 and (tomorrow is none or tomorrow | length == 0) %}
                {{ broken or missing }}
              '';
              for = "00:01:00";
            }
            {
              trigger = "time";
              id = "midnight";
              at = "00:05:00";
            }
            {
              # NOTE: an event trigger on homeassistant_started does NOT work
              # on current HA — the event fires before the automation platform
              # has armed its listener (known regression, home-assistant/core
              # #124594), so the automation silently never runs at boot. The
              # dedicated homeassistant trigger with event "start" is the
              # documented replacement and fires reliably.
              trigger = "homeassistant";
              id = "boot";
              event = "start";
            }
          ];
          actions = [
            # After a reboot the network may not be up yet; give DNS a
            # moment before the first reload attempt.
            {
              "if" = "{{ trigger.id == 'boot' }}";
              "then" = [ { delay = "00:02:00"; } ];
            }
            # Reload once unconditionally (covers the midnight freeze and
            # the missing-tomorrow case, where the entity state looks fine).
            {
              action = "homeassistant.reload_config_entry";
              target.entity_id = "sensor.nordpool_kwh_dk1_dkk_3_10_0";
            }
            # If the sensor is still unavailable (e.g. DNS came up after
            # HA did), keep retrying the reload every 2 minutes. 30 retries
            # x 2 min = one hour of coverage: WiFi/DNS can take tens of
            # minutes to come up on a laptop boot, which 10 retries only
            # barely covered.
            {
              repeat = {
                while = ''
                  {{ states('sensor.nordpool_kwh_dk1_dkk_3_10_0') in ('unknown', 'unavailable') and repeat.index < 30 }}
                '';
                sequence = [
                  { delay = "00:02:00"; }
                  {
                    action = "homeassistant.reload_config_entry";
                    target.entity_id = "sensor.nordpool_kwh_dk1_dkk_3_10_0";
                  }
                ];
              };
            }
          ];
        }
      ];

      lovelace.dashboards.nixos-lovelace = {
        mode = "yaml";
        filename = "ui-lovelace.yaml";
        title = "A Hus!";
        icon = "mdi:view-dashboard";
        show_in_sidebar = true;
      };
    };
  };

  # ── ClickHouse ──────────────────────────────────────────────────
  # HTTP port is 8124 (not 8123) to avoid conflict with HA inside the container.
  # Stays bound to 127.0.0.1: the command_line sensor below queries it over
  # localhost, so ClickHouse is never exposed to the LAN.
  services.clickhouse = {
    enable = true;
    serverConfig = {
      http_port = 8124;
      tcp_port = 9000;
      listen_host = "127.0.0.1";
    };

    # Read-only user used by the command_line sensor below. It is passwordless,
    # but the server only listens on 127.0.0.1 and `lovelace` can only SELECT,
    # as a least-privilege precaution. ClickHouse 26.x requires every
    # config-defined user to declare an authentication type, hence `no_password`.
    usersConfig = {
      profiles.readonly.readonly = 1;
      users.lovelace.profile = "readonly";
      users.lovelace.no_password = "";
      users.default.networks.ip = "127.0.0.1";

    };
  };

  # Create the read-only `reader` user. The `default` user's password is NOT
  # set here: it is defined in the stock users.xml, and config-managed users
  # cannot be modified via SQL. Its password comes from the bind-mounted
  # /etc/clickhouse-server/users.d/50-runtime-passwords.yaml instead, so this
  # oneshot authenticates as `default` with DEFAULT_PASSWORD from the start.
  systemd.services.clickhouse-set-passwords = {
    description = "Set ClickHouse user paswords from /run/Secrets";
    after = [ "clickhouse.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      . /run/secrets/clickhouse-passwords.env
      # clickhouse-client is not on the unit's PATH; use the store path directly.
      CH="${pkgs.clickhouse}/bin/clickhouse-client"

      for i in $(seq 1 30); do
        "$CH" --host 127.0.0.1 --password "$DEFAULT_PASSWORD" --query "SELECT 1" 2>/dev/null && break
        sleep 1
      done
      "$CH" --host 127.0.0.1 --password "$DEFAULT_PASSWORD" --query "SELECT 1" || { echo "ClickHouse not ready"; exit 1; }

      "$CH" --host 127.0.0.1 --password "$DEFAULT_PASSWORD" --query \
        "CREATE USER IF NOT EXISTS reader IDENTIFIED WITH scram_sha256_password BY '""$READER_PASSWORD""'"
      "$CH" --host 127.0.0.1 --password "$DEFAULT_PASSWORD" --query \
        "ALTER USER reader IDENTIFIED WITH scram_sha256_password BY '""$READER_PASSWORD""'"
      "$CH" --host 127.0.0.1 --password "$DEFAULT_PASSWORD" --query "GRANT SELECT ON *.* TO reader"
      echo "Reader user created/updated"

      # Writer user for the clickhouse-ingestor. The ingestor creates the
      # homeassistant database and states table itself, so writer needs
      # CREATE and INSERT on that database.
      "$CH" --host 127.0.0.1 --password "$DEFAULT_PASSWORD" --query \
        "CREATE USER IF NOT EXISTS writer IDENTIFIED WITH scram_sha256_password BY '""$WRITER_PASSWORD""'"
      "$CH" --host 127.0.0.1 --password "$DEFAULT_PASSWORD" --query \
        "ALTER USER writer IDENTIFIED WITH scram_sha256_password BY '""$WRITER_PASSWORD""'"
      "$CH" --host 127.0.0.1 --password "$DEFAULT_PASSWORD" --query \
        "CREATE DATABASE IF NOT EXISTS homeassistant"
      "$CH" --host 127.0.0.1 --password "$DEFAULT_PASSWORD" --query \
        "GRANT CREATE, INSERT ON homeassistant.* TO writer"
      echo "Writer user created/updated"

    '';
  };

  # Render the remote-station reader password into a file the `hass` user
  # can read. The bind-mounted /run/secrets/clickhouse-passwords.env stays
  # root:600, but the command_line sensors above run as `hass`, so they cat
  # /run/ha-reader-password instead. This keeps the secret out of both the
  # public repo and the world-readable Nix store.
  systemd.services.ha-stack-reader-password = {
    description = "Render reader password readable by Home Assistant";
    before = [ "home-assistant.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      umask 077
      . /run/secrets/clickhouse-passwords.env
      : "''${READER_PASSWORD:?READER_PASSWORD is not set in /run/secrets/clickhouse-passwords.env}"
      printf '%s' "$READER_PASSWORD" > /run/ha-reader-password
      chown hass: /run/ha-reader-password
      chmod 400 /run/ha-reader-password
    '';
  };

  # ── ClickHouse Ingestor ─────────────────────────────────────────
  # Streams HA state_changed events into ClickHouse via WebSocket.
  # Token is mounted from the host via bindMount in flake.nix.
  systemd.services.clickhouse-ingestor = {
    description = "Stream Home Assistant state changes into ClickHouse";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network.target"
      "home-assistant.service"
      "clickhouse.service"
    ];

    serviceConfig = {
      ExecStart = "${ingestorStart}";
      Restart = "always";
      RestartSec = 10;
      EnvironmentFile = "/run/secrets/clickhouse-ingestor.env";
    };

    environment = {
      # HA WebSocket inside the container
      HA__WS_URL = "ws://localhost:8123/api/websocket";
      # Local ClickHouse in this container, HTTP port (8124, since 8123 is HA).
      CLICKHOUSE__HOST = "127.0.0.1";
      CLICKHOUSE__PORT = "8124";
      CLICKHOUSE__USER = "writer";
      # CLICKHOUSE__PASSWORD comes from WRITER_PASSWORD in
      # /run/secrets/clickhouse-passwords.env via the ExecStart wrapper.
      # The writer user is created by the clickhouse-set-passwords service
      # below (CREATE/INSERT on homeassistant.*).
      CLICKHOUSE__DATABASE = "homeassistant";
      CLICKHOUSE__TABLE = "states";
      # Tuning
      BATCH_SIZE = "500";
      FLUSH_INTERVAL = "5";
    };
  };
}
