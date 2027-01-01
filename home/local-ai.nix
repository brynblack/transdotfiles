# Local coding agent: OpenCode talking to llama.cpp on this machine only.
#
#   opencode                              # unsandboxed, auto mode: no prompts
# The opencode wrapper starts llama-server and waits for it to become
# healthy, then stops it when the last opencode exits, so the model only
# holds VRAM while opencode is open. Stop it by hand if it is stuck:
#   systemctl --user stop llama-server
#
# The weights are not managed by Nix. All three files come from
# https://huggingface.co/unsloth/Muse-Glimmer-1.5-30B-GGUF
{
  config,
  lib,
  pkgs,
  ...
}:

let
  port = 8080;
  contextSize = 131072;
  models = "${config.xdg.dataHome}/models/muse-glimmer-1.5";

  # Glimmer 1.5 vision needs build 13489 or later, nixpkgs has 13368. Drop this
  # and use pkgs.llama-cpp-vulkan once nixpkgs is past that.
  llama-cpp = pkgs.llama-cpp-vulkan.overrideAttrs (old: {
    version = "1.2.0-b13810";
    src = pkgs.fetchFromGitHub {
      owner = "ggml-org";
      repo = "llama.cpp";
      rev = "2bbde6cd123cb9e344cb7fe4f58746c7f28a204d";
      hash = "sha256-IK+w9bLDPD+3lN993/9G0rmLFn5uQ2qPnohYtG6jahI=";
    };
    npmDepsHash = "sha256-DTRhawes52okfj8z8F5fhrU7KeAOUoxyAcb1xaaRyiw=";
    cmakeFlags = old.cmakeFlags ++ [
      "-DLLAMA_BUILD_NUMBER=13810"
      "-DLLAMA_BUILD_COMMIT=2bbde6c"
    ];
    doCheck = false;
  });

  # Wrapper around pkgs.opencode: set the env vars (UWSM doesn't source
  # home-manager's session variables), start llama-server, and stop it
  # when the last opencode exits. A plain wrapProgram --run could start
  # the server but, since it execs opencode, could not stop it afterwards.
  opencode = pkgs.writeShellApplication {
    name = "opencode";
    runtimeInputs = [
      pkgs.systemd
      pkgs.curl
      pkgs.procps
      pkgs.coreutils
    ];
    runtimeEnv = {
      OPENCODE_DISABLE_MODELS_FETCH = "1";
      OPENCODE_DISABLE_FREE_MODELS = "1";
      OPENCODE_DISABLE_AUTOUPDATE = "1";
    };
    text = ''
      real_opencode="${pkgs.opencode}/bin/opencode"
      started_by_us=0

      # shellcheck disable=SC2329 # invoked via trap
      cleanup() {
        # Only stop the server this wrapper started, and only once no
        # other opencode TUI remains: closing one of several open
        # sessions must not pull the model out from the rest. Match by
        # argv[0] (the real binary path), not by process name: the
        # wrapper itself runs as bash with comm "opencode", the real
        # binary's comm is ".opencode-wrapp", and the background
        # "serve --service" daemon runs as ".opencode-wrapped" -- so a
        # name match would either always or never fire. Anchoring to
        # argv[0] catches only live TUI instances, daemon excluded.
        if [[ $started_by_us -eq 1 ]]; then
          others="$(pgrep -f "^''${real_opencode}( |$)" | grep -vx "$$" || true)"
          if [[ -z $others ]]; then
            systemctl --user stop llama-server || true
          fi
        fi
      }
      trap cleanup EXIT

      # Only invocations that actually talk to the model need
      # llama-server up first: the TUI (no subcommand), run, acp,
      # serve, api, mini. Everything else -- session list, models,
      # stats, --help, --version, ... -- is local and must not pay
      # the model-load wait. First non-flag argument is the
      # subcommand; skip values of flags that take one.
      needs_server=1
      prev_takes_value=0
      for arg in "$@"; do
        if [[ $prev_takes_value -eq 1 ]]; then
          prev_takes_value=0
          continue
        fi
        case $arg in
          --help|-h|--version|-v)
            needs_server=0
            break ;;
          --server|--session|-s|--log-level|--completions|--prompt|-p)
            prev_takes_value=1 ;;
          --*|-*) ;;
          run|acp|serve|api|mini)
            break ;;
          *)
            needs_server=0
            break ;;
        esac
      done
      if [[ $needs_server -eq 0 ]]; then
        exec "$real_opencode" "$@"
      fi

      if systemctl --user is-active --quiet llama-server; then
        started_by_us=0
      elif systemctl --user start llama-server; then
        started_by_us=1
      else
        echo "opencode: warning: could not start llama-server; requests will fail until it is running" >&2
      fi

      # Wait for the model to load before handing over, so opencode's
      # first request doesn't race the server. Warn and carry on if it
      # never becomes healthy (e.g. a bad model path).
      healthy=0
      for _ in $(seq 1 180); do
        if curl -fsS --max-time 2 "http://127.0.0.1:${toString port}/health" >/dev/null 2>&1; then
          healthy=1
          break
        fi
        if ! systemctl --user is-active --quiet llama-server; then
          break
        fi
        sleep 1
      done
      if [[ $healthy -eq 0 ]]; then
        echo "opencode: warning: llama-server did not become healthy within 180s" >&2
      fi

      # Run opencode in the foreground, but not via exec, so the EXIT
      # trap above still runs afterwards to stop the server. Do NOT
      # background it ("&" + wait): a non-interactive script starts
      # async commands with SIGINT/SIGQUIT ignored, and a TUI that
      # sees SIGINT ignored refuses to enter raw mode, so keypresses
      # and mouse moves leak through as literal escape sequences.
      # Foreground, opencode shares the terminal process group and
      # gets Ctrl-C directly; this script then exits and cleans up.
      status=0
      "$real_opencode" "$@" || status=$?
      exit "$status"
    '';
  };

  opencodeConfig = {
    "$schema" = "https://opencode.ai/config.json";
    model = "local/glimmer";
    # Compact at 80% of the window (buffer 20%), keeping 24k of recent
    # context verbatim beside the summary. The buffer matters here: the
    # summary's output allowance is min(limit.output, room left), so
    # triggering earlier gives the summary more room than the 16k
    # output cap that previously cut it off.
    compaction = {
      auto = true;
      background = true;
      keep = { tokens = 24000; };
      buffer = "20%";
    };
    update = "disable";
    share = "disabled";
    # Works without an API key. Queries leave this machine.
    websearch.provider = "tinyfish";

    providers.local = {
      name = "llama.cpp (local)";
      package = "@opencode/ai/providers/openai-compatible";
      settings.baseURL = "http://127.0.0.1:${toString port}/v1";
      models.glimmer = {
        name = "Muse Glimmer 1.5 30B";
        modelID = "glimmer";
        capabilities = {
          tools = true;
          input = [
            "text"
            "image"
          ];
          output = [ "text" ];
        };
        limit = {
          context = contextSize;
          output = 32768;
        };
        # Without a variant, llama-server's --reasoning-effort (high) applies
        variants =
          map
            (effort: {
              id = effort;
              settings.reasoningEffort = effort;
            })
            [
              "low"
              "medium"
              "high"
              "xhigh"
            ];
      };
    };

    # Refuse every provider except the local one, even if credentials exist
    policies = [
      {
        action = "provider.use";
        resource = "*";
        effect = "deny";
      }
      {
        action = "provider.use";
        resource = "local";
        effect = "allow";
      }
      {
        action = "integration.use";
        resource = "opencode";
        effect = "deny";
      }
    ];

    # Full auto mode: no permission prompts. Edits, shell, webfetch,
    # websearch and external directories all run unprompted, with the
    # host user's full filesystem, process and network authority. The
    # local-only provider policies above still apply.
    permissions = [
      {
        action = "*";
        resource = "*";
        effect = "allow";
      }
    ];
  };
in
{
  home.packages = [
    opencode
  ];

  # No Install.WantedBy: the opencode wrapper starts and stops this on
  # demand, so it holds nearly all of the VRAM only while opencode runs
  # (and unloads after 15 idle minutes if it is left running somehow).
  systemd.user.services.llama-server = {
    Unit.Description = "llama.cpp server (Muse Glimmer 1.5 30B)";
    Service = {
      ExecStart = lib.escapeShellArgs [
        "${llama-cpp}/bin/llama-server"
        "--offline"
        "--host"
        "127.0.0.1"
        "--port"
        port
        # The default lets any website open in the browser read responses
        "--cors-origins"
        "localhost"
        "--alias"
        "glimmer"
        "--model"
        "${models}/Muse-Glimmer-1.5-30B-UD-Q3_K_XL.gguf"
        "--gpu-layers"
        99
        # Drafter for speculative decoding, ~1.6x generation speed. The default of 3
        # draft tokens is about the fastest here, 7 and 15 are slower
        "--spec-type"
        "draft-dflash2"
        "--spec-draft-model"
        "${models}/dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf"
        "--spec-draft-ngl"
        99
        # Vision, on the CPU since the VRAM is full: ~35 s per screenshot
        "--mmproj"
        "${models}/mmproj-Muse-Glimmer-1.5-30B-Q4_K_M.gguf"
        "--no-mmproj-offload"
        # Tuned to fit 16 GB: the q5_0 cache and small batches are what make
        # this context size fit next to the drafter
        "--fit"
        "off"
        "--ctx-size"
        contextSize
        "--parallel"
        1
        "--flash-attn"
        "on"
        "--cache-type-k"
        "q5_0"
        "--cache-type-v"
        "q5_0"
        "--batch-size"
        1024
        "--ubatch-size"
        256
        # Sampling recommended by Meta
        "--temp"
        "1.0"
        "--top-p"
        "0.95"
        "--top-k"
        64
        "--jinja"
        "--reasoning-effort"
        "high"
        # Unload after 15 idle minutes, reload on the next request
        "--sleep-idle-seconds"
        900
      ];
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  xdg.configFile."opencode/opencode.json".text = builtins.toJSON opencodeConfig;
}
