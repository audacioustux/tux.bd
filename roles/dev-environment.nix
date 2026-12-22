# Both a work account on the host and a developer in a VM need these tools.
# Login, sudo, Nix trust and container access belong to the individual roles.
pkgs: {
  programs = {
    zsh.enable = true;
    direnv.enable = true;
    nix-ld.enable = true; # Linux loader for binaries downloaded by mise and rustup
  };

  environment = {
    localBinInPath = true; # ~/.local/bin even over non-interactive SSH
    # On NixOS mise otherwise builds every tool from source.
    etc."mise/config.toml".text = ''
      [settings]
      all_compile = false
    '';
  };

  # bubblewrap: Claude Code's command sandbox. gh: git's credential helper.
  # cloudflared: SSH to machines behind Access. perf: hardware counters.
  packages = with pkgs; [ bubblewrap cloudflared curl gh git mise perf rsync ];
}
