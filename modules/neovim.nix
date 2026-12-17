{
  config,
  lib,
  pkgs-upcoming,
  ...
}: let
  optionals = lib.optionals;
  fullNeovim = pkgs-upcoming.neovim.override {
    # See https://github.com/NixOS/nixpkgs/blob/a0dfb2256cd7d89ce14c214017e6107c866469d4/pkgs/applications/editors/neovim/wrapper.nix

    withPython3 = true;
    withNodeJs = true;
    withRuby = true;

    vimAlias = true;
    viAlias = true;

    plugins = with pkgs-upcoming.vimPlugins; [
      nvim-treesitter.withAllGrammars
      nvim-treesitter-context
      nvim-treesitter-textobjects
    ];

    configure = {
      customRC = pkgs-upcoming.callPackage ../packages/neovim {};
    };
  };
in {
  config = {
    environment.systemPackages =
      if config.my.enableFullNeovim
      then
        [fullNeovim]
        ++ (with pkgs-upcoming; [
          luajit
          luajitPackages.luarocks
          stylua
        ])
        ++ (optionals (!config.my.enableLangTsJs) (with pkgs-upcoming; [deno]))
        ++ (optionals (!config.my.enableLangRust) (with pkgs-upcoming; [cargo]))
        ++ (optionals (!config.my.enableLangGo) (with pkgs-upcoming; [go]))
        ++ (optionals (!config.my.enableLangPhp) (
          with pkgs-upcoming; [
            php85
            php85Packages.composer
          ]
        ))
        ++ (optionals (!config.my.enableLangPython) (
          with pkgs-upcoming; [
            python314
            python314Packages.pip
          ]
        ))
        ++ (optionals (!config.my.enableLangC) (
          with pkgs-upcoming; [
            gcc
            gnumake
          ]
        ))
      else [pkgs-upcoming.neovim];
  };
}
