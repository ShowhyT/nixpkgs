{
  lib,
  stdenv,
  alsa-lib,
  alsa-plugins,
  autoPatchelfHook,
  copyDesktopItems,
  dbus,
  fetchFromGitHub,
  fontconfig,
  glib,
  glib-networking,
  gradle_9,
  gsettings-desktop-schemas,
  gtk3,
  hicolor-icon-theme,
  libglvnd,
  libsecret,
  libx11,
  libxext,
  libxi,
  libxrender,
  libxtst,
  makeDesktopItem,
  makeFontsConf,
  makeWrapper,
  nix-update-script,
  noto-fonts-cjk-sans,
  pipewire,
  python3,
  symlinkJoin,
  systemdLibs,
  temurin-bin-25,
  webkitgtk_4_1,
  wrapGAppsHook3,
  writableTmpDirAsHomeHook,
  writeText,
}:

let
  jdk = temurin-bin-25;
  gradle = gradle_9.override {
    javaToolchains = [ jdk ];
  };

  # Shared libraries needed by autoPatchelfHook and loaded at runtime via dlopen/JNI
  runtimeLibs = [
    stdenv.cc.cc.lib
    alsa-lib
    dbus
    fontconfig
    glib
    gtk3
    libglvnd
    libsecret
    libx11
    libxext
    libxi
    libxrender
    libxtst
    pipewire
    systemdLibs
    webkitgtk_4_1
  ];

  alsaPluginDir = symlinkJoin {
    name = "metrolist-alsa-plugins";
    paths = [
      "${alsa-plugins}/lib/alsa-lib"
      "${pipewire}/lib/alsa-lib"
    ];
  };

  # Minimal fontconfig for the build sandbox and tests only (not used at runtime)
  sandboxFontconfig = makeFontsConf {
    fontDirectories = [ ];
  };

  # Skiko does not fall back to system CJK fonts reliably, so bundle Noto CJK
  # (otherwise CJK titles render as tofu) while still including the system config.
  fontconfigFile = makeFontsConf {
    fontDirectories = [ noto-fonts-cjk-sans ];
    includes = [ "/etc/fonts/fonts.conf" ];
  };

  asoundConf = writeText "metrolist-asound.conf" ''
    pcm.!default {
      type pulse
      hint.description "Default ALSA Output (PipeWire/PulseAudio)"
    }
    ctl.!default {
      type pulse
    }
  '';

  gradleTestFilterInit = writeText "metrolist-test-filter.gradle" ''
    allprojects {
        tasks.withType(org.gradle.api.tasks.testing.Test).configureEach {
            filter {
                failOnNoMatchingTests = false
                // Windows-specific path tests fail with InvalidPathException on Linux
                excludeTestsMatching("*.WindowsAppIdentityTest")
                // Linux keyring timeout test is flaky without D-Bus and under load in the sandbox
                excludeTestsMatching("*.CredentialPersistenceTest.startupDeadlineKeepsTimedOutLinuxCredentialsPendingForRecovery")
                // Races between session teardown and local audio output restoration under sandbox load
                excludeTestsMatching("*.DeviceConnectManagerIntegrationTest.losingTheTargetRestoresLocalOutputWhileTheTargetKeepsPlaying")
            }
        }
    }
  '';
in

stdenv.mkDerivation (finalAttrs: {
  pname = "metrolist";
  version = "14.1.0";

  src = fetchFromGitHub {
    owner = "MetrolistGroup";
    repo = "Metrolist";
    tag = "v${finalAttrs.version}";
    hash = "sha256-FVO6RbrGt152FUcHeSe8ZOJ38xsSyF09E5SeU8luKt0=";
    fetchSubmodules = true;
  };

  strictDeps = true;

  nativeBuildInputs = [
    autoPatchelfHook
    copyDesktopItems
    gradle
    jdk
    makeWrapper
    # used by the packaging integrity verifier in desktopApp/packaging-integrity.gradle.kts
    python3
    wrapGAppsHook3
    writableTmpDirAsHomeHook
  ];

  buildInputs = runtimeLibs ++ [
    glib-networking
    gsettings-desktop-schemas
    hicolor-icon-theme
  ];

  mitmCache = gradle.fetchDeps {
    inherit (finalAttrs) pname;
    data = ./deps.json;
  };

  postPatch = ''
    # The Nix java launcher is a wrapper script; CDS generation needs the real ELF binary.
    substituteInPlace desktopApp/build.gradle.kts \
      --replace-fail 'File(toolchainHome.get(), "bin/$javaName").copyTo(java, overwrite = true)' \
      'File(toolchainHome.get(), "bin/.java-wrapped").copyTo(java, overwrite = true)'

    # Disable Sentry telemetry so its POST requests do not end up in the mitm-cache.
    cat >> androidApp/build.gradle.kts <<'EOF'
    sentry {
        telemetry.set(false)
    }
    EOF

    cat >> desktopApp/proguard-rules.pro <<'EOF'

    # FileKit mac-specific FoundationLibrary ID class is unused on Linux
    -dontnote io.github.vinceglb.filekit.dialogs.platform.mac.**
    EOF
  '';

  gradleFlags = [
    "-Dfile.encoding=utf-8"
    "--parallel"
    "--no-configuration-cache"
    "-Dorg.gradle.caching=false"
    "-Dorg.gradle.java.installations.auto-download=false"
    "--init-script=${gradleTestFilterInit}"
  ];

  gradleBuildTask = ":desktopApp:createReleaseDistributable";
  gradleCheckTask = ":desktopApp:check :shared:desktopTest";

  # Make mitmCache record exactly the tasks that run during build and check
  gradleUpdateTask = "${finalAttrs.gradleBuildTask} ${finalAttrs.gradleCheckTask}";

  doCheck = true;

  # Stripping breaks the jpackage launcher and the bundled jlink runtime
  dontStrip = true;
  dontWrapGApps = true;

  preConfigure = ''
    gradleFlagsArray+=("-Dorg.gradle.workers.max=$NIX_BUILD_CORES")
  '';

  # Native libraries and fontconfig for checkRuntime, CDS generation and tests in the sandbox.
  # Exported variables persist into checkPhase, so no separate preCheck is needed.
  preBuild = ''
    export LD_LIBRARY_PATH="${lib.makeLibraryPath runtimeLibs}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export FONTCONFIG_FILE="${sandboxFontconfig}"
  '';

  installPhase = ''
    runHook preInstall

    appDir="desktopApp/build/compose/binaries/main-release/app/Metrolist"
    test -d "$appDir"

    install -d "$out/opt/metrolist" "$out/bin"
    cp -a "$appDir/." "$out/opt/metrolist/"

    # Drop the CDS archive, it is incompatible with the runtime --add-opens/--enable-native-access flags.
    # patchLinuxLauncher copies the config to Metrolist.bin.cfg (the one actually read by
    # Metrolist.bin), so patch every launcher config, not only Metrolist.cfg.
    rm -f "$out/opt/metrolist/lib/runtime/lib/server/"classes*.jsa
    for cfg in "$out"/opt/metrolist/lib/app/*.cfg "$out"/opt/metrolist/bin/*.cfg; do
      [ -f "$cfg" ] || continue
      sed -i \
        -e '/-XX:SharedArchiveFile=/d' \
        -e '/-Xshare:/d' \
        -e '/-XX:+AutoCreateSharedArchive/d' \
        -e '/-XX:+VerifySharedSpaces/d' \
        "$cfg"
    done

    install -Dm644 desktopApp/src/desktopMain/resources/logo.png \
      "$out/share/icons/hicolor/512x512/apps/metrolist.png"
    install -Dm644 desktopApp/src/desktopMain/resources/logo.svg \
      "$out/share/icons/hicolor/scalable/apps/metrolist.svg"

    runHook postInstall
  '';

  # gappsWrapperArgs is fully populated (XDG_DATA_DIRS, GDK_PIXBUF_MODULE_FILE, ...)
  # only in preFixupPhases, so the wrapper must be created here rather than in installPhase.
  preFixup = ''
    makeWrapper "$out/opt/metrolist/bin/Metrolist" "$out/bin/metrolist" \
      "''${gappsWrapperArgs[@]}" \
      --prefix PATH : "${lib.makeBinPath [ libsecret ]}" \
      --suffix LD_LIBRARY_PATH : "${lib.makeLibraryPath runtimeLibs}" \
      --set-default ALSA_CONFIG_PATH "${asoundConf}" \
      --set-default ALSA_PLUGIN_DIR "${alsaPluginDir}" \
      --set FONTCONFIG_FILE "${fontconfigFile}" \
      --set METROLIST_LAUNCHER "$out/bin/metrolist"
  '';

  passthru.updateScript = nix-update-script { };

  desktopItems = [
    (makeDesktopItem {
      name = "metrolist";
      desktopName = "Metrolist";
      exec = "metrolist %U";
      icon = "metrolist";
      comment = "Metrolist music client";
      categories = [
        "AudioVideo"
        "Audio"
        "Player"
      ];
      terminal = false;
      startupWMClass = "Metrolist";
      mimeTypes = [
        "x-scheme-handler/metrolist-auth"
        "x-scheme-handler/metrolist"
      ];
    })
  ];

  meta = {
    description = "YouTube Music desktop client";
    homepage = "https://github.com/MetrolistGroup/Metrolist";
    license = lib.licenses.gpl3Only;
    platforms = lib.platforms.linux;
    mainProgram = "metrolist";
    sourceProvenance = with lib.sourceTypes; [
      fromSource
      binaryBytecode
      binaryNativeCode
    ];
  };
})
