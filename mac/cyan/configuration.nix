{
  pkgs,
  pkgs-current-stable,
  pkgs-upcoming,
  config,
  inputs,
  ...
}: let
  inherit (pkgs) lib;

  # Full launchd labels whose jobs support Mac features not used here.
  # Domain is derived from the plist location at run time:
  #   /System/Library/LaunchDaemons or /Library/LaunchDaemons -> system/<label>
  #   /System/Library/LaunchAgents  or /Library/LaunchAgents  -> gui/<uid>/<label>
  # A label in the wrong domain is silently ignored by launchctl, so never hardcode it.
  appleJobLabels = [
    # Telemetry / analytics
    "com.apple.analyticsd"
    "com.apple.diagnostics_agent"
    "com.apple.diagnosticextensionsd"
    "com.apple.inputanalyticsd"
    "com.apple.feedbackd"
    "com.apple.spindump_agent"
    "com.apple.spindump"
    "com.apple.tailspind"
    "com.apple.geoanalyticsd"
    "com.apple.ap.adprivacyd"
    "com.apple.SubmitDiagInfo"
    "com.apple.DiagnosticsReporter"
    "com.apple.diagnosticspushd"
    "com.apple.analyticsagent"
    "com.apple.osanalytics.osanalyticshelper"
    "com.apple.audioanalyticsd"
    "com.apple.wifianalyticsd"
    "com.apple.ecosystemagent"
    "com.apple.ecosystemanalyticsd"

    # Apple Intelligence / ML model services (still load even with optIn=off)
    "com.apple.generativeexperiencesd"
    "com.apple.intelligenceplatformd"
    "com.apple.intelligencetasksd"
    "com.apple.intelligenceflowd"
    "com.apple.intelligencecontextd"
    "com.apple.mlhostd"
    "com.apple.ModelCatalogAgent"
    "com.apple.modelcatalogd"
    "com.apple.modelmanagerd"
    "com.apple.callintelligenced"

    # Spotlight (never used). mds is the indexer; mdutil -a -i off is already
    # set on this machine and is the supported lever for indexing. The rest are
    # the Spotlight app + CoreSpotlight API agents.
    # LaunchDaemons:
    "com.apple.metadata.mds"
    "com.apple.metadata.mds.index"
    "com.apple.metadata.mds.index.readonly"
    "com.apple.metadata.mds.scan"
    "com.apple.metadata.mds.spindump"
    # LaunchAgents:
    "com.apple.Spotlight"
    "com.apple.corespotlightd"
    "com.apple.corespotlightservice"
    "com.apple.managedcorespotlightd"
    "com.apple.spotlightknowledged"
    "com.apple.spotlightknowledged.importer"
    "com.apple.spotlightknowledged.updater"

    # ── Optional: features you never use ────────────────────────────────
    # Uncomment the labels for features you do not use. These were verified
    # to exist as plists on cyan (2026-12-25).

    # Siri
    # "com.apple.Siri.agent"
    # "com.apple.siriactionsd"
    # "com.apple.siriknowledged"
    # "com.apple.siriinferenced"
    # "com.apple.sirittsd"
    # "com.apple.SiriTTSTrainingAgent"

    # Continuity / AirDrop
    # "com.apple.rapportd"
    # "com.apple.sharingd"

    # Photos analysis / iCloud Photos
    # "com.apple.photolibraryd"
    # "com.apple.cloudphotod"
    # "com.apple.photoanalysisd"

    # iCloud / CloudKit (risky: affects iCloud Drive and app sync)
    # "com.apple.cloudd"
    # "com.apple.bird"

    # Biome event store (feeds Siri suggestions / Intelligence)
    # "com.apple.biomed"
    # "com.apple.BiomeAgent"

    # Family Sharing
    # "com.apple.FamilyControlsAgent"
    # "com.apple.familycircled"
  ];

  # Spotlight/CoreSpotlight processes that spin CPU and relaunch on XPC demand
  # from clients (observed 2026-12-25: corespotlightd exceeds the memory high
  # watermark, ReportCrash kills it, a client's xpc event respawns it, repeat;
  # 70-80% CPU per spawn). SIGSTOP freezes them at 0% CPU and launchd still
  # sees the job as running, so there is no respawn storm. `kill -CONT <pid>`
  # reverts.
  spotlightFreezeLabels = [
    "com.apple.corespotlightd"
    "com.apple.Spotlight"
  ];

  # The 5-minute watchdog kills everything else; the frozen two are excluded so
  # it does not kill them and trigger a fresh spawn.
  watchdogJobLabels =
    builtins.filter (
      l: !(builtins.elem l spotlightFreezeLabels)
    )
    appleJobLabels;

  # Workers spawned by the metadata jobs; not launchd labels, so they have no
  # disable override and must be killed by process name. mdbulkimport is the
  # one that survived every kill cycle.
  appleJobHelpers = [
    "mdbulkimport"
    "mdworker"
    "mdworker_shared"
  ];

  # Shell shared by the switch-time activation script, the boot-time
  # disable-apple-jobs daemon (disable = true) and the periodic
  # kill-apple-jobs watchdog (disable = false).
  #
  # Facts this works around, measured on cyan 2026-12-25 (macOS 26):
  #  - launchctl disable writes overrides to /var/db/com.apple.xpc.launchd/,
  #    but macOS drops them at boot (28/29 gone after a reboot).
  #  - launchctl kill is refused ("Not privileged to signal service") even
  #    for the job's owner, and bootout fails while SIP is engaged.
  #  - disable does not unload a job already loaded in the session; clients
  #    still relaunch it on demand ("reason = xpc event" / "ipc (mach)").
  # Hence: re-disable + kill at boot, then a periodic kill watchdog.
  appleJobs = {
    disable,
    labels ? appleJobLabels,
  }: ''
    uid="$(/usr/bin/id -u '${config.system.primaryUser}')"
    apple_job_targets=""

    apple_job_target() {
      label="$1"
      if [ -e "/System/Library/LaunchDaemons/$label.plist" ] || [ -e "/Library/LaunchDaemons/$label.plist" ]; then
        echo "system/$label"
      elif [ -e "/System/Library/LaunchAgents/$label.plist" ] || [ -e "/Library/LaunchAgents/$label.plist" ]; then
        echo "gui/$uid/$label"
      fi
    }

    apple_job_pid() {
      # `|| true`: launchctl print exits 113 for a known-but-not-loaded job, and
      # activate runs with `set -e -o pipefail`; without this the whole
      # activation aborts silently on the first unloaded target.
      /bin/launchctl print "$1" 2>/dev/null \
        | /usr/bin/sed -n 's/^[[:space:]]*pid = \([0-9][0-9]*\).*/\1/p' \
        | /usr/bin/head -1 \
        || true
    }

    ${lib.optionalString disable ''
      disable_apple_job() {
        label="$1"
        target="$(apple_job_target "$label")"
        if [ -z "$target" ]; then
          echo "apple-jobs: $label: no plist found, skipped" >&2
          return 1
        fi
        apple_job_targets="$apple_job_targets $target"
        domain="''${target%/*}"

        if /bin/launchctl print-disabled "$domain" 2>/dev/null \
            | /usr/bin/grep -qF "\"$label\" => disabled"; then
          return 0   # already disabled: still killed below if running
        fi

        case "$domain" in
          gui/*)
            /bin/launchctl asuser "$uid" /bin/launchctl disable "$target" 2>/dev/null \
              || /bin/launchctl disable "$target" 2>/dev/null
            ;;
          *)
            /bin/launchctl disable "$target" 2>/dev/null
            ;;
        esac || { echo "apple-jobs: $label: disable failed ($target)" >&2; return 1; }

        echo "apple-jobs: disabled $target"
      }

      ${lib.concatMapStringsSep "\n" (l: "disable_apple_job ${l} || true") labels}
    ''}

    # Watchdog (disable = false) kills every label regardless of disabled
    # state: macOS drops the disable overrides at boot.
    if [ -z "$apple_job_targets" ]; then
      for label in ${lib.concatStringsSep " " labels}; do
        target="$(apple_job_target "$label")"
        if [ -n "$target" ]; then
          apple_job_targets="$apple_job_targets $target"
        fi
      done
    fi

    killed=""
    for target in $apple_job_targets; do
      pid="$(apple_job_pid "$target")"
      if [ -n "$pid" ]; then
        /bin/kill -TERM "$pid" 2>/dev/null || true
        killed="$killed $target:$pid"
      fi
    done

    # Helpers are not launchd labels; kill by process name.
    for name in ${lib.concatStringsSep " " appleJobHelpers}; do
      for pid in $(/usr/bin/pgrep -x "$name" 2>/dev/null || true); do
        /bin/kill -TERM "$pid" 2>/dev/null || true
        killed="$killed $name:$pid"
      done
    done

    if [ -n "$killed" ]; then
      /bin/sleep 1
      for pair in $killed; do
        pid="''${pair##*:}"
        if /bin/ps -p "$pid" >/dev/null 2>&1; then
          /bin/kill -KILL "$pid" 2>/dev/null || true
        fi
      done
      /bin/sleep 1
      stopped=""
      for pair in $killed; do
        pid="''${pair##*:}"
        if ! /bin/ps -p "$pid" >/dev/null 2>&1; then
          stopped="$stopped $pair"
        fi
      done
      if [ -n "$stopped" ]; then
        echo "apple-jobs: stopped$stopped"
      fi
    fi

    ${lib.optionalString disable ''
      # Report still-running jobs so a disable that did not stick is visible.
      # Expect some: already-loaded jobs relaunch on demand.
      for t in $apple_job_targets; do
        if /bin/launchctl print "$t" 2>/dev/null | /usr/bin/grep -q 'state = running'; then
          echo "apple-jobs: WARNING still running: $t" >&2
        fi
      done
    ''}
  '';

  # Fast watchdog for the two CPU hogs: freeze instead of kill (see above).
  freezeSpotlight = ''
    uid="$(/usr/bin/id -u '${config.system.primaryUser}')"
    for label in ${lib.concatStringsSep " " spotlightFreezeLabels}; do
      target="gui/$uid/$label"
      pid="$(/bin/launchctl print "$target" 2>/dev/null \
        | /usr/bin/sed -n 's/^[[:space:]]*pid = \([0-9][0-9]*\).*/\1/p' \
        | /usr/bin/head -1 \
        || true)"
      if [ -n "$pid" ]; then
        stat="$(/bin/ps -o stat= -p "$pid" 2>/dev/null | /usr/bin/tr -d ' ' || true)"
        case "$stat" in
          T*) ;; # already stopped
          *)
            /bin/kill -STOP "$pid" 2>/dev/null \
              && echo "apple-jobs: froze $target:$pid"
            ;;
        esac
      fi
    done
  '';
in {
  imports = [
    ../../modules/overall-options.nix
    ../../modules/interactive-cli.nix
    ../../modules/locale.nix
    ../../modules/neovim.nix
    ../../modules/optional-packages-without-config.nix
  ];

  config = {
    my.user.name = "norman";

    my.enableInteractiveCli = true;
    my.enableFullNeovim = true;

    my.enableMultiLangTools = true;
    my.enableLangTsJs = true;
    my.enableLangGo = true;
    my.enableLangRust = true;
    my.enableLangPython = true;
    my.enableLangBash = true;
    my.enableLangRuby = true;
    my.enableLangCss = true;
    my.enableLangPhp = true;
    my.enableLangLua = true;
    my.enableLangNix = true;
    my.enableLangGleam = true;
    my.enableLangErlang = true;
    my.enableLangTypst = true;
    my.enableMarkdownCliTools = true;
    my.enableMarkdownGuiTools = true;
    my.enablePkmTools = true;
    my.enableConfigLangsTools = true;

    my.enableDocker = true;
    my.enableKubernetes = false;
    my.enableSqlDbTools = true;
    my.enableMysqlMariaDbTools = true;
    my.enableNetworkingTools = true;
    my.enableFileSyncTools = true;
    my.enableBackupTools = true;
    my.enablePdfTools = true;
    my.enableWindowsTools = true;
    my.enableLogTools = true;
    my.enableSecretsTools = true;
    my.enableJujutsu = true;
    my.enableGitTools = true;
    my.enableGitHookTools = true;
    my.enableDiagramTools = true;
    my.enableAudioVideoTools = true;
    my.enableImageTools = true;
    my.enableColorTools = true;
    my.enableScreenSharingTools = false;
    my.enableFonts = true;
    my.enableJapaneseFonts = true;

    environment.systemPackages =
      [
      ]
      ++ (with pkgs-upcoming; [
        tailscale
        keepassxc
        gh # Log into this one manually

        # Packages I'm only installing on this computer for now
        terminal-notifier
        hk
        atuin
        sqlite
        himalaya
        mdwatch

        # crystal
        jre25_minimal

        # adoc
        asciidoctor-with-extensions
        kramdown-asciidoc

        # TeX Live Medium + extra CJK/XeTeX packages
        (texliveMedium.withPackages (
          ps:
            with ps; [
              xecjk
              fontspec
            ]
        ))
        ansible
        fswatch

        git-credential-oauth
        sesh

        # ────────────────────────────────────────────────────────────────────────
        # TODO: Replace many (all?) with https://github.com/berberman/nvfetcher
        # Examples of other people also using nvfetcher:
        # - https://github.com/search?q=path%3A_sources%2Fgenerated.nix&type=code
        # - https://github.com/search?q=path%3AREADME.md+nvfetcher&type=code
        # ────────────────────────────────────────────────────────────────────────

        # ── keepers ──

        (callPackage ../../packages/agent-browser {})

        # MCP relay that lets an agent drive the real browser through the
        # browse extension. Binary only: `browse install` would fork a
        # self-updating copy into ~/.local/bin, so pi's entry is wired by
        # chezmoi instead (see packages/browse/default.nix).
        (callPackage ../../packages/browse {})

        (callPackage ../../packages/lean-ctx {})
        (callPackage ../../packages/tpluck {})
        (callPackage ../../packages/duvis {})
        (callPackage ../../packages/git-surgeon {})
        (callPackage ../../packages/aven {})
        (callPackage ../../packages/opencode {})

        # Spec-driven development workflow for AI coding agents (openspec
        # 2.4.1). Standalone upstream binary: the llm-agents package below is
        # 1.6.0 and the former nixpkgs-unstable-2611 pin carried 1.16.0.
        (callPackage ../../packages/openspec {})
        # swival is a uv-locked virtualenv (uv2nix), not a plain buildPythonApplication:
        # see packages/swival/default.nix. The flake inputs are passed in because
        # callPackage here only carries nixpkgs attrs.
        (callPackage ../../packages/swival {
          inherit (inputs) uv2nix pyproject-nix pyproject-build-systems;
        })

        # ── low interest ──

        # Multi-format document parser (PDF, DOCX, XLSX, HTML, images,
        # audio). Removed entirely: pulled ~2.0 GB exclusive (torch,
        # torchvision, gfortran, scipy, onnxruntime) for a CLI rarely used.

        # ────────────────────────────────────────────────────────────────────────
        # Packages I've used before but don't need now
        # ────────────────────────────────────────────────────────────────────────

        # infisical
        # direnv
        # dolt
        # tuios
        # zola
        # repomix
        # sqlite-web
        # jcode
        # git-ai
        # arxiv-cli
        # impeccable

        # ────────────────────────────────────────────────────────────────────────
        # Example packages and overlaid packages
        # ────────────────────────────────────────────────────────────────────────

        hello-wrapped # from overlays/hello-wrapped-config — hello with default --greeting flag
        figlet-patched # from overlays/figlet-patched — figlet defaulting to smslant font
        (callPackage ../../packages/cowsay {}) # from packages/cowsay — cowsay pinned to v3.8.4
      ])
      ++ (with inputs.nix-casks.packages.${pkgs.stdenv.hostPlatform.system}; [
        flux
        keka
        key-codes
        mp3gain-express
        neovide

        ### Some of these are gigantic and slow down system rebuild, so I'm purposely just installing them imperatively, outside of Nix
        # anki
        # brave-browser
        # cursor
        # discord
        # docker
        # firefox_nightly
        # inkscape
        # iptvnator
        # libreoffice
        # notion-calendar
        # orion
        # rustrover
        # slack
        # superwhisper
        # tor-browser
        # tunnelblick
        # visual-studio-code_insiders
        # vlc
        # zed
      ])
      ++ (with inputs.herdr.packages.${pkgs.stdenv.hostPlatform.system}; [
        herdr
      ])
      ++ (with inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}; [
        # AI Coding Agents
        # jules

        # Workflow & Project Management
        # beads-rust
        # beads-viewer
        # cc-sdd # Large
        # spec-kit # Large
        # workmux

        # Others
        # tuicr
        # rtk
        # ck
        # gno
        # qmd
        # showboat
      ]);

    system.defaults.dock.persistent-apps = [
      # Terminals
      "/Applications/Ghostty.app"
      # "/Applications/kitty.app"
      # "/Applications/WezTerm.app"

      # Browsers
      "/Applications/Vivaldi.app"
      "/Applications/Zen.app"

      # Notes
      "/Applications/Notion.app"
      "/Applications/Obsidian.app"

      # Others
      "/Applications/MacParakeet.app"
      "/Applications/Draftmux.app"
      "/System/Applications/Calendar.app"
      "/Applications/Nix Apps/KeePassXC.app"
      "/Applications/LINE.app"
      "/Applications/Spark.app"
      "/Applications/Discord.app"
      "/Applications/OptiCull.app"
      "/Applications/darktable.app"
      "/Applications/QuickShade.app"
      "/System/Applications/System Settings.app"

      # "/Applications/FileZilla.app"
      # "/Applications/Insta360 Studio.app"
    ];

    system.defaults.dock.persistent-others = [
      "/Users/norman/code/CurrentlyReading-general"
      "/Users/norman/code/CurrentlyReading-japanese"
    ];

    system.stateVersion = 4;

    nix = {
      # 2.36.1 lives on the nixos-unstable pin; nixpkgs-2611 (nixos-26.11) has 2.36.0.
      package = pkgs-upcoming.nixVersions.nix_2_36;
      settings = {
        max-jobs = 10; # Apple M1 Pro has 10 CPU cores (8 performance + 2 efficiency)
      };
      extraOptions = ''
        experimental-features = nix-command flakes
        keep-outputs = false
        keep-derivations = true
        keep-failed = false
        keep-going = true
        auto-optimise-store = false
      '';
      gc = {
        automatic = true;
        options = "--delete-older-than 30d";
      };
      optimise = {
        automatic = true;
      };
    };

    nixpkgs = {
      config = {
        allowUnfree = true;
      };
    };

    networking = {
      knownNetworkServices = [
        "Wi-Fi"
        "Thunderbolt Bridge"
      ];
      dns = [
        "1.1.1.1"
        "1.0.0.1"
        "2606:4700:4700::1111"
        "2606:4700:4700::1001"
      ];
    };

    environment = {
      variables = {
        EDITOR = "nvim";
        GIT_EDITOR = "nvim";
      };
      shells = [pkgs-upcoming.fish];
    };

    programs = {
      fish = {
        enable = true;
        # Use the unstable pin so fish does not drag a second Python (3.13)
        # into the closure; 2605's fish is built against python313Packages.
        package = pkgs-upcoming.fish;
      };

      # Also see:
      # https://github.com/nix-darwin/nix-darwin/blob/master/modules/programs/tmux.nix
      # https://github.com/ScopeCreep-zip/kalilix/blob/e526cd72ef2686143ae83460d380aa04dacede34/modules/programs/tmux/config.nix
      tmux = {
        enable = true;
        extraConfig = ''
          # Load user config
          if-shell '[ -f ~/.config/tmux/tmux.conf ]' 'source-file ~/.config/tmux/tmux.conf'
        '';
      };
    };

    services = {
      nix-daemon = {
        logFile = "/var/log/nix-daemon.log";
      };
    };

    system = {
      defaults = {
        loginwindow.GuestEnabled = false;

        CustomUserPreferences = {
          "com.apple.finder" = {
            AppleShowAllExtensions = true;
            DisableAllAnimations = true;
            FXDefaultSearchScope = "SCcf"; # When searching, search the current folder by default
            FXEnableExtensionChangeWarning = false;
            NewWindowTargetPath = "file:///Users/${config.my.user.name}/Downloads/";
            ShowExternalHardDrivesOnDesktop = false;
            ShowHardDrivesOnDesktop = false;
            ShowMountedServersOnDesktop = false;
            ShowRecentTags = false;
            ShowRemovableMediaOnDesktop = false;
            ShowStatusBar = true;
            ShowPathbar = false;
            ShowTabView = false;
            WarnOnEmptyTrash = false;
            _FXSortFoldersFirst = true;
          };
          "com.apple.desktopservices" = {
            # Avoid creating .DS_Store files on network or USB volumes
            DSDontWriteNetworkStores = true;
            DSDontWriteUSBStores = true;
          };
          "com.apple.CloudSubscriptionFeatures.optIn" = {
            "545129924" = false;
            "8187947588" = false;
          };
          "com.apple.AdLib".allowApplePersonalizedAdvertising = false;
          "com.apple.assistant.support"."Assistant Enabled" = false;
          "com.apple.Siri".StatusMenuVisible = false;
          "com.apple.Siri".VoiceTriggerUserEnabled = false;
          "com.apple.suggestions".AppCanBeSuggested = false;
          "com.apple.suggestions".CloudKitSyncDisabled = true;
          "com.apple.suggestions".ContactsDisabled = true;
          "com.apple.suggestions".EventsDisabled = true;
          "com.apple.suggestions".IntentsDisabled = true;
          "com.apple.suggestions".LocationsDisabled = true;
          "com.apple.suggestions".SiriDisabledOnLockscreen = true;
          "com.apple.suggestions".UniversalLinksDisabled = true;
          "com.apple.TimeMachine".DoNotOfferNewDisksForBackup = true;
          "com.apple.ImageCapture".disableHotPlug = true;
          "com.apple.CrashReporter".DialogType = "none";
        };

        NSGlobalDomain = {
          "com.apple.mouse.tapBehavior" = 1;
          "com.apple.sound.beep.feedback" = 0;
          "com.apple.sound.beep.volume" = 0.000;
          AppleFontSmoothing = 1;
          AppleInterfaceStyle = "Dark";
          AppleMeasurementUnits = "Centimeters";
          AppleMetricUnits = 1;
          ApplePressAndHoldEnabled = false;
          AppleShowAllExtensions = true;
          AppleShowAllFiles = true;
          AppleShowScrollBars = "Automatic";
          AppleTemperatureUnit = "Celsius";
          AppleWindowTabbingMode = "always";

          # You can use https://mac-key-repeat.zaymon.dev to preview these settings without a restart
          InitialKeyRepeat = 8;
          KeyRepeat = 2;
        };

        dock = {
          appswitcher-all-displays = true;
          autohide = true;
          autohide-delay = 0.0;
          autohide-time-modifier = 0.5;
          expose-animation-duration = 0.1;
          launchanim = false;
          mineffect = null;
          minimize-to-application = true;
          mouse-over-hilite-stack = false;
          mru-spaces = false;
          orientation = "right";
          show-process-indicators = true;
          show-recents = false;
          static-only = false;
          tilesize = 48;
        };

        finder = {
          AppleShowAllExtensions = true;
          AppleShowAllFiles = true;
          CreateDesktop = false;
          FXEnableExtensionChangeWarning = true;
          _FXShowPosixPathInTitle = true;
        };

        spaces = {
          spans-displays = false;
        };

        WindowManager = {
          EnableStandardClickToShowDesktop = false;
          EnableTiledWindowMargins = true;
          EnableTopTilingByEdgeDrag = true;
          EnableTilingOptionAccelerator = true;
          GloballyEnabled = false;
          StandardHideDesktopIcons = true;
          StandardHideWidgets = true;
        };
      };

      activationScripts = {
        # Apply macOS user defaults that cannot be set via nix-darwin's defaults module,
        # plus the Apple background-job disables (appleJobs above).
        #
        # Key must be one of the names nix-darwin hardcodes into the activate script
        # (preActivation / extraActivation / postActivation / ...). An arbitrary name
        # like `setAppleDefaults` is silently ignored — nix-darwin only interpolates
        # specific fixed names into `activate` (nix-darwin issue #663). extraActivation
        # is the documented hook for custom scripts and runs as root on every switch.
        extraActivation.text = ''
          # Disable creation of .DS_Store files on network volumes (SMB, NFS, etc.)
          defaults write com.apple.desktopservices DSDontWriteNetworkStores -bool true

          # Suppress the "Are you sure you want to empty the Trash?" warning dialog
          defaults write com.apple.finder WarnOnEmptyTrash -bool false

          # Require password immediately (0s delay) after waking from sleep/screensaver
          defaults write com.apple.screensaver askForPassword -int 1
          defaults write com.apple.screensaver askForPasswordDelay -int 0

          # Register Neovide as the default handler for plain text files (public.plain-tex)
          defaults write com.apple.LaunchServices/com.apple.launchservices.secure LSHandlers -array-add '{LSHandlerContentType=public.plain-text;LSHandlerRoleAll=com.neovide.neovide;}'

          ${appleJobs {disable = true;}}
        '';
      };

      primaryUser = config.my.user.name;
    };

    launchd.daemons.my-pmset-settings = {
      script = ''
        # Low Power Mode (throttles CPU, network keepalives, background processes): 0 = disabled, 1 = enabled
        /usr/bin/pmset -c lowpowermode 0

        # Wake on Ethernet magic packet: 0 = disabled, 1 = enabled
        # Allows the machine to be woken remotely over the network
        /usr/bin/pmset -c womp 1

        # System sleep timer: value in minutes, or 0 to disable sleep entirely
        # Set to 0 so the machine never sleeps on AC power
        /usr/bin/pmset -c sleep 0

        # Disk spindown timer: value in minutes, or 0 to disable
        # Set to 0 to prevent disk sleeping, which can interfere with system wakefulness on AC
        /usr/bin/pmset -c disksleep 0

        # Power Nap: 0 = disabled, 1 = enabled (allows background network activity during display sleep)
        /usr/bin/pmset -c powernap 1

        # ── Battery power ───────────────────────────────────────────────────────
        # Everything above is scoped -c (AC). These are -b (battery). Nothing in
        # this repo declared battery settings before, so they were unmanaged
        # drift: a UI tweak or a macOS update could change them and a rebuild
        # would not put them back.
        #
        # Idle sleep on battery: sleep after 5 minutes. The live value was 0
        # (never), so an open lid on battery never slept and just drained.
        # Lid-close sleep is not governed by this: the lid is handled by
        # my-lid-ac-watch below.
        /usr/bin/pmset -b sleep 5

        # Display sleep on battery: 2 minutes, matching the previous live value
        # so declaring it does not change screen behaviour.
        /usr/bin/pmset -b displaysleep 2
      '';
      serviceConfig = {
        RunAtLoad = true; # apply settings immediately when the daemon loads at boot
        KeepAlive = false; # run once and exit, no need to keep the process running
      };
    };

    # Re-apply the Apple job disables at boot: macOS drops `launchctl disable`
    # overrides from /var/db/com.apple.xpc.launchd/ at boot, so they are only
    # good for the current session. Also kills whatever was already running.
    launchd.daemons.disable-apple-jobs = {
      script = appleJobs {disable = true;};
      serviceConfig = {
        RunAtLoad = true;
        KeepAlive = false;
        StandardOutPath = "/var/log/disable-apple-jobs.log";
        StandardErrorPath = "/var/log/disable-apple-jobs.log";
        ProcessType = "Background";
        Nice = 10;
      };
    };

    # Watchdog: kill every listed Apple job every 5 minutes. Needed because a
    # disable does not unload jobs already loaded in the session, so they
    # relaunch on demand ("xpc event" / "ipc (mach)"), and `bootout` is
    # blocked by SIP while enabled.
    launchd.daemons.kill-apple-jobs = {
      script = appleJobs {
        disable = false;
        labels = watchdogJobLabels;
      };
      serviceConfig = {
        RunAtLoad = true;
        StartInterval = 300;
        StandardOutPath = "/var/log/kill-apple-jobs.log";
        StandardErrorPath = "/var/log/kill-apple-jobs.log";
        ProcessType = "Background";
        Nice = 10;
      };
    };

    # Fast watchdog for the two CPU hogs (corespotlightd, Spotlight.app).
    # SIGSTOP freezes them at 0% CPU without causing the kill -> xpc respawn
    # loop that burns CPU on every spawn. 5 s interval bounds the window after
    # a reboot or a fresh demand launch.
    launchd.daemons.freeze-spotlight = {
      script = freezeSpotlight;
      serviceConfig = {
        RunAtLoad = true;
        StartInterval = 5;
        StandardOutPath = "/var/log/freeze-spotlight.log";
        StandardErrorPath = "/var/log/freeze-spotlight.log";
        ProcessType = "Background";
        Nice = 10;
      };
    };

    # Keep `disablesleep` in sync with the power source, so closing the lid keeps
    # the machine awake on AC power only.
    #
    # Why a daemon and not a pmset setting: `pmset` cannot scope `disablesleep` to
    # one power source. The -a/-b/-c flags are accepted but ignored for that key;
    # it is one system-wide flag. Setting it by hand therefore also disables lid
    # sleep on battery, which means a closed lid in a bag stays awake and drains.
    # This daemon does the scoping that pmset will not.
    #
    # Why `disablesleep` at all: `pmset sleep 0` only defeats the idle timer. Lid
    # close is a separate clamshell event that powerd turns into an immediate
    # sleep request regardless of the idle timer. `disablesleep` is the only
    # pmset knob that makes powerd ignore the clamshell request.
    launchd.daemons.my-lid-ac-watch = {
      # Runs as root (LaunchDaemon in the system domain), which pmset requires.
      script = ''
        set -u

        log() { /bin/echo "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

        # Log only when the message changes, so a condition that stays broken
        # writes one line rather than one line every 20 seconds forever.
        last_msg=""
        note() {
          if [ "$1" != "$last_msg" ]; then
            log "$1"
            last_msg="$1"
          fi
        }

        # Current value of the system-wide disablesleep flag. `pmset -g` omits the
        # SleepDisabled line entirely when the flag is 0, so absence means 0.
        #
        # This is read back after every write because `pmset` exits 0 even when it
        # refuses the change, so its exit status proves nothing.
        read_disablesleep() {
          /usr/bin/pmset -g \
            | /usr/bin/awk '/SleepDisabled/ { print $2; found = 1 } END { if (!found) print 0 }'
        }

        # Read ExternalConnected from the IORegistry rather than parsing
        # `pmset -g ps`. The pmset output is localized, so it would break on a
        # non-English system locale. Prints Yes, No, or nothing.
        ac_state() {
          /usr/sbin/ioreg -rn AppleSmartBattery \
            | /usr/bin/awk -F' = ' '/"ExternalConnected"/ { gsub(/"/, "", $2); print $2; exit }'
        }

        # A LaunchDaemon starts as root; this fires only if someone runs the script
        # by hand, which would otherwise fail silently (see read_disablesleep).
        if [ "$(/usr/bin/id -u)" != 0 ]; then
          log "FATAL not running as root, pmset cannot apply anything; exiting"
          exit 1
        fi

        log "watcher starting, disablesleep=$(read_disablesleep)"

        while :; do
          state="$(ac_state)"
          case "$state" in
            Yes) want=1; source_name=ac ;;
            No)  want=0; source_name=battery ;;
            *)
              note "ERROR could not read ExternalConnected from IORegistry, leaving disablesleep untouched"
              /bin/sleep 20
              continue
              ;;
          esac

          current="$(read_disablesleep)"
          if [ "$current" != "$want" ]; then
            result="$(/usr/bin/pmset -a disablesleep "$want" 2>&1)"
            rc=$?
            current="$(read_disablesleep)"
            if [ "$current" = "$want" ]; then
              note "$source_name (ExternalConnected=$state) -> disablesleep=$want"
            else
              note "ERROR pmset -a disablesleep $want did not take effect (now=$current rc=$rc output=$result)"
            fi
          fi

          # Plain polling sleep, not a launchd StartInterval timer: this process
          # holds no power assertion and does not wake the system, so it costs
          # nothing while the machine sleeps.
          /bin/sleep 20
        done
      '';
      serviceConfig = {
        RunAtLoad = true; # apply the correct value at boot, before any lid close
        KeepAlive = true; # must stay resident to react to plug and unplug
        ThrottleInterval = 10; # if it crashes, do not respawn in a tight loop
        StandardOutPath = "/var/log/my-lid-ac-watch.log";
        StandardErrorPath = "/var/log/my-lid-ac-watch.log";
        ProcessType = "Background";
        Nice = 10;
      };
    };

    # Unattended dotfiles sync: the script is
    # private-dotfiles/chezmoi/dot_local/bin/executable_dotfiles-sync (mac-gated),
    # the schedule is here. Failures land in ~/Library/Logs/dotfiles-sync.log.
    # Disable: delete this block and `darwin-rebuild switch`.
    launchd.user.agents.dotfiles-sync = {
      serviceConfig = {
        ProgramArguments = [
          "/Users/${config.my.user.name}/.local/bin/dotfiles-sync"
        ];
        StartInterval = 300;
        RunAtLoad = true;
        StandardOutPath = "/Users/${config.my.user.name}/Library/Logs/dotfiles-sync.log";
        StandardErrorPath = "/Users/${config.my.user.name}/Library/Logs/dotfiles-sync.log";
        ProcessType = "Background";
        Nice = 10;
      };
    };

    # Private tunnel; the script is in private-dotfiles
    # (chezmoi/dot_local/bin/executable_laminar-tunnel).
    # Disable: delete this block and `darwin-rebuild switch`.
    launchd.user.agents.laminar-tunnel = {
      serviceConfig = {
        ProgramArguments = [
          "/Users/${config.my.user.name}/.local/bin/laminar-tunnel"
        ];
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 30; # a down VM must not mean one attempt per second
        StandardOutPath = "/Users/${config.my.user.name}/Library/Logs/laminar-tunnel.log";
        StandardErrorPath = "/Users/${config.my.user.name}/Library/Logs/laminar-tunnel.log";
        ProcessType = "Background";
        Nice = 10;
      };
    };
  };
}
