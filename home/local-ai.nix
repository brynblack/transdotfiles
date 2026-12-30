# Local coding agent: OpenCode talking to llama.cpp on this machine only.
#
#   systemctl --user start llama-server   # load the model (~15 GB of VRAM)
#   opencode                              # in a Git project: isolated, no prompts
#   opencode-host                         # not isolated: asks first, full network
#   systemctl --user stop llama-server    # free the VRAM, e.g. before gaming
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
  contextSize = 65536;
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

  # Set in a wrapper since UWSM doesn't source home-manager's session variables.
  opencode = pkgs.symlinkJoin {
    name = "opencode-local";
    paths = [ pkgs.opencode ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/opencode \
        --set OPENCODE_DISABLE_MODELS_FETCH 1 \
        --set OPENCODE_DISABLE_FREE_MODELS 1 \
        --set OPENCODE_DISABLE_AUTOUPDATE 1
    '';
  };

  # The unsandboxed version, under its own name so that plain `opencode` is the
  # sandbox. Also needed for `service`, `auth` and other management commands.
  opencode-host = pkgs.writeShellScriptBin "opencode-host" ''
    exec ${opencode}/bin/opencode "$@"
  '';

  # The only internet host the sandbox can reach, used by OpenCode's TinyFish search
  searchHost = "agent.tinyfish.ai";
  # Minimal HTTPS proxy, run outside the sandbox for each connection. The
  # destination is fixed, whatever the client asks for.
  searchProxy = pkgs.writeShellScript "opencode-search-proxy" ''
    read -r method target _
    while IFS= read -r line && [ -n "''${line%$'\r'}" ]; do :; done
    if [ "$method $target" != "CONNECT ${searchHost}:443" ]; then
      printf 'HTTP/1.1 403 Forbidden\r\n\r\n'
      exit
    fi
    printf 'HTTP/1.1 200 Connection established\r\n\r\n'
    exec ${pkgs.socat}/bin/socat - TCP:${searchHost}:443
  '';

  # OpenCode without permission prompts, boxed in with bubblewrap. It can write to
  # the current Git project and its own state, and reach the llama-server port and
  # the search host. There is no other network, and no access to the rest of $HOME,
  # the Nix daemon, D-Bus or Wayland.
  opencode-sandbox = pkgs.writeShellApplication {
    name = "opencode";
    runtimeInputs = with pkgs; [
      bubblewrap
      coreutils
      git
      socat
    ];
    text = ''
      die() { echo "opencode: $*" >&2; exit 1; }

      project=$(git rev-parse --show-toplevel 2>/dev/null) \
        || die "not in a Git repository, run 'git init' and commit first, or use opencode-host"
      project=$(realpath "$project")
      home=$(realpath "$HOME")
      [ -d "$project/.git" ] || die "Git worktrees and submodules are not supported, use opencode-host"
      case "$home/" in "$project"/*) die "refusing to expose the home directory" ;; esac

      state="''${XDG_DATA_HOME:-$HOME/.local/share}/opencode-sandbox"
      # Theme and other interface settings, starting from the unsandboxed ones. Kept
      # separate so that the agent cannot change what opencode-host loads.
      config="''${XDG_CONFIG_HOME:-$HOME/.config}"
      settings="$config/opencode-sandbox"
      mkdir -p "$state" "$settings"
      if [ ! -e "$settings/cli.json" ] && [ -e "$config/opencode/cli.json" ]; then
        cp "$config/opencode/cli.json" "$settings/cli.json"
      fi

      # The sandbox has no network of its own, so carry these two over sockets
      run=$(mktemp -d)
      socat "UNIX-LISTEN:$run/llama.sock,fork" TCP:127.0.0.1:${toString port} 2>/dev/null &
      bridges=($!)
      socat "UNIX-LISTEN:$run/search.sock,fork" EXEC:${searchProxy} 2>/dev/null &
      bridges+=($!)
      trap 'kill "''${bridges[@]}" 2>/dev/null || true; rm -rf "$run"' EXIT
      while [ ! -S "$run/llama.sock" ] || [ ! -S "$run/search.sock" ]; do
        kill -0 "''${bridges[@]}" 2>/dev/null || die "could not start the network bridges"
        sleep 0.05
      done

      # Files that programs outside the sandbox may execute or trust. Existing ones
      # are read-only, new ones are reported afterwards.
      trusted=(.opencode opencode.json opencode.jsonc .envrc .claude .mcp.json .vscode)
      protect=(--ro-bind "$project/.git" "$project/.git")
      absent=()
      for f in "''${trusted[@]}"; do
        if [ -L "$project/$f" ]; then
          die "$f is a symlink, which cannot be protected"
        elif [ -e "$project/$f" ]; then
          protect+=(--ro-bind "$project/$f" "$project/$f")
        else
          absent+=("$f")
        fi
      done

      status=0
      # shellcheck disable=SC2016
      bwrap \
        --unshare-all --die-with-parent --clearenv \
        --cap-drop ALL \
        --proc /proc --dev /dev --tmpfs /tmp \
        --ro-bind /nix/store /nix/store \
        --ro-bind /run/current-system /run/current-system \
        --ro-bind /bin /bin --ro-bind /usr/bin /usr/bin \
        --ro-bind /etc/static /etc/static \
        --ro-bind /etc/profiles /etc/profiles \
        --ro-bind /etc/passwd /etc/passwd --ro-bind /etc/group /etc/group \
        --tmpfs "$home" \
        --bind "$state" "$home/.local/share/opencode" \
        --bind "$settings" "$home/.config/opencode" \
        --ro-bind ${sandboxConfig} "$home/.config/opencode/opencode.json" \
        --bind "$project" "$project" "''${protect[@]}" \
        --ro-bind "$run" /run/bridge \
        --setenv HOME "$home" --setenv USER "$(id -un)" \
        --setenv PATH "$PATH" --setenv SHELL ${pkgs.bashInteractive}/bin/bash \
        --setenv TERM "''${TERM:-xterm-256color}" \
        --setenv COLORTERM "''${COLORTERM:-truecolor}" \
        --setenv LANG "''${LANG:-C.UTF-8}" \
        --setenv LOCALE_ARCHIVE "''${LOCALE_ARCHIVE:-}" \
        --setenv GIT_OPTIONAL_LOCKS 0 \
        --setenv HTTPS_PROXY http://127.0.0.1:3128 \
        --chdir "$project" \
        ${pkgs.bash}/bin/bash -c '
          ${pkgs.socat}/bin/socat TCP-LISTEN:${toString port},bind=127.0.0.1,fork,reuseaddr \
            UNIX-CONNECT:/run/bridge/llama.sock 2>/dev/null &
          ${pkgs.socat}/bin/socat TCP-LISTEN:3128,bind=127.0.0.1,fork,reuseaddr \
            UNIX-CONNECT:/run/bridge/search.sock 2>/dev/null &
          "$@"
        ' sandbox "''${OPENCODE_SANDBOX_EXEC:-${opencode}/bin/opencode}" "$@" || status=$?

      for f in "''${absent[@]}"; do
        if [ -e "$project/$f" ] || [ -L "$project/$f" ]; then
          echo "opencode: WARNING: $f was created, check it before using this project" >&2
        fi
      done
      exit "$status"
    '';
  };

  opencodeConfig = {
    "$schema" = "https://opencode.ai/config.json";
    model = "local/glimmer";
    update = "disable";
    share = "disabled";
    # Works without an API key. Queries leave this machine, so each one asks below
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
          output = 16384;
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

    # Without these, edits and commands run unprompted. Last match wins.
    permissions =
      map
        (action: {
          inherit action;
          resource = "*";
          effect = "ask";
        })
        [
          "edit"
          "shell"
          "webfetch"
          "websearch"
          "external_directory"
        ];
  };

  # The sandbox is the protection there, so nothing asks. webfetch has no network
  # to use, search does.
  sandboxConfig = pkgs.writeText "opencode-sandbox.json" (
    builtins.toJSON (
      opencodeConfig
      // {
        permissions = [
          {
            action = "*";
            resource = "*";
            effect = "allow";
          }
          {
            action = "webfetch";
            resource = "*";
            effect = "deny";
          }
        ];
      }
    )
  );
in
{
  home.packages = [
    opencode-host
    opencode-sandbox
  ];

  # Started by hand: it takes nearly all of the VRAM.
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
        # Tuned to fit 16 GB: the q8_0 cache and small batches are what make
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
        "q8_0"
        "--cache-type-v"
        "q8_0"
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
