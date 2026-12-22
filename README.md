# home-assistant-setup

NixOS flake module that bundles Home Assistant + the ClickHouse ingestor into a single declarative container. Import it on any NixOS machine with one line. The ClickHouse server itself lives in a separate `databaseContainer` on the same host; this container only runs HA and the ingestor, both talking to it over the host's forwarded ports.

## Purpose

Stores Home Assistant entity state changes (e.g. Fronius inverter data at 5s intervals) in ClickHouse for long-term retention and analytics. The built-in HA recorder (SQLite/PostgreSQL) is not efficient enough for high-frequency data over long periods.

## Architecture

```
┌─ Host (any NixOS machine) ──────────────────────────────┐
│  configuration.nix                                      │
│    modules = [ ha-stack.nixosModules.default ]          │
│                                                         │
│    ┌───────────────────────────────────────────┐        │
│    │ Container: ha-stack                       │        │
│    │  ├─ Home Assistant  (port 8126)           │        │
│    │  └─ Ingestor        (localhost websocket) │        │
│    └───────────────────────────────────────────┘        │
│    ┌───────────────────────────────────────────┐        │
│    │ Container: databaseContainer             │        │
│    │  └─ ClickHouse (HTTP 8123, native 9000)   │        │
│    └───────────────────────────────────────────┘        │
│                                                         │
│    Both containers share the host's network namespace   │
│    (nspawn without privateNetwork): HA binds the        │
│    host's interfaces directly on port 8126, and the     │
│    ingestor/sensors reach ClickHouse over 127.0.0.1.   │
└─────────────────────────────────────────────────────────┘
```

HA listens on 8126 (not its default 8123) because the databaseContainer's
ClickHouse already binds 8123 in the same shared network namespace.

- **Home Assistant** — collects data from Fronius, Nordpool, etc.
- **ClickHouse Ingestor** — streams HA state changes into ClickHouse via WebSocket. Adapted from [apbodrov/clickhouse-hassio](https://github.com/apbodrov/clickhouse-hassio) (ClickHouse Ingestor add-on)
- **ClickHouse** — column-store database for long-term storage, running in the separate `databaseContainer`

## Status

Work in progress. Not yet tested on the target server.

## Usage

### With a flake (recommended)

Add to your `flake.nix`:

```nix
inputs = {
  nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  ha-stack.url = "github:katrineLundager/home-assistant-setup";
};

outputs = { self, nixpkgs, ha-stack, ... }: {
  nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
    modules = [
      ./configuration.nix
      ha-stack.nixosModules.default
    ];
  };
};
```

### Without a flake

```nix
containers.ha-stack = {
  autoStart = true;
  bindMounts = {
    "/run/secrets/clickhouse-ingestor.env" = {
      hostPath = "/run/secrets/clickhouse-ingestor.env";
      isReadOnly = true;
    };
  };
  config = import ./path/to/container.nix { inherit pkgs lib; };
};
```

Note that the container shares the host's network namespace (the default
without `privateNetwork`), so HA binds the host's interfaces directly on its
configured `server_port` (8126) — there is no port forwarding, and the host
firewall governs LAN access.

Without the module, you must create `/run/secrets/clickhouse-ingestor.env`
manually on the host before the container starts — and recreate it after every
reboot, since `/run` is tmpfs.

The ClickHouse password setup (below) additionally needs the
`/run/secrets/clickhouse-passwords.env` bind mount and a host-side service
that generates it — with the module, all of this is handled automatically.

### Providing the HA access token

The ingestor needs a long-lived HA access token. The module's
`ha-stack-secret.service` copies it from a persistent host file to
`/run/secrets/clickhouse-ingestor.env` at boot (and after each rebuild),
so it survives the tmpfs `/run` wipe.

#### 1. Create a long-lived access token in Home Assistant

1. Open `http://<server>:8126` and log in.
2. Click your profile picture (bottom-left).
3. Scroll to **Long-Lived Access Tokens** (bottom of the page).
4. Click **Create Token**, give it a name (e.g. `clickhouse-ingestor`).
5. Copy the token — it is shown only once.

#### 2. Write it to a file on the host

```fish
sudo mkdir -p /var/lib/ha-stack
echo "SUPERVISOR_TOKEN=<paste your token here>" | sudo tee /var/lib/ha-stack/clickhouse-ingestor.env >/dev/null
sudo chmod 600 /var/lib/ha-stack/clickhouse-ingestor.env
```

The module defaults `tokenFile` to this path, so no extra NixOS config is
needed. If you want a different path, set it in your system config:

```nix
services.ha-stack.tokenFile = "/var/lib/ha-stack/clickhouse-ingestor.env"
```


#### 3. Apply and verify

```bash
sudo nixos-rebuild switch
sudo cat /run/secrets/clickhouse-ingestor.env   # should show SUPERVISOR_TOKEN=<long string>
```

### ClickHouse users and passwords

ClickHouse runs in the separate `databaseContainer`, which shares the host's
network namespace — HTTP 8123 and native 9000, reachable over loopback from
the ha-stack container. Its users are created by the databaseContainer's own
`clickhouse-set-passwords` service; this repo's container only consumes the
shared password file.

#### 1. Create the database secrets on the host

```fish
sudo mkdir -p /var/lib/secrets
echo "DEFAULT_PASSWORD=<superuser password>" | sudo tee /var/lib/secrets/clickhouse-passwords.env >/dev/null
echo "READER_PASSWORD=<read-only password>" | sudo tee -a /var/lib/secrets/clickhouse-passwords.env >/dev/null
echo "WRITER_PASSWORD=<ingestor password>" | sudo tee -a /var/lib/secrets/clickhouse-passwords.env >/dev/null
sudo chmod 600 /var/lib/secrets/clickhouse-passwords.env
```

#### 2. Prepare the secrets on the host at every boot

The host needs a oneshot service (in `configuration.nix`) that copies the file
to `/run/secrets/` (tmpfs, wiped at boot). The file is bind-mounted read-only
into the container by the module (`flake.nix`):

```nix
systemd.services.clickhouse-secrets = {
  description = "Prepare ClickHouse secrets for the containers";
  wantedBy = [ "multi-user.target" ];
  before = [ "container@databaseContainer.service" "container@ha-stack.service" ];
  serviceConfig = {
    Type = "oneshot";
    RemainAfterExit = true;
  };
  script = ''
    install -d -m 0755 /run/secrets
    umask 077
    cp -- /var/lib/secrets/clickhouse-passwords.env /run/secrets/clickhouse-passwords.env
    chmod 600 /run/secrets/clickhouse-passwords.env
  '';
};
```

#### 3. Users

| User | Password | Access | Used by |
|---|---|---|---|
| `default` | `DEFAULT_PASSWORD` | full access | interactive admin |
| `reader` | `READER_PASSWORD` | `SELECT` only | HA `command_line` sensors, read-only queries |
| `writer` | `WRITER_PASSWORD` | `CREATE, INSERT, ALTER, DROP, SELECT` on `homeassistant.*` | ingestor (writes) |

`reader` and `writer` are created/updated at every databaseContainer boot by
its `clickhouse-set-passwords` oneshot, which authenticates as `default`
with `DEFAULT_PASSWORD`.

#### 4. Ingestor database password

The ingestor writes as `writer`. Its password is taken from `WRITER_PASSWORD`
in the bind-mounted `/run/secrets/clickhouse-passwords.env` by the
`ingestorStart` wrapper — nothing to add to the token file.

#### 5. Connecting

`clickhouse-client` never prompts on its own — without credentials it fails
with `Code: 516`. Use `--ask-password` to be prompted:

```bash
clickhouse-client --host 127.0.0.1 --port 9000 --user reader --ask-password --query "SELECT currentUser()"
```

To change a password, edit `/var/lib/secrets/clickhouse-passwords.env`, then
restart `clickhouse-secrets.service` and the containers.

### Dashboard charts backed by ClickHouse

The ingestor stores every state change with its full attributes as JSON
(`homeassistant.states.attributes`), so history is available for everything —
sun elevation, weather, prices — back to when ingestion started. No ingestor
change is needed for this; the charts query the stored data.

The `command_line` sensors (in `container.nix`) query ClickHouse over loopback
as the read-only `reader` user and expose parallel arrays as attributes (hourly
averages over the last 7 days, hours in Europe/Copenhagen):

| Sensor | Queries |
|---|---|
| `sensor.clickhouse_sun_elevation` | `avg(elevation)` from `sun.sun` attributes |
| `sensor.clickhouse_temperature` | `avg(temperature)` from `weather.forecast_home` attributes |
| `sensor.clickhouse_nordpool_price` | latest row's `raw_today`/`raw_tomorrow` from `attributes` JSON |
| `sensor.clickhouse_nordpool_history` | 15-min avg `state_float` over the last 31 days (pre-change slots materialized by `backfill_nordpool.sh`), for the 1w/1mo price history chart |

The **ClickHouse** tab of the "A Hus!" dashboard (`home-assistant-dashboard.yaml`)
renders them with `apexcharts-card` charts: daily consumption, sun elevation,
temperature and spot price. Charts show the trailing range (last 7 days;
14 days for consumption) ending at the end of the current day, with a `Now`
marker — `span: { end: day }` in apexcharts-card.

Notes:

- `sun.sun` has no temperature attribute — temperature comes from the weather
  entity (`weather.forecast_home`).
- DK1 is a 15-minute electricity market, so the nordpool sensor fires
  `state_changed` once per 15-min price slot and its `raw_today` array holds
  96 slots/day. It is not throttled (`THROTTLE_ENTITIES` empty) — ClickHouse
  stores ~96 rows/day, one per slot, which `clickhouse_nordpool_history`
  graphs. `backfill_nordpool.sh` unfolds `raw_today` from the period before
  this setup into the same one-row-per-slot shape (run it once with `--apply`;
  it is idempotent). The dashboard price chart reads
  `raw_today`/`raw_tomorrow` directly from the live HA entity, and
  `clickhouse_nordpool_price` reads them from the latest stored row
  (`last_updated <= now()`, i.e. strictly historical rows).
- Hours are formatted server-side in Europe/Copenhagen, so chart times match
  local time (the raw `last_updated` column is stored in UTC).

### Adding the Nordpool integration

The Nordpool custom component is packaged via `nordpool.nix` and bundled
into the container automatically. To activate it:

1. Open `http://<server>:8126`.
2. Go to **Settings → Devices & Services → Add Integration**.
3. Search for **Nordpool** and select it.
4. Configure the region and currency (e.g. DK1, DKK).
5. Entities like `sensor.nordpool_kwh_dk1_dkk_3_10_0_raw_today` will appear
   and their state changes will be captured by the ingestor automatically.

### Start

```bash
sudo nixos-rebuild switch
```

HA will be available at `http://<server>:8126`.



## Observe data coming in to clickhouse DB
To observe whether the database and ingestor are correctly set up you can query some data from the database.
Query as the read-only `reader` user against the databaseContainer's forwarded HTTP port:
```fish
curl -s 'http://192.168.1.194:8123/?user=reader&password=<READER_PASSWORD>&database=homeassistant&query=SELECT+entity_id,state,last_updated+FROM+states+ORDER+BY+last_updated+DESC+LIMIT+10+FORMAT+PrettyCompact'
```


## Files

| File | Purpose |
|---|---|
| `flake.nix` | Exposes `nixosModules.default` — the container definition |
| `container.nix` | Inner container config (HA + ingestor) |
| `nordpool.nix` | Nordpool custom component package |
| `clickhouse-ingestor.nix` | Ingestor package (from apbodrov/clickhouse-hassio) |
| `home-assistant-dashboard.yaml` | Lovelace dashboard config |
