{
  lib,
  pkgs,
  config,
  ...
}:
let
  cfg = config.ai.local-llm;

  # ollama resolves a bare name to its ":latest" tag, and reports models
  # back over the API fully qualified, so compare on the qualified form or
  # a declared "gemma4" would never match the installed "gemma4:latest"
  # and the prune would delete a model that is in fact declared.
  qualify = model: if lib.hasInfix ":" model then model else "${model}:latest";

  protectedModels = lib.unique (map qualify (cfg.models ++ cfg.keepModels));
in
{
  options.ai.local-llm = {
    enable = lib.mkEnableOption "local LLM stack (Ollama + Open WebUI)";

    ollamaPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.ollama-rocm;
      description = "Ollama package to use (rocm by default, override for CPU).";
    };

    ollamaPort = lib.mkOption {
      type = lib.types.port;
      default = 11434;
      description = "Port for Ollama API";
    };

    openwebPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.open-webui;
      description = "Open Web UI package to use";
    };

    webuiPort = lib.mkOption {
      type = lib.types.port;
      default = 8889;
      description = "Port for Open WebUI";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Bind address for services";
    };

    contextLength = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 65536;
      description = ''
        Context window in tokens, as OLLAMA_CONTEXT_LENGTH.

        `null` (the default) omits the variable and lets ollama size the
        window itself: it picks a default from the accelerator's reported
        memory and then clamps that to each model's trained maximum, so a
        model is never run past the context it was trained for. On a 24 GiB
        card that currently yields 32768; on fredhub's 62.5 GiB of unified
        memory it yields the full 262144 of qwen3.6.

        Set a number only to override that per host. It applies to every
        model on the host, so size it for the largest one -- a value the
        weights plus KV cache cannot fit in will push layers onto the CPU
        and cost far more speed than the longer window buys. Individual
        requests can still ask for a smaller or larger `num_ctx`.
      '';
    };

    models = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "qwen3-coder"
        "qwen2.5-coder:7b"
      ];
      description = ''
        Models to pull at boot and keep updated on a weekly schedule.
        Passed to services.ollama.loadModels and also checked for
        updates by a periodic systemd timer.

        This list is authoritative: anything in the model store that is
        not named here or in `keepModels` is removed on activation. A tag
        is optional and defaults to `:latest`, matching ollama itself.
      '';
    };

    webSearch = {
      enable = lib.mkEnableOption ''
        web search in Open WebUI, so a model can answer from current sources
        instead of only its training data. Without this a model has no way to
        reach the web, and will say so -- or, less helpfully, answer anyway
      '';

      queryUrl = lib.mkOption {
        type = lib.types.str;
        example = "http://192.168.31.20:4444/api/search?q=<query>";
        description = ''
          A SearXNG-compatible JSON search endpoint.

          Open WebUI strips the query string from this and sends its own
          parameters, so the `?q=<query>` suffix is decorative; the path is
          what matters.

          The endpoint must return `{"results": [...]}` whose entries carry
          `url`, `title` and `content`, since that is what Open WebUI's
          SearXNG client reads, plus `score`, which it sorts on.
        '';
      };

      resultCount = lib.mkOption {
        type = lib.types.ints.positive;
        default = 8;
        description = ''
          How many results to hand the model per search.

          Open WebUI defaults to 3, which is mean with the context windows
          these hosts now have; every result is fetched and injected whole
          (see the bypass note on the Open WebUI unit), so this trades
          context for coverage rather than retrieval quality.
        '';
      };
    };

    keepModels = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "qwen4:35b-a3b" ];
      description = ''
        Models to leave in place that `models` does not name, exempting
        them from the activation-time prune.

        Use this for weights that should survive a deploy without being
        pulled or refreshed -- a model being evaluated before it earns a
        place in `models`, or one kept for comparison. Everything here is
        unmanaged: nothing pulls it, and the weekly updater ignores it.

        Models pulled by hand and listed nowhere are not an error; they
        simply last until the next activation.
      '';
    };
  };

  imports = [ ./linux.nix ];

  config = lib.mkIf cfg.enable {
    nixpkgsUnfree.allowed = [ "open-webui" ];

    ########################################
    # REQUIRED: group must exist
    ########################################
    users.groups.ollama = { };

    ########################################
    # Ollama (AMD ROCm)
    ########################################
    services.ollama = {
      enable = true;

      package = cfg.ollamaPackage;

      inherit (cfg) host;
      port = cfg.ollamaPort;

      loadModels = cfg.models;

      environmentVariables = {
        OLLAMA_KEEP_ALIVE = "5m";
      }
      // lib.optionalAttrs (cfg.contextLength != null) {
        OLLAMA_CONTEXT_LENGTH = toString cfg.contextLength;
      };
    };

    ########################################
    # Periodic model update checker
    ########################################
    systemd = {
      timers.ollama-model-updater = lib.mkIf (cfg.models != [ ]) {
        description = "Weekly ollama model update check";
        wantedBy = [ "timers.target" ];

        timerConfig = {
          OnCalendar = "weekly";
          Persistent = true;
          RandomizedDelaySec = "6h";
        };
      };

      ########################################
      # Open WebUI
      ########################################
      services = {
        ollama-model-updater = lib.mkIf (cfg.models != [ ]) {
          description = "Check for ollama model updates";
          after = [ "ollama.service" ];
          requires = [ "ollama.service" ];

          serviceConfig = {
            Type = "oneshot";
            DynamicUser = true;
          };

          environment = {
            HOME = "/var/lib/ollama";
            OLLAMA_HOST = "${cfg.host}:${toString cfg.ollamaPort}";
            OLLAMA_MODELS = "/var/lib/ollama/models";
          };

          script = ''
            ${lib.concatMapStringsSep "\n" (model: ''
              echo "Updating ${model}..."
              ${lib.getExe cfg.ollamaPackage} pull ${lib.escapeShellArg model}
            '') cfg.models}
          '';
        };

        # Makes `models` authoritative rather than merely additive. Dropping
        # a model from that list used to leave its weights on disk forever
        # while the updater kept refreshing only the current list, which is
        # how five superseded models sat unused for seven months and cost
        # 57 GiB on each host.
        #
        # Activation-scoped on purpose: this is wanted by multi-user.target
        # and driven by no timer, so a prune follows a deliberate change to
        # the config (and a boot), and a model pulled by hand to try out
        # survives in between. `keepModels` exempts one for longer.
        ollama-model-pruner = lib.mkIf (cfg.models != [ ]) {
          description = "Remove ollama models that are no longer declared";
          wantedBy = [ "multi-user.target" ];
          after = [
            "ollama.service"
            # The loader pulls the declared models; pruning before it
            # finishes would race it over a partially fetched model.
            "ollama-model-loader.service"
          ];
          requires = [ "ollama.service" ];

          serviceConfig = {
            Type = "oneshot";
            DynamicUser = true;
          };

          environment = {
            HOME = "/var/lib/ollama";
            OLLAMA_HOST = "${cfg.host}:${toString cfg.ollamaPort}";
          };

          script = ''
            set -euo pipefail

            protected=(${lib.escapeShellArgs protectedModels})

            # Wait for the API rather than trusting `after=`: the unit is
            # up before the server is listening, and a connection refused
            # here reads as an empty model list.
            answered=""
            tags=""
            for _ in $(seq 1 30); do
              if tags=$(${lib.getExe pkgs.curl} -sf --max-time 10 \
                "http://$OLLAMA_HOST/api/tags"); then
                answered=1
                break
              fi
              sleep 2
            done

            # A failed query must never be read as "nothing is installed",
            # which would prune every model on the host. Note this tests
            # whether the server answered, not whether the answer was
            # empty: an empty store is a legitimate answer, and the loader
            # fetches the declared models in the background, so on a fresh
            # host this unit can genuinely find nothing yet.
            if [ -z "$answered" ]; then
              echo "could not read the installed model list; pruning nothing" >&2
              exit 1
            fi

            installed=$(printf '%s' "$tags" | ${lib.getExe pkgs.jq} -r '.models[].name')

            if [ -z "$installed" ]; then
              echo "no models installed; nothing to prune"
              exit 0
            fi

            while IFS= read -r model; do
              [ -n "$model" ] || continue

              for keep in "''${protected[@]}"; do
                if [ "$model" = "$keep" ]; then
                  continue 2
                fi
              done

              echo "pruning $model: named by neither models nor keepModels"
              ${lib.getExe cfg.ollamaPackage} rm "$model"
            done <<< "$installed"
          '';
        };

        open-webui = {
          description = "Open WebUI (UI for Ollama)";
          wantedBy = [ "multi-user.target" ];
          after = [
            "network.target"
            "ollama.service"
          ];
          requires = [ "ollama.service" ];

          serviceConfig = {
            ExecStart = "${cfg.openwebPackage}/bin/open-webui serve --host ${cfg.host} --port ${toString cfg.webuiPort}";

            Restart = "always";
            RestartSec = 3;

            StateDirectory = "open-webui";
            WorkingDirectory = "/var/lib/open-webui";

            Environment = [
              "OLLAMA_BASE_URL=http://${cfg.host}:${toString cfg.ollamaPort}"

              "WEBUI_AUTH=false"
              "ENABLE_SIGNUP=false"

              # Writable dirs (critical on NixOS)
              "DATA_DIR=/var/lib/open-webui"
              "STATIC_DIR=/var/lib/open-webui/static"

              "HOST=${cfg.host}"
              "PORT=${toString cfg.webuiPort}"
            ]
            ++ lib.optionals cfg.webSearch.enable [
              # Without this, none of the settings below take effect. Open
              # WebUI treats its environment as *seed* values for a config
              # table in its own database: a key absent from the table is
              # written from the environment on startup, and a key already
              # present wins over it forever after. This instance was first
              # started in July 2026, long before any of these variables
              # existed here, so `web.search.enable` had already been stored
              # as false and no amount of setting ENABLE_WEB_SEARCH could
              # move it. Turning persistence off makes the environment
              # authoritative on every start, which is the behaviour a
              # declaratively configured host wants in the first place.
              #
              # The cost is that the admin settings UI stops having a
              # durable effect, since the environment now wins. That is
              # cheap here: of the 487 keys in that table, every one holds
              # the default it was seeded with, either at install or when a
              # later version added the key -- nothing in this instance was
              # ever configured by hand.
              "ENABLE_PERSISTENT_CONFIG=false"

              "ENABLE_WEB_SEARCH=true"
              "WEB_SEARCH_ENGINE=searxng"
              "SEARXNG_QUERY_URL=${cfg.webSearch.queryUrl}"
              "WEB_SEARCH_RESULT_COUNT=${toString cfg.webSearch.resultCount}"

              # Inject the fetched pages straight into the model's context
              # instead of embedding them and retrieving chunks. Open WebUI's
              # retrieval path would otherwise want an embedding model, which
              # it downloads into its state directory at first use -- an
              # undeclared runtime dependency, on a host whose context window
              # is large enough that the chunking buys nothing. Switch this
              # off if a host ever runs a context too small to hold
              # resultCount pages.
              "BYPASS_WEB_SEARCH_EMBEDDING_AND_RETRIEVAL=true"
            ];

            LimitNOFILE = 1048576;
          };
        };
      };
    };

    users.users.ollama = {
      isSystemUser = true;
      home = "/var/lib/ollama";
      createHome = true;
      group = "ollama";
    };

    ########################################
    # System requirements
    ########################################
    #hardware.graphics.enable = true;

    environment.systemPackages = [
      cfg.ollamaPackage
      # pkgs.open-webui
    ];
  };
}
