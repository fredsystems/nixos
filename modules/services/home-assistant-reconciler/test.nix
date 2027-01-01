# VM test for ./default.nix, run against the Home Assistant corehub runs:
# flake/dev/checks.nix imports corehub's home-automation/unstable.nix into the
# node, so the Home Assistant APIs exercised are the ones that will be
# deployed.
#
# Home Assistant and Mosquitto. The reconciler onboards, creates the mqtt
# entry, prunes onboarding's leftovers, names a device that MQTT discovery
# registers and hides its switch, places the light that wraps that switch,
# an entity with no device, and sets the trackers the owner's person follows. Then it runs again, and after a Home Assistant restart, and must
# change nothing either time.
#
# zwave_js is not covered: zwave-js-server's --mock-driver gets the config
# flow as far as creating the entry, but lacks controller calls Home
# Assistant makes while loading it (getProvisioningEntries), so the entry
# never loads.
_:
let
  mqttPassword = "test-mqtt-password";
  rotatedPassword = "rotated-mqtt-password";
  ownerPassword = "test-owner-password";

  # A second entity on the same device, which keepEntities must disable.
  discoveryExtra = builtins.toJSON {
    name = "Temperature";
    unique_id = "testdev_temperature";
    state_topic = "test/temperature";
    device.identifiers = [ "testdev" ];
  };

  # A device of two sensors for the disableEntities rule, which must disable
  # the humidity sensor and leave the pressure sensor.
  meterSensor =
    kind:
    builtins.toJSON {
      name = kind;
      unique_id = "meter_${kind}";
      state_topic = "test/meter/${kind}";
      device = {
        identifiers = [ "meter" ];
        name = "Meter";
      };
    };

  # A sensor the same rule covers, published only after the full runs, on a
  # device of its own so that nothing but the rule has an opinion about it:
  # an integration registers an entity when it first has a value for it, so a
  # rule's entities can appear between runs, and the light pass is what must
  # disable them.
  lateSensor = builtins.toJSON {
    name = "humidity";
    unique_id = "meter_humidity_late";
    state_topic = "test/meter-late/humidity";
    device = {
      identifiers = [ "meter-late" ];
      name = "Late Meter";
    };
  };

  # A device whose declared rename clashes and whose keepEntities names the
  # wanted ID: its sensor must stay enabled under the ID it keeps.
  gadget = builtins.toJSON {
    name = "Level";
    unique_id = "gadget_level";
    state_topic = "test/gadget/level";
    device = {
      identifiers = [ "gadget" ];
      name = "Gadget";
    };
  };

  # A second gadget sensor its integration disables by default; declared with
  # `enable`, it must end up enabled.
  gadgetBattery = builtins.toJSON {
    name = "Battery";
    unique_id = "gadget_battery";
    state_topic = "test/gadget/battery";
    enabled_by_default = false;
    device.identifiers = [ "gadget" ];
  };

  # A temperature sensor whose display unit is declared, and that has
  # another sensor option (its display precision) the declaration must keep.
  thermometer = builtins.toJSON {
    name = "Temperature";
    unique_id = "thermo_temperature";
    state_topic = "test/thermo/temperature";
    device_class = "temperature";
    unit_of_measurement = "°C";
    suggested_display_precision = 1;
    device = {
      identifiers = [ "thermo" ];
      name = "Thermometer";
    };
  };

  discovery = builtins.toJSON {
    name = "Relay";
    unique_id = "testdev_relay";
    command_topic = "test/relay/set";
    state_topic = "test/relay";
    device = {
      identifiers = [ "testdev" ];
      name = "Test device";
    };
  };

  # Prints one of an entity's state attributes from Home Assistant's API, as
  # the owner, or with "state" its state.
  entityAttribute =
    pkgs: ownerUsername:
    pkgs.writers.writePython3Bin "ha-attribute"
      {
        libraries = [ pkgs.python3Packages.aiohttp ];
        flakeIgnore = [ "E501" ];
      }
      ''
        import asyncio
        import sys

        import aiohttp

        URL = "http://127.0.0.1:8123"


        async def main(entity, attribute):
            async with aiohttp.ClientSession() as s:
                flow = await (await s.post(URL + "/auth/login_flow", json={"client_id": URL + "/", "handler": ["homeassistant", None], "redirect_uri": URL + "/"})).json()
                result = await (await s.post(URL + "/auth/login_flow/" + flow["flow_id"], json={"client_id": URL + "/", "username": "${ownerUsername}", "password": "${ownerPassword}"})).json()
                tokens = await (await s.post(URL + "/auth/token", data={"grant_type": "authorization_code", "code": result["result"], "client_id": URL + "/"})).json()
                state = await (await s.get(URL + "/api/states/" + entity, headers={"Authorization": "Bearer " + tokens["access_token"]})).json()
                print(state["state"] if attribute == "state" else state["attributes"].get(attribute))
                await s.post(URL + "/auth/revoke", data={"token": tokens["refresh_token"]})


        asyncio.run(main(sys.argv[1], sys.argv[2]))
      '';

  # A test-only integration with brother's race: its user step takes a while
  # (brother reads the printer over SNMP) before it claims its unique ID, so
  # a discovery that finishes meanwhile makes it abort as already_in_progress.
  # The step touches a file as it starts, for the test to discover the device
  # inside that window. Discovered over MQTT.
  slowDiscovery =
    hass:
    let
      manifestJson = hass.unstablePkgs.writeText "manifest.json" (
        builtins.toJSON {
          domain = "slow_discovery";
          name = "Slow discovery";
          version = "1.0.0";
          config_flow = true;
          dependencies = [ "mqtt" ];
          mqtt = [ "slow/discovery/#" ];
          iot_class = "local_push";
          codeowners = [ ];
          documentation = "https://example.invalid";
          requirements = [ ];
        }
      );
      initPy = hass.unstablePkgs.writeText "__init__.py" ''
        async def async_setup_entry(hass, entry):
            return True


        async def async_unload_entry(hass, entry):
            return True
      '';
      configFlowPy = hass.unstablePkgs.writeText "config_flow.py" ''
        import asyncio
        from pathlib import Path

        from homeassistant.config_entries import ConfigFlow


        class SlowFlow(ConfigFlow, domain="slow_discovery"):
            VERSION = 1

            async def async_step_user(self, user_input=None):
                if user_input is None:
                    return self.async_show_form(step_id="user")
                Path(self.hass.config.path("slow-user-step")).touch()
                await asyncio.sleep(20)
                await self.async_set_unique_id("slow")
                self._abort_if_unique_id_configured()
                return self.async_create_entry(title="Slow", data={})

            async def async_step_mqtt(self, discovery_info):
                await self.async_set_unique_id("slow")
                self._abort_if_unique_id_configured()
                return self.async_show_form(step_id="confirm")

            async def async_step_confirm(self, user_input=None):
                return self.async_create_entry(title="Slow", data={})
      '';
    in
    hass.unstablePkgs.buildHomeAssistantComponent {
      owner = "test";
      domain = "slow_discovery";
      version = "1.0.0";
      # Copied, not linked: the manifest check looks for regular files.
      src = hass.unstablePkgs.runCommand "slow_discovery" { } ''
        mkdir $out
        cp ${manifestJson} $out/manifest.json
        cp ${initPy} $out/__init__.py
        cp ${configFlowPy} $out/config_flow.py
      '';
    };

  # Lists the config flows Home Assistant has in progress without a user
  # having started them (discoveries), one "<handler> <source>" per line.
  discoveredFlows =
    pkgs: ownerUsername:
    pkgs.writers.writePython3Bin "ha-discovered-flows"
      {
        libraries = [ pkgs.python3Packages.aiohttp ];
        flakeIgnore = [ "E501" ];
      }
      ''
        import asyncio

        import aiohttp

        URL = "http://127.0.0.1:8123"


        async def main():
            async with aiohttp.ClientSession() as s:
                flow = await (await s.post(URL + "/auth/login_flow", json={"client_id": URL + "/", "handler": ["homeassistant", None], "redirect_uri": URL + "/"})).json()
                result = await (await s.post(URL + "/auth/login_flow/" + flow["flow_id"], json={"client_id": URL + "/", "username": "${ownerUsername}", "password": "${ownerPassword}"})).json()
                tokens = await (await s.post(URL + "/auth/token", data={"grant_type": "authorization_code", "code": result["result"], "client_id": URL + "/"})).json()
                async with s.ws_connect(URL + "/api/websocket") as ws:
                    await ws.receive_json()
                    await ws.send_json({"type": "auth", "access_token": tokens["access_token"]})
                    await ws.receive_json()
                    await ws.send_json({"id": 1, "type": "config_entries/flow/progress"})
                    reply = await ws.receive_json()
                for f in reply["result"]:
                    print(f["handler"], f["context"]["source"])
                await s.post(URL + "/auth/revoke", data={"token": tokens["refresh_token"]})


        asyncio.run(main())
      '';

  # Registers a phone the way the companion app does, as the owner, so the
  # test can check that its mobile_app entry survives pruning.
  registerPhone =
    pkgs: ownerUsername:
    pkgs.writers.writePython3Bin "register-test-phone"
      {
        libraries = [ pkgs.python3Packages.aiohttp ];
        flakeIgnore = [ "E501" ];
      }
      ''
        import asyncio

        import aiohttp

        URL = "http://127.0.0.1:8123"


        async def main():
            async with aiohttp.ClientSession() as s:
                flow = await (await s.post(URL + "/auth/login_flow", json={
                    "client_id": URL + "/",
                    "handler": ["homeassistant", None],
                    "redirect_uri": URL + "/",
                })).json()
                result = await (await s.post(
                    URL + "/auth/login_flow/" + flow["flow_id"],
                    json={
                        "client_id": URL + "/",
                        "username": "${ownerUsername}",
                        "password": "${ownerPassword}",
                    },
                )).json()
                tokens = await (await s.post(URL + "/auth/token", data={
                    "grant_type": "authorization_code",
                    "code": result["result"],
                    "client_id": URL + "/",
                })).json()
                headers = {"Authorization": "Bearer " + tokens["access_token"]}
                r = await s.post(
                    URL + "/api/mobile_app/registrations",
                    headers=headers,
                    json={
                        "device_id": "testphone",
                        "app_id": "io.robbie.HomeAssistant.test",
                        "app_name": "Home Assistant",
                        "app_version": "1.0",
                        "device_name": "Test Phone",
                        "manufacturer": "Test",
                        "model": "Test",
                        "os_name": "iOS",
                        "os_version": "18",
                        "supports_encryption": False,
                        "app_data": {},
                    },
                )
                assert r.status == 201, (r.status, await r.text())
                await s.post(URL + "/auth/revoke", data={"token": tokens["refresh_token"]})


        asyncio.run(main())
      '';
in
{
  name = "home-assistant-reconciler";

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # discovered, and the slow integration declared.
      slow = {
        imports = [ discovered ];
        services.home-assistant-reconciler.integrations.slow_discovery.steps.user = { };
      };

      discovered = {
        imports = [ rotated ];
        services.home-assistant-reconciler.integrations.tasmota.steps.config.discovery_prefix =
          "tasmota/discovery";
      };

      # A rotated MQTT password changes the mqtt entry's declared steps.
      rotated = {
        services.mosquitto.listeners = lib.mkForce [
          {
            address = "127.0.0.1";
            port = 1883;
            settings.allow_anonymous = false;
            users.homeassistant = {
              password = rotatedPassword;
              acl = [ "readwrite #" ];
            };
          }
        ];
        services.home-assistant-reconciler.secrets.mqtt-password = lib.mkForce (
          pkgs.writeText "mqtt-password" rotatedPassword
        );
      };
    in
    {
      imports = [ ./default.nix ];

      virtualisation.memorySize = 2048;

      environment = {
        etc = {
          "test/discovery.json".text = discovery;
          "test/discovery-extra.json".text = discoveryExtra;
          "test/meter-humidity.json".text = meterSensor "humidity";
          "test/meter-pressure.json".text = meterSensor "pressure";
          "test/meter-late.json".text = lateSensor;
          "test/gadget.json".text = gadget;
          "test/gadget-battery.json".text = gadgetBattery;
          "test/thermometer.json".text = thermometer;
        };
        systemPackages = [
          pkgs.mosquitto
          pkgs.jq
          (registerPhone pkgs "owner")
          (entityAttribute pkgs "owner")
          (discoveredFlows pkgs "owner")
        ];
      };

      services = {
        mosquitto = {
          enable = true;
          listeners = [
            {
              address = "127.0.0.1";
              port = 1883;
              settings.allow_anonymous = false;
              users.homeassistant = {
                password = mqttPassword;
                acl = [ "readwrite #" ];
              };
            }
          ];
        };

        home-assistant = {
          enable = true;
          extraComponents = [
            "default_config"
            "met"
            "google_translate"
            "radio_browser"
            "shopping_list"
            "mqtt"
            # Discovered over MQTT (the retained message the test script
            # publishes), then declared by the `discovered` specialisation.
            "tasmota"
            # Discovered over MQTT too, and in ignoreDiscoveries.
            "dsmr_reader"
          ];
          customComponents = [ (slowDiscovery config.services.home-assistant) ];
          config = {
            default_config = { };
            homeassistant = {
              name = "Test";
              latitude = 0.0;
              longitude = 0.0;
              elevation = 0;
              unit_system = "metric";
              time_zone = "UTC";
              country = "US";
            };
            # Shaped like corehub's light wrappers in devices.nix.
            template = [
              {
                light = [
                  {
                    name = "Lamp Light";
                    unique_id = "light_wrapper_lamp";
                    state = "{{ is_state('switch.lamp', 'on') }}";
                    availability = "{{ has_value('switch.lamp') }}";
                    turn_on = [
                      {
                        action = "switch.turn_on";
                        target.entity_id = "switch.lamp";
                      }
                    ];
                    turn_off = [
                      {
                        action = "switch.turn_off";
                        target.entity_id = "switch.lamp";
                      }
                    ];
                  }
                ];
              }
            ];
          };
        };

        home-assistant-reconciler = {
          enable = true;

          ignoreDiscoveries = [ "dsmr_reader" ];

          # Home Assistant starts on its defaults (all addresses), so the
          # first run must apply this, restart it, and confirm it.
          http = {
            server_host = [ "127.0.0.1" ];
            server_port = 8123;
            use_x_forwarded_for = true;
            trusted_proxies = [ "127.0.0.1/32" ];
          };
          owner = {
            name = "Test Owner";
            username = "owner";
            passwordFile = pkgs.writeText "owner-password" ownerPassword;
          };
          # Onboarding makes the owner's person. Its tracker is the phone the
          # test registers later; until then the person takes it anyway.
          persons."Test Owner".deviceTrackers = [ "device_tracker.test_phone" ];
          # Set, so the test proves that setting it cannot drop mobile_app.
          keepDomains = [ "sun" ];
          # Any reload without data will do; input_boolean is in
          # default_config.
          afterRename = [ "input_boolean.reload" ];
          disableEntities = [
            {
              platform = "mqtt";
              uniqueId = "meter_hum.*";
            }
          ];
          secrets.mqtt-password = pkgs.writeText "mqtt-password" mqttPassword;

          integrations = {
            mqtt.steps.broker = {
              broker = "127.0.0.1";
              port = 1883;
              username = "homeassistant";
              password._secret = "mqtt-password";
              # A required section from Home Assistant 2026.11: plain TCP, no TLS
              # client certificate or CA, as before.
              other_settings = {
                set_client_cert = false;
                set_ca_cert = "off";
                transport = "tcp";
              };
            };
            # The options flow, as corehub's Frigate entry uses one. The test
            # device is announced under this prefix, so it is only discovered
            # if the option took effect.
            mqtt.optionsFlow.options.discovery_prefix = "discovered";
          };
          pruneIntegrations = true;

          areas = [
            "Office"
            "Kitchen"
          ];
          # Kitchen only: Office keeps whatever icon it has.
          areaIcons.Kitchen = "mdi:silverware-fork-knife";
          pruneAreas = true;

          floors = {
            Upstairs = {
              level = 1;
              icon = "mdi:home-floor-1";
              areas = [ "Office" ];
            };
            Downstairs = {
              level = 0;
              areas = [ "Kitchen" ];
            };
          };
          pruneFloors = true;

          devices = [
            {
              identifier = [
                "mqtt"
                "gadget"
              ];
              entities = [
                {
                  domain = "sensor";
                  uniqueId = "gadget_level";
                  entityId = "sensor.meter_pressure";
                  icon = "mdi:gauge";
                }
                {
                  domain = "sensor";
                  uniqueId = "gadget_battery";
                  entityId = "sensor.gadget_battery";
                  enable = true;
                }
              ];
              keepEntities = [
                "sensor.meter_pressure"
                "sensor.gadget_battery"
              ];
            }
            # An entity ID that is already taken: the rename must warn and the
            # run carry on.
            {
              identifier = [
                "mqtt"
                "meter"
              ];
              entities = [
                {
                  domain = "sensor";
                  uniqueId = "meter_humidity";
                  entityId = "sensor.meter_pressure";
                }
              ];
              # Keeps pressure, whose ID humidity wanted, and so humidity too,
              # which the disableEntities rule still disables: no flip-flop
              # (the second run must change nothing).
              keepEntities = [ "sensor.meter_pressure" ];
            }
            # Fahrenheit on a metric system, as corehub declares Celsius on
            # its US customary one.
            {
              identifier = [
                "mqtt"
                "thermo"
              ];
              entities = [
                {
                  domain = "sensor";
                  uniqueId = "thermo_temperature";
                  entityId = "sensor.thermometer_temperature";
                  unitOfMeasurement = "°F";
                }
              ];
            }
            {
              identifier = [
                "mqtt"
                "testdev"
              ];
              name = "Lamp";
              area = "Office";
              keepEntities = [ "switch.lamp" ];
              entities = [
                {
                  domain = "switch";
                  entityId = "switch.lamp";
                  name = "Lamp";
                  hidden = true;
                }
                # Never created: must warn, not fail the run.
                {
                  domain = "cover";
                  entityId = "cover.lamp_cover";
                }
              ];
            }
          ];

          entities = [
            {
              entityId = "light.lamp_light";
              area = "Office";
            }
            # Named here; the unruled specialisation clears it again.
            {
              entityId = "sensor.meter_pressure";
              name = "Pressure";
            }
          ];

          # The shape corehub uses, so a schema change in it fails here.
          # The shape corehub uses: a grid source with a power sensor, and a
          # device. Home Assistant stores the sources with defaults filled
          # in (stat_cost = null, ...), which the zero-change run below
          # must not take for a difference.
          energy = {
            energy_sources = [
              {
                type = "grid";
                stat_energy_from = "sensor.test_daily_energy";
                stat_rate = "sensor.test_power";
              }
            ];
            device_consumption = [ { stat_consumption = "sensor.test_device_energy"; } ];
          };

          backup = {
            automatic_backups_configured = true;
            create_backup = {
              agent_ids = [ "backup.local" ];
              include_database = true;
              password = null;
            };
            agents."backup.local".protected = false;
            retention = {
              copies = 3;
              days = null;
            };
            schedule = {
              recurrence = "daily";
              time = "02:30:00";
            };
          };
        };

      };
      specialisation = {
        # The disableEntities rule gone: what it disabled comes back.
        unruled.configuration = {
          services.home-assistant-reconciler.disableEntities = lib.mkForce [ ];
          services.home-assistant-reconciler.entities = lib.mkForce [
            {
              entityId = "light.lamp_light";
              area = "Office";
            }
            {
              entityId = "sensor.meter_pressure";
              nameFromDevice = true;
            }
          ];
        };

        rotated.configuration = rotated;

        # rotated, and Tasmota declared while Home Assistant has a discovered
        # flow for it pending.
        discovered.configuration = discovered;

        slow.configuration = slow;

        # slow, and the grid source's stat_rate taken out of the energy
        # declaration: it must go from Home Assistant's preferences too.
        unrated.configuration = {
          imports = [ slow ];
          services.home-assistant-reconciler.energy = lib.mkForce {
            energy_sources = [
              {
                type = "grid";
                stat_energy_from = "sensor.test_daily_energy";
              }
            ];
            device_consumption = [ { stat_consumption = "sensor.test_device_energy"; } ];
          };
        };
      };
    };

  testScript = ''
    import time

    def wait_reconciled(timeout=600):
        """Wait for the reconciler to be active. A run that applies HTTP
        settings is stopped by the Home Assistant restart they cause and
        started again, so the unit is briefly inactive; only failed means
        failed."""
        deadline = time.monotonic() + timeout
        while True:
            state = machine.succeed(
                "systemctl show -p ActiveState --value home-assistant-reconciler.service"
            ).strip()
            if state == "active":
                return
            if state == "failed":
                raise Exception("home-assistant-reconciler.service failed")
            if time.monotonic() > deadline:
                raise Exception(f"home-assistant-reconciler.service still {state}")
            time.sleep(2)

    machine.wait_for_unit("mosquitto.service")
    machine.wait_for_open_port(1883)
    # Retained, so Home Assistant sees it as soon as the mqtt entry exists.
    machine.succeed(
        "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${mqttPassword} -r "
        "-t discovered/switch/testdev/config -f /etc/test/discovery.json"
    )
    machine.succeed(
        "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${mqttPassword} -r "
        "-t discovered/sensor/testdev/config -f /etc/test/discovery-extra.json"
    )
    machine.succeed(
        "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${mqttPassword} -r "
        "-t discovered/sensor/gadget_level/config -f /etc/test/gadget.json"
    )
    machine.succeed(
        "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${mqttPassword} -r "
        "-t discovered/sensor/gadget_battery/config -f /etc/test/gadget-battery.json"
    )
    machine.succeed(
        "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${mqttPassword} -r "
        "-t discovered/sensor/thermo_temperature/config -f /etc/test/thermometer.json"
    )
    machine.succeed(
        "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${mqttPassword} -r "
        "-t test/thermo/temperature -m 20"
    )
    for kind in ("humidity", "pressure"):
        machine.succeed(
            "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${mqttPassword} -r "
            f"-t discovered/sensor/meter_{kind}/config -f /etc/test/meter-{kind}.json"
        )

    # Tasmota's discovery topic: Home Assistant starts a tasmota flow on it
    # and leaves it pending, as it does a discovered printer. Any payload
    # starts the flow; once the entry exists, Tasmota logs that this one is
    # not a real device's.
    machine.succeed(
        "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${mqttPassword} -r "
        "-t tasmota/discovery/AABBCCDDEEFF/config -m '{}'"
    )

    machine.wait_for_unit("home-assistant.service")
    wait_reconciled()
    print(machine.succeed("journalctl -u home-assistant-reconciler.service -o cat"))

    with subtest("the HTTP settings were applied, then confirmed"):
        out = machine.succeed("journalctl -u home-assistant-reconciler.service -o cat")
        assert "http: applied new settings" in out, out
        assert "http: confirmed the new settings" in out, out
        machine.wait_until_succeeds(
            "jq -e '.data.pending == null and .data.stable.server_host == [\"127.0.0.1\"] "
            "and .data.stable.trusted_proxies == [\"127.0.0.1/32\"]' /var/lib/hass/.storage/http",
            timeout=60,
        )
        machine.succeed("ss -ltn | grep -q '127.0.0.1:8123 '")
        machine.fail("ss -ltn | grep -qE '(0.0.0.0|\\[::\\]):8123 '")

    with subtest("onboarding is finished"):
        # Not /api/onboarding: once onboarding is done, Home Assistant stops
        # serving it after a restart, and the HTTP cycle above restarts it.
        machine.wait_until_succeeds(
            "jq -e '.data.done | sort == [\"analytics\", \"core_config\", \"integration\", \"user\"]' "
            "/var/lib/hass/.storage/onboarding",
            timeout=60,
        )

    with subtest("declared entries exist, onboarding's are pruned"):
        # Home Assistant writes .storage on a short delay, hence waiting.
        # sun is created from default_config in configuration.yaml, so it is
        # kept; the rest were started by onboarding and are removed.
        machine.wait_until_succeeds(
            "jq -e '[.data.entries[] | select(.source != \"ignore\" and .source != \"system\") "
            "| .domain] | sort == [\"mqtt\", \"sun\"]' /var/lib/hass/.storage/core.config_entries",
            timeout=60,
        )

    with subtest("the options flow ran"):
        machine.wait_until_succeeds(
            "jq -e '.data.entries[] | select(.domain == \"mqtt\" and .options.discovery_prefix == \"discovered\")' "
            "/var/lib/hass/.storage/core.config_entries",
            timeout=60,
        )

    with subtest("areas are exactly the declared ones"):
        machine.wait_until_succeeds(
            "jq -e '[.data.areas[].name] | sort == [\"Kitchen\", \"Office\"]' /var/lib/hass/.storage/core.area_registry",
            timeout=60,
        )

    with subtest("floors exist, and their areas are on them"):
        machine.wait_until_succeeds(
            "jq -e '[.data.floors[] | {name, level}] | sort_by(.level) == "
            "[{\"name\": \"Downstairs\", \"level\": 0}, {\"name\": \"Upstairs\", \"level\": 1}]' "
            "/var/lib/hass/.storage/core.floor_registry",
            timeout=60,
        )
        machine.wait_until_succeeds(
            "jq -e '[.data.areas[] | {name, floor_id}] | sort_by(.name) == "
            "[{\"name\": \"Kitchen\", \"floor_id\": \"downstairs\"}, {\"name\": \"Office\", \"floor_id\": \"upstairs\"}]' "
            "/var/lib/hass/.storage/core.area_registry",
            timeout=60,
        )

    with subtest("declared icons are set on areas, floors and entities, and only those"):
        machine.wait_until_succeeds(
            "jq -e '[.data.areas[] | {name, icon}] | sort_by(.name) == "
            "[{\"name\": \"Kitchen\", \"icon\": \"mdi:silverware-fork-knife\"}, {\"name\": \"Office\", \"icon\": null}]' "
            "/var/lib/hass/.storage/core.area_registry",
            timeout=60,
        )
        machine.wait_until_succeeds(
            "jq -e '[.data.floors[] | {name, icon}] | sort_by(.name) == "
            "[{\"name\": \"Downstairs\", \"icon\": null}, {\"name\": \"Upstairs\", \"icon\": \"mdi:home-floor-1\"}]' "
            "/var/lib/hass/.storage/core.floor_registry",
            timeout=60,
        )
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.unique_id == \"gadget_level\" and .icon == \"mdi:gauge\")' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )

    with subtest("the discovered device and entity are renamed"):
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.entity_id == \"switch.lamp\" and .name == \"Lamp\")' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )
        machine.wait_until_succeeds(
            "jq -e '.data.devices[] | select(.name_by_user == \"Lamp\" and .area_id != null)' "
            "/var/lib/hass/.storage/core.device_registry",
            timeout=60,
        )

    with subtest("the wrapped switch is hidden, and its light wrapper placed"):
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.entity_id == \"switch.lamp\" and .hidden_by == \"user\")' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.entity_id == \"light.lamp_light\" and .area_id == \"office\")' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )

    with subtest("keepEntities disables the device's other entities"):
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.unique_id == \"testdev_temperature\" and .disabled_by == \"user\")' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )
        machine.succeed(
            "jq -e '.data.entities[] | select(.entity_id == \"switch.lamp\" and .disabled_by == null)' "
            "/var/lib/hass/.storage/core.entity_registry"
        )

    with subtest("disableEntities disables exactly the matching entities"):
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.unique_id == \"meter_humidity\" and .disabled_by == \"user\")' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )
        machine.succeed(
            "jq -e '.data.entities[] | select(.unique_id == \"meter_pressure\" and .disabled_by == null)' "
            "/var/lib/hass/.storage/core.entity_registry"
        )

    with subtest("a rename to a taken entity ID warns, and the run carries on"):
        out = machine.succeed("journalctl -u home-assistant-reconciler.service -o cat")
        assert "cannot rename sensor.meter_humidity to sensor.meter_pressure" in out, out
        machine.succeed(
            "jq -e '.data.entities[] | select(.unique_id == \"meter_pressure\" and .entity_id == \"sensor.meter_pressure\")' "
            "/var/lib/hass/.storage/core.entity_registry"
        )

    with subtest("a run that renames calls the afterRename services, others do not"):
        out = machine.succeed("journalctl -u home-assistant-reconciler.service -o cat")
        assert "called input_boolean.reload after renames" in out, out

    with subtest("a skipped rename keeps its entity enabled under keepEntities"):
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.unique_id == \"gadget_level\" and .disabled_by == null)' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=30,
        )

    with subtest("an entity its integration disables is enabled when declared with enable"):
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.unique_id == \"gadget_battery\" "
            "and .entity_id == \"sensor.gadget_battery\" and .disabled_by == null)' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=30,
        )

    with subtest("a declared unit is set on the sensor, keeping its other options"):
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.unique_id == \"thermo_temperature\" "
            "and .options.sensor.unit_of_measurement == \"°F\" "
            "and .options.sensor.suggested_display_precision == 1)' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )
        unit = machine.succeed("ha-attribute sensor.thermometer_temperature unit_of_measurement").strip()
        assert unit == "°F", unit
        value = machine.succeed("ha-attribute sensor.thermometer_temperature state").strip()
        assert float(value) == 68, value

    with subtest("the owner's person follows exactly the declared trackers"):
        machine.wait_until_succeeds(
            "jq -e '.data.items[] | select(.name == \"Test Owner\") "
            "| .device_trackers == [\"device_tracker.test_phone\"]' "
            "/var/lib/hass/.storage/person",
            timeout=60,
        )

    with subtest("backup settings are applied"):
        machine.wait_until_succeeds(
            "jq -e '.data.config.retention.copies == 3' /var/lib/hass/.storage/backup",
            timeout=60,
        )

    with subtest("energy preferences are applied"):
        machine.wait_until_succeeds(
            "jq -e '.data.energy_sources[0].stat_energy_from == \"sensor.test_daily_energy\" "
            "and .data.energy_sources[0].stat_rate == \"sensor.test_power\" "
            "and .data.device_consumption == [{\"stat_consumption\": \"sensor.test_device_energy\"}]' "
            "/var/lib/hass/.storage/energy",
            timeout=60,
        )

    def refresh_tokens():
        # Settle past Home Assistant's storage write delay first.
        machine.sleep(15)
        return machine.succeed(
            "jq '[.data.refresh_tokens[] | select(.token_type == \"normal\")] | length' "
            "/var/lib/hass/.storage/auth"
        ).strip()

    with subtest("a second run changes nothing, and leaves no session behind"):
        before = refresh_tokens()
        machine.succeed("systemctl restart home-assistant-reconciler.service")
        out = machine.succeed("journalctl -u home-assistant-reconciler.service -o cat")
        last = [line for line in out.splitlines() if "done:" in line][-1]
        assert "done: 0 changes" in last, last
        tail = out[out.rindex("Starting Apply declared"):] if "Starting Apply declared" in out else out
        assert "called input_boolean.reload" not in tail, tail
        after = refresh_tokens()
        assert before == after, f"refresh tokens went from {before} to {after}"

    with subtest("a Home Assistant restart re-runs it, still changing nothing"):
        # Judged by the new run's own journal, so an earlier run's result
        # cannot pass for it.
        show = "systemctl show -p InvocationID --value home-assistant-reconciler.service"
        before = machine.succeed(show).strip()
        machine.succeed("systemctl restart home-assistant.service")
        machine.wait_until_succeeds(f'test "$({show})" != "{before}"', timeout=120)
        wait_reconciled()
        run = machine.succeed(show).strip()
        out = machine.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={run} -o cat")
        assert "done: 0 changes" in out, out

    with subtest("a registered phone's entry is never pruned"):
        machine.succeed("register-test-phone")
        machine.wait_until_succeeds(
            "jq -e '.data.entries[] | select(.domain == \"mobile_app\")' "
            "/var/lib/hass/.storage/core.config_entries",
            timeout=60,
        )
        show = "systemctl show -p InvocationID --value home-assistant-reconciler.service"
        machine.succeed("systemctl restart home-assistant-reconciler.service")
        run = machine.succeed(show).strip()
        out = machine.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={run} -o cat")
        assert "done:" in out, out
        assert "removed mobile_app" not in out, out
        machine.sleep(15)
        machine.succeed(
            "jq -e '.data.entries[] | select(.domain == \"mobile_app\")' "
            "/var/lib/hass/.storage/core.config_entries"
        )

    with subtest("the light pass ignores a new discovery and disables a late ruled entity"):
        # Both are published only now, after the full runs, so the timer's
        # pass is what must handle them: a discovery arrives when a device
        # shows up on the network, and an entity when its integration first
        # has a value for it, neither of which waits for a deploy.
        #
        # The timer is armed, then stopped for the subtest: a tick of its own
        # between a publish and the wait below would do the work before the
        # wait saw it.
        machine.succeed("systemctl is-active home-assistant-reconciler-light.timer")
        machine.succeed("systemctl stop home-assistant-reconciler-light.timer")
        # Stopping the timer prevents new passes only; let one it already
        # started finish. By its state, not is-active: a oneshot is
        # "activating" while it runs, which is-active also reports as not
        # active.
        machine.wait_until_succeeds(
            "systemctl show -p ActiveState --value home-assistant-reconciler-light.service "
            "| grep -qxE 'inactive|failed'",
            timeout=120,
        )
        machine.succeed(
            "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${mqttPassword} -r "
            "-t dsmr/reading/electricity_currently_delivered -m 0.5"
        )
        machine.wait_until_succeeds("ha-discovered-flows | grep -qx 'dsmr_reader mqtt'", timeout=120)
        machine.succeed(
            "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${mqttPassword} -r "
            "-t discovered/sensor/meter_humidity_late/config -f /etc/test/meter-late.json"
        )
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.unique_id == \"meter_humidity_late\")' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=120,
        )
        machine.succeed("systemctl start home-assistant-reconciler-light.service")
        out = machine.succeed("journalctl -u home-assistant-reconciler-light.service -o cat")
        assert "ignored the discovered dsmr_reader flow" in out, out
        assert "entity sensor.late_meter_humidity: {'disabled_by': 'user'}" in out, out
        # One pass, both halves: the flow and the entity.
        assert "light pass done: 2 changes, 0 warnings" in out, out
        machine.fail("ha-discovered-flows | grep -q dsmr_reader")
        machine.wait_until_succeeds(
            "jq -e '.data.entries[] | select(.domain == \"dsmr_reader\" and .source == \"ignore\")' "
            "/var/lib/hass/.storage/core.config_entries",
            timeout=60,
        )
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.unique_id == \"meter_humidity_late\" "
            "and .disabled_by == \"user\")' /var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )
        # A second pass changes nothing: what it disabled, it leaves.
        machine.succeed("systemctl start home-assistant-reconciler-light.service")
        out = machine.succeed("journalctl -u home-assistant-reconciler-light.service -o cat")
        assert "light pass done: 0 changes, 0 warnings" in out, out
        machine.succeed("systemctl start home-assistant-reconciler-light.timer")

    with subtest("a declared entity name is set"):
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.entity_id == \"sensor.meter_pressure\" and .name == \"Pressure\")' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )

    with subtest("a rule's entities come back when it goes, and nothing else does"):
        machine.succeed(
            "/run/booted-system/specialisation/unruled/bin/switch-to-configuration test"
        )
        wait_reconciled()
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.unique_id == \"meter_humidity\" and .disabled_by == null)' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )
        # The one the light pass disabled comes back too, which is the proof
        # that it recorded what it had disabled: an entity disabled by a rule
        # and owned by nobody would stay disabled for good.
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.unique_id == \"meter_humidity_late\" "
            "and .disabled_by == null)' /var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )
        # Disabled by keepEntities, not by the rule.
        machine.succeed(
            "jq -e '.data.entities[] | select(.unique_id == \"testdev_temperature\" and .disabled_by == \"user\")' "
            "/var/lib/hass/.storage/core.entity_registry"
        )
        # nameFromDevice replaced the name the base configuration gave it
        # with an empty one, so the entity shows as its device alone; with no
        # name it would fall back to the integration's ("Meter pressure").
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.entity_id == \"sensor.meter_pressure\" and .name == \"\")' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )
        shown = machine.succeed("ha-attribute sensor.meter_pressure friendly_name").strip()
        assert shown == "Meter", shown

    with subtest("changed steps recreate the entry, and the names come back"):
        machine.succeed(
            "/run/booted-system/specialisation/rotated/bin/switch-to-configuration test"
        )
        wait_reconciled()
        out = machine.succeed("journalctl -u home-assistant-reconciler.service -o cat")
        assert "removed mqtt entry '127.0.0.1' (declaration changed)" in out, out
        last = [line for line in out.splitlines() if "done:" in line][-1]
        # The cover that is never created, and the two clashing renames.
        assert "3 warnings" in last, last
        machine.wait_until_succeeds(
            "jq -e '.data.entities[] | select(.entity_id == \"switch.lamp\" and .name == \"Lamp\")' "
            "/var/lib/hass/.storage/core.entity_registry",
            timeout=60,
        )

    with subtest("a declared integration cancels its pending discovery first"):
        machine.wait_until_succeeds("ha-discovered-flows | grep -qx 'tasmota mqtt'", timeout=120)
        machine.succeed(
            "/run/booted-system/specialisation/discovered/bin/switch-to-configuration test"
        )
        wait_reconciled()
        out = machine.succeed("journalctl -u home-assistant-reconciler.service -o cat")
        assert "cancelled the discovered tasmota flow (mqtt)" in out, out
        assert "created tasmota entry 'Tasmota'" in out, out
        machine.fail("ha-discovered-flows | grep -q tasmota")

    with subtest("a discovery during the declared flow is cancelled, and the flow tried again"):
        # The switch waits for the reconciler's run, so it goes in the
        # background while the device is discovered mid-flow.
        machine.succeed(
            "(/run/booted-system/specialisation/slow/bin/switch-to-configuration test "
            ">/tmp/switch.log 2>&1; echo $? >/tmp/switch.rc) >/dev/null 2>&1 &"
        )
        machine.wait_for_file("/var/lib/hass/slow-user-step", timeout=300)
        machine.succeed(
            "mosquitto_pub -h 127.0.0.1 -u homeassistant -P ${rotatedPassword} "
            "-t slow/discovery/device -m found"
        )
        machine.wait_for_file("/tmp/switch.rc", timeout=300)
        # The deploy's view: the first attempt's abort must not fail it.
        rc = machine.succeed("cat /tmp/switch.rc").strip()
        assert rc == "0", machine.succeed("cat /tmp/switch.log")
        wait_reconciled()
        out = machine.succeed("journalctl -u home-assistant-reconciler.service -o cat")
        assert "integration 'slow_discovery': a discovery got there first; again" in out, out
        assert "cancelled the discovered slow_discovery flow (mqtt)" in out, out
        assert "created slow_discovery entry 'Slow'" in out, out
        machine.fail("ha-discovered-flows | grep -q slow_discovery")

    with subtest("a field taken out of the energy declaration goes from Home Assistant"):
        machine.succeed(
            "/run/booted-system/specialisation/unrated/bin/switch-to-configuration test"
        )
        wait_reconciled()
        machine.wait_until_succeeds(
            "jq -e '.data.energy_sources[0] | has(\"stat_rate\") | not' /var/lib/hass/.storage/energy",
            timeout=60,
        )
        machine.succeed(
            "jq -e '.data.energy_sources[0].stat_energy_from == \"sensor.test_daily_energy\"' "
            "/var/lib/hass/.storage/energy"
        )
  '';
}
