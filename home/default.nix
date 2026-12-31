{
  config,
  pkgs,
  ...
}:

{
  imports = [
    ./bat.nix
    ./git.nix
    ./gpg.nix
    ./hyprland
    ./kitty.nix
    ./local-ai.nix
    ./mangohud.nix
    ./nixvim
    ./noctalia
    ./stellaris.nix
    ./tmux.nix
    ./zsh.nix
  ];

  home = {
    stateVersion = "27.05";
    preferXdgDirectories = true;
    pointerCursor = {
      enable = true;
      package = pkgs.capitaine-cursors;
      name = "capitaine-cursors";
      size = 24;
      # Still linked into $XDG_DATA_HOME/icons, which libXcursor searches by
      # default, so the ~/.icons copy is redundant.
      dotIcons.enable = false;
    };
  };

  xdg.userDirs = {
    enable = true;
    createDirectories = true;
  };
}
